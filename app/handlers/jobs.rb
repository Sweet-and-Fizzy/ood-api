# frozen_string_literal: true

require 'digest'
require 'pathname'
require 'set'
require 'ood_core'
require_relative 'errors'
require_relative 'clusters'
require_relative 'files'
require_relative 'audit'
require_relative 'slurm_command'
require_relative 'submitted_jobs'
require_relative '../../lib/process_user'

module Handlers
  # Scheduler jobs through ood_core: list, inspect, submit, cancel, hold and
  # release, with the paths a job writes to checked like any other write.
  module Jobs
    def self.list(clusters:, cluster_id:, user:)
      require_user!(user)
      cluster = Clusters.get(clusters: clusters, id: cluster_id)
      jobs = Handlers.with_adapter(cluster, 'list jobs') { Handlers.job_adapter(cluster).info_where_owner(user) }
      [jobs, cluster]
    end

    # A scheduler asked about a missing user lists nobody's jobs or, for
    # history, everybody's; so neither is asked.
    def self.require_user!(user)
      return unless user.to_s.strip.empty?

      raise ConfigurationError, "This app can't tell which user it is running as: the process's account has " \
                                'no entry and USER and LOGNAME are unset, so jobs are not looked up.'
    end

    # What a scheduler says when it keeps no record of finished jobs: Slurm's
    # sacct without slurmdbd.
    NO_ACCOUNTING = /accounting storage is disabled/i

    # How far back job history goes when the caller names no window, and the
    # longest window a caller may ask for. Without a start, sacct lists only
    # jobs since midnight. ood_core reads sacct's whole answer before it
    # returns, so the window is what bounds that read; the list handed on
    # stops at the most recent HISTORY_JOBS.
    HISTORY_DAYS = 7
    MAX_HISTORY_DAYS = 90
    HISTORY_JOBS = 5000

    # What Slurm says when slurmdbd's MaxQueryTimeRange refuses a query: some
    # sites cap how wide a range of dates one sacct call may cover.
    TOO_WIDE = /too wide of a date range/i
    # The width of each piece a refused range is read in: narrower than any
    # cap a site is likely to set.
    WINDOW_DAYS = 7

    def self.too_wide?(error)
      TOO_WIDE.match?(error.message.to_s.scrub('?'))
    end

    # The last `days` days as sacct date ranges, newest first: [start, end]
    # pairs relative to the clock of the host sacct runs on. The newest ends
    # at `now` rather than leaving the end to slurmdbd's clock, which reads
    # it a moment later and would make a week slightly wider than a week.
    # Each call works out "now" when it runs, so reading newest first makes
    # neighbouring ranges overlap by the moments between calls rather than
    # leave gaps.
    def self.windows(days)
      (0...days.fdiv(WINDOW_DAYS).ceil).map do |index|
        newer = index * WINDOW_DAYS
        ["now-#{[newer + WINDOW_DAYS, days].min}days", (newer.zero? ? 'now' : "now-#{newer}days")]
      end
    end

    def self.range_refused(cluster)
      NotSupportedError.new(
        "Cluster '#{cluster.id}' limits how many days of job history one query may cover, and refused even " \
        "#{WINDOW_DAYS} days. Ask for fewer days."
      )
    end

    # The days a caller asked for, as a whole number within the limits;
    # the default for nothing given.
    def self.history_days(raw)
      return HISTORY_DAYS if raw.nil? || raw.to_s.strip.empty?

      days = Integer(raw.to_s, 10)
      raise ValidationError, "days must be between 1 and #{MAX_HISTORY_DAYS}" unless days.between?(1, MAX_HISTORY_DAYS)

      days
    rescue ArgumentError
      raise ValidationError, 'days must be a whole number'
    end

    # The user's jobs on the cluster in the last `days` days, oldest
    # submitted first: [jobs, cluster, how many earlier ones were left out,
    # and the days actually read when that is fewer than asked, else nil].
    def self.historic(clusters:, cluster_id:, user:, days: HISTORY_DAYS)
      require_user!(user)
      cluster = Clusters.get(clusters: clusters, id: cluster_id)
      jobs, days_read = read_history(cluster, days)
      jobs = with_step_memory(jobs)
      # Filter by user — some adapters (e.g., Slurm sacct) may return
      # cluster-wide history, not just the current user's jobs.
      jobs = jobs.select { |j| j.job_owner == user } if user
      # Oldest first, so the last are the most recent.
      [jobs.last(HISTORY_JOBS), cluster, [jobs.size - HISTORY_JOBS, 0].max, days_read]
    end

    # One query for the whole range; when the site refuses one that wide,
    # the range in pieces.
    def self.read_history(cluster, days)
      [history_part(cluster, "now-#{days}days", 'now'), nil]
    rescue AdapterError => e
      raise unless too_wide?(e)
      raise range_refused(cluster) if days <= WINDOW_DAYS

      history_in_pieces(cluster, days)
    end

    # The newest piece first, and a job seen in a newer piece is kept from
    # there, as it was then. When an older piece fails, what came before it
    # is kept, and the days it covered are returned so the answer can say
    # how far back it reaches.
    def self.history_in_pieces(cluster, days)
      seen = Set.new
      jobs = []
      windows(days).each_with_index do |(from, till), index|
        part = piece(cluster, from, till, index)
        return [by_submission(jobs), index * WINDOW_DAYS] unless part

        part.each { |job| jobs << job if seen.add?(job.id.to_s) }
      end
      [by_submission(jobs), nil]
    end

    # One piece's jobs; nil when an older piece fails. The newest piece
    # failing fails the whole answer, and its refusal means the site's cap is
    # narrower than a piece.
    def self.piece(cluster, from, till, index)
      history_part(cluster, from, till)
    rescue AdapterError => e
      raise range_refused(cluster) if index.zero? && too_wide?(e)
      raise if index.zero?

      nil
    end

    # Pieces put together are in no one order, so jobs are put back in the
    # order they were submitted, keeping the order they came in for ties.
    def self.by_submission(jobs)
      jobs.each_with_index.sort_by do |job, index|
        time = job.submission_time
        [time ? 1 : 0, time.to_i, index]
      end.map(&:first)
    end

    # Relative to the clock of the host sacct runs on, which may not share
    # this process's time zone.
    def self.history_part(cluster, from, till = nil)
      opts = { show_steps: true, from: from }
      opts[:to] = till if till
      Handlers.with_adapter(cluster, 'get job history') do
        Handlers.job_adapter(cluster).info_historic(opts: opts)
      end
    rescue AdapterError => e
      raise unless NO_ACCOUNTING.match?(e.message.to_s.scrub('?'))

      raise NotSupportedError,
            "Cluster '#{cluster.id}' keeps no record of finished jobs, because its scheduler has job " \
            'accounting turned off. A job can still be looked up by its id for a few minutes after it ' \
            "finishes, and a job's output file shows how it ended."
    end

    # A Slurm job step's id: the job's id, a dot, and the step (`batch`,
    # `extern` or a number).
    STEP_ID = /\A(?<job>[^.]+)\.[^.]+\z/
    MEMORY = /\A(?<amount>\d+(?:\.\d+)?)(?<unit>[KMGTP]?)\z/i

    # Slurm records the most memory used on each step of a job, not on the
    # job itself, so the largest step's figure is put on the job, and the
    # steps are left out of the list.
    def self.with_step_memory(jobs)
      steps, own = jobs.partition { |job| STEP_ID.match?(job.id) }
      peaks = step_peaks(steps)
      own.each do |job|
        native = native_of(job)
        native[:max_rss] = peaks[job.id] if peaks[job.id] && native[:max_rss].to_s.strip.empty?
      end
    end

    ACCOUNTING_FIELDS = { exit_code: 'ExitCode', work_dir: 'WorkDir', submit_line: 'SubmitLine' }.freeze

    # What accounting knows about jobs that ood_core's calls leave out: the
    # exit code, and, with `submission`, where each ran and the sbatch
    # command that submitted it, which together say where its output went.
    # Slurm keeps those two from 21.08 on, and an older sacct refuses the
    # whole request when asked for them, so it is asked again for the exit
    # code alone. Only plain job ids are asked about: a pending array's
    # range such as 123_[1-50] would make sacct refuse the list. A field
    # already known is kept; nothing changes for another adapter or a
    # failed call.
    def self.with_accounting(adapter, jobs, submission: false)
      ids = jobs.map { |job| job.id.to_s }.grep(SlurmCommand::JOB_ID)
      fields = submission ? ACCOUNTING_FIELDS.values : ['ExitCode']
      rows = SlurmCommand.accounting(adapter, ids, fields)
      rows = SlurmCommand.accounting(adapter, ids, ['ExitCode']) if rows.empty? && submission
      jobs.each { |job| fill_native(job, rows[job.id.to_s]) }
    end

    def self.fill_native(job, row)
      return unless row

      native = native_of(job)
      ACCOUNTING_FIELDS.each do |key, field|
        native[key] ||= row[field] unless row[field].to_s.strip.empty?
      end
    end

    # A job still in the controller's queue: whether its memory request is
    # per node or per CPU, which squeue leaves out; where its output and
    # errors go, with every pattern filled in, including an -o given to
    # sbatch on its command line, which squeue doesn't show; and for a finished one
    # its exit code, which the controller holds for MinJobAge, so the answer
    # doesn't wait on the accounting database. squeue already gave its
    # directory and script.
    def self.with_controller_details(adapter, job)
      out = controller_record(adapter, job.id)
      native = native_of(job)
      code = out[/(?:\A|\s)ExitCode=(\d+:\d+)/, 1]
      native[:exit_code] ||= code if code && job.status.completed?
      per = out[/(?:\A|\s)MinMemory(CPU|Node)=/, 1]
      native[:memory_per] ||= per == 'CPU' ? 'CPU' : 'node' if per
      native.merge!(controller_paths(out).merge(tres: controller_tres(out)).compact) { |_key, known, _found| known }
      job
    end

    # The resources the job holds, or for one still waiting those it asked
    # for, as `scontrol show job` lists them on a line of their own:
    # cpu=8,mem=32G,node=2,gres/gpu=8. A job name can't stand in for it.
    def self.controller_tres(out)
      held = out[/^[ \t]+AllocTRES=(\S+)/, 1]
      held = nil if held.nil? || held == '(null)'
      asked = out[/^[ \t]+(?:Req)?TRES=(\S+)/, 1]
      held || (asked unless asked == '(null)')
    end

    # The controller's record of a job; nothing for an id the adapter echoed
    # back that isn't one, since it would reach the command line.
    def self.controller_record(adapter, id)
      job_id?(id) ? SlurmCommand.run(adapter, 'scontrol', 'show', 'job', id.to_s).to_s : ''
    end

    # StdOut and StdErr from `scontrol show job`, which gives each a line of
    # its own, so a path may hold spaces and a job name or comment holding
    # "StdOut=" can't stand in for it. A pending array is printed as one
    # record per group of tasks, with %a filled in by a placeholder number,
    # so no path is taken from it.
    def self.controller_paths(out)
      return {} if pending_array?(out)

      { std_out: 'StdOut', std_err: 'StdErr' }.each_with_object({}) do |(key, field), paths|
        path = out[/^[ \t]+#{field}=(.*?)[ \t]*$/, 1]
        paths[key] = path if path&.start_with?('/')
      end
    end

    def self.pending_array?(out)
      out.strip.split(/\n[ \t]*\n/).size > 1 || out[/\A.*\bArrayTaskId=(\S+)/, 1].to_s.match?(/\D/)
    end

    # The largest memory-used figure among each job's steps, by job id.
    def self.step_peaks(steps)
      steps.group_by { |step| STEP_ID.match(step.id)[:job] }.transform_values do |list|
        list.map { |step| native_of(step)[:max_rss] }.select { |value| memory_bytes(value) }
            .max_by { |value| memory_bytes(value) }
      end
    end

    def self.native_of(job)
      job.native.is_a?(Hash) ? job.native : {}
    end

    # Bytes in a figure such as `214316K` or `0.20G`, or nil when it is not one.
    def self.memory_bytes(value)
      match = MEMORY.match(value.to_s.strip)
      match && (match[:amount].to_f * (1024**' KMGTP'.index(match[:unit].upcase.rjust(1)))).round
    end

    # The shapes schedulers give job ids: Slurm's 123, 123_4, 123_[1-5%2],
    # 123+1 and 123.batch; PBS's 123.server and 123[4].server; LSF's 123[4];
    # SGE's 123.4. On a cluster with a submit_host, ood_core runs scheduler
    # commands over ssh without quoting them, so the remote shell reads every
    # argument, and an id is held to these characters before it is passed on.
    # It starts with a letter or digit, so it can't be taken for an option,
    # and a comma appears only inside an array's brackets, since outside them
    # it would make one argument a list of jobs.
    JOB_ID_FORMAT = /\A[A-Za-z0-9](?:[\w.%+-]|\[[\w.%,+-]*\])*\z/
    JOB_ID_MAX = 128

    def self.job_id?(job_id)
      id = job_id.to_s
      id.valid_encoding? && id.length <= JOB_ID_MAX && JOB_ID_FORMAT.match?(id)
    end

    # A job id that is not well-formed text reaches the adapter, which shells
    # out and fails on the encoding — reported as 503, implying our scheduler
    # is down when in fact the caller sent a malformed id.
    def self.validate_job_id!(job_id, field: 'job id')
      raise ValidationError, "#{field} is not valid UTF-8" unless job_id.to_s.valid_encoding?
      return if job_id?(job_id)

      raise ValidationError,
            "#{field} is not a job id: it must start with a letter or digit and hold only " \
            'letters, digits and _.[]%+-, with commas only inside [] (at most 128 characters)'
    end

    def self.get(clusters:, cluster_id:, job_id:)
      validate_job_id!(job_id)
      cluster = Clusters.get(clusters: clusters, id: cluster_id)

      # Deliberately does NOT map JobAdapterError to NotFoundError. The adapter
      # already separates the two cases: an id the scheduler has never heard of
      # comes back as Info(status: :completed) — caught by the shape check
      # below — while a scheduler it cannot reach raises. Collapsing both into
      # 404 told clients "this job does not exist" during an outage, which is a
      # confident wrong answer rather than an honest 503, and one a client may
      # act on by resubmitting.
      job = Handlers.with_adapter(cluster, 'get job') do
        Handlers.job_adapter(cluster).info(job_id)
      end

      # Adapters echo the requested id back rather than signalling "no such
      # job", so `job.id` is always populated and cannot be used to detect a
      # miss. A job the scheduler has never heard of — or one aged out of the
      # queue past MinJobAge — comes back as :completed with every other field
      # nil. A finished job ages out of the queue minutes after it ends
      # (Slurm's MinJobAge, 300 s by default), so that shape is looked up in
      # the scheduler's accounting before it is called not found. A job that
      # genuinely finished always carries an owner.
      raise NotFoundError, 'Job not found' if job.id.nil? || job.id.to_s.empty?

      if job.job_owner.nil? && job.status.to_s == 'completed'
        job = from_history(cluster, job_id)
        raise NotFoundError, 'Job not found' unless job

        with_accounting(Handlers.job_adapter(cluster), [job], submission: true)
      else
        with_controller_details(Handlers.job_adapter(cluster), job)
      end

      [job, cluster]
    end

    # A finished job from the scheduler's accounting, with its steps' peak
    # memory on it; nil when the scheduler keeps no such record or has none
    # for this id.
    def self.from_history(cluster, job_id)
      validate_job_id!(job_id)
      adapter = Handlers.job_adapter(cluster)
      return nil unless adapter.respond_to?(:info_historic)

      jobs = Handlers.with_adapter(cluster, 'get job history') do
        adapter.info_historic(opts: { job_ids: [job_id.to_s], show_steps: true })
      end
      with_step_memory(jobs).find { |job| job.id.to_s == job_id.to_s && job.job_owner }
    rescue NotSupportedError
      nil
    rescue AdapterError => e
      raise unless NO_ACCOUNTING.match?(e.message.to_s.scrub('?'))

      nil
    end

    # Usage of finished jobs, keyed by job id, for the jobs accounting knows;
    # a job still pending or running has used nothing to judge yet. Ids in
    # `interactive_ids` are the Dashboard's sessions on this cluster. A job's
    # script is read, through the same checks as read_file, for #SBATCH
    # memory lines; one that can't be read leaves its submit line alone to
    # say how memory was asked for. job_usage.rb loads this file, so it is
    # loaded here, when first used, rather than at the top.
    # Only `user`'s rows are kept, before any script is read: sacct can give
    # another user's job for an id, such as one reused after the counter
    # wrapped.
    def self.usage_for(cluster, job_ids, interactive_ids: Set.new, user: OodApi::ProcessUser.name)
      return {} if user.to_s.empty?

      require_relative 'job_usage'
      rows = SlurmCommand.usage_rows(Handlers.job_adapter(cluster), job_ids, user: user)
      scripts = {}
      rows[:jobs].each_with_object({}) do |(id, row), usage|
        next if row['State'].to_s.upcase.start_with?('PENDING', 'RUNNING')

        text = script_text(row, scripts) || kept_script(cluster, id, row)
        usage[id] = JobUsage.of(row, rows[:steps].fetch(id, []), interactive: interactive_ids.include?(id),
                                                                 script_text: text)
      end
    end

    # The script this app kept for a job it submitted, as text for reading
    # its #SBATCH lines.
    def self.kept_script(cluster, id, row)
      kept = SubmittedJobs.find(cluster_id: cluster.id, job_id: id, workdir: row['WorkDir'], job_name: row['JobName'])
      kept && kept[:script].dup.force_encoding(Encoding::UTF_8).scrub
    end

    # A relative script is found from WorkDir, where sbatch ran, unless the
    # submit line moved it with -D or --chdir.
    # `scripts` is the one call's memo by path, so the tasks of an array job
    # read their shared script once.
    def self.script_text(row, scripts = {})
      return nil if row['SubmitLine'].to_s.strip.empty?

      require_relative 'job_details'

      path = JobDetails.submitted_script({ submit_line: row['SubmitLine'], work_dir: row['WorkDir'] })
      return nil unless path

      scripts.fetch(path) { scripts[path] = Files.read(path: path, max_size: JobDetails::SCRIPT_LIMIT) }
    rescue StandardError
      nil
    end

    # Job paths are not files this API writes itself — they are handed to the
    # scheduler layer, and not every backend treats them as inert data. To stay
    # safe across all of them without assuming which one a site runs, the path
    # fields take an allow-list rather than trying to enumerate what to reject.
    #
    # The permitted set is what a real scheduler output path needs and nothing
    # more: alphanumerics, `._-/+=:@~` for path structure and file names, `%`
    # for the job-id token (`slurm-%j.out`; see job_path_patterns!), and any non-ASCII codepoint so an
    # accented or CJK username in a path is not refused. What is excluded is
    # the ASCII danger set — spaces, control characters, and punctuation — none
    # of which belongs in a job path. The list is intentionally tight; loosen
    # it only with care, since these values leave the app's control once
    # submitted. General file paths (the file API) are unaffected; this guards
    # only the scheduler-bound path fields.
    JOB_PATH_ALLOWED = %r{\A[A-Za-z0-9._/%+=:@~\u{0080}-\u{10FFFF}-]*\z}

    # Paths the scheduler will write to on the user's behalf get the same
    # treatment as paths the file tools touch.
    def self.job_path!(path)
      return if path.nil? || path.to_s.empty?

      # A path has to be a String. `to_s` below would happily turn a Hash into
      # `{"a"=>1}` and validate that, and Pathname.new then raises TypeError on
      # the original object — a client mistake surfacing as a 500. Reject the
      # shape here, where the other path rules already live.
      raise ValidationError, 'path options must be strings' unless path.is_a?(String)

      # valid_encoding? first: Regexp#match? raises ArgumentError on invalid
      # UTF-8, which would surface as a 500. A malformed path is a bad request,
      # and normalize_path below reports it as one — but only if we reach it.
      unless path.valid_encoding? && path.match?(JOB_PATH_ALLOWED)
        raise ValidationError,
              'job path may contain only letters, digits and ._-/%+=:@~ ' \
              '(no spaces or other punctuation)'
      end

      job_path_patterns!(path)
      normalized = Files.normalize_path(path)
      Files.validate_path!(normalized)
      normalized.to_s
    end

    # The filename patterns a job path may hold, which name the job itself:
    # Slurm's %j %J %A %a %s %t %n %b, LSF's %J %I, an optional width such
    # as %10j, and %% for a literal %. Slurm fills %x with the job's name,
    # %u with a user name and %N with a node's, so a path holding them names
    # a file the checks above never saw; those, and any pattern not listed,
    # are refused.
    JOB_PATH_PATTERN = /%\d*([AabIjJnst])?/

    def self.job_path_patterns!(path)
      return unless path.include?('%')

      bare = path.gsub('%%', '')
      return if bare.scan(JOB_PATH_PATTERN).all? { |(letter)| letter }

      raise ValidationError, 'job path may use only the patterns %j %J %A %a %s %t %n %b %I and %% ' \
                             '(not %x, %u, %N or others, which fill in names this app does not check)'
    end

    # Flags that name a file or directory the scheduler will write to, across
    # the adapters ood_core ships. Long forms may be spelled `--output=PATH` or
    # `--output PATH`; short forms take the next element.
    NATIVE_PATH_FLAGS = [
      '-o', '--output', '-e', '--error', '-D', '--chdir', '--workdir',
      '-oo', '-eo', '-cwd', '-wd', '-w'
    ].freeze

    # Short flags may be written bundled with their value: getopt_long treats
    # `-o/path` as identical to `-o /path`, so checking only the separated form
    # leaves the bundled one unvalidated. Longest-first so `-oo` is tried
    # before `-o` and its value is not mistaken for `o/path`.
    NATIVE_SHORT_PATH_FLAGS = NATIVE_PATH_FLAGS.reject { |f| f.start_with?('--') }
                                               .sort_by { |f| -f.length }.freeze

    NATIVE_LONG_PATH_FLAGS = NATIVE_PATH_FLAGS.select { |f| f.start_with?('--') }.freeze

    # getopt_long accepts any unambiguous abbreviation of a long option, so
    # sbatch reads `--out=PATH` as `--output=PATH`. Matching exact spellings
    # would validate `--output` and let `--out` reach the same destination, so
    # any long flag that is a prefix of a path-bearing one counts as one.
    #
    # This over-matches deliberately: `--o` is ambiguous to sbatch and would be
    # rejected there anyway, and refusing a path the scheduler would not have
    # accepted is the safe direction. Prefix rather than substring, so
    # `--outputfoo` — a different option — is left alone.
    def self.long_path_flag?(flag)
      return false unless flag.start_with?('--') && flag.length > 2

      NATIVE_LONG_PATH_FLAGS.any? { |known| known.start_with?(flag) }
    end

    # What the audit log records about a job script. The script is the one
    # input here that can do anything the user can, so the record carries a
    # digest that ties a log line to an exact script without storing it.
    def self.script_audit(content)
      return {} unless content.is_a?(String)

      { script_sha256: Digest::SHA256.hexdigest(content), script_bytes: content.bytesize }
    end

    # %j is Slurm's job-id token. Other schedulers use different tokens, but
    # they all treat an unrecognised one as a literal, so the file still lands
    # inside the validated workdir — the property that matters here.
    def self.default_output_path(workdir)
      File.join(workdir.to_s, 'slurm-%j.out')
    end

    # `native` is off unless a site turns it on.
    #
    # Elsewhere in OOD, `native` comes from a site admin's config rather than
    # from a request, and raw argv is tolerated because OOD ships a Shell app —
    # anyone who can set it already has a terminal. This app removes that
    # assumption: an agent driving these tools over MCP has no shell, and the
    # deny-list is the only thing between it and ~/.ssh/authorized_keys.
    #
    # validate_native_paths! is defence in depth, not a substitute for the
    # gate. It only knows the flags listed above, and `native` is argv for
    # whatever scheduler the site runs.
    def self.native_allowed?
      ENV['OOD_API_ALLOW_NATIVE'] == 'true'
    end

    def self.reject_native!(native)
      return if native.nil? || (native.respond_to?(:empty?) && native.empty?)

      unless native_allowed?
        raise ValidationError,
              'options.native is disabled. It is raw scheduler argv and can override ' \
              'validated job paths, so it is opt-in, enabled by OOD_API_ALLOW_NATIVE=true.'
      end

      validate_native_paths!(native)
      validate_native_text!(native)
    end

    # Every element of `native` is an argument on the scheduler's command
    # line, which a submit host's shell reads, so each is held to what a
    # scheduler option needs: the job path characters, plus `,` and `[]` for
    # lists and node ranges. A constraint such as `a&b` or anything with a
    # space can't be passed this way.
    NATIVE_ALLOWED = %r{\A[A-Za-z0-9._/%+=:@~,\[\]\u{0080}-\u{10FFFF}-]*\z}

    def self.validate_native_text!(native)
      return if native.all? { |arg| arg.to_s.match?(NATIVE_ALLOWED) }

      raise ValidationError, 'options.native elements may contain only letters, digits and ._-/%+=:@~,[] ' \
                             '(no spaces or other punctuation)'
    end

    # Anything other than a flat array of scalars is refused rather than
    # skipped. Skipping meant a String or Hash `native` bypassed path
    # validation entirely, leaving whatever ood_core made of it to decide the
    # outcome — and a nested array flattens to argv on the way to the
    # scheduler, so its contents are argv too. Numerics are allowed because
    # `['--nodes', 4]` is an ordinary way to write scheduler argv in JSON.
    def self.validate_native_shape!(native)
      unless native.is_a?(Array) && native.all? { |a| a.is_a?(String) || a.is_a?(Numeric) }
        raise ValidationError, 'options.native must be a flat array of strings or numbers'
      end

      # Every element is about to be `split` on `=`, and String#split raises on
      # invalid UTF-8. Reject a malformed element here — before the loop — so a
      # stray byte is a 400, not a 500. The same guard sits ahead of every
      # other regex/split on request data in this app; `native` reaches its
      # split before job_path! runs, so it needs its own.
      return if native.all? { |a| a.is_a?(Numeric) || a.to_s.valid_encoding? }

      raise ValidationError, 'options.native contains a value that is not valid UTF-8'
    end

    # Path checking for sites that have opted in.
    #
    # Adapters append `native` AFTER the options this handler validated —
    # ood_core's Slurm adapter builds `-o script.output_path` at slurm.rb:644
    # and concatenates native at :671 — and sbatch honours the last occurrence
    # of a repeated flag. So an unchecked `--output=` here silently overrides
    # the path job_path! just approved.
    #
    # Only path-bearing flags are inspected; `--nodes=4` and site-specific
    # flags pass through untouched. The shape is checked first; see
    # validate_native_shape!.
    def self.validate_native_paths!(native)
      return if native.nil?

      validate_native_shape!(native)
      args = native.map(&:to_s)
      index = 0
      while index < args.length
        path, consumed = native_path_at(args, index)
        refuse_node_local!(Pathname.new(job_path!(path)), 'paths in options.native') if path && !path.empty?
        index += consumed
      end
    end

    # @return [Array(String, Integer), Array(nil, Integer)] the path the
    #   argument at `index` names, if it names one, and how many elements it
    #   took up
    def self.native_path_at(args, index)
      flag, inline = args[index].split('=', 2)
      # `--output=PATH` carries its value; `-o PATH` takes the next element.
      return [inline || args[index + 1], inline ? 1 : 2] if NATIVE_PATH_FLAGS.include?(flag) || long_path_flag?(flag)

      [bundled_path(args[index]), 1]
    end

    # `-o/path` with no separator. Long flags are excluded: `--outputfoo` is a
    # different option, not `--output` with a value, and matching it would
    # refuse flags this app knows nothing about.
    def self.bundled_path(arg)
      flag = NATIVE_SHORT_PATH_FLAGS.find { |f| arg.start_with?(f) && arg.length > f.length }
      return nil unless flag

      value = arg[flag.length..]
      # `-o=path` is handled by the split above; anything starting with `-` is
      # another flag rather than a path.
      return nil if value.start_with?('=', '-')

      value
    end

    # wall_time reaches the scheduler unmodified; a non-numeric value silently
    # became "no limit" rather than an error.
    def self.validate_wall_time(value)
      return nil if value.nil?

      seconds = Integer(value)
      raise ValidationError, 'options.wall_time must be greater than zero' if seconds < 1

      seconds
    # RangeError as well: JSON parses `1e400` to Float::INFINITY, and
    # Integer(Infinity) raises FloatDomainError — a RangeError, not an
    # ArgumentError — so an oversized literal escaped as a 500 rather than a
    # 400. Same for NaN.
    rescue TypeError, ArgumentError, RangeError
      raise ValidationError, 'options.wall_time must be an integer number of seconds'
    end

    # The submit fields that go on the scheduler's command line, which a
    # submit host's shell reads, each held to the characters its values
    # need. None may start with `-`, where it would be read as an option.
    # A queue may be a comma-separated list of partitions, as Slurm takes,
    # each held to the same rule; a job name may not start with `=` either.
    SUBMIT_FIELDS = {
      job_name:      [/\A[A-Za-z0-9_.+@:][\w.+@:=-]{0,127}\z/, '._+@:=-', 'not starting with - or ='],
      queue_name:    [/\A(?=.{1,128}\z)[A-Za-z0-9_.+@:][\w.+@:-]*(?:,[A-Za-z0-9_.+@:][\w.+@:-]*)*\z/m,
                      '._+@:-, with commas between partitions', 'none starting with -'],
      accounting_id: [/\A[A-Za-z0-9_.+@:][\w.+@:-]{0,127}\z/, '._+@:-', 'not starting with -']
    }.freeze

    # The field as the scheduler is given it; nil for one not given.
    def self.submit_field(options, field)
      value = options[field]
      return nil if value.nil? || value.to_s.empty?

      format, punctuation, start = SUBMIT_FIELDS.fetch(field)
      raise ValidationError, "options.#{field} must be a string" unless value.is_a?(String) || value.is_a?(Integer)

      text = value.to_s
      return text if text.valid_encoding? && format.match?(text)

      raise ValidationError, "options.#{field} may hold only letters, digits and #{punctuation} (at most 128 " \
                             "characters, #{start})"
    end

    def self.build_script(content, workdir, options)
      OodCore::Job::Script.new(
        content:       content,
        workdir:       Pathname.new(workdir),
        job_name:      submit_field(options, :job_name),
        queue_name:    submit_field(options, :queue_name),
        accounting_id: submit_field(options, :accounting_id),
        wall_time:     validate_wall_time(options[:wall_time]),
        output_path:   options[:output_path] ? Pathname.new(options[:output_path]) : nil,
        error_path:    options[:error_path] ? Pathname.new(options[:error_path]) : nil,
        native:        options[:native]
      )
    end

    def self.submit(clusters:, cluster_id:, script_content:, workdir: nil, **options)
      cluster, script, dependencies = prepare_submission(clusters: clusters, cluster_id: cluster_id,
                                                         script_content: script_content, workdir: workdir, **options)
      job_id = Handlers.with_adapter(cluster, 'submit job') do
        from_workdir(script.workdir) { Handlers.job_adapter(cluster).submit(script, **dependencies) }
      end
      keep_submitted(cluster, job_id, script, dependencies)

      [info_after_submit(cluster, job_id), cluster]
    end

    # What was submitted, as the scheduler was given it.
    def self.keep_submitted(cluster, job_id, script, dependencies)
      SubmittedJobs.keep(cluster_id: cluster.id, job_id: job_id, script: script.content,
                         workdir: script.workdir, options: submitted_options(script, dependencies))
    end

    def self.submitted_options(script, dependencies)
      { job_name: script.job_name, queue_name: script.queue_name, accounting_id: script.accounting_id,
        wall_time: script.wall_time, output_path: script.output_path, error_path: script.error_path,
        native: script.native }.merge(dependencies)
    end

    # The cluster, the script and the dependencies a submission would give
    # the scheduler, after every check a submission makes. A dry run uses the
    # same, so it judges the job that would be submitted.
    def self.prepare_submission(clusters:, cluster_id:, script_content:, workdir: nil, **options)
      raise ValidationError, 'script.content must be a string' unless script_content.is_a?(String)
      raise ValidationError, 'script.content cannot be empty' if script_content.strip.empty?

      # The user's home when none is given, as for sbatch run from a login
      # shell, not /tmp, where anyone can make a file of the same name first.
      # An empty workdir means the same as none given.
      workdir = nil if workdir.to_s.scrub.strip.empty?
      workdir ||= Files.home_directory!.to_s
      cluster = Clusters.get(clusters: clusters, id: cluster_id)

      # The scheduler writes to these paths as the user, so they are subject to
      # the same policy as the file tools. Without this, `output_path` is a
      # write primitive that ignores the allowed roots and the deny-list — a
      # job redirecting stdout to ~/.ssh/authorized_keys would sail past a
      # check that refuses the identical path via write_file.
      # The scheduler is given the normalised spelling that was checked, not
      # the caller's. `dir/link/../x` is `dir/x` to the check but the parent of
      # the link's target to the kernel, so passing the raw string on would
      # submit a path the check never saw.
      workdir = job_path!(workdir)
      shared_directory_check!(workdir)
      options = with_checked_paths(cluster, workdir, options)
      [:output_path, :error_path].each { |key| output_directory_check!(options[key]) if options[key] }

      [cluster, build_script(script_content, workdir, options), dependencies(options)]
    end

    # The working directory is where the job writes, so it is held to the
    # rules for a directory something is written in: if it exists here, it
    # is checked itself, and otherwise the one it would be made in.
    def self.shared_directory_check!(workdir)
      path = Pathname.new(workdir)
      refuse_node_local!(path, 'working directory')
      return Files.deny_unsafe_directory!(path) if path.directory?

      Files.deny_unsafe_parent!(path, creating_directory: true)
    end

    def self.output_directory_check!(output)
      path = Pathname.new(output)
      refuse_node_local!(path, 'output and error files')
      Files.deny_unsafe_parent!(path)
    end

    # A job runs on a compute node, whose /tmp is its own, so a path in a
    # temp directory here is not the one the job would use, and the checks
    # on it would be made on the wrong machine. A home that happens to sit
    # in one, as in a test, is still the user's home.
    def self.refuse_node_local!(path, what)
      return unless Files.temp_root?(path) && !Files.path_under_home?(path)

      raise ForbiddenError, "Access denied: a job's #{what} can't be in /tmp or another temp directory, since " \
                            'the job runs on a compute node with a /tmp of its own. Home, scratch and project ' \
                            'space are usually shared with compute nodes.'
    end

    SUBMIT_DIRECTORY = Mutex.new

    # Runs the submission from the job's working directory, as the Dashboard
    # does. The scheduler records the directory it was submitted from (Slurm
    # as SLURM_SUBMIT_DIR), and the common `cd $SLURM_SUBMIT_DIR` at the top
    # of a script would otherwise take the job to this app's own directory.
    # The current directory belongs to the whole process, so submissions take
    # turns. The working directory is a path on the cluster, which this host
    # may not mount, or which a remote submit host would not see as its own
    # current directory; then the job is submitted from where this app runs,
    # and the scheduler still runs it in its working directory.
    # The block runs once either way; an error inside it is the scheduler's
    # and is never taken for a missing directory.
    def self.from_workdir(workdir, &)
      dir = workdir.to_s
      SUBMIT_DIRECTORY.synchronize do
        next yield unless File.directory?(dir) && File.executable?(dir)

        Dir.chdir(dir, &)
      end
    end

    # A relative output or error path names a file in the job's working
    # directory, as it does for sbatch, so it is checked there and not
    # against this app's own directory.
    def self.in_workdir(path, workdir)
      return path unless path.is_a?(String) && !path.empty? && !path.start_with?('/', '~')

      File.join(workdir.to_s, path)
    end

    # The caller's options with the output and error paths checked,
    # normalised and defaulted, and `native` refused unless the site allows it.
    # Only the dependencies that were given. `false` and an empty list are
    # not job ids, and the adapter would pass them to the scheduler as one.
    # Each is a job id, or a list of them, held to the job id rule.
    def self.dependencies(options)
      options.slice(:after, :afterok, :afternotok, :afterany)
             .reject { |_kind, jobs| !jobs || (jobs.respond_to?(:empty?) && jobs.empty?) }
             .each { |kind, jobs| check_dependency!(kind, jobs) }
    end

    # A job a dependency names: a number, an array task (123_4) or a
    # heterogeneous component (123+1). Nothing else, since a submit host's
    # shell reads the id and would expand a bracket as a file name.
    DEPENDENCY_ID = /\A\d+(?:[_+]\d+)?\z/

    def self.check_dependency!(kind, jobs)
      Array(jobs).each do |id|
        raise ValidationError, "options.#{kind} must be job ids" unless id.is_a?(String) || id.is_a?(Integer)
        next if DEPENDENCY_ID.match?(id.to_s)

        raise ValidationError, "options.#{kind} must be job ids such as 123, 123_4 or 123+1"
      end
    end

    def self.with_checked_paths(cluster, workdir, options)
      options = options.merge(output_path: job_path!(in_workdir(options[:output_path], workdir)),
                              error_path:  job_path!(in_workdir(options[:error_path], workdir)))
      reject_native!(options[:native])

      # Always give the adapter an output path, even when the caller omitted
      # one. sbatch lets command-line options beat #SBATCH directives, and
      # ood_core emits `-o` only `unless script.output_path.nil?` — so with no
      # output_path a `#SBATCH --output=~/.ssh/authorized_keys` in the script
      # body took effect, reaching a path the same request would be refused for
      # as output_path. Defaulting it means -o is always on the command line
      # and a script directive can never win.
      #
      # The default matches what Slurm would have done anyway: slurm-<jobid>.out
      # in the working directory, which job_path! has already validated.
      options = options.merge(output_path: default_output_path(workdir)) if options[:output_path].nil?
      # Same reasoning for stderr: ood_core emits `-e` only when error_path is
      # set, so `#SBATCH --error=<path>` in the script body was honoured when
      # the caller omitted it. Sending stderr to the output file is what Slurm
      # does by default. Slurm only: other schedulers do not all accept one
      # file for both streams.
      return options unless options[:error_path].nil? && cluster.job_config[:adapter].to_s == 'slurm'

      options.merge(error_path: options[:output_path])
    end

    # The job is queued by the time this runs. A failure looking up its status
    # must NOT surface as a submission failure — a client told "submit is not
    # supported" will retry and queue a second job. Fall back to a minimal
    # record carrying the id the scheduler already gave us.
    def self.info_after_submit(cluster, job_id)
      return OodCore::Job::Info.new(id: job_id, status: :undetermined) unless job_id?(job_id)

      Handlers.with_adapter(cluster, 'get submitted job status') do
        Handlers.job_adapter(cluster).info(job_id)
      end
    rescue AdapterError, NotSupportedError => e
      Audit.emit_event(op: 'submit_job_status_unavailable', user: nil, source: 'internal',
                       job_id: job_id, error: e.message)
      OodCore::Job::Info.new(id: job_id, status: :undetermined)
    end

    # ood_core deliberately swallows "Invalid job id specified" on hold,
    # release and delete — see the `unless /Invalid job id specified/` rescue in
    # its Slurm adapter, commented "assume successful job hold if can't find job
    # id". The adapter therefore returns normally for a job that does not exist,
    # and these operations have no return value to inspect, so the only way to
    # avoid reporting a fabricated status is to confirm the job first.
    #
    # This is best-effort, not a guarantee: the job can still vanish between the
    # lookup and the operation. It converts the common case — a typo'd or
    # long-gone id — from a confident lie into a 404.
    #
    # A scheduler can let one account act on another's jobs (an operator, a
    # coordinator), but this app acts only for the signed-in user, so a job
    # owned by anyone else is refused.
    def self.assert_job_exists!(clusters:, cluster_id:, job_id:)
      validate_job_id!(job_id)
      user = OodApi::ProcessUser.name
      require_user!(user)
      job, cluster = get(clusters: clusters, cluster_id: cluster_id, job_id: job_id)
      owner = job.job_owner.to_s
      return [job, cluster] if owner == user

      raise ForbiddenError, "Job #{job_id} belongs to #{owner.empty? ? 'an unknown user' : owner}, not #{user}; " \
                            "only the signed-in user's own jobs can be cancelled, held or released here."
    end

    def self.cancel(clusters:, cluster_id:, job_id:)
      validate_job_id!(job_id)
      assert_job_exists!(clusters: clusters, cluster_id: cluster_id, job_id: job_id)
      cluster = Clusters.get(clusters: clusters, id: cluster_id)
      Handlers.with_adapter(cluster, 'cancel job') { Handlers.job_adapter(cluster).delete(job_id) }
      { job_id: job_id, status: 'cancelled' }
    end

    # These two return the ood_core Status vocabulary (see docs/api.md) rather
    # than adapter-specific words like 'held'/'released', which is now also
    # what the read endpoints return — job_json reports the portable status and
    # carries the scheduler's own word separately as native_state. A client can
    # therefore branch on one vocabulary across reads and writes alike.
    def self.hold(clusters:, cluster_id:, job_id:)
      validate_job_id!(job_id)
      assert_job_exists!(clusters: clusters, cluster_id: cluster_id, job_id: job_id)
      cluster = Clusters.get(clusters: clusters, id: cluster_id)
      Handlers.with_adapter(cluster, 'hold job') { Handlers.job_adapter(cluster).hold(job_id) }
      { job_id: job_id, status: status_after(cluster, job_id, 'queued_held') }
    end

    def self.release(clusters:, cluster_id:, job_id:)
      validate_job_id!(job_id)
      assert_job_exists!(clusters: clusters, cluster_id: cluster_id, job_id: job_id)
      cluster = Clusters.get(clusters: clusters, id: cluster_id)
      Handlers.with_adapter(cluster, 'release job') { Handlers.job_adapter(cluster).release(job_id) }
      { job_id: job_id, status: status_after(cluster, job_id, 'queued') }
    end

    WAITING_STATUSES = ['queued', 'queued_held', 'undetermined', ''].freeze

    # The status to report after a hold or release. Schedulers accept both on
    # a job that has already started (Slurm records the hold for a later
    # requeue), and the job keeps running, so the answer has to come from the
    # scheduler. A job still waiting gets `expected`, because adapters do not
    # all tell a held job from a queued one. If the lookup fails the operation
    # still succeeded, so `expected` is reported then too.
    def self.status_after(cluster, job_id, expected)
      info = Handlers.with_adapter(cluster, 'get job status') { Handlers.job_adapter(cluster).info(job_id) }
      actual = info.status.to_s
      WAITING_STATUSES.include?(actual) ? expected : actual
    rescue AdapterError, NotSupportedError
      expected
    end
  end
end
