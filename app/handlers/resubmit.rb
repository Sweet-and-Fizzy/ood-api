# frozen_string_literal: true

require 'digest'
require 'json'
require_relative 'errors'
require_relative 'jobs'
require_relative 'job_details'
require_relative 'slurm_command'
require_relative 'submitted_jobs'
require_relative 'slurm_record'
require_relative '../../lib/resubmit_settings'

module Handlers
  # Running one of the user's own finished jobs again with more time,
  # memory, CPUs, tasks, nodes or GPUs, and nothing else changed. The
  # script and everything it was submitted with come from the copy this app
  # kept when it submitted the job, so only jobs submitted here can be run
  # again. The kept copy is the user's own file, which the user's jobs can
  # change, so it goes through every check a new submission does, and the
  # client shows the script before it is run. Where Slurm keeps job scripts
  # (AccountingStoreFlags=job_script), the kept copy is compared with
  # Slurm's, which no job can change: a mismatch is refused, and a match
  # marks the plan verified. A client that would run a rerun without a
  # person reading its script should do so only for a verified plan.
  #
  # The changes are passed to sbatch as options, which beat the script's own
  # #SBATCH lines; the script itself is not changed. Memory and GPUs are
  # asked for in the form the original used.
  #
  # The limits are ones a person can't undo from their own files: each
  # change, and the cost, at most FACTOR times the job's, never past what
  # the partition allows or the site's caps on core-hours and GPU-hours,
  # and at most max_reruns reruns a week of jobs alike, counted from Slurm's
  # accounting. Growth is so at most FACTOR ** max_reruns in a week. Slurm's
  # own QOS and account limits apply on top.
  module Resubmit
    CHANGES = [:time, :memory, :cpus_per_task, :ntasks, :nodes, :gpus].freeze
    COUNTS = [:cpus_per_task, :ntasks, :nodes, :gpus].freeze
    # Each changed resource, and the core-hours and GPU-hours reserved, are
    # at most this many times the job's being run again.
    FACTOR = 2
    # Reruns are counted over this many days.
    WINDOW_DAYS = 7
    # The time and partition every rerun is given last, as Slurm records
    # them on its submit line: what marks a job as one this app reran.
    RERUN_MARK = /(?:\A|\s)--time=\d+-\d\d:\d\d:\d\d --partition=[\w.-]+(?:\s|\z)/
    RERUN_FIELDS = ['JobID', 'State', 'WorkDir', 'JobName', 'SubmitLine'].freeze
    # Slurm states of a job not yet done.
    ACTIVE_STATES = ['PENDING', 'RUNNING', 'SUSPENDED', 'REQUEUED', 'REQUEUE_HOLD', 'REQUEUE_FED', 'RESIZING',
                     'CONFIGURING', 'COMPLETING', 'STOPPED', 'SIGNALING', 'STAGE_OUT'].freeze
    # The record is written just after sbatch answers, so its time is a
    # little after the scheduler's submit time; a record further off is for
    # another job that had the same id.
    SUBMIT_SLACK = 300
    MEMORY = /\A(?<amount>\d+)(?<unit>[KMGT]?)B?\z/i
    GRES_GPU = /\Agpu(?::(?<type>[\w.-]+))?:(?<count>\d+)\z/
    GPU_COUNT = /\A(?:(?<type>[\w.-]+):)?(?<count>\d+)\z/
    STILL_GOING = [:queued, :queued_held, :running, :suspended].freeze

    # A refusal with a kind a client can act on without reading the message:
    #   script_unavailable  no kept copy of this job, so submit_job is the way
    #   still_active        the job hasn't finished
    #   array, heterogeneous, has_dependencies  jobs this can't rerun
    #   resubmission_active an earlier rerun of it is still queued or running
    #   over_limit          a change, the site's caps, or the reruns this week
    #   partition_limit     the partition would never run it
    #   unsupported         the job asks for resources in a way this can't change
    #   script_changed      the kept script differs from Slurm's own copy
    #   forbidden           another user's job
    #   invalid             the changes asked for aren't valid
    class Refused < ValidationError
      attr_reader :kind

      def initialize(kind, message)
        @kind = kind
        super(message)
      end
    end

    # What a resubmission would run: everything a client shows before it is
    # approved, and what submit needs.
    Plan = Struct.new(:cluster, :job, :record, :script, :changes, :flags, :options, :cost, :reruns, :verified,
                      :prepared, keyword_init: true) do
      # A digest of everything shown, which submit is given back, so what
      # runs is what a person approved.
      def id
        Digest::SHA256.hexdigest(JSON.generate(to_h(with_id: false)))[0, 32]
      end

      def to_h(with_id: true)
        shown = { cluster: cluster.id.to_s, job_id: job.id.to_s, workdir: record[:workdir], script: script_text,
          script_sha256: record[:script_sha256], changes: changes.transform_values { |from, to| { from:, to: } },
          **submitted_with, **reserved, reruns_this_week: reruns[:made], reruns_allowed: reruns[:allowed],
          script_verified: verified ? true : false,
          source: record[:source] || 'kept', environment_kept: record[:environment_kept] != false }
        with_id ? shown.merge(plan_id: id) : shown
      end

      def script_text
        script.dup.force_encoding(Encoding::UTF_8).scrub
      end

      # The fields it is submitted with, and the options added.
      def submitted_with
        { partition: options[:queue_name], account: options[:accounting_id], time_limit: options[:wall_time],
          native: Array(options[:native]), sbatch_options: flags,
          output_path: (prepared&.output_path || options[:output_path]).to_s,
          error_path: (prepared&.error_path || options[:error_path]).to_s }
      end

      # Core-hours and GPU-hours the new job reserves.
      def reserved
        { core_hours: (cost[:cpu] / 3600.0).round(1), gpu_hours: (cost[:gpu] / 3600.0).round(1) }
      end
    end

    module_function

    # @param changes [Hash] some of CHANGES: time in seconds, memory as a
    #   size such as "16G" (in the original's form: per node, per CPU or per
    #   GPU), the rest counts (GPUs in the original's form)
    # @return [Plan]
    def plan(clusters:, cluster_id:, job_id:, changes:)
      plan = unprepared(clusters, cluster_id, job_id, changes)
      # Every check a submission makes, so the check refuses what submit
      # would, and shows the paths as they will be given.
      _, plan.prepared, = Jobs.prepare_submission(clusters: clusters, cluster_id: cluster_id,
                                                  script_content: plan.script, workdir: plan.record[:workdir],
                                                  **plan.options)
      plan
    end

    def unprepared(clusters, cluster_id, job_id, changes)
      wanted = checked_changes(changes)
      job, cluster = Jobs.get(clusters: clusters, cluster_id: cluster_id, job_id: job_id)
      refuse_job!(job, cluster)
      record = record_for(cluster, job)
      verified = matches_slurm_copy(cluster, job, record[:script]) && options_confirmed?(cluster, job, record)
      original = Original.new(job, record)
      planned(cluster, job, record, original, wanted).tap do |plan|
        refuse_cost!(plan.cost, original.cost(per_cpu_mb(cluster, job)))
        plan.reruns = refuse_reruns!(cluster, job, record)
        plan.verified = verified
      end
    end

    def planned(cluster, job, record, original, wanted)
      changed = original.changes(wanted, cluster)
      refuse_width!(original, changed)
      time = changed[:time] ? changed[:time][:to] : original.time
      refuse_partition!(cluster, job, time)
      Ceilings.new(cluster, job.queue_name.to_s).refuse!(original, changed)
      added = changed.values.filter_map { |change| change[:flag] }
      Plan.new(cluster: cluster, job: job, record: record, script: record[:script],
               changes: changed.transform_values { |change| [change[:from], change[:to]] },
               flags: [*carried(record, added), *pinned_flags(job, time), *added],
               options: options_for(record, job, time),
               cost: cost_after(original, changed, per_cpu_mb(cluster, job)))
    end

    # CPUs and GPUs together grow at most FACTOR times, so a shorter time
    # can't pay for a job many times as wide.
    def refuse_width!(original, changed)
      grown = ->(names) { names.map { |name| ratio(changed, name) }.inject(1.0, :*) }
      cpus = grown.call([:cpus_per_task, :ntasks, :nodes])
      gpus = grown.call(original.gpus_per_node? ? [:gpus, :nodes] : [:gpus])
      return if cpus <= FACTOR && gpus <= FACTOR

      raise Refused.new('over_limit', "CPUs and GPUs together can be at most #{FACTOR} times the job's; change " \
                                      'fewer of nodes, tasks and CPUs per task, or use submit_job')
    end

    # How much a count grows, never less than 1: fewer of one doesn't make
    # the job smaller when another holds the node.
    def ratio(changed, name)
      change = changed[name]
      change ? [change[:to].fdiv(change[:from]), 1.0].max : 1.0
    end

    # The partition's MaxMemPerCPU in MB, past which Slurm gives a job more
    # CPUs for its memory.
    def per_cpu_mb(cluster, job)
      require_relative '../mcp_tools/efficiency'
      bytes = OodApi::Tools::Efficiency::PartitionLimits.new(cluster).max_mem_per_cpu(job.queue_name.to_s)
      bytes && (bytes / (1024**2))
    end

    # The kept options, but for any a change gives again.
    def carried(record, added)
      names = added.map { |flag| flag.split('=', 2).first }
      Array(record[:flags]).reject { |flag| names.include?(flag.split('=', 2).first) }
    end

    # Whether Slurm confirms the options a kept record carries: those from
    # Slurm's own records are, and a kept record's sbatch options must each
    # be on the submit line Slurm recorded for the job.
    def options_confirmed?(cluster, job, record)
      return true if record[:source] == 'slurm'

      row = SlurmCommand.usage_rows(Handlers.job_adapter(cluster), [job.id.to_s], user: OodApi::ProcessUser.name)[:jobs][job.id.to_s]
      submitted = JobDetails.submit_words(row && row['SubmitLine'])
      fields_on_line?(record[:options], submitted) &&
        in_order?([*Array(record.dig(:options, :native)), *Array(record[:flags])].map(&:to_s), submitted)
    end

    # ood_core gives each submit field as an option and its value.
    SUBMIT_FIELD_FLAGS = { accounting_id: '-A', output_path: '-o', error_path: '-e', job_name: '-J' }.freeze

    def fields_on_line?(options, submitted)
      SUBMIT_FIELD_FLAGS.all? do |field, flag|
        value = options[field]
        value.nil? || submitted.each_cons(2).any? { |pair| pair == [flag, value.to_s] }
      end
    end

    # Whether the words appear on the line in this order.
    def in_order?(words, submitted)
      at = 0
      words.all? do |word|
        found = submitted.index.with_index { |given, index| index >= at && given == word }
        at = found + 1 if found
        found
      end
    end

    # The time limit and partition as Slurm recorded them for the job (the
    # time changed if asked), last on the command line, so a kept field or
    # option that says otherwise can't stand.
    def pinned_flags(job, time)
      partition = job.queue_name.to_s
      [format('--time=%<d>d-%<h>02d:%<m>02d:%<s>02d', d: time / 86_400, h: time % 86_400 / 3600,
                                                      m: time % 3600 / 60, s: time % 60),
       "--partition=#{partition}"]
    end

    # Whether Slurm's own copy of the script is the kept one; nil when Slurm
    # keeps none for the job. sacct prints a header, then the script.
    def matches_slurm_copy(cluster, job, script)
      return nil unless cluster.job_config[:adapter].to_s == 'slurm' && Jobs.job_id?(job.id)

      stored = slurm_script(SlurmCommand.run(Handlers.job_adapter(cluster), 'sacct', '-j', job.id.to_s,
                                             '--batch-script'))
      return nil unless stored
      # sacct ends the script with a newline of its own.
      return true if [stored, stored.delete_suffix("\n")].any? { |text| text.chomp == script.b.chomp }

      raise Refused.new('script_changed', "The kept copy of job #{job.id}'s script differs from the one Slurm " \
                                          'ran, so it is not run again. Use submit_job with the script you want.')
    end

    # The script in sacct's answer, which is a "Batch Script for N" line, a
    # line of dashes, then the script; nil when Slurm kept none.
    def slurm_script(out)
      header, dashes, script = out.to_s.b.split("\n", 3)
      return nil unless header.to_s.start_with?('Batch Script for') && dashes.to_s.match?(/\A-+\z/) && script
      return nil if script.strip.empty? || script.strip == 'NONE'

      script
    end

    # Submits the plan's job. Every check a new submission makes runs again
    # on the kept fields, so a record a job changed is held to the same
    # rules as a request.
    # @return [Array(OodCore::Job::Info, OodCore::Job::Cluster, Plan)]
    # @param plan_id [String] the plan_id check gave, so what runs is what
    #   was shown; a plan that has changed since is refused
    def submit(clusters:, cluster_id:, job_id:, changes:, plan_id:)
      plan = plan(clusters: clusters, cluster_id: cluster_id, job_id: job_id, changes: changes)
      unless plan_id.is_a?(String) && plan_id == plan.id
        raise Refused.new('plan_changed', 'What this would run is not what check_resubmit_job showed (or no ' \
                                          'plan_id was given). Check it again and confirm the new plan.')
      end
      cluster = plan.cluster
      script = plan.prepared
      flagged = with_flags(script, plan.flags)
      new_id = Handlers.with_adapter(cluster, 'resubmit job') do
        Jobs.from_workdir(flagged.workdir) { Handlers.job_adapter(cluster).submit(flagged) }
      end
      keep(plan, cluster, new_id, script)
      [Jobs.info_after_submit(cluster, new_id), cluster, plan]
    end

    # What the audit log keeps of a resubmission: enough to tell what ran
    # without the user's own copy of the record.
    def audit_fields(plan, info)
      { job_id: plan.job.id.to_s, new_job_id: info.id, script_sha256: plan.record[:script_sha256],
        changes: plan.changes.to_json, sbatch_options: plan.flags.join(' '), verified: plan.verified ? true : false,
        record_source: plan.record[:source], plan_id: plan.id }
    end

    def checked_changes(changes)
      raise Refused.new('invalid', 'changes must be an object') unless changes.is_a?(Hash)

      wanted = changes.transform_keys(&:to_sym).compact
      unknown = wanted.keys - CHANGES
      if unknown.any?
        raise Refused.new('invalid',
                          "Only #{CHANGES.join(', ')} can be changed, not #{unknown.join(', ')}")
      end
      raise Refused.new('invalid', 'Give at least one change') if wanted.empty?

      wanted.to_h { |name, value| [name, change_value(name, value)] }
    end

    def change_value(name, value)
      return memory_mb(value) || raise(Refused.new('invalid', 'memory must be a size such as 16G')) if name == :memory

      number = Integer(value, exception: false)
      return number if number&.positive? && (value.is_a?(Integer) || value.to_s.match?(/\A\d+\z/))

      unit = name == :time ? 'a whole number of seconds' : 'a whole number'
      raise Refused.new('invalid', "#{name} must be #{unit}, more than 0")
    end

    # A size in whole megabytes, as Slurm takes it; nil for anything else.
    def memory_mb(value)
      match = MEMORY.match(value.to_s.strip)
      return nil unless match

      megabytes = match[:amount].to_i * (1024**'MGT'.index(match[:unit].upcase.then { |u| u.empty? ? 'M' : u }).to_i)
      megabytes = (match[:amount].to_i / 1024.0).ceil if match[:unit].upcase == 'K'
      megabytes.positive? ? megabytes : nil
    end

    def refuse_job!(job, cluster)
      refuse_scheduler!(cluster)
      unless job.queue_name.to_s.match?(/\A[\w.-]+\z/)
        raise Refused.new('unsupported', "Slurm recorded no single partition for job #{job.id}; use submit_job")
      end
      raise Refused.new('forbidden', "Job #{job.id} is not yours") unless JobDetails.own?(job)
      if STILL_GOING.any? { |state| job.status.public_send(:"#{state}?") }
        raise Refused.new('still_active', "Job #{job.id} hasn't finished; it can be run again once it has")
      end
      raise Refused.new('array', 'An array job is not run again this way; use submit_job') if array?(job)
      return unless job.id.to_s.include?('+')

      raise Refused.new('heterogeneous', 'A heterogeneous job is not run again this way; use submit_job')
    end

    def refuse_scheduler!(cluster)
      return if cluster.job_config[:adapter].to_s == 'slurm'

      raise Refused.new('unsupported', 'Jobs are run again this way only on Slurm clusters; use submit_job')
    end

    def array?(job)
      native = job.native.is_a?(Hash) ? job.native : {}
      job.id.to_s.include?('_') || !JobDetails.value(native[:array_task_id]).nil?
    end

    def record_for(cluster, job)
      record = kept_record(cluster, job) || SlurmRecord.of(cluster, job)
      unless record
        raise Refused.new('script_unavailable', "Neither ood-api nor Slurm kept job #{job.id}'s script and how it " \
                                                'was submitted, so it is not run again this way. Read the script ' \
                                                'and use submit_job instead.')
      end
      refuse_dependencies!(record)
      record
    end

    # Where a record came from is known here, never read from its file. It
    # runs where Slurm says the job ran, which the user's jobs can't change,
    # rather than another path the record names for it.
    def kept_record(cluster, job)
      record = SubmittedJobs.find(cluster_id: cluster.id, job_id: job.id.to_s, workdir: slurm_dir(job),
                                  job_name: job.job_name)
      return nil unless record && well_formed?(record) && same_submission?(record, job)

      record.merge(source: 'kept', workdir: slurm_dir(job) || record[:workdir]).except(:environment_kept)
    end

    def slurm_dir(job)
      JobDetails.value(job.native[:work_dir]) if job.native.is_a?(Hash)
    end

    # A record a job rewrote into another shape is treated as missing.
    def well_formed?(record)
      native = record.dig(:options, :native)
      return false unless record[:workdir].is_a?(String)
      return false unless native.nil? || (native.is_a?(Array) && native.all?(String))

      record[:flags].nil? || SlurmRecord.allowed_flags?(record[:flags])
    end

    def same_submission?(record, job)
      submitted = job.submission_time
      return true unless submitted

      kept = Time.iso8601(record[:submitted_at].to_s)
      (kept - submitted).abs <= SUBMIT_SLACK
    rescue ArgumentError
      false
    end

    def refuse_dependencies!(record)
      waited = record[:options].to_h.slice(:after, :afterok, :afternotok, :afterany).values
      return if waited.all? { |jobs| jobs.nil? || (jobs.respond_to?(:empty?) && jobs.empty?) }

      raise Refused.new('has_dependencies', 'A job that waited for other jobs is not run again this way')
    end

    # The reruns this app made in the last WINDOW_DAYS of jobs alike: the
    # same name, in the same directory. They are read from Slurm's
    # accounting, which the user's jobs can't change, so removing a kept
    # record doesn't reset the count. One still waiting or running is
    # refused, as is one past the site's max_reruns.
    #
    # @return [Hash] {made:, allowed:}
    def refuse_reruns!(cluster, job, record)
      allowed = OodApi::ResubmitSettings.current.max_reruns
      made = reruns_of(cluster, job, record)
      made += kept_reruns(cluster, record, made.map { |row| row['JobID'] })
      active = made.find { |row| ACTIVE_STATES.include?(row['State'].to_s.split.first) }
      if active
        raise Refused.new('resubmission_active', "Job #{active['JobID']}, a rerun of a job like this, is still " \
                                                 "#{active['State'].to_s.downcase}; wait for it to finish or " \
                                                 'cancel it first')
      end
      if made.size >= allowed
        raise Refused.new('over_limit', "Jobs like this were run again #{made.size} times in the last " \
                                        "#{WINDOW_DAYS} days, which is as many as this site allows; use submit_job")
      end
      { made: made.size, allowed: allowed }
    end

    def reruns_of(cluster, job, record)
      rows = rerun_rows(cluster, job.job_name.to_s)
      rows.select do |row|
        row['WorkDir'] == record[:workdir].to_s && row['JobName'] == job.job_name.to_s &&
          RERUN_MARK.match?(row['SubmitLine'].to_s)
      end.uniq { |row| row['JobID'] }
    end

    def rerun_rows(cluster, name)
      SlurmCommand.recent_rows(Handlers.job_adapter(cluster), OodApi::ProcessUser.name, WINDOW_DAYS, RERUN_FIELDS,
                               name: name)
    rescue AdapterError => e
      if Jobs.too_wide?(e)
        raise Refused.new('unsupported', 'This cluster\'s accounting does not answer for a week at a time, so ' \
                                         'reruns can\'t be counted; use submit_job')
      end
      raise unless SlurmCommand.recent_rows(Handlers.job_adapter(cluster), OodApi::ProcessUser.name, 1, ['JobID'],
                                            name: name)

      raise Refused.new('unsupported', 'This Slurm does not record how jobs were submitted (it needs 21.08 or ' \
                                       'later), so reruns can\'t be counted; use submit_job')
    end

    # Reruns this app kept a record of that Slurm's accounting doesn't list
    # yet, as it can lag the scheduler. A record can only add to the count.
    def kept_reruns(cluster, record, listed)
      SubmittedJobs.records(cluster.id).filter_map do |kept|
        id = kept[:job_id].to_s
        next if listed.include?(id) || !Jobs.job_id?(id) || !rerun_alike?(kept, record)

        info = Handlers.with_adapter(cluster, 'check earlier resubmission') { Handlers.job_adapter(cluster).info(id) }
        { 'JobID' => id, 'State' => going?(info) ? 'PENDING' : 'COMPLETED' }
      end
    end

    def rerun_alike?(kept, record)
      kept[:resubmitted_from] && kept[:workdir] == record[:workdir] &&
        kept.dig(:options, :job_name).to_s == record.dig(:options, :job_name).to_s &&
        Time.iso8601(kept[:submitted_at].to_s) > Time.now - (WINDOW_DAYS * 86_400)
    rescue ArgumentError
      false
    end

    def going?(info)
      STILL_GOING.any? { |state| info.status.public_send(:"#{state}?") }
    end

    # Core-seconds and GPU-seconds the new job may use: its CPUs and GPUs
    # for its whole time limit. CPUs scale with each count changed, which
    # overstates a change of nodes alone rather than understate any.
    def cost_after(original, changed, per_cpu = nil)
      time = changed[:time] ? changed[:time][:to] : original.time
      cpus = original.cpus * ratio(changed, :cpus_per_task) * ratio(changed, :ntasks) * ratio(changed, :nodes)
      gpus = original.gpus * ratio(changed, :gpus) * (original.gpus_per_node? ? ratio(changed, :nodes) : 1.0)
      cpus = Original.memory_cpus(cpus, original.memory_form == '--mem' && after(original, changed, :memory),
                                  after(original, changed, :nodes), per_cpu)
      { cpu: (cpus * time).round, gpu: (gpus * time).round }
    end

    def after(original, changed, name)
      changed[name] ? changed[name][:to] : original.size(name)
    end

    # At most FACTOR times what the job being run again reserved, and the
    # site's caps on one rerun, when it sets them.
    def refuse_cost!(cost, before)
      [[:cpu, 'core-hours'], [:gpu, 'GPU-hours']].each do |key, unit|
        next if cost[key] <= FACTOR * before[key]

        raise Refused.new('over_limit', "This would reserve #{(cost[key] / 3600.0).round(1)} #{unit}, more than " \
                                        "#{FACTOR} times the job's #{(before[key] / 3600.0).round(1)}; change " \
                                        'less at once, or use submit_job for a bigger job.')
      end
      limits = OodApi::ResubmitSettings.current
      [[:cpu, limits.max_core_hours, 'core-hours'], [:gpu, limits.max_gpu_hours, 'GPU-hours']].each do |key, most, unit|
        next if most.nil? || cost[key] <= most * 3600

        raise Refused.new('over_limit', "This would reserve #{(cost[key] / 3600.0).round(1)} #{unit}, more than " \
                                        "this site's #{most} for a rerun. Use submit_job for a bigger job.")
      end
    end

    def refuse_partition!(cluster, job, time)
      return unless cluster.job_config[:adapter].to_s == 'slurm'

      require_relative '../mcp_tools/efficiency'
      most = OodApi::Tools::Efficiency::PartitionLimits.new(cluster).max_time(job.queue_name)
      return unless most && time > most

      raise Refused.new('partition_limit', "Partition #{job.queue_name} runs jobs for at most " \
                                           "#{JobDetails.span(most)}, so it would never start this one")
    end

    # The kept submit fields, with the time and partition Slurm recorded (or
    # the new time), and output and error files that won't overwrite the
    # earlier run's when their names lack its id.
    def options_for(record, job, time)
      options = record[:options].slice(*SubmittedJobs::FIELDS).except(:after, :afterok, :afternotok, :afterany)
      options[:wall_time] = time
      options[:queue_name] = job.queue_name.to_s unless job.queue_name.to_s.empty?
      [:output_path, :error_path].each do |key|
        options[key] = with_job_id(options[key]) if options[key]
      end
      options
    end

    def with_job_id(path)
      text = path.to_s
      return text if text.match?(/%j|%A/)

      dir, name = File.split(text)
      ext = File.extname(name)
      named = "#{File.basename(name, ext)}.%j#{ext}"
      text.include?('/') ? File.join(dir, named) : named
    end

    def with_flags(script, flags)
      return script if flags.empty?

      OodCore::Job::Script.new(**script.to_h.compact, native: [*Array(script.native), *flags])
    end

    # The new job's record keeps the options added here apart from any kept
    # native options, so a rerun of it needs no native opt-in either. The
    # time and partition are left out: they are Slurm's on each rerun.
    def keep(plan, cluster, new_id, script)
      changes = plan.changes.transform_values(&:last)
      SubmittedJobs.keep(cluster_id: cluster.id, job_id: new_id, script: script.content, workdir: script.workdir,
                         options: Jobs.submitted_options(script, {}),
                         extra: { flags: plan.flags.reject { |flag| flag.start_with?('--time=', '--partition=') },
                                  resubmitted_from: plan.job.id.to_s, changes: changes })
    end

    # What the partition lets one job have, for the changes that have a
    # limit there: nodes, CPUs per task, and memory per node or per CPU.
    class Ceilings
      def initialize(cluster, partition)
        require_relative '../mcp_tools/efficiency'
        @limits = OodApi::Tools::Efficiency::PartitionLimits.new(cluster)
        @partition = partition
      end

      SIZES = [:memory, :cpus_per_task, :ntasks, :nodes, :gpus].freeze

      # Each of nodes, CPUs a node and memory a node, as the job would ask
      # for them after the changes, against the partition's most.
      def refuse!(original, changed)
        return unless changed.keys.intersect?(SIZES)

        size = ->(name) { Resubmit.after(original, changed, name) }
        nodes = [size.call(:nodes).to_i, 1].max
        cpus = size.call(:cpus_per_task).to_i * original.tasks_per_node(size.call(:ntasks).to_i, nodes)
        check(nodes, @limits.count(@partition, 'MaxNodes'), 'nodes')
        check(cpus, @limits.count(@partition, 'MaxCPUsPerNode'), 'CPUs on a node')
        memory_checks(original, size, nodes, cpus)
      end

      private

      def memory_checks(original, size, nodes, cpus)
        memory = size.call(:memory)
        return unless memory

        per_cpu = @limits.max_mem_per_cpu(@partition)&./(1024**2)
        check(memory, per_cpu, 'MB of memory a CPU') if original.memory_form == '--mem-per-cpu'
        gpus = size.call(:gpus).to_i
        gpus = (gpus.to_f / nodes).ceil unless original.gpus_per_node?
        node_memory = { '--mem' => memory, '--mem-per-cpu' => memory * cpus,
                        '--mem-per-gpu' => memory * gpus }[original.memory_form]
        check(node_memory, @limits.most_node_memory_mb(@partition), 'MB of memory a node')
      end

      def check(wanted, most, what)
        return unless most && wanted && wanted > most

        raise Refused.new('partition_limit', "Partition #{@partition} gives a job at most #{most} #{what}, and " \
                                             "this would ask for #{wanted}, so it would never start")
      end
    end

    # What the original job asked for, from its kept script and options and
    # what the scheduler recorded.
    class Original
      attr_reader :job

      def initialize(job, record)
        @job = job
        @record = record
        script = record[:script].dup.force_encoding(Encoding::UTF_8).scrub
        # Command-line options come after the script's lines, so the last
        # one given is the one sbatch used.
        @words = JobDetails.sbatch_lines(script).flatten + Array(record.dig(:options, :native)).map(&:to_s) +
                 Array(record[:flags])
      end

      # Slurm's time limit. A job with none (UNLIMITED, or the partition's)
      # has no cost to bound, so it is not run again this way.
      def time
        limit = @job.wallclock_limit.to_i
        return limit if limit.positive?

        raise Refused.new('unsupported', "Slurm recorded no time limit for job #{@job.id}, so its cost can't be " \
                                         'bounded; use submit_job')
      end

      # What the job asked for, which a job that never started was not
      # given: the most of the CPUs Slurm counted and those its options ask.
      def cpus
        native = @job.native.is_a?(Hash) ? @job.native : {}
        [@job.procs.to_i, native[:req_cpus].to_i, count('--cpus-per-task', '-c') * count('--ntasks', '-n'), 1].max
      end

      def gpus
        [tres_gpus.to_i, @job.gpus.to_i * [tres_nodes || count('--nodes', '-N'), 1].max].max
      end

      # GPUs asked for a node; an unknown form counts as one, so a change of
      # nodes is never missed.
      def gpus_per_node?
        gpu_flag&.first != '--gpus'
      end

      # The size a change would start from.
      def size(name)
        case name
        when :nodes then tres_nodes || count('--nodes', '-N')
        when :ntasks then count('--ntasks', '-n')
        when :cpus_per_task then count('--cpus-per-task', '-c')
        when :gpus then gpu_count
        when :memory then memory_flag && Resubmit.memory_mb(memory_flag.last)
        end
      end

      def tasks_per_node(ntasks, nodes)
        given = last_value('--ntasks-per-node', '--ntasks-per-node')
        return given.to_i if given&.match?(/\A\d+\z/)

        [(ntasks.to_f / nodes).ceil, 1].max
      end

      # The CPUs Slurm gives a job whose memory a node is past the
      # partition's memory a CPU.
      def self.memory_cpus(cpus, memory, nodes, per_cpu)
        return cpus unless memory && per_cpu&.positive?

        [cpus, (memory.to_f * [nodes.to_i, 1].max / per_cpu).ceil].max
      end

      # How the job asked for memory: --mem (per node, Slurm's default),
      # --mem-per-cpu or --mem-per-gpu.
      def memory_form
        memory_flag&.first || '--mem'
      end

      def cost(per_cpu = nil)
        held = Original.memory_cpus(cpus, memory_form == '--mem' && size(:memory), size(:nodes), per_cpu)
        { cpu: held * time, gpu: gpus * time }
      end

      # Requests that tie CPUs or GPUs to tasks or each other, which the
      # bounds here don't follow.
      LINKED = ['--gpus-per-task', '--gpus-per-socket', '--cpus-per-gpu', '--ntasks-per-gpu'].freeze

      # Each change as {from:, to:, flag:}, after the bounds on each.
      def changes(wanted, cluster)
        refuse_linked!(wanted)
        wanted.to_h do |name, to|
          from = from_value(name, cluster)
          unless from&.positive?
            raise Refused.new('over_limit', "The original job asked for no #{name.to_s.tr('_', ' ')}, so it " \
                                            'cannot be added this way; use submit_job')
          end
          if to > from * FACTOR
            raise Refused.new('over_limit', "#{name} can be at most #{FACTOR} times the original's " \
                                            "(#{from}); use submit_job for more")
          end
          [name, { from: from, to: to, flag: flag_for(name, to) }]
        end
      end

      private

      def refuse_linked!(wanted)
        linked = LINKED.find { |flag| @words.any? { |word| word == flag || word.start_with?("#{flag}=") } }
        return unless linked && wanted.keys.intersect?(COUNTS)

        raise Refused.new('unsupported', "The job asks for #{linked}, so its CPUs and GPUs can't be changed this " \
                                         'way; use submit_job')
      end

      def from_value(name, cluster)
        case name
        when :time then time
        when :memory then memory_from(cluster)
        when :gpus then gpu_count
        when :nodes then tres_nodes || count('--nodes', '-N')
        when :ntasks then count('--ntasks', '-n')
        when :cpus_per_task then count('--cpus-per-task', '-c')
        end
      end

      def flag_for(name, value)
        case name
        when :time then nil
        when :memory then "#{memory_flag&.first || '--mem'}=#{value}M"
        when :gpus then gpu_text(value)
        else "--#{name.to_s.tr('_', '-')}=#{value}"
        end
      end

      # Slurm's default for each count is 1.
      def count(long, short)
        found = last_value(long, short)
        found&.match?(/\A\d+\z/) ? found.to_i : 1
      end

      def last_value(long, short = nil)
        @words.each_with_index.filter_map { |word, index| JobDetails.flag_value(word, @words[index + 1], long, short) }
              .last
      end

      # [flag, value] of the last memory request, in whatever form.
      def memory_flag
        @words.each_with_index.filter_map do |word, index|
          flag = ['--mem-per-gpu', '--mem-per-cpu', '--mem'].find do |name|
            word == name || word.start_with?("#{name}=")
          end
          [flag, JobDetails.flag_value(word, @words[index + 1], flag, flag)] if flag
        end.last
      end

      # Without a memory line the job had the partition's default per node,
      # which accounting recorded.
      def memory_from(cluster)
        flag = memory_flag
        return Resubmit.memory_mb(flag.last) if flag

        usage = Jobs.usage_for(cluster, [@job.id.to_s])[@job.id.to_s]
        usage&.memory_per_node && (usage.memory_per_node / (1024**2)).floor
      end

      # [flag, value] of the last GPU request: --gres=gpu[:type]:N, or
      # --gpus or --gpus-per-node with [type:]N.
      def gpu_flag
        @words.each_with_index.filter_map { |word, index| gpu_request(word, @words[index + 1]) }.last
      end

      # A --gres request is kept whole, as its other resources go with it.
      def gpu_request(word, following)
        gres = JobDetails.flag_value(word, following, '--gres', '--gres')
        return ['--gres', gres] if gres&.split(',')&.any? { |part| GRES_GPU.match?(part) }

        per_node = JobDetails.flag_value(word, following, '--gpus-per-node', '--gpus-per-node')
        return ['--gpus-per-node', per_node] if per_node

        total = JobDetails.flag_value(word, following, '--gpus', '-G')
        ['--gpus', total] if total
      end

      # The type and count a GPU request gives; nil for a form not read here.
      def gpu_parts
        flag, given = gpu_flag
        return nil unless flag

        given = given.split(',').find { |part| GRES_GPU.match?(part) } if flag == '--gres'
        match = flag == '--gres' ? GRES_GPU.match(given) : GPU_COUNT.match(given)
        match && [flag, match[:type], match[:count].to_i]
      end

      def gpu_count
        gpu_parts&.last
      end

      # A --gres list keeps its other resources, each held to the characters
      # Slurm uses in one.
      def gpu_text(value)
        flag, type, = gpu_parts
        return "#{flag}=#{"#{type}:" if type}#{value}" unless flag == '--gres'

        gpu = "gpu#{":#{type}" if type}:#{value}"
        parts = gpu_flag.last.split(',').map { |part| GRES_GPU.match?(part) ? gpu : part }
        unless parts.all? { |part| part.match?(/\A[\w.:-]+\z/) }
          raise Refused.new('unsupported', 'The job\'s --gres list is not one this can repeat; use submit_job')
        end

        "--gres=#{parts.join(',')}"
      end

      def tres
        native = @job.native.is_a?(Hash) ? @job.native : {}
        (native[:tres] || native[:gres]).to_s
      end

      def tres_gpus
        tres[%r{(?:\A|,)gres/gpu=(\d+)(?:,|\z)}, 1]&.to_i || (@job.gpus.to_i if @job.gpus.to_i.positive?)
      end

      def tres_nodes
        tres[/(?:\A|,)node=(\d+)(?:,|\z)/, 1]&.to_i
      end
    end
  end
end
