# frozen_string_literal: true

require 'fileutils'
require_relative 'errors'
require_relative 'pinned_dir'

module Handlers
  # The file operations, done relative to directories that are held open. Used
  # wherever PinnedDir is supported, which is every Linux host. Each operation
  # applies the path policy to where the kernel says the open directory is,
  # then acts on an entry inside it by name, so nothing is resolved twice.
  #
  # Callers have already normalised the path and map Errno errors to responses.
  module PinnedFiles
    OPEN_SAFELY = File::NONBLOCK | File::NOFOLLOW

    # @return [String] up to `limit` bytes of the file, from its start or,
    #   with `from_end`, its end
    def self.read(path, limit:, refuse_larger:, from_end: false)
      with_target(path) do |dir, name, _real, stat|
        raise Errno::ENOENT if stat.nil?
        raise ValidationError, 'Cannot read directory contents' if stat.directory?
        # Checked before the open as well as after: opening some devices has
        # effects of its own.
        raise ValidationError, 'Not a regular file' unless stat.file?

        File.open(dir.entry(name), File::RDONLY | OPEN_SAFELY) do |file|
          raise ValidationError, 'Not a regular file' unless file.stat.file?

          Files.deny_inode!(file.stat)
          Files.deny_system_filesystem!(file.stat, path)
          Files.read_open(file, limit: limit, refuse_larger: refuse_larger, from_end: from_end)
        end
      end
    end

    def self.write(path, content, append:)
      with_target(path, create_parents: true, creating: :file) do |dir, name, real, stat|
        raise ValidationError, 'Cannot write to directory' if stat&.directory?
        raise ValidationError, 'Not a regular file' if stat && !stat.file?

        flags = File::WRONLY | File::CREAT | OPEN_SAFELY | (append ? File::APPEND : 0)
        File.open(dir.entry(name), flags, Files.creation_modes(real).first) do |file|
          raise ValidationError, 'Not a regular file' unless file.stat.file?

          Files.deny_inode!(file.stat)
          Files.deny_system_filesystem!(file.stat, path)
          Files.deny_shared_conda_file!(real, file.stat)
          file.truncate(0) unless append
          file.write(content)
        end
      end
    end

    # @return [File::Stat] the file itself, reached through the user's own
    #   symlinks and looked at inside the pinned directory
    def self.stat(path)
      with_target(path) do |_dir, _name, _real, stat|
        raise Errno::ENOENT if stat.nil?

        stat
      end
    end

    def self.mkdir(path)
      pin(path, create_parents: true, creating: :directory) do |dir, name, real|
        raise ValidationError, 'Path already exists' if dir.lstat(name)

        Dir.mkdir(dir.entry(name), Files.creation_modes(real).last)
      end
    end

    # Follows the user's own symlinks, as read and write do. The times are set
    # on the entry by name without following a link, so a file the user owns
    # but cannot open is still touched, and an entry swapped for a symlink
    # after it was looked at changes nothing but the link.
    def self.touch(path)
      with_target(path, creating: :file) do |dir, name, real, stat|
        if stat.nil?
          next File.open(dir.entry(name), File::WRONLY | File::CREAT | OPEN_SAFELY, Files.creation_modes(real).first,
                         &:close)
        end
        raise ValidationError, 'Not a regular file' unless stat.file? || stat.directory?

        Files.deny_inode!(stat) if stat.file?
        now = Time.now
        File.lutime(now, now, dir.entry(name))
      end
    end

    def self.delete(path, recursive:)
      pin(path) do |dir, name, real|
        stat = dir.lstat(name)
        raise Errno::ENOENT if stat.nil?
        next File.unlink(dir.entry(name)) unless stat.directory?
        next remove_tree(dir, name, real) if recursive
        raise ValidationError, 'Directory not empty' unless Dir.empty?(dir.entry(name))

        Dir.rmdir(dir.entry(name))
      end
    end

    def self.remove_tree(dir, name, real)
      Files.deny_recursive!(real)
      remove_directory(dir, name)
    end

    # Removes a directory and everything in it, holding each level open and
    # never following a symlink. Walking the tree by name would let whoever
    # owns part of it swap a subdirectory for a symlink mid-walk and have the
    # contents of the link's target deleted. Here a swapped entry makes the
    # open or the unlink fail, and the removal stops.
    def self.remove_directory(parent, name)
      directory = open_for_removal(parent, name)
      return remove_unreadable(parent, name) unless directory

      Dir.children(directory.entry('.')).each do |child|
        next remove_directory(directory, child) if directory.lstat(child)&.directory?

        File.unlink(directory.entry(child))
      end
      Dir.rmdir(parent.entry(name))
    ensure
      directory&.close
    end

    # A directory the user cannot read can still be removed if it is empty,
    # so that is left to rmdir to decide.
    #
    # @return [PinnedDir, nil] nil when the directory cannot be opened
    def self.open_for_removal(parent, name)
      parent.descend(name)
    rescue Errno::EACCES
      nil
    end

    # It goes if it is empty. If it is not, the trouble is that it cannot be
    # read, and that is what the caller is told.
    def self.remove_unreadable(parent, name)
      Dir.rmdir(parent.entry(name))
    rescue Errno::ENOTEMPTY
      raise Errno::EACCES
    end

    # @return [Array<Array(String, File::Stat)>] each name in the directory
    #   with the stat of the entry itself, not of what a symlink points at
    def self.children(path)
      dir = PinnedDir.open(path)
      Files.validate_real!(dir.real)
      Files.deny_system_filesystem!(dir.stat, path)
      Dir.children(dir.entry('.')).filter_map do |name|
        stat = dir.lstat(name)
        [name, stat, (File.readlink(dir.entry(name)) if stat.symlink?)] if stat
      rescue SystemCallError
        nil
      end
    ensure
      dir&.close
    end

    # Yields the open parent directory of `path`, the entry's name, and where
    # the entry really is. Missing parents are created one level at a time
    # inside the pinned directory, so none can be redirected while it happens.
    #
    # With `creating` (:file or :directory), each directory something is
    # made or written in is judged on the open directory itself, so one
    # another user made or re-pointed after the path check is caught.
    def self.pin(path, create_parents: false, creating: nil)
      existing, missing = split_existing(path.parent)
      raise Errno::ENOENT unless missing.empty? || create_parents

      dir = PinnedDir.open(existing)
      Files.validate_real!(dir.real)
      Files.deny_system_filesystem!(dir.stat, path)
      missing.each do |part|
        deeper = descend_checked(dir, part, creating)
        dir.close
        dir = deeper
      end

      name = path.basename.to_s
      real = dir.real + name
      Files.validate_real!(real)
      # An existing directory is left to the operation, which refuses to
      # write it or make it again.
      if creating && !dir.lstat(name)&.directory?
        Files.deny_unsafe_stat!(dir.real, dir.stat, creating_directory: creating == :directory)
      end
      yield dir, name, real
    ensure
      dir&.close
    end

    # Makes `part` in `dir`, or opens it if it is already there. Checked
    # before it is made, so a refused request leaves no directory behind.
    def self.descend_checked(dir, part, creating)
      Files.validate_real!(dir.real + part)
      Files.deny_unsafe_stat!(dir.real, dir.stat, creating_directory: true) if creating
      dir.descend(part, create: true, mode: Files.creation_modes(dir.real + part).last)
    end

    # @return [Array(Pathname, Array<String>)] the deepest directory that
    #   exists, and the names below it that do not
    def self.split_existing(directory)
      missing = []
      until File.directory?(directory.to_s)
        missing.unshift(directory.basename.to_s)
        directory = directory.parent
      end
      [directory, missing]
    end

    # Like `pin`, but when the entry is a symlink it follows the link itself,
    # pinning and checking each hop, and also yields the entry's lstat.
    def self.with_target(path, create_parents: false, creating: nil, &block)
      Files::MAX_SYMLINK_HOPS.times do
        # Each symlink hop's own spelling is checked as well as where the
        # kernel says it is: through /proc/<pid>/root, another mount
        # namespace's file has a kernel path with no /proc in it.
        Files.deny_system_directories!(path)
        link = nil
        result = pin(path, create_parents: create_parents, creating: creating) do |dir, name, real|
          stat = dir.lstat(name)
          next link = link_target(dir, name, real, stat) if stat&.symlink?

          block.call(dir, name, real, stat)
        end
        return result unless link

        path = link
      end
      raise ForbiddenError, 'Access denied: symbolic link could not be resolved'
    end

    # Where a symlink points, if it may be followed. Only the user's own
    # links and root's are. The kernel refuses to follow another user's link
    # in a sticky directory such as /tmp, and following it here by hand would
    # sidestep that: someone else's link could steer a write onto one of the
    # user's own files.
    def self.link_target(dir, name, real, stat)
      unless [Process.euid, 0].include?(stat.uid)
        raise ForbiddenError, 'Access denied: symbolic link belongs to another user'
      end

      Pathname.new(File.expand_path(File.readlink(dir.entry(name)), real.parent.to_s))
    end

    private_class_method :pin, :descend_checked, :split_existing, :with_target, :link_target, :remove_tree,
                         :remove_directory,
                         :open_for_removal, :remove_unreadable
  end
end
