# frozen_string_literal: true

require 'pathname'
require 'fileutils'
require 'etc'
require 'tmpdir'
require 'digest'
require 'time'
require_relative 'errors'
require_relative '../../lib/site_config'
require_relative '../../lib/log'
require_relative 'pinned_dir'

module Handlers
  # File operations confined to the allowed directories and kept away from the
  # denied paths inside them.
  module Files
    MAX_FILE_READ  = OodApi::SiteConfig.limit('OOD_API_MAX_FILE_READ', 10 * 1024 * 1024)
    MAX_FILE_WRITE = OodApi::SiteConfig.limit('OOD_API_MAX_FILE_WRITE', 50 * 1024 * 1024)

    # Every way the filesystem says "no room", mapped to 507 rather than a bare
    # 500. EDQUOT is the one that actually bites on HPC sites — a per-user home
    # quota is far more common than a genuinely full filesystem — and ENOSPC
    # covers exhausted inodes as well as exhausted blocks. Errno constants are
    # platform-dependent, so look them up rather than naming them directly.
    OUT_OF_SPACE_ERRORS = [:ENOSPC, :EDQUOT, :EFBIG].filter_map do |name|
      Errno.const_get(name) if Errno.const_defined?(name)
    end.freeze

    # Filesystem complaints about the shape of the path itself. Each is the
    # caller's mistake, not a server fault: a component that is not a directory,
    # a symlink loop, or a name longer than the filesystem allows. They escaped
    # as blank 500s on REST and as -32603 protocol errors on MCP.
    #
    # EEXIST is here because a symlink loop makes `exist?` false — the kernel
    # answers ELOOP, not "no" — so `mkpath` runs on a parent that is already
    # there and raises. Listing it centrally keeps every method that shares
    # this rescue consistent; mkdir additionally maps it to its own message.
    BAD_PATH_ERRORS = [:ENOTDIR, :ELOOP, :ENAMETOOLONG, :EISDIR, :EINVAL, :EEXIST].filter_map do |name|
      Errno.const_get(name) if Errno.const_defined?(name)
    end.freeze

    # What a client is told for each thing the filesystem can say. ENXIO is a
    # FIFO with no reader; with one, the open succeeds and the type check on
    # the open file refuses it.
    FILESYSTEM_ERRORS = {
      [Errno::EACCES]                => [ForbiddenError, 'Permission denied'],
      [Errno::EPERM]                 => [ForbiddenError, 'Operation not permitted'],
      [Errno::EROFS]                 => [ForbiddenError, 'Read-only file system'],
      [Errno::ENXIO]                 => [ValidationError, 'Not a regular file'],
      [Errno::ENOTEMPTY]             => [ValidationError, 'Directory not empty'],
      [Errno::EEXIST]                => [ValidationError, 'Path already exists'],
      [Errno::EBUSY, Errno::ETXTBSY] => [ValidationError, 'File or directory is in use'],
      [Errno::EIO, Errno::ESTALE]    => [FilesystemError, 'The filesystem reported an error'],
      [Errno::EMFILE, Errno::ENFILE] => [ValidationError, 'Too many files are open; a smaller directory tree may work']
    }.freeze

    def self.out_of_space_message(err)
      case err
      when Errno::EDQUOT then 'Disk quota exceeded'
      when Errno::EFBIG then 'File too large for the filesystem'
      else 'No space left on device'
      end
    end

    # --- public API ---

    # How file operations are carried out on this host: `:pinned` wherever
    # PinnedDir works, `:path_checked` on systems that never had /proc/self/fd
    # (macOS development), and `:unavailable` on a Linux host that is missing
    # it. That last case is refused outright. The pinned method is what makes
    # the path rules hold against a swapped symlink, and a control that turns
    # itself off without a word is worse than one that is plainly absent.
    def self.access_mode
      return :pinned if PinnedDir.supported?

      PinnedDir.expected? ? :unavailable : :path_checked
    end

    def self.require_file_access!
      return unless access_mode == :unavailable

      raise NotSupportedError,
            'File access is unavailable on this host: /proc/self/fd is not mounted, ' \
            'and file operations cannot be done safely without it'
    end

    # One thing in a listing: where it is, and what it is. The stat is of the
    # entry itself, so a symlink is reported as a link. It carries the path
    # written in the link, which is the link's own content, and nothing about
    # the thing at that path, which may be outside the allowed directories.
    Entry = Struct.new(:path, :stat, :link_target) do
      def basename = path.basename
      def directory? = stat.directory?
      def symlink? = stat.symlink?
      def to_s = path.to_s
    end

    # @return [Array<Entry>, Entry] the directory's entries, or the file itself
    def self.list(path:)
      reading { list_entries(path) }
    end

    def self.list_entries(path)
      translating_errors do
        p = checked_path(path)
        raise Errno::ENOENT unless p.exist?
        next Entry.new(p, backend.stat(p)) unless p.directory?

        # Joined as strings: a name need not be valid UTF-8, and Pathname#+
        # raises on one that is not.
        entries = backend.children(p).map do |name, stat, target|
          Entry.new(Pathname.new(File.join(p.to_s, name)), stat, target)
        end
        entries.sort_by { |entry| [entry.directory? ? 0 : 1, entry.basename.to_s.scrub.downcase] }
      end
    end

    FIND_MAX_RESULTS = 100
    FIND_MAX_DIRECTORIES = 500
    FIND_MAX_DEPTH = 8
    # A name's {a,b} groups are expanded once, up front, into plain patterns.
    # Left to the matcher, each combination of alternatives is tried against
    # every entry, which makes a name with many groups expensive enough to
    # stall the app. The length and the number of expanded patterns are
    # limited before any directory is read.
    FIND_MAX_NAME_BYTES = 255
    FIND_MAX_PATTERNS = 64

    # Files and directories under `path` whose names match `name`, a shell
    # pattern such as `*.out`, with ASCII letters in either case. The search lists one directory at a time
    # through #list, so every check a listing makes applies at every level:
    # a directory the site refuses is skipped and counted, and a link to a
    # directory is reported but not followed. It stops at FIND_MAX_RESULTS
    # matches, FIND_MAX_DIRECTORIES directories or FIND_MAX_DEPTH levels and
    # says so.
    #
    # With an `order`, :largest or :newest, only regular files count, the
    # search does not stop at FIND_MAX_RESULTS matches, and the
    # FIND_MAX_RESULTS biggest or most recently modified are kept, in that
    # order.
    #
    # @return [Hash] :matches (Array<Entry>), :truncated, :skipped
    def self.find(path:, name:, order: nil)
      pattern = name.to_s
      if pattern.strip.empty? || pattern.include?('/') || pattern.include?("\0")
        raise ValidationError, 'name must be a file name pattern without a slash, such as *.out'
      end

      if pattern.bytesize > FIND_MAX_NAME_BYTES
        raise ValidationError, "name may be at most #{FIND_MAX_NAME_BYTES} bytes long"
      end

      search = Search.new(expand_braces(pattern), order: find_order(order))
      holding_alias_targets { search.run(path.to_s) }
    end

    # The order a search keeps its matches in: nil, :largest or :newest.
    def self.find_order(order)
      return nil if order.nil? || order.to_s.empty?
      return order.to_sym if Search::ORDERS.key?(order.to_s.to_sym)

      raise ValidationError, 'order must be largest or newest'
    end

    # The most nodes of a name's brace structure that expanding it may visit.
    FIND_MAX_EXPANSION_STEPS = 4096

    # The plain patterns a name stands for once its {a,b} groups, which may
    # nest, are expanded; an escaped brace or comma is literal, as is a brace
    # with no partner. The braces are paired once, in a single pass, and the
    # patterns are built from that structure without rescanning the name. It
    # refuses as soon as more than FIND_MAX_PATTERNS are produced, or if the
    # structure is larger than FIND_MAX_EXPANSION_STEPS.
    def self.expand_braces(pattern)
      steps = [0]
      expand_sequence(parse_braces(pattern), steps).uniq
    end

    # A sequence is an array of literal strings and groups; a group is an array
    # of alternatives, each a sequence.
    def self.parse_braces(pattern)
      frames = [[[], []]] # [alternatives so far, current sequence]
      chars = pattern.chars
      index = 0
      while index < chars.size
        token = chars[index] == '\\' ? chars[index, 2].join : chars[index]
        index += token.length
        case token
        when '{' then frames.push([[], []])
        when ',' then frames.size > 1 ? close_alternative(frames.last) : append_literal(frames.last[1], token)
        when '}' then frames.size > 1 ? append_group(frames) : append_literal(frames.last[1], token)
        else append_literal(frames.last[1], token)
        end
      end
      unwind_all(frames)
    end

    def self.append_literal(sequence, text)
      sequence.last.is_a?(String) ? sequence.last << text : sequence << +text
    end

    def self.close_alternative(frame)
      frame[0] << frame[1]
      frame[1] = []
    end

    def self.append_group(frames)
      alternatives, sequence = frames.pop
      group = [*alternatives, sequence]
      frames.last[1] << group
    end

    # Braces still open at the end have no partner: each becomes a literal
    # brace followed by what it held, its commas literal too.
    def self.unwind_all(frames)
      while frames.size > 1
        alternatives, sequence = frames.pop
        literal = ['{']
        alternatives.each { |alt| literal.concat(alt).push(',') }
        literal.concat(sequence)
        literal.each { |item| item.is_a?(String) ? append_literal(frames.last[1], item) : frames.last[1] << item }
      end
      frames.first[1]
    end

    def self.expand_sequence(sequence, steps)
      sequence.reduce(['']) do |results, item|
        count_step(steps)
        options = item.is_a?(String) ? [item] : item.flat_map { |alternative| expand_sequence(alternative, steps) }
        refuse_too_many(results.size * options.size)
        results.product(options).map(&:join)
      end
    end

    def self.count_step(steps)
      steps[0] += 1
      raise ValidationError, 'name has too many {...} groups' if steps[0] > FIND_MAX_EXPANSION_STEPS
    end

    def self.refuse_too_many(count)
      return if count <= FIND_MAX_PATTERNS

      raise ValidationError, "name expands to more than #{FIND_MAX_PATTERNS} patterns"
    end

    # One run of #find, breadth first.
    class Search
      ORDERS = {
        # Ties go by path, so the same tree always gives the same answer.
        largest: ->(entry) { [-entry.stat.size, entry.path.to_s] },
        newest:  ->(entry) { [-entry.stat.mtime.to_r, entry.path.to_s] }
      }.freeze

      # People seldom mean the case of what they type, so *Cell* finds
      # cell-growth.csv. fnmatch folds ASCII letters only.
      CASE = File::FNM_CASEFOLD

      def initialize(patterns, order: nil)
        @patterns = patterns
        @order = ORDERS.fetch(order) if order
        @matches = []
        @found = 0
        @hidden_dirs = {}
        @skipped = 0
        @searched = 0
        @truncated = false
        @limits = []
      end

      # Hidden directories, and everything below them, are searched after
      # the rest. Names starting with a dot sort first, and in a home
      # directory they are mostly caches and package libraries, which would
      # otherwise use up the directory limit before the user's own work.
      def run(start)
        @queue = [[start, 0]]
        @hidden = []
        until done? || full?
          dir, depth = @queue.shift || @hidden.shift
          entries = entries_of(dir, depth)
          entries&.each { |entry| visit(entry, depth, hidden_below?(dir)) }
        end
        stop_short unless done?
        keep_first if @order
        { matches: @matches.first(FIND_MAX_RESULTS), found: @found, truncated: @truncated, limits: @limits.uniq,
          skipped: @skipped }
      end

      private

      def stop_short
        stopped(enough_matches? ? :matches : :directories)
      end

      def done?
        @queue.empty? && @hidden.empty?
      end

      def hidden_below?(dir)
        @hidden_dirs.key?(dir)
      end

      # Which limit cut the search short: :matches, :directories or :depth.
      def stopped(limit)
        @truncated = true
        @limits << limit
      end

      def full?
        enough_matches? || @searched >= FIND_MAX_DIRECTORIES
      end

      # An ordered search can't stop early: the file it wants may come last.
      def enough_matches?
        !@order && @matches.size >= FIND_MAX_RESULTS
      end

      # Only the first FIND_MAX_RESULTS in the order are held, so a large
      # tree costs no more memory than an ordinary search.
      def keep_first
        @matches = @matches.sort_by(&@order).first(FIND_MAX_RESULTS)
      end

      def collect(entry)
        return unless match?(entry)

        @matches << entry
        @found += 1
        keep_first if @order && @matches.size >= 2 * FIND_MAX_RESULTS
      end

      # A refused starting directory is the caller's error, as is a start
      # that is not a directory; a refused one below it is skipped and counted.
      def entries_of(dir, depth)
        Files.recheck_alias_targets
        entries = Files.list(path: dir)
        unless entries.is_a?(Array)
          raise ValidationError, 'path is not a directory' if depth.zero?

          return nil
        end

        @searched += 1
        entries
      rescue Error
        raise if depth.zero?

        @skipped += 1
        nil
      end

      def match?(entry)
        return false if @order && !entry.stat.file?

        base = entry.basename.to_s
        base.valid_encoding? && @patterns.any? { |pattern| File.fnmatch?(pattern, base, CASE) }
      end

      def visit(entry, depth, hidden)
        # Past the limit, the search stopped short only if this entry would
        # have matched or is a directory that might hold matches.
        return stopped_at_matches(entry) if enough_matches?

        collect(entry)
        return unless entry.directory?
        return stopped(:depth) unless depth < FIND_MAX_DEPTH

        enqueue(entry.path.to_s, depth + 1, hidden || entry.basename.to_s.start_with?('.'))
      end

      def stopped_at_matches(entry)
        stopped(:matches) if entry.directory? || match?(entry)
      end

      def enqueue(dir, depth, hidden)
        if hidden
          @hidden_dirs[dir] = true
          @hidden << [dir, depth]
        else
          @queue << [dir, depth]
        end
      end
    end

    # True only for a value that converts to a positive integer. Infinity and
    # NaN raise from to_i rather than returning something comparable, so the
    # conversion has to be guarded rather than trusted.
    def self.positive_size?(value)
      Integer(value).positive?
    rescue TypeError, ArgumentError, RangeError
      false
    end

    # Up to `limit` bytes of a file both backends have opened and checked,
    # from its start or, with `from_end`, its end.
    def self.read_open(file, limit:, refuse_larger:, from_end:)
      raise PayloadTooLargeError, "File too large (max #{limit} bytes)" if refuse_larger && file.stat.size > limit

      file.seek([file.stat.size - limit, 0].max) if from_end
      file.read(limit) || ''
    end

    def self.read(path:, max_size: nil, from_end: false)
      # Guard here as well as at the route: MCP passes max_size straight
      # through, and a negative would reach File.read and raise ArgumentError.
      # `to_i` is not safe on its own — JSON's `1e400` parses to
      # Float::INFINITY, whose to_i raises FloatDomainError. The REST route's
      # /\A\d+\z/ blocks that spelling, so MCP was the only way in.
      raise ValidationError, 'max_size must be greater than zero' if max_size && !positive_size?(max_size)

      limit = max_size ? [Integer(max_size), MAX_FILE_READ].min : MAX_FILE_READ
      reading do
        translating_errors('File not found') do
          backend.read(inside_root(checked_path(path)), limit: limit, refuse_larger: !max_size, from_end: from_end)
        end
      end
    end

    # What a client needs to know about a file before changing it, without
    # its content: whether it exists, its kind, size, mode and modification
    # time, and for a file whether it holds text and its digest. The path is
    # checked as for read_file, the user's own links are followed as every
    # file operation follows them, and a denied path is refused.
    #
    # @return [Hash] { exists: false } for a path with nothing at it
    def self.info(path:)
      reading do
        translating_errors do
          steady_facts(checked_path(path))
        rescue Errno::ENOENT
          { exists: false }
        end
      end
    end

    # The stat and the content are read one after the other, so a file that
    # changed between them is looked at again; one that keeps changing, such
    # as a job's output being written, is refused rather than described by
    # facts from two different moments.
    def self.steady_facts(path, tries: 2)
      tries.times do
        stat = backend.stat(path)
        facts = { exists: true, type: info_type(stat), size: stat.size, mode: format('%04o', stat.mode & 0o7777),
                  executable: stat.mode.anybits?(0o111), modified: stat.mtime.utc.iso8601 }
        return facts unless stat.file?

        content = content_facts(path, stat.size)
        return facts.merge(content.except(:bytes)) if unchanged?(stat, backend.stat(path), content[:bytes])
      end
      raise FilesystemError, 'The file changed while it was being looked at; try again once it stops changing'
    end

    def self.unchanged?(before, after, bytes_read)
      same = [:dev, :ino, :size, :mtime].all? { |field| before.public_send(field) == after.public_send(field) }
      same && (bytes_read.nil? || bytes_read == before.size)
    end

    def self.info_type(stat)
      if stat.file? then 'file'
      elsif stat.directory? then 'directory'
      else
        'other'
      end
    end

    # How much of a file too big to digest is looked at to judge whether it
    # holds text.
    TEXT_SAMPLE = 8192

    # Whether a file holds text, and its SHA-256 when it is no bigger than a
    # read may be. Text means no NUL byte and valid UTF-8; a sample may end
    # part way through a character, which is up to three bytes short.
    def self.content_facts(path, size)
      whole = size <= MAX_FILE_READ
      bytes = backend.read(path, limit: whole ? MAX_FILE_READ : TEXT_SAMPLE, refuse_larger: false).b
      cut = whole ? [0] : (0..[3, bytes.bytesize].min)
      text = !bytes.include?("\0") && cut.any? { |short| utf8?(bytes.byteslice(0, bytes.bytesize - short)) }
      return { binary: !text } unless whole

      { binary: !text, sha256: Digest::SHA256.hexdigest(bytes), bytes: bytes.bytesize }
    end

    def self.utf8?(bytes)
      bytes.dup.force_encoding(Encoding::UTF_8).valid_encoding?
    end

    def self.write(path:, content:, append: false)
      raise ValidationError, 'content must be a string' unless content.is_a?(String)
      raise PayloadTooLargeError, "Content too large (max #{MAX_FILE_WRITE} bytes)" if content.bytesize > MAX_FILE_WRITE

      translating_errors do
        writable_path(path).tap { |p| backend.write(p, content, append: append) }
      end
    end

    def self.mkdir(path:)
      translating_errors do
        writable_path(path, directory: true).tap { |p| backend.mkdir(p) }
      end
    end

    def self.touch(path:)
      translating_errors do
        writable_path(path).tap { |p| backend.touch(p) }
      end
    end

    # A checked path, not an allowed root itself, whose directory is also
    # safe to create or change an entry in. An existing directory is left to
    # the operation, which refuses to write it or make it again.
    def self.writable_path(path, directory: false)
      inside_root(checked_path(path)).tap do |p|
        deny_unsafe_parent!(p, creating_directory: directory) unless p.directory?
      end
    end

    # --- shared directories ---

    # The temp roots, where every user can create files.
    def self.temp_roots
      [Pathname.new('/tmp'), Pathname.new(Dir.tmpdir)].map { |root| root.exist? ? root.realpath : root }.uniq
    end

    def self.path_under_home?(path)
      home = Pathname.new(Dir.home)
      real = resolved_destination(Pathname.new(path.to_s))
      [home, (home.realpath if home.exist?)].compact.any? { |root| path_under?(real, root) }
    end

    def self.temp_root?(path)
      real = resolved_destination(Pathname.new(path.to_s))
      temp_roots.any? { |root| path_under?(real, root) }
    end

    # Why an entry should not be made or changed in a directory, or nil when
    # it may. Anyone can replace what is in a directory writable by everyone
    # without the sticky bit. In one with the sticky bit, such as /tmp,
    # anyone can make a name first, so only a new directory, which is then
    # the user's own, may be made there and files go in a directory of the
    # user's own. In a temp root, another user's directory is refused too.
    # Elsewhere, such as a project directory a group shares, a directory
    # owned by someone else is left to its permissions.
    #
    # @param stat [File::Stat] the directory's
    # @param creating_directory [Boolean] whether the entry made in it is a new directory
    # @param temp [Boolean] whether the directory is in a temp root
    def self.unsafe_directory_reason(stat, creating_directory:, temp:)
      if stat.world_writable?
        return 'is writable by everyone without the sticky bit' unless stat.sticky?
        return nil if stat.uid == Process.euid || creating_directory

        return 'is shared by every user; only a directory of the user\'s own inside it can hold the file'
      end
      return nil if stat.uid == Process.euid || !temp

      'belongs to another user'
    end

    # Refuses a change in the directory `path` would be made in: its parent,
    # or the nearest one that exists, under which a directory is made first.
    def self.deny_unsafe_parent!(path, creating_directory: false)
      parent = path.parent
      existing = parent
      existing = existing.parent until existing.exist? || existing.root?
      deny_unsafe_directory!(existing, creating_directory: creating_directory || existing != parent)
    end

    def self.deny_unsafe_directory!(dir, creating_directory: false)
      real = dir.realpath
      deny_unsafe_stat!(real, real.stat, creating_directory: creating_directory)
    end

    # The same judgement on a directory already resolved and looked at, such
    # as one held open: `real` is where it is, `stat` its own.
    def self.deny_unsafe_stat!(real, stat, creating_directory: false)
      reason = unsafe_directory_reason(stat, creating_directory: creating_directory, temp: temp_root?(real))
      raise ForbiddenError, "Access denied: #{real} #{reason}" if reason
    end

    # Permissions for what this app creates: private in a temp root, where
    # other users could otherwise read it, and the usual ones elsewhere,
    # which the umask then narrows.
    #
    # @return [Array(Integer, Integer)] the file mode and the directory mode
    def self.creation_modes(path)
      temp_root?(path) ? [0o600, 0o700] : [0o666, 0o777]
    end

    def self.delete(path:, recursive: false)
      translating_errors do
        require_file_access!
        p = normalize_path(path)
        p.symlink? ? validate_link_location!(p) : validate_path!(p)
        raise Errno::ENOENT unless p.exist? || p.symlink?

        # A link is removed as a link, even one that points at an allowed
        # top-level directory.
        inside_root(p) unless p.symlink?
        remove(p, recursive)
        { path: p.to_s, deleted: true }
      end
    end

    # A recursive delete that fails part-way has already removed something,
    # and the caller needs to know that the tree is no longer whole.
    #
    # Only a failure of the filesystem during the walk counts. A refusal by
    # the path rules comes before anything is touched.
    def self.remove(path, recursive)
      backend.delete(path, recursive: recursive)
    rescue SystemCallError => e
      raise unless recursive

      begin
        translating_errors { raise e }
      rescue Error => err
        raise err.class, "#{err.message}. Part of the directory may already have been removed"
      end
    end

    # The path every operation but delete works on: normalised, and checked
    # against the allowed roots and the deny-list.
    def self.checked_path(path)
      require_file_access!
      normalized = normalize_path(path)
      validate_path!(normalized)
      normalized
    end

    # An allowed directory can be listed but not read, written, replaced or
    # removed as a whole. Said plainly here: the operations work from the
    # parent directory, which for one of these is outside what is allowed,
    # and "not in allowed directories" would be the wrong answer.
    def self.inside_root(path)
      return path unless path.directory? && allowed_path_roots.include?(path.realpath)

      raise ValidationError, 'This is one of the allowed top-level directories; work on something inside it'
    end

    # How the operations are carried out on this host. See access_mode.
    def self.backend
      PinnedDir.supported? ? PinnedFiles : PathCheckedFiles
    end

    # Turns what the filesystem said into the error a client should see. The
    # path checks run inside it as well as the operation: they touch the
    # filesystem too, and a path that changes underneath them raises from
    # there.
    def self.translating_errors(not_found = 'Path not found')
      yield
    rescue Errno::ENOENT
      raise NotFoundError, not_found
    rescue *OUT_OF_SPACE_ERRORS => e
      raise StorageError, out_of_space_message(e)
    rescue SystemCallError => e
      kind, message = FILESYSTEM_ERRORS.find { |errors, _| errors.any? { |error| e.is_a?(error) } }&.last
      raise kind, message if kind
      # Ruby appends the call and the path, which here is an internal
      # descriptor path and not the one the caller gave.
      raise ValidationError, e.message.sub(/ (@|-) .*/m, '') if BAD_PATH_ERRORS.any? { |error| e.is_a?(error) }

      raise
    end

    # Removing a symlink unlinks the link and never touches its target, so the
    # policy applies to where the link is, not to where it points. Judging it
    # by its target made a dangling link, or one pointing outside the allowed
    # roots, impossible to remove.
    def self.validate_link_location!(link)
      location = link.parent.realpath.join(link.basename)
      unless allowed_path_roots.any? { |root| path_under?(location, root) }
        raise ForbiddenError, 'Access denied: path not in allowed directories'
      end

      deny_sensitive!(link, location)
    end

    # The policy applied to a path the kernel has already resolved, so there
    # is nothing left in it to re-point: it must be inside an allowed root and
    # must not be, or be an alias of, anything on the deny-list.
    def self.validate_real!(real)
      unless allowed_path_roots.any? { |root| path_under?(real, root) }
        raise ForbiddenError, 'Access denied: path not in allowed directories'
      end

      deny_sensitive!(real, real)
      deny_aliases!(real)
      deny_by_inode!(real)
      # The entry itself: a symlink's target is pinned and judged on its own,
      # and the link can still be removed.
      deny_system_filesystem!(safe_lstat(Pathname.new(real)), real)
    end

    # --- path validation ---

    # Single chokepoint for every file operation, so path-shape rejections
    # belong here rather than in each caller.
    #
    # The encoding check guards the security check itself: Pathname#ascend
    # matches against a regex, which raises ArgumentError on invalid UTF-8, and
    # validate_path! calls it via find_real_parent. So a path with one stray
    # byte crashed out of the allowed-roots and deny-list checks before they
    # could reach a verdict — a 500 rather than a refusal. Reject it here, as a
    # malformed request, so the checks always run on something well-formed.
    def self.normalize_path(path_str)
      raw = path_str.to_s
      raise ValidationError, 'path contains a null byte' if raw.include?("\0")
      raise ValidationError, 'path is not valid UTF-8' unless raw.valid_encoding?

      Pathname.new(File.expand_path(raw))
    rescue ArgumentError
      # File.expand_path raises for `~name` when there is no such user.
      raise ValidationError, 'path could not be expanded'
    end

    def self.validate_path!(path)
      allowed_roots = allowed_path_roots
      real_path = path.exist? ? path.realpath : find_real_parent(path)
      allowed = allowed_roots.any? { |root| path_under?(real_path, root) }
      raise ForbiddenError, 'Access denied: path not in allowed directories' unless allowed

      deny_sensitive!(path, real_path)
      deny_system_filesystem!(safe_stat(real_path), path)
      # real_path stops at the nearest existing ancestor, which is not where
      # the write lands when a component above the target is a symlink. Check
      # the true destination against both the allowed roots and the deny-list.
      destination = resolved_destination(path)
      unless allowed_roots.any? { |root| path_under?(destination, root) }
        raise ForbiddenError, 'Access denied: path not in allowed directories'
      end

      # Order matters and is load-bearing. resolved_destination resolves
      # symlinked ANCESTORS but not a symlinked leaf; resolve_link_chain,
      # inside deny_dangling_symlink!, resolves a leaf chain but not its
      # ancestors. Neither is complete alone, and they disagree for a leaf
      # link whose own path runs through a symlinked directory. The accurate
      # one for that shape must vote first, so do not move the checks above
      # below this line.
      deny_sensitive!(path, destination)
      deny_aliases!(destination)
      deny_dangling_symlink!(path)
      deny_by_inode!(path)
    end

    # Follow a symlink chain to its end, lexically. realpath cannot do this
    # when the final target does not exist, which is the whole case this
    # guards. A single readlink is not enough either: with a -> b -> denied,
    # one hop reports `b`, an innocuous name, and the real destination is
    # never examined — that let a two-hop chain write outside every allowed
    # root, not just past the deny-list.
    MAX_SYMLINK_HOPS = 32

    def self.resolve_link_chain(path)
      current = path
      MAX_SYMLINK_HOPS.times do
        return current unless current.symlink?

        current = Pathname.new(File.expand_path(File.readlink(current.to_s), current.dirname.to_s))
      end
      # Still a link after the cap: a loop, or nested past anything legitimate.
      raise ForbiddenError, 'Access denied: symbolic link could not be resolved'
    end

    # A symlink whose target does not exist yet defeats every other check here.
    # `exist?` follows the link, so a dangling one is "missing": validate_path!
    # takes find_real_parent, which ascends the LINK's own path and reports the
    # link's directory rather than the target's. A link at /tmp/x -> ~/.bashrc
    # therefore resolves to /tmp, passes the allowed-roots test, and reaches
    # deny_sensitive! as the pair (/tmp/x, /tmp) — neither is under $HOME, so
    # the deny-list never fires. deny_by_inode! then returns early for the same
    # reason. The subsequent write follows the link and creates the file at the
    # target.
    #
    # That is the persistence case the deny-list exists to stop, and absent
    # files are exactly the ones worth planting: .bashrc and .zshrc are missing
    # on plenty of HPC accounts, and ~/.ssh/authorized_keys on any account that
    # has never used key auth.
    #
    # readlink is resolved lexically against the link's directory rather than
    # with realpath, because realpath on a dangling link raises ENOENT — the
    # very case this guards. Relative targets ("../../.bashrc") resolve
    # correctly through expand_path.
    def self.deny_dangling_symlink!(path)
      return unless path.symlink?

      target = resolve_link_chain(path)
      # The allowed roots are realpath'd, so the target must be too or nothing
      # matches: on macOS Dir.tmpdir is /var/folders/... while its realpath is
      # /private/var/folders/.... The target itself may not exist, so resolve
      # through its nearest existing ancestor, as validate_path! does.
      resolved = target.exist? ? target.realpath : resolved_destination(target)

      deny_sensitive!(target, resolved)
      raise ForbiddenError, 'Access denied: path not in allowed directories' unless
        allowed_path_roots.any? { |root| path_under?(resolved, root) }
    rescue SystemCallError
      # Unreadable link: refuse rather than guess where it points.
      raise ForbiddenError, 'Access denied: symbolic link could not be resolved'
    end

    # Name-based checks cannot see a hardlink: a second name for a denied
    # inode resolves to itself, so realpath reports the alias, not the
    # original. Compare device+inode against the denied files themselves.
    def self.deny_by_inode!(path)
      return unless path.exist?
      return if path.directory?

      target = safe_lstat(path)
      deny_inode!(target) if target
    end

    # The same check on a stat, which for an open file cannot be of anything
    # but the file that will be read or written.
    def self.deny_inode!(target)
      return if target.nlink < 2 # not hardlinked; the name checks already covered it

      denied_inodes.each do |(dev, ino), label|
        next unless target.dev == dev && target.ino == ino

        raise ForbiddenError, "Access denied: #{label} is not accessible through this API"
      end
    end

    # conda links a package's files into every install that uses it, with
    # hardlinks by default, so a file in its package cache or an environment
    # can be the same file as one in the base install, whose code runs at
    # every login. A file under a conda root with more than one link is
    # refused to writes; checked on the open file, so it is that file.
    #
    # A conda prefix can be anywhere (`conda create -p`, envs_dirs in project
    # space, a base under a name of its own), and every one has a
    # conda-meta directory, so a file with one above it counts too.
    def self.deny_shared_conda_file!(real, stat)
      return unless stat.file? && stat.nlink > 1
      return unless named_conda_path?(real) || conda_ancestor(real) { |dir| entry_directory?(dir, 'conda-meta') }

      raise ForbiddenError, 'Access denied: this file is shared with other conda installs or environments through ' \
                            'a hard link, so changing it here would change them too; change it from a shell'
    end

    # Whether a path is in one of the conda installs named in home, or ~/.conda.
    def self.named_conda_path?(real)
      home = Pathname.new(Dir.home)
      homes = home.exist? ? [home, home.realpath].uniq : [home]
      roots = homes.product([*CONDA_ROOTS, '.conda']).flat_map do |base, name|
        root = base + name
        root.exist? ? [root, root.realpath] : [root]
      end
      roots.any? { |root| path_under?(real, root) }
    end

    # How many directories above a path are looked at for a conda prefix.
    CONDA_ANCESTOR_LIMIT = 32

    # The nearest directory above `path`, below its allowed root and at most
    # CONDA_ANCESTOR_LIMIT levels up, for which the block is true. Each
    # entry is looked at with lstat, so no link is followed on the way.
    #
    # @return [Pathname, nil]
    def self.conda_ancestor(path)
      root = allowed_path_roots.select { |candidate| path_under?(path, candidate) }.max_by { |r| r.to_s.length }
      return nil unless root

      dir = path.parent
      CONDA_ANCESTOR_LIMIT.times do
        return nil unless path_under?(dir, root)
        return dir if yield(dir)
        return nil if dir == root

        dir = dir.parent
      end
      nil
    end

    def self.entry_directory?(dir, name)
      File.lstat(dir.join(name).to_s).directory?
    rescue SystemCallError
      false
    end

    # A conda base under a name of its own, found by what it holds: refused
    # to writes like the named installs, apart from its envs and pkgs.
    def self.deny_unnamed_conda_base!(*paths)
      return if reading?

      paths.uniq.each do |path|
        base = conda_ancestor(path) { |dir| entry_directory?(dir, 'conda-meta') && entry_directory?(dir, 'condabin') }
        next unless base
        next if path.relative_path_from(base).each_filename.first.to_s.match?(/\A(envs|pkgs)\z/i)

        raise ForbiddenError, "Access denied: #{path.relative_path_from(base)} in the conda install " \
                              "#{base.basename} is not writable through this API"
      end
    end

    # device+inode of every currently-existing denied file, mapped to the
    # relative name used in error messages.
    def self.denied_inodes
      home = Pathname.new(Dir.home)
      home = home.realpath if home.exist?
      map = {}

      DENIED_EXACT.each { |rel| record_inode(map, home + rel, rel) }
      record_startup_inodes(map, home) unless reading?
      DENIED_DIRS.each do |dir|
        base = home + dir
        next unless base.directory?

        base.find { |child| record_inode(map, child, "#{dir}/#{child.basename}") unless child.directory? }
      end
      map
    end

    def self.record_startup_inodes(map, home)
      pattern_matches(home, WRITE_INODE_GLOBS).reject(&:directory?).each do |path|
        record_inode(map, path, path.relative_path_from(home).to_s)
      end
    end

    def self.safe_lstat(pathname)
      pathname.lstat
    rescue SystemCallError
      nil
    end

    def self.record_inode(map, pathname, label)
      st = safe_lstat(pathname)
      map[[st.dev, st.ino]] = label if st
    end

    # Refuse a recursive delete whose tree contains a denied path. Compares
    # prefixes rather than walking the tree: the denied set is small and fixed,
    # and walking a large home directory on every delete would be slow.
    #
    # A git repository inside the tree is removed with it. Its internals are
    # denied to writes because a hook or a config line is code that runs
    # later; removing them leaves nothing behind to run.
    def self.deny_recursive!(dir)
      home = Pathname.new(Dir.home)
      home = home.realpath if home.exist?
      root = dir.exist? ? dir.realpath : dir

      denied_in_home(home).each do |rel, denied|
        next unless path_under?(denied, root)

        raise ForbiddenError,
              "Access denied: recursive delete would remove #{rel}, which is not accessible through this API"
      end
    end

    # @return [Array<Array(String, Pathname)>] each denied path that exists
    #   in the home directory, as written on the deny-list and as resolved
    def self.denied_in_home(home)
      named = denied_names.map { |rel| home + rel }
      matched = pattern_matches(home, DENIED_GLOBS) + write_denied_matches(home)
      (named + matched).select(&:exist?).map { |path| [path.relative_path_from(home).to_s, path.realpath] }
    end

    # Paths this API refuses to touch even though they sit inside the user's
    # own home and the user could edit them by other means (a shell, the Files
    # app). The point is not privilege — the PUN already runs as the user — but
    # blast radius: an agent driving these tools on injected input should not
    # be able to establish access that outlives the session.
    #
    # Checked against BOTH the requested path and its resolved form, so a
    # symlink into a denied directory does not slip through.
    DENIED_EXACT = [
      '.bashrc', '.bash_profile', '.bash_login', '.bash_logout',
      # Sourced by the stock Debian and Ubuntu .bashrc, so allowing it while
      # denying .bashrc protects the door and leaves the window open.
      '.bash_aliases',
      '.profile', '.login',
      '.zshrc', '.zshenv', '.zprofile', '.zlogin',
      '.cshrc', '.tcshrc', '.kshrc',
      # Read by every git invocation. core.pager and core.sshCommand are
      # arbitrary commands, so a write here is code execution the next time
      # the user runs git.
      '.gitconfig',
      # Credentials in plaintext, read by curl, ftp and git.
      '.netrc',
      # Run at login by MTAs that honour it; "|command" is code execution.
      '.forward',
      # Read by PAM at session start on distributions that enable it.
      '.pam_environment',
      # Grant login to other Kerberos principals or other hosts.
      '.k5login', '.rhosts', '.shosts',
      # Run at logout or at the start of a graphical session.
      '.zlogout', '.logout', '.xsession', '.xinitrc', '.xprofile',
      # Run by every R session.
      '.Rprofile',
      # Read by R before .Rprofile, and can name another file to run in its place.
      '.Renviron',
      # Credentials in plaintext.
      '.git-credentials', '.pgpass', '.my.cnf',
      # Package index and registry tokens for npm and PyPI uploads, a Vault
      # token, and the Hugging Face token in its current and older places.
      '.npmrc', '.pypirc', '.vault-token',
      '.cache/huggingface/token', '.cache/huggingface/stored_tokens', '.huggingface/token',
      # Apptainer, Singularity and Podman remote endpoints and registry
      # logins. The files only, so their image caches can still be cleared.
      '.apptainer/remote.yaml', '.apptainer/docker-config.json',
      '.singularity/remote.yaml', '.singularity/docker-config.json',
      '.config/containers/auth.json',
      # The key that marks notebooks as trusted, so their output runs.
      '.local/share/jupyter/notebook_secret',
      # Name where later installs download code from, and can hold proxy
      # passwords or tokens in channel and index URLs.
      '.condarc',
      # Shell and interpreter histories, which hold passwords and tokens
      # typed or pasted on a command line.
      '.bash_history', '.zsh_history', '.python_history', '.psql_history', '.mysql_history', '.lesshst',
      '.node_repl_history',
      # Globus, S3, Google Cloud Storage (boto) and hub (GitHub) credentials.
      '.globus-native-apps.cfg', '.s3cfg', '.boto', '.config/hub',
      # Package registry tokens for RubyGems and Maven, and Terraform's.
      '.gem/credentials', '.m2/settings.xml', '.terraform.d/credentials.tfrc.json'
    ].freeze

    # The directory names Open OnDemand keeps the user's apps and app data
    # under: `ondemand`, and OOD_PORTAL when it is set to a plain name.
    def self.portal_names(given = ENV.fetch('OOD_PORTAL', nil))
      ['ondemand', given.to_s].grep(/\A[A-Za-z0-9][A-Za-z0-9._-]*\z/).uniq
    end

    DENIED_DIRS = [
      '.ssh',
      '.config/ondemand',
      '.config/systemd/user',
      # Ahead of the system paths in PATH by default on current Fedora and
      # Ubuntu, so a file written here shadows the real command.
      '.local/bin',
      # Same reasoning as .gitconfig — this is git's XDG location.
      '.config/git',
      # Launched on graphical login under the XDG autostart spec.
      '.config/autostart',
      # On PATH by default on RHEL-family systems, like .local/bin.
      'bin',
      # Sourced by the stock RHEL 9 and Fedora .bashrc, and by systemd and fish
      # at session start.
      '.bashrc.d', '.config/environment.d', '.config/fish',
      # Run when a VNC or Jupyter session starts. Jupyter's config can also
      # hold the server's password hash, in any of its config directories.
      '.vnc', '.jupyter', '.config/jupyter', '.local/etc/jupyter',
      # Connection files of running kernels: their key lets anyone who has
      # it run code in the kernel.
      '.local/share/jupyter/runtime',
      # Credential stores for cloud, cluster and registry clients, and the
      # Apptainer and Singularity signing keys.
      '.aws', '.azure', '.config/gcloud', '.kube', '.docker', '.gnupg',
      '.config/gh', '.config/rclone', '.apptainer/keys', '.singularity/sypgp',
      # pip's and uv's config can hold an index URL with credentials.
      '.config/pip', '.pip', '.config/uv',
      # Browser profiles, with saved passwords and session cookies.
      '.mozilla', '.config/google-chrome', '.config/chromium', '.config/BraveSoftware',
      # Data transfer and object store credentials: iRODS, Globus, Kaggle,
      # MinIO's mc and Oracle Cloud.
      '.irods', '.globus', '.kaggle', '.mc', '.oci',
      # Coding assistants' logins and the desktop keyring and pass stores.
      '.claude', '.codex', '.local/share/keyrings', '.password-store',
      # ood-agent's conversation store, kept with the user's other Open
      # OnDemand app data.
      *portal_names.map { |portal| "#{portal}/data/sys/ood-agent" }
    ].freeze

    # Patterns of the full deny-list, matched against the lower-cased path
    # relative to home. `m` so that `.` also matches a newline, which a file
    # name may contain.
    DENIED_PATTERNS = [
      # ipyparallel's connection files, whose key lets the holder run code
      # on the engines.
      %r{\A\.ipython/profile_[^/]+/security(/.*)?\z}m,
      # Cargo's registry token, as credentials or credentials.toml.
      %r{\A\.cargo/credentials[^/]*\z}m
    ].freeze

    # The paths DENIED_PATTERNS match, in the form a directory search takes.
    DENIED_GLOBS = ['.ipython/profile_*/security', '.cargo/credentials*'].freeze

    # Code that runs when a program starts, refused to writes only. Reading
    # it is how the assistant answers "why won't my package import" or "why
    # won't my kernel start"; the secrets kept beside it are on the full list.
    WRITE_DENIED_EXACT = [
      # Sourced by the shell init rustup writes.
      '.cargo/env',
      # Read by vim, emacs, tmux, screen, Mercurial, curl and wget when they
      # start; each can run a command.
      '.vimrc', '.emacs', '.tmux.conf', '.screenrc', '.hgrc', '.curlrc', '.wgetrc',
      # Read by Environment Modules and Lmod at every module command, and by
      # mamba like .condarc.
      '.modulerc', '.modulerc.lua', '.mambarc'
    ].freeze

    # Where the common conda installers put themselves in home. Their init
    # sources etc/profile.d at every login, puts bin or condabin on PATH and
    # runs conda's own code from lib, so the whole install is refused to
    # writes apart from its environments and package cache.
    CONDA_ROOTS = ['miniconda3', 'anaconda3', 'miniforge3', 'mambaforge', 'micromamba'].freeze

    WRITE_DENIED_DIRS = [
      # Every IPython profile's config and startup files run as Python when
      # IPython or a kernel starts.
      '.ipython',
      # Kernel specs, whose argv is the command that starts a kernel.
      '.local/share/jupyter',
      # Run at every Julia start, like .Rprofile.
      '.julia/config',
      # nvm is sourced at login; vim, neovim and emacs run their plugin and
      # init directories at start.
      '.nvm', '.vim', '.config/nvim', '.emacs.d',
      # Lmod's and Spack's configuration, read at every module or spack
      # command, and matplotlib's, read by every plotting script.
      '.lmod.d', '.config/lmod', '.spack', '.config/matplotlib',
      # code-server's config and settings, which name commands it runs.
      '.config/code-server', '.local/share/code-server',
      # Sandbox apps, which the Dashboard runs as the user, and shared apps,
      # which other users launch.
      *portal_names.product(['dev', 'share']).map { |p, d| "#{p}/#{d}" }
    ].freeze

    # Matched against the lower-cased path relative to home. `m` so that `.`
    # also matches a newline, which a file name may contain.
    WRITE_DENIED_PATTERNS = [
      # The user's own site-packages comes ahead of the system's on sys.path,
      # so a module written there replaces the real one in every Python
      # process the user starts, and its .pth, usercustomize and
      # sitecustomize files run at interpreter start.
      # PyPy keeps its own beside CPython's.
      %r{\A\.local/lib/(python|pypy)[^/]+/site-packages(/.*)?\z}m,
      # R's user library comes ahead of the site library in the same way.
      %r{\Ar/[^/]+-library(/.*)?\z}m,
      # The same files in any environment in home, a virtualenv or a conda
      # env: Python runs every .pth file in a site-packages it loads, and a
      # sitecustomize or usercustomize module wherever it finds one.
      %r{\A(.+/)?lib/(python|pypy)[^/]*/site-packages/[^/]+\.pth\z}m,
      %r{(\A|/)(site|user)customize(\.[^/]*)?(/.*)?\z}m,
      %r{\A(#{CONDA_ROOTS.join('|')})(/(?!(envs|pkgs)(/|\z)).*)?\z}m,
      # Run whenever a conda environment is activated or deactivated.
      %r{(\A|/)etc/conda/(de)?activate\.d(/.*)?\z}m
    ].freeze

    # Refused to writes wherever they are, matched against the whole
    # lower-cased path: VS Code's tasks, launch configurations, settings and
    # workspace files, and a Project Manager launcher's form.yml, which says
    # what a launch submits.
    # A project's job log holds job ids the Dashboard passes to the
    # scheduler itself, and a launcher's cache.json fills its form.
    WRITE_DENIED_ANYWHERE = [
      # VS Code runs tasks and launch configurations, and its settings and a
      # workspace file can name commands and interpreters to run.
      %r{/\.vscode/(tasks|launch|settings)\.json\z}m,
      /\.code-workspace\z/m,
      %r{/\.ondemand/launchers/[^/]+/(form\.yml|cache\.json)\z}m,
      %r{/\.ondemand/job_log\.yml\z}m
    ].freeze

    # The directories WRITE_DENIED_PATTERNS match, in the form a directory
    # search takes.
    WRITE_DENIED_GLOBS = [
      '.local/lib/{python,pypy}*/site-packages',
      'R/*-library',
      # The parts of a conda install that run, not its environments, so a
      # recursive delete of the install is refused but one of an env is not.
      "{#{CONDA_ROOTS.join(',')}}/{bin,condabin,etc,lib,shell}"
    ].freeze

    # The directories under which WRITE_DENIED_PATTERNS look. When one is a
    # symlink, or under one, the paths beneath its real location are matched
    # as if under home, including those that do not exist yet.
    WRITE_PATTERN_ROOTS = ['.local/lib', 'R', *CONDA_ROOTS].freeze
    WRITE_PATTERN_CHILDREN = ['.local/lib/{python,pypy}*', 'R/*-library'].freeze

    # Files whose hardlinks are refused to writes, as the files on the full
    # list are to everything: the startup files that run as code, small
    # enough to look up on every write, unlike whole package trees.
    WRITE_INODE_GLOBS = [
      '.ipython/profile_*/startup/**/*', '.ipython/profile_*/*.py',
      '.local/share/jupyter/kernels/**/*', '.julia/config/**/*'
    ].freeze

    # Read and list run inside this, and the write-only part of the
    # deny-list does not apply there. Everything else, including job paths
    # and anything new, is held to the whole list.
    def self.reading
      previous = Thread.current[:ood_api_files_reading]
      Thread.current[:ood_api_files_reading] = true
      yield
    ensure
      Thread.current[:ood_api_files_reading] = previous
    end

    def self.reading?
      Thread.current[:ood_api_files_reading] == true
    end

    # The names and directories that apply to the operation under way.
    def self.denied_names
      reading? ? DENIED_EXACT + DENIED_DIRS : DENIED_EXACT + DENIED_DIRS + WRITE_DENIED_EXACT + WRITE_DENIED_DIRS
    end

    # A denied name can itself be a symlink: `~/.bashrc -> ~/dots/bashrc` is a
    # common way to keep dotfiles in a repository. The name is refused, but the
    # file it points at is the one the shell reads, so that is refused too.
    def self.deny_aliases!(resolved)
      deny_pattern_roots!(resolved)
      denied_alias_targets.each do |rel, target|
        next unless resolved == target || path_under?(resolved, target)

        raise ForbiddenError, "Access denied: #{rel} is not accessible through this API"
      end
    end

    # Where each denied name really is, for the ones that are not where their
    # name says: the name is a symlink, or a directory above it is. With
    # `~/.config -> /scratch/me/config`, the token store and
    # `systemd/user` live under /scratch, and the rules keyed to $HOME never
    # see a request for them there.
    #
    # @return [Hash{String => Pathname}] denied relative name => real location
    def self.denied_alias_targets
      held = Thread.current[:ood_api_files_alias_targets]
      return held[reading?] ||= find_alias_targets if held

      find_alias_targets
    end

    # Within the block, where the denied names really are is worked out once
    # and kept rather than for every path: a search checks hundreds of
    # directories, and resolving every denied name for each one was most of
    # its time. Each path is still checked against all of them.
    def self.holding_alias_targets
      previous = Thread.current[:ood_api_files_alias_targets]
      Thread.current[:ood_api_files_alias_targets] = {}
      yield
    ensure
      Thread.current[:ood_api_files_alias_targets] = previous
    end

    # Drops what is kept if any denied name, or a directory the denied
    # patterns match, is no longer the file it was: a name made a symlink, or
    # a directory above one swapped for a link, during a search. Taking each
    # one's lstat costs a fraction of resolving them all.
    def self.recheck_alias_targets
      held = Thread.current[:ood_api_files_alias_targets]
      return unless held

      now = reading { alias_fingerprint }
      return if held[:fingerprint] == now

      held.clear
      held[:fingerprint] = now
    end

    def self.alias_fingerprint
      home = Pathname.new(Dir.home)
      names = denied_names + pattern_matches(home, DENIED_GLOBS).map { |match| match.relative_path_from(home).to_s }
      [safe_realpath(home), *names.map { |rel| file_identity(home + rel) }]
    end

    def self.file_identity(path)
      stat = File.lstat(path.to_s)
      [path.to_s, stat.dev, stat.ino, stat.mode]
    rescue SystemCallError
      [path.to_s]
    end

    def self.safe_realpath(path)
      path.realpath.to_s
    rescue SystemCallError
      path.to_s
    end

    def self.find_alias_targets
      home = Pathname.new(Dir.home)
      real_home = home.exist? ? home.realpath : home
      # A pattern names no single path, so the directories it matches stand in
      # for it: with `~/.local -> /scratch/me/local`, site-packages is under
      # /scratch, where the pattern keyed to $HOME never sees it.
      matched = (pattern_matches(home, DENIED_GLOBS) + write_denied_matches(home))
                .map { |match| match.relative_path_from(home).to_s }
      (denied_names + matched).each_with_object({}) do |rel, found|
        denied = home + rel
        target = denied.symlink? ? link_destination(denied) : resolved_destination(denied)
        found[rel] = target unless target == real_home + rel
      rescue SystemCallError
        next
      end
    end

    # The existing directories WRITE_DENIED_GLOBS name, for a write.
    def self.write_denied_matches(home)
      return [] if reading?

      pattern_matches(home, WRITE_DENIED_GLOBS)
    end

    # WRITE_PATTERN_ROOTS and the directories just below them that a pattern
    # names, since any of them can be a symlink: `~/.local/lib/python3.12 ->
    # /scratch/me/py312`, with no site-packages there yet.
    def self.pattern_roots(home)
      below = pattern_matches(home, WRITE_PATTERN_CHILDREN).map { |match| match.relative_path_from(home).to_s }
      WRITE_PATTERN_ROOTS + below
    end

    def self.pattern_matches(home, globs)
      globs.flat_map { |glob| Pathname.glob(home.join(glob).to_s) }
    end

    # A write-denied pattern applied at the real location of its root, for a
    # path that may not exist yet: with `~/.local -> /scratch/me/local`, a new
    # python3.12/site-packages under /scratch is matched as if under home.
    def self.deny_pattern_roots!(resolved)
      return if reading?

      home = Pathname.new(Dir.home)
      pattern_roots(home).each do |base|
        real = resolved_destination(home + base)
        next unless path_under?(resolved, real)

        rel = "#{base}/#{resolved.relative_path_from(real)}"
        next unless WRITE_DENIED_PATTERNS.any? { |pattern| pattern.match?(rel.downcase) }

        raise ForbiddenError, "Access denied: #{rel} is not accessible through this API"
      rescue SystemCallError
        next
      end
    end

    def self.link_destination(link)
      link.exist? ? link.realpath : resolved_destination(resolve_link_chain(link))
    rescue SystemCallError
      link
    end

    # Nothing inside a `.git` directory, and no file named `.git`, in any
    # allowed location. Hooks and config there are run or read by every git
    # command in the repository, and a `.git` file can point git at a
    # directory of them anywhere.
    def self.deny_git_internals!(*paths)
      return unless paths.any? { |path| git_internal?(path) }

      raise ForbiddenError, 'Access denied: git internals are not accessible through this API'
    end

    GIT_DIR_MARKERS = ['HEAD', 'objects', 'refs', 'commondir'].freeze

    # A `.git` component is the usual sign, but git treats any directory
    # holding HEAD, objects and refs as a repository, wherever it is and
    # whatever it is called, and accepts a `commondir` file naming another
    # directory in place of objects and refs. So a path inside such a
    # directory counts, and so does the entry that would complete one.
    def self.git_internal?(path)
      return true if path.each_filename.any? { |part| part.casecmp?('.git') }

      name = path.basename.to_s
      return true if GIT_DIR_MARKERS.include?(name) && git_dir?(git_markers(path.parent) | [name])

      path.parent.ascend.any? { |ancestor| git_dir?(git_markers(ancestor)) }
    end

    # @param markers [Array<String>] the marker names present in a directory
    def self.git_dir?(markers)
      markers.include?('HEAD') && (markers.include?('commondir') || (['objects', 'refs'] - markers).empty?)
    end

    # Not in a directory anyone may write to. Counting those would let one
    # user put three files in /tmp and have this app refuse every path under
    # it for everybody. A repository kept in such a directory is not one
    # this rule can protect in any case.
    def self.git_markers(directory)
      stat = safe_stat(directory)
      return [] if stat.nil? || stat.world_writable?

      GIT_DIR_MARKERS.select { |marker| File.exist?(File.join(directory.to_s, marker)) }
    end

    # The kernel's own filesystems: they hold no user files, and what they
    # show of the user's processes (their environments and open files) is
    # not the user's data to hand on. Refused whatever the allowed
    # directories are: by where they are, and, wherever else one is
    # mounted, by the device it is on. /dev/shm is a shared temp directory
    # like /tmp, which some sites make TMPDIR, so it is left to the allowed
    # directories.
    SYSTEM_DIRECTORIES = ['/proc', '/sys', '/dev'].freeze
    SYSTEM_DIRECTORY = %r{\A/+(?:proc|sys|dev(?!/+shm(?:/|\z)))(?:/|\z)}
    SYSTEM_FILESYSTEMS = ['proc', 'sysfs', 'devtmpfs', 'devpts', 'debugfs', 'tracefs', 'securityfs', 'configfs',
                          'efivarfs', 'bpf', 'pstore', 'cgroup', 'cgroup2', 'mqueue', 'binfmt_misc',
                          'fusectl', 'nsfs', 'selinuxfs'].freeze
    MOUNTINFO = '/proc/self/mountinfo'
    # How long the list of system mounts is kept before it is read again.
    MOUNTS_TTL = 60

    def self.deny_system_directories!(*paths)
      paths.uniq.each do |path|
        next unless SYSTEM_DIRECTORY.match?(path.to_s)

        raise ForbiddenError, "Access denied: #{path} is not accessible through this API"
      end
    end

    # @param stat [File::Stat, nil] of a directory or file about to be used
    def self.deny_system_filesystem!(stat, path)
      return unless stat && system_devices.include?([stat.dev_major, stat.dev_minor])

      raise ForbiddenError, "Access denied: #{path} is not accessible through this API"
    end

    # The devices the kernel's own filesystems are mounted from, as
    # [major, minor]; none on a host without /proc/self/mountinfo.
    def self.system_devices
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      return @system_devices if @system_devices && now - @system_devices_at < MOUNTS_TTL

      @system_devices_at = now
      @system_devices = File.readable?(MOUNTINFO) ? system_devices_in(File.read(MOUNTINFO)) : []
    end

    # @param mountinfo [String] /proc/self/mountinfo's text
    def self.system_devices_in(mountinfo)
      mountinfo.lines.filter_map do |line|
        mount, filesystem = line.split(' - ', 2)
        next unless filesystem && SYSTEM_FILESYSTEMS.include?(filesystem.split.first)

        mount.split[2].to_s.split(':').map { |number| Integer(number, 10) }
      rescue ArgumentError
        nil
      end.uniq
    end

    def self.deny_sensitive!(requested, resolved)
      deny_system_directories!(requested, resolved)
      deny_git_internals!(requested, resolved)

      # Compare against both the literal and resolved home: on systems where
      # home is reached through a symlink (/var -> /private/var on macOS) the
      # requested path and the resolved one sit under different prefixes, and
      # checking only one of them lets the other slip past.
      raw_home = Pathname.new(Dir.home)
      homes = raw_home.exist? ? [raw_home, raw_home.realpath].uniq : [raw_home]

      relatives = [requested, resolved].uniq.product(homes).map { |candidate, home| relative_to_home(candidate, home) }
      relatives << relative_to_home_by_identity(resolved, raw_home)
      relatives.compact.uniq.each do |rel|
        # Case-folded, because macOS and Windows filesystems are usually
        # case-insensitive: ~/.SSH/authorized_keys IS ~/.ssh/authorized_keys
        # there, so an exact-case comparison refuses one spelling and permits
        # the other. realpath canonicalises the case once the file exists,
        # which is why this only mattered for a path not yet created — the
        # same window the symlink bypasses used.
        #
        # Folding on a case-sensitive filesystem costs only that a genuinely
        # distinct ~/.SSH is refused too, which is the safe direction.
        next unless denied_relative?(rel.downcase)

        raise ForbiddenError, "Access denied: #{rel} is not accessible through this API"
      end
      deny_session_files!(requested, resolved)
      deny_credential_caches!(requested, resolved)
      deny_write_anywhere!(requested, resolved)
      deny_unnamed_conda_base!(requested, resolved)
    end

    # Kerberos ticket caches (krb5cc_*) and grid proxy certificates
    # (x509up_u*), which sit in /tmp by default and act as the user's login
    # to other hosts, are refused by name in every allowed location. The
    # older tkt<uid> caches, and the tkt files inside a krb5cc DIR cache, are
    # refused only in a temp directory, since elsewhere a name such as
    # tkt2024 is an ordinary one. Only the last part of the path is looked
    # at, so a directory whose name happens to match doesn't shut off
    # everything below it.
    CREDENTIAL_CACHE = /\A(?:krb5cc_|x509up_u)/i
    TEMP_TICKET_CACHE = /\Atkt(?:[0-9_]|\z)/i

    def self.deny_credential_caches!(*paths)
      paths.uniq.each do |path|
        name = path.basename.to_s
        next unless CREDENTIAL_CACHE.match?(name) || (TEMP_TICKET_CACHE.match?(name) && temp_root?(path))

        raise ForbiddenError, "Access denied: #{name} is a credential cache and not accessible through this API"
      end
    end

    # A Batch Connect session's directory under the Dashboard's data root:
    # batch_connect/<sys|dev|usr/owner>/<app>/output/<session id>/, and the
    # path below it.
    SESSION_PATH = %r{\Abatch_connect/(?:.+/)?output/[^/]+(?:/(?<inside>.*))?\z}m

    # Under the data root, refused to writes: the session records, whose job
    # ids the Dashboard passes to the scheduler itself, and each app's
    # context.json, which fills its form.
    DATA_ROOT_WRITE_DENIED = [
      %r{\Abatch_connect/db(/.*)?\z}m,
      %r{\Abatch_connect/(.+/)?context\.json\z}m
    ].freeze

    # Files a session stages that hold the password to its desktop or
    # notebook server.
    SESSION_SECRETS = /\A(?:connection\.yml|.*\.passwd)\z/m

    # The Dashboard's data root, as it is configured and in its default place
    # under home, spelled as given and as resolved.
    def self.dashboard_data_roots
      roots = [OodApi::SiteConfig.dashboard_data_root, Pathname.new(Dir.home).join('ondemand/data/sys/dashboard')]
      roots.flat_map { |root| root.exist? ? [root, root.realpath] : [root] }.uniq
    end

    # A session's password files are refused to every operation, and
    # nothing in a session's directory may be written: the Dashboard runs
    # the scripts it stages there when the session starts.
    def self.deny_session_files!(*paths)
      roots = dashboard_data_roots
      paths.uniq.product(roots).each do |path, root|
        rel = relative_to_home(path, root)
        deny_data_root_entry!(rel) if rel
      end
      deny_batch_connect_anywhere!(paths) if OodApi::SiteConfig.dashboard_data_root_unresolved?
    end

    # When the env file names a data root this app can't work out, it could
    # be anywhere, so every path with a batch_connect directory in it is
    # held to the data-root rules from that directory down.
    def self.deny_batch_connect_anywhere!(paths)
      paths.uniq.each do |path|
        parts = path.each_filename.to_a
        parts.each_index.select { |i| parts[i] == 'batch_connect' }.each do |i|
          deny_data_root_entry!(parts[i..].join('/'))
        end
      end
    end

    # @param rel [String] a path relative to the Dashboard's data root
    def self.deny_data_root_entry!(rel)
      unless reading?
        if DATA_ROOT_WRITE_DENIED.any? { |pattern| pattern.match?(rel.downcase) }
          raise ForbiddenError, "Access denied: the Dashboard's #{rel} cannot be changed through this API"
        end
        if SESSION_PATH.match?(rel)
          raise ForbiddenError, 'Access denied: Batch Connect session files cannot be changed through this API'
        end
      end
      match = SESSION_PATH.match(rel)
      return unless match && SESSION_SECRETS.match?(File.basename(match[:inside].to_s).downcase)

      raise ForbiddenError, 'Access denied: Batch Connect session passwords are not accessible through this API'
    end

    def self.deny_write_anywhere!(*paths)
      return if reading?

      paths.uniq.each do |path|
        next unless WRITE_DENIED_ANYWHERE.any? { |pattern| pattern.match?(path.to_s.downcase) }

        raise ForbiddenError, "Access denied: #{path.basename} is not writable through this API"
      end
    end

    # @param folded [String] a path relative to home, lower-cased
    def self.denied_relative?(folded)
      dirs, exact, patterns = reading? ? READ_RULES : WRITE_RULES
      dirs.any? { |dir| folded == dir.downcase || folded.start_with?("#{dir.downcase}/") } ||
        exact.any? { |name| folded == name.downcase } ||
        patterns.any? { |pattern| pattern.match?(folded) }
    end

    # [directories, exact names, patterns] for each kind of operation.
    READ_RULES = [DENIED_DIRS, DENIED_EXACT, DENIED_PATTERNS].freeze
    WRITE_RULES = [DENIED_DIRS + WRITE_DENIED_DIRS, DENIED_EXACT + WRITE_DENIED_EXACT,
                   DENIED_PATTERNS + WRITE_DENIED_PATTERNS].freeze

    # The same question answered by what the directories are rather than by
    # how they are spelled. A home that is also mounted at a second path is
    # the same directory under another name, and the string comparison never
    # recognises it there.
    def self.relative_to_home_by_identity(path, home)
      home_stat = home.stat
      path.ascend do |ancestor|
        stat = safe_stat(ancestor)
        next unless stat && stat.dev == home_stat.dev && stat.ino == home_stat.ino

        return path.relative_path_from(ancestor).to_s.sub(/\A\.\z/, '')
      end
      nil
    rescue SystemCallError
      nil
    end

    def self.safe_stat(pathname)
      pathname.stat
    rescue SystemCallError
      nil
    end

    def self.relative_to_home(path, home)
      s = path.to_s
      h = home.to_s
      return nil unless s == h || s.start_with?("#{h}/")

      s[(h.length + 1)..] || ''
    end

    # --- internal helpers ---

    # Where file operations are allowed. A site that sets an allowlist for the
    # Dashboard file browser (OOD_ALLOWLIST_PATH, or allowlist_path in
    # ondemand.d) gets exactly those paths here too, so there is one policy.
    # With no allowlist the Dashboard allows everything; this app is narrower
    # and keeps to the home and temp directories. The project tools read
    # within the same roots.
    def self.allowed_path_roots
      home_directory!
      configured = OodApi::SiteConfig.allowlist_paths
      roots = configured.empty? ? [Pathname.new(Dir.home), Pathname.new('/tmp'), Pathname.new(Dir.tmpdir)] : configured

      roots.map { |root| root.exist? ? root.realpath : root }.uniq
    end

    # The user's home, which the allowed roots and the deny-list are worked
    # out from. With HOME empty or relative, a root of "" would match every
    # absolute path, so nothing is served until it is an existing absolute
    # directory, and the site is told once.
    #
    # @return [Pathname]
    # @raise [ConfigurationError]
    def self.home_directory!
      home = Dir.home.to_s
      return Pathname.new(home) if home.start_with?('/') && File.directory?(home)

      unless @home_problem_logged == home
        @home_problem_logged = home
        OodApi::Log.line 'op=file_access status=error error="the home directory is empty, relative or missing"'
      end
      raise ConfigurationError, "This app can't find the user's home directory (HOME is empty, relative or not a " \
                                'directory), so files and jobs are not served.'
    rescue ArgumentError
      raise ConfigurationError, "This app can't find the user's home directory, so files and jobs are not served."
    end

    def self.path_allowed?(path)
      real = Pathname.new(path.to_s).expand_path
      real = real.realpath if real.exist?
      allowed_path_roots.any? { |root| path_under?(real, root) }
    end

    def self.path_under?(child, parent)
      child_str = child.to_s
      parent_str = parent.to_s
      return true if child_str == parent_str

      child_str.start_with?(parent_str) && child_str[parent_str.length] == '/'
    end

    def self.find_real_parent(path)
      path.ascend do |p|
        return p.realpath if p.exist?
      end
      Pathname.new('/')
    end

    # Where a write to `path` would actually land, with every symlinked
    # component resolved — including ones above a target that does not exist.
    #
    # find_real_parent alone is not enough for the deny-list. It stops at the
    # nearest EXISTING ancestor, so a link like /tmp/hd -> $HOME turns a request
    # for /tmp/hd/.ssh/authorized_keys (leaf and .ssh both absent) into the
    # resolved path $HOME — whose path relative to home is "", which matches no
    # denied entry. Neither the requested string nor that answer is under a
    # denied path, so the deny-list passed and the write landed on the real
    # authorized_keys. The leaf is not itself a symlink here, so
    # deny_dangling_symlink! does not fire either.
    #
    # Resolving the deepest existing ancestor and re-appending the components
    # below it reconstructs the true destination, so the deny-list compares
    # against the file that would actually be created.
    def self.resolved_destination(path)
      return path.realpath if path.exist?

      remainder = []
      current = path
      loop do
        parent = current.parent
        remainder.unshift(current.basename)
        break if parent == current # reached the root without finding one

        return remainder.inject(parent.realpath) { |acc, part| acc + part } if parent.exist?

        current = parent
      end
      path
    end

    private_class_method :list_entries
    private_class_method :path_under?, :find_real_parent,
                         :deny_sensitive!, :relative_to_home,
                         :deny_by_inode!, :denied_inodes, :record_inode, :safe_lstat
  end
end

require_relative 'pinned_files'
require_relative 'path_checked_files'
