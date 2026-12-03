# frozen_string_literal: true

require_relative 'jobstats'
require_relative 'job_details'
require_relative 'jobs'
require_relative 'slurm_command'

module Handlers
  # What a finished job used against what it asked for, from the Jobstats
  # summary in its AdminComment when there is one, otherwise from Slurm
  # accounting. A value that wasn't recorded is nil, never 0, so nothing
  # downstream reads a missing figure as an idle job.
  #
  # `partition` is the Slurm partition; Enumerable#partition, which it
  # hides, means nothing for one job's figures.
  #
  # `memory_peak` is the job's peak as its source gives it (summed over
  # nodes for Jobstats); `memory_peak_node` is the largest one node used,
  # for comparing with a per-node request, and nil when that isn't known.
  #
  # `memory_peak_cpu` is the peak per CPU for a job that asked per CPU: for
  # Jobstats the largest used memory over a node's CPUs on any node, so a
  # one-CPU node is not averaged away by a big one; for sacct the per-node
  # peak over the CPUs on each node. nil when it can't be worked out, as when
  # a Jobstats node has no usable CPU count.
  #
  # `memory_peak_step` is the largest single step's (or Jobstats node's) peak,
  # a lower bound on the job's peak that never includes other steps' memory;
  # the out-of-memory detector compares it, not the summed peak, to the request.
  #
  # `exit_code` is Slurm's ExitCode, "<exit>:<signal>", as sacct gives it.
  #
  # `limit_unlimited` is true when Slurm recorded the job had no time limit,
  # which `limit_seconds` alone can't tell apart from a limit not recorded.
  JobUsage = Struct.new(
    :id, :owner, :name, :source, :state, :step_states, :completed, :run_seconds, :limit_seconds,
    :cores_asked, :cores_allocated, :cpu_seconds, :cpu_percent, :nodes, :idle_nodes,
    :memory_requested, :memory_per_node, :memory_peak, :memory_peak_node, :memory_peak_step, :memory_peak_cpu,
    :memory_peak_step_state, :memory_trusted, :memory_note, :memory_directive, :gpus, :gpu_percent, :gpu_idle_count,
    :billing, :partition, # rubocop:disable Lint/StructNewOverride
    :interactive, :limit_unlimited, :exit_code,
    keyword_init: true
  )

  # Reading sacct and Jobstats rows into a JobUsage. Rows are Hashes keyed by
  # sacct field name, as SlurmCommand.usage_rows gives them.
  class JobUsage
    # Elapsed and Timelimit are [DD-]HH:MM:SS; TotalCPU is [DD-][HH:]MM:SS[.mmm].
    DURATION = /\A(?:(?<days>\d+)-)?(?:(?<hours>\d+):)?(?<minutes>\d+):(?<seconds>\d+(?:\.\d+)?)\z/
    # ReqMem before 21.08 ends in c or n for a request per CPU or per node;
    # from 21.08 on it is the job's total.
    REQUESTED = /\A(?<size>\d+(?:\.\d+)?[KMGTP]?)(?<per>[cn]?)\z/i
    # AllocTRES lists both gres/gpu=N and each typed gres/gpu:TYPE=N, so only
    # the untyped figure is counted.
    GPUS = %r{(?:\A|,)gres/gpu=(\d+)(?:,|\z)}
    BILLING = /(?:\A|,)billing=(\d+)(?:,|\z)/
    MEMORY_FLAG = /\A--mem(?:-per-(?<per>cpu|gpu))?(?:=|\z)/
    # A session's working directory is the Dashboard's per-session output
    # directory: .../batch_connect/<app>/output/<uuid>.
    SESSION_WORK_DIR = %r{/batch_connect/.+/output/\h{8}-\h{4}-\h{4}-\h{4}-\h{12}/?\z}

    class << self
      # @param job_row [Hash] the job's row, with TotalCPU from its own row in the steps call
      # @param step_rows [Array<Hash>] rows whose JobID has a step part
      # @param interactive [Boolean] the Dashboard holds a session for this job
      # @param script_text [String, nil] the batch script, for its #SBATCH lines
      def of(job_row, step_rows, interactive: false, script_text: nil)
        summary = Jobstats.decode(job_row['AdminComment'])
        # A summary with no nodes measured nothing; accounting says more.
        summary = nil if summary && summary[:nodes].empty?
        fields = common(job_row, step_rows, interactive, script_text)
        fields.merge!(summary ? from_jobstats(summary) : from_sacct(job_row, step_rows, fields[:nodes]))
        fields[:gpus] = summary[:gpus] if summary && summary[:gpus]
        fields[:memory_per_node] = per_node(fields[:memory_requested], fields[:nodes])
        fields[:memory_peak_cpu] = sacct_peak_cpu(fields) unless summary
        fields[:cpu_percent] = cpu_percent(fields[:cpu_seconds], fields[:cores_asked], fields[:run_seconds])
        new(**fields)
      end

      def common(row, steps, interactive, script_text)
        state = upper(row['State'])
        {
          id: row['JobID'], owner: row['User'], name: row['JobName'], state: state, exit_code: row['ExitCode'],
          completed: state.start_with?('COMPLETED'),
          limit_seconds: duration(row['Timelimit'])&.round, limit_unlimited: upper(row['Timelimit']) == 'UNLIMITED',
          cores_asked: count(row['ReqCPUS']),
          cores_allocated: count(row['AllocCPUS']), nodes: count(row['NNodes']),
          memory_directive: memory_directive(row['SubmitLine'], script_text, row['ReqMem']),
          partition: row['Partition'],
          interactive: interactive || session_row?(row) || no_batch_step?(steps)
        }.merge(tres(row), step_figures(steps))
      end

      # Dashboard sessions are named <portal>/<app> and run in a session
      # output directory. The portal name is read at call time.
      def session_row?(row)
        row['JobName'].to_s.start_with?("#{portal_name}/") ||
          row['WorkDir'].to_s.match?(SESSION_WORK_DIR)
      end

      def portal_name
        ENV['OOD_PORTAL'].to_s.empty? ? 'ondemand' : ENV.fetch('OOD_PORTAL')
      end

      # salloc and srun --pty run no batch script, so their steps have no
      # batch step. With no step rows at all nothing is known, and the job
      # is judged as a batch job.
      def no_batch_step?(steps)
        steps.any? && steps.none? { |step| step['JobID'].to_s.end_with?('.batch') }
      end

      def step_figures(steps)
        { step_states:            steps.map { |step| upper(step['State']) },
          memory_peak_step_state: peak_step(steps)&.then { |step| upper(step['State']) } }
      end

      def tres(row)
        { gpus: row['AllocTRES'].to_s[GPUS, 1].to_i, billing: row['ReqTRES'].to_s[BILLING, 1]&.to_i }
      end

      # Jobstats measures each node, so its memory figures are whole-job and
      # trustworthy however many tasks ran.
      def from_jobstats(summary)
        nodes = summary[:nodes].values
        {
          source: 'Jobstats', run_seconds: summary[:run_seconds],
          cpu_seconds: nodes.sum { |node| node[:cpu_seconds] },
          idle_nodes: nodes.count { |node| node[:cpu_seconds].zero? },
          memory_requested: positive(nodes.sum { |node| node[:memory_total] }),
          memory_trusted: true, memory_note: nil
        }.merge(jobstats_peaks(nodes), gpu_figures(nodes.flat_map { |node| node[:gpu_utilization].values }))
      end

      def jobstats_peaks(nodes)
        busiest = positive(nodes.map { |node| node[:memory_used] }.max)
        { memory_peak: positive(nodes.sum { |node| node[:memory_used] }), memory_peak_node: busiest,
          memory_peak_step: busiest, memory_peak_cpu: positive(jobstats_peak_cpu(nodes)) }
      end

      # The largest memory used per CPU over the nodes; nil when any node has
      # no usable CPU count, since there is then no honest divisor.
      def jobstats_peak_cpu(nodes)
        return nil unless nodes.all? { |node| node[:cpus].positive? }

        nodes.map { |node| node[:memory_used].to_f / node[:cpus] }.max
      end

      def sacct_peak_cpu(fields)
        peak, cores, nodes = fields.values_at(:memory_peak_node, :cores_asked, :nodes)
        peak && cores&.positive? && nodes&.positive? ? peak / (cores.to_f / nodes) : nil
      end

      # The mean over every GPU and how many sat at 0; nil for both when no
      # GPU was measured.
      def gpu_figures(utilization)
        return { gpu_percent: nil, gpu_idle_count: nil } if utilization.empty?

        { gpu_percent: utilization.sum / utilization.size, gpu_idle_count: utilization.count(&:zero?) }
      end

      def from_sacct(row, steps, nodes)
        {
          source: 'Slurm accounting', run_seconds: duration(row['Elapsed'])&.round,
          cpu_seconds: duration(row['TotalCPU']), idle_nodes: nil,
          memory_requested: requested(row, nodes), gpu_percent: nil, gpu_idle_count: nil
        }.merge(sacct_memory(steps, nodes, row))
      end

      # A step's MaxRSS is the largest of its tasks, on one node. Every step
      # of a job shares its allocation and the batch step lives as long as
      # the job, so the fields fetched can't show the steps ran one after
      # another. On a single node with one task per step the job's peak is
      # therefore the sum over the steps, an upper bound on the real peak,
      # capped at the request, because the job's memory limit holds all its
      # steps, though never below the largest single step. A several-task
      # step is estimated as that figure for every task, summed over steps;
      # on several nodes the figure is one task's.
      NO_MEMORY = { memory_peak: nil, memory_peak_node: nil, memory_peak_step: nil, memory_trusted: false,
                    memory_note: nil }.freeze

      def sacct_memory(steps, nodes, row)
        measured = measured_steps(steps)
        return NO_MEMORY if measured.empty?

        tasks = measured.map { |step, _| count(step['NTasks']) }
        note = memory_note(nodes, tasks)
        peak = sacct_peak(measured, tasks, note, requested(row, nodes))
        # One task's peak is a figure from one node; an estimate is not.
        { memory_peak: peak, memory_peak_node: (peak unless note == 'estimate'),
          memory_peak_step: (measured.map(&:last).max unless note == 'estimate'),
          memory_trusted: note.nil?, memory_note: note }
      end

      def sacct_peak(measured, tasks, note, requested)
        bytes = measured.map(&:last)
        return bytes.max if note == 'one task'
        return measured.zip(tasks).sum { |(_, step_bytes), n| step_bytes * n } if note == 'estimate'

        total = bytes.sum
        # Capped at the request, but never below the largest single step: a
        # step above the request is a memory kill's evidence, not a sum.
        requested ? [total.clamp(..requested), bytes.max].max : total
      end

      # An unknown task count can't be multiplied out, so its figure is one
      # task's, as on several nodes.
      def memory_note(nodes, tasks)
        return 'one task' if nodes != 1 || tasks.include?(nil)

        'estimate' unless tasks.all?(1)
      end

      # Steps with a MaxRSS, as [row, bytes], leaving out extern, which
      # holds the job's allocation open and runs none of its work.
      def measured_steps(steps)
        steps.filter_map do |step|
          next if step['JobID'].to_s.end_with?('.extern')

          bytes = positive(Jobs.memory_bytes(step['MaxRSS']))
          [step, bytes] if bytes
        end
      end

      def peak_step(steps)
        measured_steps(steps).max_by(&:last)&.first
      end

      def requested(row, nodes)
        match = REQUESTED.match(row['ReqMem'].to_s.strip)
        bytes = match && positive(Jobs.memory_bytes(match[:size]))
        return nil unless bytes

        times = { '' => 1, 'c' => count(row['ReqCPUS']), 'n' => nodes }[match[:per].downcase]
        times && (bytes * times)
      end

      # Command-line options override the script's, as in sbatch. What
      # --wrap runs is the job's command, not sbatch's options. A script is
      # the user's own text, so nothing in it stops the rest being read.
      # When neither names a memory option (a script sbatch read from stdin
      # is gone) the answer is nil, not --mem, except that a ReqMem from
      # before 21.08 says per CPU or per node by its c or n suffix.
      def memory_directive(submit_line, script_text, req_mem = nil)
        given = JobDetails.command_line(submit_line.to_s.strip.empty? ? nil : submit_line)[:options].map(&:first)
        script = script_text ? JobDetails.sbatch_lines(script_text).flatten : []
        flag = given.grep(MEMORY_FLAG).last || script.grep(MEMORY_FLAG).last
        flag ? named_directive(flag) : suffix_directive(req_mem)
      rescue StandardError
        nil
      end

      def named_directive(flag)
        per = MEMORY_FLAG.match(flag)[:per]
        per ? "mem-per-#{per}" : 'mem'
      end

      def suffix_directive(req_mem)
        { 'c' => 'mem-per-cpu', 'n' => 'mem' }[REQUESTED.match(req_mem.to_s.strip)&.[](:per)&.downcase]
      end

      def per_node(total, nodes)
        total && nodes&.positive? ? total / nodes : nil
      end

      # A recorded TotalCPU of zero is a real 0%; only the cores and run time
      # must be above zero to divide by.
      def cpu_percent(cpu_seconds, cores, run_seconds)
        return nil unless cpu_seconds && [cores, run_seconds].all? { |value| value&.positive? }

        cpu_seconds.to_f / (cores * run_seconds) * 100
      end

      # Seconds as a Float, or nil for a limit Slurm leaves open (UNLIMITED,
      # Partition_Limit) or a field it didn't fill.
      def duration(text)
        match = DURATION.match(text.to_s.strip)
        return nil unless match

        (((match[:days].to_i * 24) + match[:hours].to_i) * 3600) + (match[:minutes].to_i * 60) + match[:seconds].to_f
      end

      def count(text)
        Integer(text.to_s.strip, 10, exception: false)
      end

      def positive(number)
        number&.positive? ? number : nil
      end

      def upper(text)
        text.to_s.strip.upcase
      end
    end
  end
end
