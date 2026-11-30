# frozen_string_literal: true

require 'etc'
require 'shellwords'
require 'time'
require_relative 'files'
require_relative 'jobs'
require_relative '../../lib/process_user'

module Handlers
  # What a job's scheduler knows about it beyond the portable status: its own
  # word for the state, which tells failed, timed-out and out-of-memory jobs
  # apart where the portable status says only "completed"; the reason it
  # ended or is waiting; the memory it asked for; the directory it runs in;
  # its script; and, for Slurm, the files its output and errors go to.
  #
  # Slurm does not report a job's output files to ood_core, so they are
  # worked out the way sbatch does: from the options on the sbatch command
  # line, which job accounting keeps, then the script's #SBATCH --output and
  # --error lines, then Slurm's default of slurm-<id>.out in the working
  # directory. Each path says where it came from. The script is read through
  # the same checks as read_file.
  module JobDetails
    SCRIPT_LIMIT = 64 * 1024
    EMPTY = ['', '(null)', 'n/a', 'none'].freeze

    module_function

    # @param info [OodCore::Job::Info]
    # @param adapter [String, Symbol, nil] the cluster's job adapter
    # @param read_files [Boolean] whether the job's script may be opened for
    #   its #SBATCH lines; false for another user's job, which is described
    #   from what the scheduler says alone
    # @return [Hash{Symbol => String}] only the details that are known
    def of(info, adapter, read_files: true)
      native = info.native.is_a?(Hash) ? info.native : {}
      details = {
        native_state:   state_words(value(native[:state])&.downcase),
        reason:         value(native[:reason]),
        dependency:     waiting?(info) ? dependency_text(native[:dependency]) : nil,
        exit:           exit_for(info, native),
        expected_start: expected_start(info, native),
        ended:          ended(info, native),
        memory:         memory_text(native),
        memory_used:    memory_size(native[:max_rss]),
        work_dir:       value(native[:work_dir]),
        script:         value(native[:command]) || submitted_script(native)
      }
      details.merge!(output_files(info, native, details, read_files: read_files)) if adapter.to_s == 'slurm'
      details.compact
    end

    # Whether a job is the signed-in user's own. A scheduler may show anyone
    # another user's job, but its files are that user's business, so only
    # the user's own job has its script and output read.
    def own?(info)
      user = OodApi::ProcessUser.name
      !user.nil? && info.job_owner.to_s == user
    end

    # Slurm's estimate of when a waiting job will start, with its UTC offset;
    # nothing for a job that is not waiting or has no estimate. squeue prints
    # it in the local time zone of the process that ran it, which is this
    # one (TZ, if the caller set it), with no zone marked, so it is read as
    # local time.
    def expected_start(info, native)
      return nil unless waiting?(info)

      local_time(value(native[:start_time]))&.iso8601
    end

    # When a finished job ended, from squeue's end time or sacct's End, with
    # its UTC offset; nothing for a job still queued or running, or one with
    # no recorded end. Both print local time with no zone marked.
    def ended(info, native)
      return nil unless info.status.completed?

      local_time(value(native[:end_time]) || value(native[:end]))&.iso8601
    end

    # A scheduler time such as 2026-11-28T16:08 or 2026-11-28T16:08:48, read
    # in this process's local zone; nil for anything else ("Unknown", "None").
    def local_time(text)
      return nil unless text&.match?(/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(:\d{2})?\z/)

      Time.strptime(text, text.length == 16 ? '%Y-%m-%dT%H:%M' : '%Y-%m-%dT%H:%M:%S')
    rescue ArgumentError
      nil
    end

    # A time followed by how far it is from `now`, such as
    # "Sat 28 Nov 2026, 5:01 PM EST (UTC-05:00), in 2h 06m", so whoever
    # reads it neither converts a UTC offset nor works out the difference
    # between timestamps.
    def when_text(time, now)
      "#{clock_text(time)}, #{relative(time.is_a?(String) ? Time.iso8601(time) : time, now)}"
    end

    # A time as a person reads it, in this process's local zone (TZ, when
    # the caller sets it). The zone's abbreviation is followed by its UTC
    # offset, since abbreviations such as CST or IST name several zones.
    def clock_text(time)
      time = (time.is_a?(String) ? Time.iso8601(time) : time).getlocal
      text = time.strftime('%a %-d %b %Y, %-I:%M %p %Z')
      time.utc_offset.zero? && time.zone == 'UTC' ? text : "#{text} (UTC#{time.strftime('%:z')})"
    end

    # A job's exit code in words, except Slurm's 0:0 for a job that never
    # ran: one cancelled or failed while it waited, whose start time, if
    # any, is when it was cancelled. That would read as success. A nonzero
    # code is always given, since it may be the only sign of what failed.
    def exit_for(info, native)
      code = value(native[:exit_code])
      return nil if code == '0:0' && !ran?(info)

      exit_text(code)
    end

    def ran?(info)
      !info.dispatch_time.nil? && info.wallclock_time.to_i.positive?
    end

    # The scheduler's word for a job's state, with a user id ("CANCELLED by
    # 1000") given as the account's name where this host knows it.
    def state_words(raw)
      text = value(raw)
      text&.sub(/\bby (\d+)\z/) do
        uid = Regexp.last_match(1)
        name = account_name(uid.to_i)
        name ? "by #{name}" : "by user id #{uid}"
      end
    end

    # Account names by uid, kept for the life of the process: a directory
    # lookup that misses can be slow, and a list repeats the same few ids.
    @account_names = {}

    def account_name(uid)
      names = JobDetails.instance_variable_get(:@account_names)
      return names[uid] if names.key?(uid)

      names[uid] = begin
        Etc.getpwuid(uid)&.name
      rescue ArgumentError
        nil
      end
    end

    def relative(time, now)
      seconds = (time - now).round
      return 'within the last minute' if seconds.between?(-59, 0)
      return 'within the next minute' if seconds.between?(1, 59)

      seconds.positive? ? "in #{span(seconds)}" : "#{span(-seconds)} ago"
    end

    # A whole number of seconds, at least a minute, as 4m, 2h 06m or 3d 05h.
    def span(seconds)
      minutes = seconds / 60
      hours, minutes = minutes.divmod(60)
      days, hours = hours.divmod(24)
      return format('%<d>dd %<h>02dh', d: days, h: hours) if days.positive?
      return format('%<h>dh %<m>02dm', h: hours, m: minutes) if hours.positive?

      "#{minutes}m"
    end

    # The memory the job asked the scheduler for, written as memory_size
    # writes it; nothing when it asked for none. squeue gives a waiting or
    # running job's request, sacct a finished one's.
    def memory(native)
      raw = value(native[:min_memory]) || value(native[:req_mem])
      return nil if raw.nil? || raw.match?(/\A0+(\.0+)?[KMGTP]?[cn]?\z/i)

      memory_size(raw.sub(PER_SUFFIX, ''))
    end

    # Slurm before 21.08 marks sacct's ReqMem per CPU (c) or per node (n).
    PER_SUFFIX = /(?<=[KMGTP])[cn]\z/

    # What the request counts: 'node', 'CPU' or 'job' (the whole job's
    # total), or nil when that is not known or there is no request.
    # squeue's figure doesn't say: the controller does, which Jobs.get asks
    # for a job still in the queue. From Slurm 21.08 on, sacct's ReqMem is
    # the whole job's total, the request multiplied out over its nodes or
    # CPUs; before that it is marked per CPU or per node with a suffix.
    def memory_per(native)
      return nil unless memory(native)
      return native[:memory_per] if native[:memory_per]
      return nil if value(native[:min_memory])

      { 'c' => 'CPU', 'n' => 'node' }.fetch(value(native[:req_mem])[PER_SUFFIX], 'job')
    end

    # The request with what it counts, such as "256M per node" or "1G for
    # the whole job"; nil when there is none.
    def memory_text(native)
      size = memory(native)
      return nil unless size

      case memory_per(native)
      when 'job' then "#{size} for the whole job"
      when nil then "#{size} (per node, or per CPU if the job asked for memory per CPU)"
      else "#{size} per #{memory_per(native)}"
      end
    end

    MIB = 1024**2
    GIB = 1024**3

    # A memory figure as Slurm writes it, where K, M and G count in 1024s
    # (214316K, 0.59G, 256M), in one form: K below a megabyte, M below a
    # gigabyte, and G with one decimal place from there, so a job's request
    # and its use read alike. A figure with no unit, or that isn't one, is
    # kept as written.
    def memory_size(raw)
      text = value(raw)
      match = text && Jobs::MEMORY.match(text)
      return text unless match && !match[:unit].empty?

      bytes = Jobs.memory_bytes(text)
      kib = (bytes / 1024.0).round
      mib = (bytes.to_f / MIB).round
      if kib < 1024 then "#{kib}K"
      elsif mib < 1024 then "#{mib}M"
      else "#{format('%.1f', bytes.to_f / GIB).delete_suffix('.0')}G"
      end
    end

    def waiting?(info)
      info.status.queued? || info.status.queued_held?
    end

    DEPENDS = {
      'after' => ' to start', 'afterany' => ' to end', 'afterok' => ' to finish successfully',
      'afternotok' => ' to fail',
      'afterburstbuffer' => ' to end and its burst buffer to be torn down'
    }.freeze
    DEPENDS_STATE = { 'unfulfilled' => 'not yet', 'fulfilled' => 'met', 'failed' => 'can no longer be met' }.freeze
    DEPENDENCY = /\A(?<type>[a-z]+)(?::(?<ids>[^(]+))?(?:\((?<state>[a-z]+)\))?\z/

    # What a waiting job waits for, from Slurm's dependency field such as
    # "afterok:4300088(unfulfilled)": the field, then the same in words,
    # "job 4300088 to finish successfully (not yet)". Several joined by ","
    # must all be met, by "?" any one. The field alone when it doesn't parse.
    def dependency_text(raw)
      text = value(raw)
      return nil unless text

      joiner = text.include?('?') ? ' or ' : ' and '
      words = text.split(/[,?]/).map { |part| dependency_words(part) }
      words.all? ? "#{text}: #{words.join(joiner)}" : text
    end

    def dependency_words(part)
      match = DEPENDENCY.match(part.strip)
      return nil unless match

      state = DEPENDS_STATE[match[:state]]
      done = state ? " (#{state})" : ''
      return "no other job of the same name and user running#{done}" if match[:type] == 'singleton'
      return nil unless match[:ids]

      waits = wait_words(match[:type], match[:ids].split(':'))
      waits && "#{waits}#{done}"
    end

    # "jobs 1, 2 to end"; an after dependency's +N is minutes after each
    # job starts: "job 5 to start, then 30 minutes", or "then up to 30
    # minutes" when the jobs' delays differ.
    def wait_words(type, ids)
      plain = ids.map { |id| id.sub(/\+\d+\z/, '') }
      jobs = "job#{'s' if plain.size > 1} #{plain.join(', ')}"
      return "the matching array tasks of #{jobs} to finish successfully" if type == 'aftercorr'
      return nil unless DEPENDS[type]

      "#{jobs}#{DEPENDS[type]}#{delay_words(ids)}"
    end

    def delay_words(ids)
      delays = ids.map { |id| id[/\+(\d+)\z/, 1].to_i }
      return '' unless delays.max.positive?

      ", then #{'up to ' if delays.uniq.size > 1}#{delays.max} minutes"
    end

    # The portable status, followed by the scheduler's own word for a
    # finished job whose state the portable status hides ("completed" for a
    # failed, timed-out or out-of-memory job).
    def status_text(status, native_state)
      native = value(native_state)&.downcase
      return status.to_s unless status.to_s == 'completed' && native && native != 'completed'

      "#{status} (#{native})"
    end

    # Why a waiting job is waiting and when the scheduler expects it to
    # start, such as "reason=BeginTime, expected start Sat 28 Nov 2026,
    # 8:59 PM UTC, in 2h 06m"; for a finished job, when it
    # ended; nil for a running job, or one with none of these.
    def timing_text(info, now)
      native = info.native.is_a?(Hash) ? info.native : {}
      if info.status.completed?
        ended = ended(info, native)
        return ended && "ended #{when_text(ended, now)}"
      end
      return nil unless info.status.queued? || info.status.queued_held?

      waiting_parts(info, native, now)
    end

    def waiting_parts(info, native, now)
      reason = value(native[:reason])
      start = expected_start(info, native)
      parts = [reason && "reason=#{reason}", start && "expected start #{when_text(start, now)}"].compact
      parts.empty? ? nil : parts.join(', ')
    end

    # Slurm's ExitCode, "<exit>:<signal>", in words: "exit code 2", or
    # "killed by signal 9 (KILL)" when a signal ended it; nil when unknown.
    # Slurm also puts codes of its own in the signal place, such as 125 for
    # a job it ended for running out of memory, which name no signal.
    def exit_text(raw)
      match = value(raw)&.match(/\A(\d+):(\d+)\z/)
      return nil unless match

      code, signal = match.captures.map(&:to_i)
      return "exit code #{code}" if signal.zero?

      name = signal < 64 ? Signal.signame(signal) : nil
      name ? "killed by signal #{signal} (#{name})" : "ended by Slurm (code #{signal})"
    end

    TAIL_BYTES = 4096
    TAIL_LINES = 20

    # The last lines of a file a job wrote, read through the same checks as
    # read_file, as UTF-8 with anything else replaced. One byte more than is
    # kept is read, which says whether the file goes back further; if it
    # does, the first line read is partial and is dropped.
    def file_tail(path)
      raw = Handlers::Files.read(path: path, max_size: TAIL_BYTES + 1, from_end: true)
      lines = raw.b.lines
      lines.shift if raw.bytesize > TAIL_BYTES
      lines.last(TAIL_LINES).join.force_encoding(Encoding::UTF_8).scrub('?')
    end

    def value(raw)
      text = raw.to_s.scrub.strip
      EMPTY.include?(text.downcase) ? nil : text
    end

    # The controller's paths, when it still has the job, over those worked
    # out from the submission and script.
    # The script's #SBATCH lines are read only when `read_files` allows.
    def output_files(info, native, details, read_files: true)
      return from_controller(info, native) unless details[:work_dir]

      named = read_files && details[:script] ? directives(details[:script]) : {}
      slurm_files(info, native, details, named).merge(from_controller(info, native))
    end

    # Options given to sbatch on its command line override the script's.
    def slurm_files(info, native, details, named)
      given = submission(native)[:options]
      array = value(native[:array_task_id])
      output, output_source = chosen(:output, given, named) || [array ? 'slurm-%A_%a.out' : 'slurm-%j.out', nil]
      error, error_source = chosen(:error, given, named) ||
                            [output, output_source && "same as output, from the #{output_source}"]
      {
        output_path:   absolute(expand(output, info, native), details[:work_dir]),
        output_source: output_source || 'Slurm default',
        error_path:    absolute(expand(error, info, native), details[:work_dir]),
        error_source:  error_source || 'Slurm default'
      }
    end

    # The controller's own paths for a job still in its queue, which hold
    # whatever sbatch was given. Slurm fills in their patterns from 21.08 on;
    # an older one prints them as written.
    def from_controller(info, native)
      { output: native[:std_out], error: native[:std_err] }.each_with_object({}) do |(kind, path), found|
        next unless value(path)

        found[:"#{kind}_path"] = expand(path, info, native)
        found[:"#{kind}_source"] = 'from the scheduler'
      end
    end

    def chosen(key, given, named)
      return [given[key], 'sbatch command line'] if given[key]

      [named[key], 'job script'] if named[key]
    end

    # sbatch options that take no value as a separate word: flags, and those
    # whose value is optional and so can only be given with "=". Every other
    # option takes the next word as its value unless it has one attached.
    FLAG_SHORT = ['-h', '-H', '-I', '-k', '-O', '-Q', '-s', '-v', '-V', '-W'].freeze
    FLAG_LONG = [
      '--contiguous', '--exclusive', '--get-user-env', '--help', '--hold', '--ignore-pbs', '--immediate',
      '--no-kill', '--no-requeue', '--overcommit', '--oversubscribe', '--parsable', '--propagate', '--quiet',
      '--reboot', '--requeue', '--spread-job', '--test-only', '--usage', '--use-min-nodes', '--verbose',
      '--version', '--wait'
    ].freeze

    # What the sbatch command that submitted a job says, which accounting
    # keeps: the options before the script, read as sbatch reads them, and
    # the script it was given, if any. Words after the script are the
    # script's own arguments, and what --wrap runs is the job's command, so
    # neither is read as an option. A job whose script came on standard
    # input, as the Dashboard sends it, has no script here.
    def submission(native)
      found = command_line(value(native[:submit_line]))
      options = {}
      found[:options].each { |word, following| option(word, following, options) }
      { options: options, script: found[:script] }
    end

    # The options sbatch read from a submit line, each with the word it took
    # as its value (nil for one with no separate value), and the script.
    def command_line(line)
      words = submit_words(line)
      options = []
      index = 0
      while index < words.size
        word = words[index]
        break if word.start_with?('--wrap')
        return { options: options, script: word } unless word.start_with?('-') && word != '-'

        following = takes_value?(word) ? words[index + 1] : nil
        options << [word, following]
        index += following ? 2 : 1
      end
      { options: options, script: nil }
    end

    # Records an --output or --error option.
    def option(word, following, options)
      FLAGS.each do |key, (long, short)|
        given = flag_value(word, following, long, short)
        options[key] = given if given
      end
    end

    def submit_words(line)
      return [] unless line

      split_words(line).drop(1)
    end

    def takes_value?(word)
      return false if word.include?('=') || FLAG_LONG.include?(word) || FLAG_SHORT.include?(word)

      word.start_with?('--') || word.length == 2
    end

    # The script a job was submitted from, as a full path. sbatch finds a
    # relative script from the directory it was run in, which is the job's
    # working directory unless the command moved it with -D or --chdir;
    # then the directory sbatch ran in is unknown and so is the script.
    def submitted_script(native)
      found = submission(native)
      script = found[:script]
      return script if script.nil? || script.start_with?('/')

      work_dir = value(native[:work_dir])
      moved = submit_words(value(native[:submit_line])).any? { |word| word.match?(/\A(-D|--chdir)/) }
      work_dir && !moved ? File.join(work_dir, script) : nil
    end

    # The --output and --error a batch script names.
    def directives(script)
      text = Handlers::Files.read(path: script, max_size: SCRIPT_LIMIT)
      found = {}
      sbatch_lines(text).each { |words| options(words, found) }
      found
    rescue StandardError
      {}
    end

    # The words of each #SBATCH line in a script's text, one Array per line.
    # sbatch reads #SBATCH lines only until the first command, and so does
    # this.
    def sbatch_lines(text)
      lines = []
      text.each_line.with_index do |line, index|
        line = line.strip
        next if index.zero? && line.start_with?('#!')
        break unless line.empty? || line.start_with?('#')
        next unless line.start_with?('#SBATCH')

        lines << split_words(line.delete_prefix('#SBATCH'))
      end
      lines
    end

    def split_words(text)
      Shellwords.split(text)
    rescue ArgumentError
      text.split
    end

    FLAGS = { output: ['--output', '-o'], error: ['--error', '-e'] }.freeze

    def options(words, found)
      words.each_with_index do |word, i|
        FLAGS.each do |key, (long, short)|
          given = flag_value(word, words[i + 1], long, short)
          found[key] = given if given
        end
      end
    end

    # The value of one option in its three spellings: --output=FILE,
    # --output FILE or -o FILE, and -oFILE.
    def flag_value(word, following, long, short)
      return word.delete_prefix("#{long}=") if word.start_with?("#{long}=")
      return following if [long, short].include?(word)
      return nil unless word.start_with?(short) && !word.start_with?('--') && word.length > short.length

      word.delete_prefix(short)
    end

    # Fills in the filename patterns Slurm documents that are known here;
    # any other pattern is left as written.
    def expand(pattern, info, native)
      known = {
        'j' => info.id,
        'x' => info.job_name,
        'u' => value(native[:user]) || info.job_owner,
        'A' => value(native[:array_job_id]) || info.id,
        'a' => value(native[:array_task_id])
      }
      pattern.gsub(/%(%|[jxuAa])/) do
        token = Regexp.last_match(1)
        next '%' if token == '%'

        known[token].nil? ? "%#{token}" : known[token].to_s
      end
    end

    def absolute(path, work_dir)
      path.start_with?('/') ? path : File.join(work_dir, path)
    end
  end
end
