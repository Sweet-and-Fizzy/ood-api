# frozen_string_literal: true

require 'open3'
require 'time'
require 'ood_core'
require_relative 'errors'
require_relative 'audit'
require_relative 'jobs'
require_relative '../../lib/process_user'
require_relative '../../lib/log'

module Handlers
  # Asks Slurm whether it would accept a job, without submitting it: sbatch
  # with --test-only, given the arguments a submission would use. ood_core
  # builds those arguments in its adapter's `submit` and hands them to its
  # command runner, which keeps only sbatch's standard output; Slurm writes
  # its estimate to standard error. So `submit` runs on a copy of the
  # adapter whose runner is a Probe, which runs sbatch the way ood_core's
  # runner does, with --test-only added, and keeps both.
  #
  # A check must never leave a job behind. sbatch is given only the
  # script's #SBATCH lines, under a plain #!/bin/sh, followed by `exit 0`,
  # so a job a site's sbatch wrapper makes anyway does nothing. Raw
  # scheduler arguments (`native`) are refused, since they can hand sbatch
  # other work to run. Any answer a test-only run never gives is taken as
  # a job made: the job is cancelled, the event logged, and checks on that
  # cluster stop.
  module JobCheck
    # A check made a real job: the job, if its id could be read, and whether
    # it was sent a cancel.
    class SubmittedError < AdapterError
      attr_reader :job_id, :cancelled

      def initialize(message, job_id:, cancelled:)
        super(message)
        @job_id = job_id
        @cancelled = cancelled
      end
    end

    # Checks are off for a cluster where one made a real job.
    class TurnedOffError < AdapterError; end

    # sbatch prints its estimate in SLURM_TIME_FORMAT, in the zone of the
    # host it runs on. As seconds since 1970 it means the same in any zone.
    # Where the variable does not reach sbatch, such as through a site's own
    # wrapper that runs it over ssh, the time is read in this host's zone.
    TIME_FORMAT = 'SLURM_TIME_FORMAT=%s'

    # What Slurm said: :accept with its estimate, or :refuse with its reason.
    Result = Struct.new(:verdict, :start_time, :partition_name, :nodes, :processors, :reason, keyword_init: true)

    # sbatch's estimate. The job number in it is a placeholder: no job is made.
    ESTIMATE = /to start at (?<start>\S+)/
    DETAIL = Regexp.new('using (?<processors>\\d+) processors on nodes (?<nodes>\\S+) in partition ' \
                        '(?<partition>\\S+)')
    # The controller's refusal, when there is one, says more than sbatch's
    # own lines before it.
    ALLOCATION_FAILURE = /^allocation failure: (.+)$/
    SBATCH_PREFIX = /\Asbatch: (?:error|fatal): /
    # Failures that say nothing about the job: the controller or database
    # could not be reached or dropped the connection.
    TRANSIENT = [/Zero Bytes were transmitted/i, /can'?t be reached now/i, /communication connection failure/i].freeze
    SUBMITTED = /Submitted batch job (\d+)/

    # Clusters where a check made a real job. Checks stay off for them until
    # this process restarts.
    @off = {}
    @off_lock = Mutex.new

    module_function

    def check(clusters:, cluster_id:, script_content:, workdir: nil, **options)
      native = options[:native]
      unless native.nil? || (native.respond_to?(:empty?) && native.empty?)
        raise ValidationError, 'A job with options.native cannot be checked before it is submitted.'
      end

      cluster, script, dependencies = Jobs.prepare_submission(clusters: clusters, cluster_id: cluster_id,
                                                              script_content: script_content, workdir: workdir,
                                                              **options)
      adapter = Handlers.with_adapter(cluster, 'check job') { cluster.job_adapter }
      batch = adapter.instance_variable_get(:@slurm)
      unless batch.is_a?(OodCore::Job::Adapters::Slurm::Batch)
        raise NotSupportedError, "Checking a job before it is submitted needs Slurm; cluster '#{cluster.id}' " \
                                 'uses another scheduler.'
      end
      refuse_if_off!(cluster)

      probe = run_probe(cluster, adapter, batch, script, dependencies)
      result(probe)
    end

    # Runs sbatch through the Probe. Whatever happens after sbatch ran, a
    # job it made is dealt with before anything else is reported.
    def run_probe(cluster, adapter, batch, script, dependencies)
      probe = Probe.new(batch)
      copy = adapter.dup
      copy.instance_variable_set(:@slurm, probe)
      begin
        Handlers.with_adapter(cluster, 'check job') do
          Jobs.from_workdir(script.workdir) { copy.submit(script, **dependencies) }
        end
      ensure
        submitted!(cluster, adapter, probe) if probe.made_job?
      end
      probe
    end

    # The result as data: {slurm: 'accept', start_time:, partition:, nodes:,
    # processors:} with only the fields Slurm gave, or {slurm: 'refuse', reason:}.
    def summary(result)
      return { slurm: 'refuse', reason: result.reason } if result.verdict == :refuse

      { slurm: 'accept', start_time: result.start_time&.iso8601, partition: result.partition_name,
        nodes: result.nodes, processors: result.processors }.compact
    end

    # Why a check failed, as data, so a client can tell a job made by mistake
    # from a check that simply could not be made:
    #   submitted      a check made a real job (with job_id and cancelled)
    #   disabled       the site has not turned check_submit_job on
    #   turned_off     checks are off for the cluster after one made a job
    #   not_supported  the cluster's scheduler is not Slurm
    #   unavailable    Slurm could not be reached
    #   invalid        the request was refused before Slurm was asked
    #   failed         anything else
    def error_summary(error)
      summary = { slurm: 'error', kind: error_kind(error), message: error.message.to_s.scrub }
      return summary unless error.is_a?(SubmittedError)

      summary.merge(job_id: error.job_id, cancelled: error.cancelled ? true : false)
    end

    def error_kind(error)
      case error
      when SubmittedError then 'submitted'
      when TurnedOffError then 'turned_off'
      when NotSupportedError then 'not_supported'
      when SchedulerUnavailableError then 'unavailable'
      when ValidationError, NotFoundError, ForbiddenError then 'invalid'
      else 'failed'
      end
    end

    def off?(cluster_id)
      @off_lock.synchronize { @off.key?(cluster_id.to_s) }
    end

    def reset!
      @off_lock.synchronize { @off.clear }
    end

    def refuse_if_off!(cluster)
      return unless off?(cluster.id)

      raise TurnedOffError, "Checking jobs is turned off for cluster '#{cluster.id}' because a check made a real " \
                            'job. It stays off until the app restarts.'
    end

    # sbatch wrote what only a real submission writes, so whatever ran it
    # ignored --test-only: a site's sbatch wrapper, or a submit host that
    # rewrites the command. The job was never approved, so it is cancelled.
    def submitted!(cluster, adapter, probe)
      @off_lock.synchronize { @off[cluster.id.to_s] = true }
      job_id = probe.job_id
      cancelled = job_id && cancel(adapter, job_id)
      audit_submitted(cluster, job_id, cancelled)
      raise SubmittedError.new("Checking this job made a real one on cluster '#{cluster.id}': sbatch there " \
                               "ignores --test-only. #{cancel_text(job_id, cancelled)} It was given only the " \
                               "script's #SBATCH lines and `exit 0`, so it runs nothing. Checking jobs is turned " \
                               'off for this cluster until the app restarts.',
                               job_id: job_id, cancelled: cancelled)
    end

    # The job is reported to the caller whether or not the audit log takes it.
    def audit_submitted(cluster, job_id, cancelled)
      Audit.emit_event(op: 'check_submit_job_submitted', user: OodApi::ProcessUser.label, source: 'internal',
                       cluster: cluster.id.to_s, job_id: job_id, cancelled: cancelled ? true : false)
    rescue StandardError => e
      OodApi::Log.line "op=check_submit_job_submitted status=error error=#{e.class}"
    end

    # Only a job of the user's is cancelled: an id read from a wrapper's
    # output could name someone else's, or one the check didn't make.
    def cancel(adapter, job_id)
      return false unless adapter.info(job_id).job_owner.to_s == OodApi::ProcessUser.name.to_s

      adapter.delete(job_id)
      true
    rescue StandardError
      false
    end

    def cancel_text(job_id, cancelled)
      return 'Its job id could not be read; look for it with squeue and cancel it.' unless job_id
      return "Job #{job_id} was sent a cancel." if cancelled

      "Job #{job_id} could not be cancelled; cancel it."
    end

    # A success always carries an estimate: Probe#made_job? has dealt with
    # one that doesn't.
    def result(probe)
      stderr = probe.stderr.to_s.scrub
      return refusal(stderr) unless probe.success

      found = ESTIMATE.match(stderr)

      detail = DETAIL.match(stderr)
      Result.new(verdict: :accept, start_time: start_time(found[:start]), partition_name: detail&.[](:partition),
                 nodes: detail&.[](:nodes), processors: detail&.[](:processors)&.to_i)
    end

    # A refusal is Slurm's own: the controller's "allocation failure" or
    # sbatch's "error:" and "fatal:" lines. A controller that can't be
    # reached, or a command that failed some other way (a submit host that
    # refused the connection), means the job was not checked.
    def refusal(stderr)
      text = stderr.strip
      if Handlers.unavailable?(text) || TRANSIENT.any? { |pattern| pattern.match?(text) }
        raise SchedulerUnavailableError, "Failed to check job: #{text}"
      end

      reason = slurm_reason(text.lines.map(&:strip))
      raise AdapterError, "Failed to check job: #{text.empty? ? 'sbatch gave no answer' : text}" unless reason

      Result.new(verdict: :refuse, reason: reason)
    end

    # The controller's reason when it gave one, otherwise sbatch's errors;
    # nil when neither said anything.
    def slurm_reason(lines)
      failure = lines.filter_map { |line| line[ALLOCATION_FAILURE, 1] }.first
      return failure if failure

      errors = lines.grep(SBATCH_PREFIX).map { |line| line.sub(SBATCH_PREFIX, '') }
      errors.join(' ') unless errors.empty?
    end

    # Seconds since 1970, as TIME_FORMAT asks for, or a time with no zone
    # where the format did not reach sbatch, read in this host's zone.
    def start_time(text)
      # 9 to 11 digits are this century's; a longer number is a site's own
      # format, such as %Y%m%d%H%M%S, and is not read as seconds.
      return Time.at(text.to_i) if text.match?(/\A\d{9,11}\z/)

      Time.strptime(text, '%Y-%m-%dT%H:%M:%S')
    rescue ArgumentError
      nil
    end

    # The script as sbatch is given it for a check: its leading lines up to
    # the first command, which hold every #SBATCH line sbatch reads, then
    # `exit 0`. sbatch needs a shebang but never reads it, so one is
    # replaced with a plain #!/bin/sh: its options could run commands.
    def header_only(script)
      lines = script.to_s.lines.take_while { |line| line.strip.empty? || line.lstrip.start_with?('#') }
      # The line endings are kept, so sbatch refuses DOS line breaks here as
      # it would in the script.
      lines[0] = "#!/bin/sh#{lines.first[/\r?\n\z/]}" if lines.first&.start_with?('#!')
      header = lines.join
      ending = header.include?("\r\n") ? "\r\n" : "\n"
      header += ending unless header.empty? || header.end_with?("\n")
      "#{header}exit 0#{ending}"
    end

    # Stands in for the adapter's Slurm runner during a check. Only
    # `submit_string` is called by the adapter's `submit`; it runs sbatch as
    # ood_core's runner would (the site's bin, bin_overrides, conf, cluster
    # and submit host, with the arguments in the same order), with
    # --test-only first, and never raises, so a refusal is an answer rather
    # than an error. On a submit host it goes through env, so a shell
    # function or alias named sbatch there is not used.
    class Probe
      attr_reader :stdout, :stderr, :success

      def initialize(batch)
        @batch = batch
      end

      def submit_string(str, args: [], env: {})
        env = env.to_h.each_with_object({}) { |(k, v), h| h[k.to_s] = v.to_s }
        cluster = @batch.cluster ? ['-M', @batch.cluster] : []
        out, err, status = run(['--test-only', *args.map(&:to_s), '--parsable', *cluster], env,
                               JobCheck.header_only(str))
        @stdout = out.to_s.scrub
        @stderr = err.to_s.scrub
        @success = status.success?
        ''
      end

      # A test-only run writes nothing on standard output, never says it
      # submitted a job, and when it succeeds always gives an estimate.
      def made_job?
        !@stdout.to_s.strip.empty? || SUBMITTED.match?(@stderr.to_s) || (@success && !ESTIMATE.match?(@stderr.to_s))
      end

      # The id of the job made, only where sbatch plainly gave one: its
      # usual line, or standard output that is nothing but --parsable's
      # answer. nil otherwise, so a number in some other text is never
      # cancelled.
      def job_id
        found = "#{@stdout}\n#{@stderr}"[SUBMITTED, 1]
        return found if found

        @stdout.to_s.strip[/\A(\d+)(?:;\S+)?\z/, 1]
      end

      private

      def run(args, env, stdin)
        helper = OodCore::Job::Adapters::Helper
        cmd = helper.bin_path('sbatch', @batch.bin, @batch.bin_overrides)
        env['SLURM_CONF'] = @batch.conf.to_s if @batch.conf
        env['SLURM_TIME_FORMAT'] = TIME_FORMAT.split('=', 2).last
        # ssh does not pass the variable on, so on a submit host sbatch is run
        # through env, which works whatever the login shell is. env would
        # take a path with `=` in it for another variable.
        if @batch.submit_host.to_s != '' && !cmd.to_s.include?('=')
          args = [TIME_FORMAT, cmd, *args]
          cmd = 'env'
        end
        cmd, args = helper.ssh_wrap(@batch.submit_host, cmd, args, @batch.strict_host_checking)
        Open3.capture3(env, cmd, *args.map(&:to_s), stdin_data: stdin)
      end
    end
  end
end
