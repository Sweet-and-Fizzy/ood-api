# frozen_string_literal: true

require_relative 'job_usage'
require_relative 'job_details'
require_relative 'jobs'
require_relative '../../lib/efficiency_settings'

module Handlers
  # What to say about one job's usage: at most a few findings from one rule
  # table, each with its evidence in exact numbers, a next step, and the rule
  # and values behind it. The thresholds are Jobstats' unless the site has
  # changed them, and every finding says which.
  #
  # Two kinds of finding. A failure (out of memory, out of time, or a batch
  # job that failed for another reason) comes from any job, and only a
  # failure offers to resubmit. The rest are "for next time", only from a job
  # that completed and ran long enough to judge, and offer to edit the script
  # instead. Interactive sessions are idle much of the time by design and
  # usually end by running out of time, so they get their own two rules, keep
  # only the memory failure, and are pointed at the session form, never at a
  # script.
  module Findings
    Finding = Struct.new(:rule, :strength, :failure, :summary, :evidence, :next_step, :suggestion, :unused,
                         :rule_text, :source, keyword_init: true)

    LIMIT = 3
    MIB = 1024**2
    GIB = 1024**3
    QUARTER_HOUR = 900
    # slurmstepd's own words when the kernel kills a task for memory. A
    # program's message such as "CUDA out of memory" is about a GPU, or the
    # program's own limit, and is not one of them.
    KILL_LINE = /oom[-_]kill event|Exceeded (?:job|step) memory limit/i
    MEMORY_KILL_STEP = 'CANCELLED BY 0'
    # Below this a job did essentially nothing, whatever it asked for.
    NO_WORK_PERCENT = 1
    # Cores used at or under this is a serial program. Jobstats calls a job
    # serial when it used 0.85 to 1.01 of one core; a little above that
    # allows for a helper thread. Any more and one core would be less than
    # the job used.
    SERIAL_CORES = 1.05
    SESSION_CORES = 4
    DEFAULTS_CREDIT = '(the defaults, from Jobstats)'
    SITE_CREDIT = "(this site's setting)"
    # The failure rules and the session cores note have no threshold a site
    # sets; they are ood-api's own.
    OWN_CREDIT = "(ood-api's rule)"
    EDIT_NOTE = 'The script can be edited for that.'
    REPLACE_LINE = "The script's existing memory line should be replaced, not added to."

    module_function

    # @param usage [JobUsage]
    # @param rules [OodApi::EfficiencySettings::Rules] the thresholds for the job's cluster and partition
    # @param node_memory_mb [Integer, nil] the most memory a node on the partition can give a job
    # @param limits [Hash] the partition's `max_time` (longest time limit in seconds; nil when unlimited or
    #   unknown) and `max_mem_per_cpu` (the most memory per CPU, in bytes)
    # @param error_tail [String, nil] the end of the job's error file
    # @return [Array<Finding>] failures first, then strong, then plain
    def for(usage, rules:, node_memory_mb: nil, error_tail: nil, **limits)
      found = Check.new(usage, rules, error_tail, limits.merge(node_memory_mb: node_memory_mb)).findings
      found.each_with_index.sort_by { |finding, index| [rank(finding), index] }.map(&:first).first(LIMIT)
    end

    def rank(finding)
      return 0 if finding.failure

      finding.strength == :strong ? 1 : 2
    end

    # Memory as ood-api suggests it: up to the next 100M to 900M, then up to
    # the next whole G, so a request is a figure a person would write.
    def memory_request(bytes)
      mib = bytes.to_f / MIB
      return "#{[(mib / 100).ceil, 1].max * 100}M" if mib <= 900

      "#{(bytes.to_f / GIB).ceil}G"
    end

    def size(bytes)
      JobDetails.memory_size("#{(bytes / 1024.0).round(3)}K")
    end

    def clock(seconds)
      total = seconds.to_f.round
      format('%<h>d:%<m>02d:%<s>02d', h: total / 3600, m: total % 3600 / 60, s: total % 60)
    end

    def percent(value)
      return 'under 0.1%' if value.positive? && value < 0.05

      "#{format('%.1f', value).delete_suffix('.0')}%"
    end

    # A percent for the plain-words part: whole numbers, or "under 1%".
    def rough_percent(value)
      return 'under 1%' if value.positive? && value < 1

      "#{value.round}%"
    end

    # A run time as people say it: seconds, then minutes, then hours, with
    # the minutes kept between one and two hours.
    def spoken_time(seconds)
      return plural(seconds.to_f.round, 'second') if seconds.to_f < 60

      minutes = (seconds.to_f / 60).round
      if minutes < 60 then plural(minutes, 'minute')
      elsif minutes < 120 then ['1 hour', (plural(minutes - 60, 'minute') if minutes > 60)].compact.join(' ')
      else plural((seconds.to_f / 3600).round, 'hour')
      end
    end

    # A limit as an adjective ("a 30-minute limit"), or H:MM:SS when it isn't
    # a whole number of minutes.
    def limit_words(seconds)
      seconds = seconds.to_i
      if (seconds % 3600).zero? then "#{seconds / 3600}-hour"
      elsif (seconds % 60).zero? then "#{seconds / 60}-minute"
      else clock(seconds)
      end
    end

    def number(value)
      value.is_a?(Integer) || value.to_s.end_with?('.0') ? value.to_i.to_s : value.to_s
    end

    def plural(count, word)
      "#{count} #{word}#{'s' unless count == 1}"
    end

    # One job's findings, one method per rule, each a Finding or nil.
    class Check
      attr_reader :usage, :rules

      def initialize(usage, rules, error_tail, limits)
        @usage = usage
        @rules = rules
        @node_memory_mb = limits[:node_memory_mb]
        @max_time = limits[:max_time]
        @max_mem_per_cpu = limits[:max_mem_per_cpu]
        @error_tail = error_tail
      end

      def findings
        oom = out_of_memory
        rest = usage.interactive ? session_findings : next_time_findings
        # A job that ran out of memory, even in a step of a job that went
        # on to complete, is never told it could ask for less.
        rest = rest.compact.reject { |finding| finding.rule == 'memory_unused' } if oom
        ([oom, (out_of_time unless usage.interactive), (failed unless usage.interactive)] + rest).compact
      end

      private

      def on?(rule)
        !rules.off.include?(rule)
      end

      def credit(*fields)
        fields.any? { |field| rules.from_site.include?(field) } ? SITE_CREDIT : DEFAULTS_CREDIT
      end

      def finding(rule, strength, failure: false, **fields)
        Finding.new(rule: rule, strength: strength, failure: failure, suggestion: {}, unused: {},
                    source: usage.source, **fields)
      end

      def run_hours
        usage.run_seconds.to_f / 3600
      end

      def run_clock
        Findings.clock(usage.run_seconds)
      end

      def gpu_job?
        usage.gpus.to_i.positive?
      end

      # Cores used, judged against what the job asked for (ReqCPUS), not
      # what Slurm gave it.
      def cores_used
        usage.cores_asked * usage.cpu_percent.to_f / 100
      end

      def cores_used_words
        "about #{[cores_used.round, 1].max} of the #{usage.cores_asked} cores it asked for"
      end

      def judged?
        usage.completed && usage.run_seconds.to_i >= rules.min_run_seconds
      end

      # ---- failures ----

      def out_of_memory
        reason = on?('out_of_memory') && memory_kill
        return unless reason

        size = oom_size
        finding('out_of_memory', :strong,
                failure: true, summary: oom_summary, evidence: "#{reason}. #{memory_evidence}",
                next_step: oom_next_step(size), suggestion: size ? oom_suggestion(size) : {},
                rule_text: 'Out of memory: the job or a step ended OUT_OF_MEMORY, a failed job had a step Slurm ' \
                           'stopped at or above its memory request, or slurmstepd ' \
                           "reported a memory kill #{OWN_CREDIT}; " \
                           'the next request is the larger of the request × 1.5 and the peak × 2, rounded up ' \
                           'by ood-api.')
      end

      def memory_kill
        if [usage.state, *usage.step_states].include?('OUT_OF_MEMORY')
          'Slurm recorded the state OUT_OF_MEMORY'
        elsif stopped_step_at_the_request?
          'A step ended CANCELLED BY 0 (stopped by Slurm) with its memory peak at or above the request'
        elsif @error_tail.to_s.each_line.any? { |line| line.include?('slurmstepd') && KILL_LINE.match?(line) }
          "The job's error output has slurmstepd's out-of-memory message"
        end
      end

      # A step Slurm stopped ("CANCELLED by 0") is only read as a memory kill
      # when the job itself failed. On a TIMEOUT, user or admin cancel,
      # preemption or node failure, Slurm stops the steps for those reasons.
      def stopped_step_at_the_request?
        usage.step_states.include?(MEMORY_KILL_STEP) && ['FAILED', 'OUT_OF_MEMORY'].include?(usage.state) &&
          peak_reached_request?
      end

      def peak_reached_request?
        usage.memory_peak_step && usage.memory_per_node && usage.memory_peak_step >= usage.memory_per_node
      end

      def oom_summary
        return completed_oom_summary if usage.completed

        what = usage.interactive ? 'The session' : 'It'
        return "#{what} ran out of memory and Slurm stopped it." unless peak_unit && request_unit

        "#{what} ran out of memory: it asked for #{request_words} and reached " \
          "#{Findings.size(peak_unit)} #{unit_words}before Slurm stopped it."
      end

      # A step was stopped for memory while the job itself went on to
      # complete, as when an srun step dies and the script carries on.
      def completed_oom_summary
        what = usage.interactive ? 'the session' : 'the job'
        return "A step ran out of memory and Slurm stopped it, though #{what} completed." \
          unless peak_unit && request_unit

        "A step ran out of memory: #{what} asked for #{request_words} and reached " \
          "#{Findings.size(peak_unit)} #{unit_words}before Slurm stopped the step, though #{what} completed."
      end

      # The larger of the request × 1.5 and the peak × 2, in the job's own
      # unit. Rounding up keeps it strictly above the request that died.
      def oom_size
        need = oom_need
        need && (per_cpu? ? cap_per_cpu(need) : need)
      end

      def oom_need
        figures = [request_unit&.*(1.5), peak_unit&.*(2)].compact
        figures.empty? ? nil : Findings.memory_request(figures.max)
      end

      # A per-CPU size cut to the partition's MaxMemPerCPU, which Slurm
      # would not give more than. Never above the cap.
      def cap_per_cpu(size)
        return size unless over_cpu_cap?(size)

        cpu_cap_text
      end

      # A per-CPU job whose request is already at the partition's most per
      # CPU, with a need above it: more memory can only come from more CPUs.
      def at_cap?
        need = per_cpu? && oom_need
        !!(need && request_unit && over_cpu_cap?(need) && @max_mem_per_cpu <= request_unit)
      end

      def cpus_for_need(size)
        (Jobs.memory_bytes(oom_need) * usage.cores_asked).fdiv(Jobs.memory_bytes(size)).ceil
      end

      def oom_suggestion(size)
        return memory_suggestion(size, oom_cpu_size) unless at_cap?

        { mem_per_cpu: size, cpus: cpus_for_need(size) }
      end

      def over_cpu_cap?(size)
        @max_mem_per_cpu && Jobs.memory_bytes(size) > @max_mem_per_cpu
      end

      def cpu_cap_text
        mib = @max_mem_per_cpu / MIB
        (mib % 1024).zero? ? "#{mib / 1024}G" : "#{mib}M"
      end

      # Said when the per-CPU size this needs is more than the partition gives.
      def cpu_cap_note
        need = per_cpu? ? oom_need : oom_cpu_need
        return '' unless need && over_cpu_cap?(need)
        return '' if directive_unknown? && !oom_cpu_size

        with = 'with --mem-per-cpu ' if directive_unknown?
        ", but #{with}the partition allows at most #{cpu_cap_text} per CPU (this needs #{need}), " \
          'so more CPUs, or a partition with more memory per CPU, are needed'
      end

      # A job that completed despite a step running out of memory is told
      # what to change for next time and offered a script edit, since only
      # a failed job is offered a resubmit.
      def oom_next_step(size)
        if size && (at_cap? || beyond_node?(size))
          limit_step(size)
        elsif usage.interactive
          interactive_step(size)
        else
          "#{size ? oom_ask(size) : ask_next('more memory')}#{oom_offer}"
        end
      end

      # The size this needs is more than the partition can give: per CPU, or
      # per node.
      def limit_step(size)
        return at_cap_step(size) if at_cap?

        "#{oom_lead}#{usage.completed ? 'For next time, it' : 'It'} would ask for about " \
          "#{"#{size} #{unit_words}".strip}, more than one node on this partition can give " \
          "(#{@node_memory_mb}M), so a partition with more memory per node is needed#{oom_offer(' there')}"
      end

      def interactive_step(size)
        ask = "#{oom_lead}Next time, #{size ? "#{size} #{unit_words}".strip : 'more memory'} on the session " \
              'form if it has a memory field'
        cap = session_cap_note
        return "#{ask}. #{cap}, or an option with more memory per node, would fit." if cap

        "#{ask}, or an option with more memory per node, would fit."
      end

      # The cap sentence for a session, in what its form offers: CPUs and options.
      def session_cap_note
        note = cpu_cap_note
        return if note.empty?

        need = per_cpu? ? oom_need : oom_cpu_need
        "The partition allows at most #{cpu_cap_text} per CPU (this needs #{need}), so more CPUs on the form"
      end

      def cap_fact(cap)
        at = (request_unit - @max_mem_per_cpu).abs < 1
        return "already asks for the partition's most memory per CPU (#{cap})" if at

        "asks for #{Findings.size(request_unit)} per CPU, more than the partition's most (#{cap} per CPU)"
      end

      def at_cap_step(size)
        cpus = cpus_for_need(size)
        what = usage.interactive ? 'session' : 'job'
        lead = "#{usage.completed ? 'For next time, the' : "#{oom_lead}The"} #{what} #{cap_fact(size)}"
        if usage.interactive
          return "#{lead}; at least #{cpus} CPUs on the session form, or an option with more " \
                 'memory per CPU, would fit.'
        end

        "#{lead}, so the request needs --mem-per-cpu=#{size} with --ntasks/--cpus-per-task giving at least " \
          "#{cpus} CPUs, or a partition with more memory per CPU#{oom_offer}"
      end

      def oom_ask(size)
        replace = ". #{REPLACE_LINE.chomp('.')}" if directive_unknown?
        "#{ask_next(memory_ask(size, oom_cpu_size))}, the larger of the request × 1.5 and the peak × 2" \
          "#{cpu_cap_note}#{replace}"
      end

      def ask_next(what)
        return "For next time, #{what} is the request to make" if usage.completed

        "#{oom_lead}The next request should be #{what}"
      end

      def oom_lead
        return '' if usage.completed

        "The true memory need is unknown because the #{usage.interactive ? 'session' : 'job'} didn't finish. "
      end

      def oom_offer(where = '')
        if usage.interactive then '.'
        elsif usage.completed then ". #{EDIT_NOTE}"
        else ". A resubmit#{where} with that change is the next step."
        end
      end

      def out_of_time
        return unless on?('out_of_time') && usage.state.start_with?('TIMEOUT')

        limit = usage.limit_seconds && Findings.clock(usage.limit_seconds)
        spoken = usage.limit_seconds && "#{Findings.limit_words(usage.limit_seconds)} "
        finding('out_of_time', :strong,
                failure:   true,
                summary:   "It ran out of time: it reached its #{spoken}limit before finishing.",
                evidence:  "State TIMEOUT. Ran #{run_clock}#{" of a #{limit} limit" if limit}.",
                next_step: time_next_step,
                rule_text: "Out of time: the job ended TIMEOUT #{OWN_CREDIT}.")
      end

      # A job that already had the partition's longest limit is not offered
      # a longer one; any other is offered no more than that limit.
      def time_next_step
        checkpoints = 'the program could save checkpoints so a rerun picks up where it stopped'
        unless @max_time
          return "It needs more time, or #{checkpoints}. A resubmit with a longer limit is the next step."
        end

        longest = Findings.clock(@max_time)
        if usage.limit_seconds && usage.limit_seconds >= @max_time
          "It already had the partition's longest limit (#{longest}), so more time isn't available here. " \
            'A partition with a longer limit, or checkpoints saved by the program so a rerun picks up where it ' \
            'stopped, is the way forward.'
        else
          "It needs more time, up to the partition's longest limit of #{longest}, or #{checkpoints}. " \
            "A resubmit with a longer limit, no longer than #{longest}, is the next step."
        end
      end

      # A batch job Slurm recorded as FAILED for a reason no other failure
      # rule names: most often the program's own non-zero exit. A memory kill
      # rules it out even where a site has turned out_of_memory off.
      def failed
        return unless on?('failed') && usage.state.start_with?('FAILED') && !memory_kill

        finding('failed', :strong,
                failure:   true,
                summary:   failed_summary,
                evidence:  "State FAILED#{", ExitCode #{usage.exit_code}" if usage.exit_code}. Ran #{run_clock}.",
                next_step: 'The end of its output and error files usually says why.',
                rule_text: "Failed: the job ended FAILED, with no memory kill on record #{OWN_CREDIT}.")
      end

      def failed_summary
        how = JobDetails.exit_text(usage.exit_code)
        if how.nil? || how == 'exit code 0' then 'It failed.'
        elsif how.start_with?('exit code') then "It failed with #{how}."
        else "It failed: #{how}."
        end
      end

      # ---- for next time ----

      def next_time_findings
        return [] unless judged?

        idle = did_not_run
        found = [idle, (cores_unused unless idle), gpu_unused]
        # A job that did nothing says nothing about what it needs, so there
        # is no smaller request or shorter limit to suggest from it.
        no_work? ? found : found + [memory_unused, time_unused]
      end

      def no_work?
        no_cpu = usage.cpu_percent && usage.cpu_percent < NO_WORK_PERCENT
        if gpu_job?
          no_cpu && usage.gpu_percent && usage.gpu_idle_count.to_i >= usage.gpus
        else
          no_cpu || usage.idle_nodes.to_i.positive?
        end
      end

      def did_not_run
        return unless on?('did_not_run') && !gpu_job?

        no_cpu = usage.cpu_percent && usage.cpu_percent < NO_WORK_PERCENT
        idle_nodes = usage.idle_nodes.to_i
        return unless no_cpu || idle_nodes.positive?

        finding('did_not_run', :strong,
                summary: no_work_words(idle_nodes),
                evidence: cpu_evidence, unused: cpu_unused,
                next_step: "For next time, the script and the program's settings are worth checking, such as its " \
                           "input paths and that it starts work on every node. #{EDIT_NOTE}",
                rule_text: "Didn't run: CPU under #{NO_WORK_PERCENT}%, or a node with no CPU time #{DEFAULTS_CREDIT}.")
      end

      def no_work_words(idle_nodes)
        return "#{idle_nodes} of the #{usage.nodes} nodes did no work." if idle_nodes.positive?

        "It did almost no work: its CPU use was #{Findings.rough_percent(usage.cpu_percent)}."
      end

      def cores_unused
        return unless on?('cores_unused') && !gpu_job? && usage.cpu_percent && usage.cores_asked&.positive?

        strength = cpu_strength
        return unless strength

        serial = cores_used <= SERIAL_CORES
        finding('cores_unused', strength,
                summary: "It used #{cores_used_words}.", evidence: cpu_evidence, unused: cpu_unused,
                suggestion: serial ? { cpus: 1 } : {}, next_step: cores_next_step(serial),
                rule_text: "Cores unused: CPU efficiency under #{Findings.number(rules.cpu_plain)}% counts, and " \
                           "under #{Findings.number(rules.cpu_strong)}% ranks higher " \
                           "#{credit(:cpu_strong, :cpu_plain)}.")
      end

      def cpu_strength
        if usage.cpu_percent < rules.cpu_strong then :strong
        elsif usage.cpu_percent < rules.cpu_plain then :plain
        end
      end

      def cores_next_step(serial)
        if serial
          "For next time, it looks like a serial program, so asking for 1 core should be enough. #{EDIT_NOTE}"
        else
          "For next time, it is worth checking that the program is told to use all #{usage.cores_asked} " \
            "cores, such as its thread count or MPI ranks. #{EDIT_NOTE}"
        end
      end

      def cpu_evidence
        text = if usage.cpu_percent
                 "CPU efficiency #{Findings.percent(usage.cpu_percent)}: CPU time " \
                   "#{Findings.clock(usage.cpu_seconds)} against #{Findings.plural(usage.cores_asked, 'core')} × " \
                   "#{run_clock} run time, from #{usage.source}."
               else
                 "CPU time not recorded, from #{usage.source}."
               end
        text += " #{usage.idle_nodes} of #{usage.nodes} nodes had no CPU time." if usage.idle_nodes.to_i.positive?
        text + allocation_note
      end

      def allocation_note
        return '' unless usage.cores_allocated.to_i > usage.cores_asked

        " Slurm gave it #{usage.cores_allocated} CPUs where it asked for #{usage.cores_asked} (hyperthreads or " \
          'a whole node), and it is judged only on what it asked for.'
      end

      def cpu_unused
        return {} unless usage.cpu_percent

        share = 1 - (usage.cpu_percent.to_f / 100)
        with_billing({ core_hours: (usage.cores_asked * share * run_hours).round(2) }, share)
      end

      def gpu_unused_hours
        share = 1 - (usage.gpu_percent / 100.0)
        with_billing({ gpu_hours: (usage.gpus * share * run_hours).round(2) }, share)
      end

      def with_billing(unused, share)
        usage.billing ? unused.merge(billing_hours: (usage.billing * run_hours * share).round(2)) : unused
      end

      def gpu_unused
        return unless on?('gpu_unused') && gpu_job? && usage.gpu_percent

        strength = gpu_strength
        return unless strength

        finding('gpu_unused', strength,
                summary: gpu_summary, unused: gpu_unused_hours,
                evidence: "GPU utilization #{Findings.percent(usage.gpu_percent)} across " \
                          "#{Findings.plural(usage.gpus, 'GPU')}#{idle_gpu_words}, from #{usage.source}.",
                next_step: 'For next time, it is worth checking that the code uses the GPU, for example that it ' \
                           "finds the GPU when it starts. A smaller GPU or a CPU partition would also do. #{EDIT_NOTE}",
                rule_text: "GPU unused: any GPU at 0%, or GPU use at or under #{Findings.number(rules.gpu_strong)}%, " \
                           "ranks higher; GPU use at or under #{Findings.number(rules.gpu_plain)}% also counts " \
                           "#{credit(:gpu_strong, :gpu_plain)}.")
      end

      def idle_gpu_words
        usage.gpus > 1 && usage.gpu_idle_count.to_i.positive? ? ", #{usage.gpu_idle_count} of them at 0%" : ''
      end

      def gpu_strength
        if usage.gpu_idle_count.to_i.positive? || usage.gpu_percent <= rules.gpu_strong then :strong
        elsif usage.gpu_percent <= rules.gpu_plain then :plain
        end
      end

      def gpu_summary
        idle = usage.gpu_idle_count.to_i
        use = Findings.rough_percent(usage.gpu_percent)
        if idle >= usage.gpus
          "It held #{Findings.plural(usage.gpus, 'GPU')} and didn't use #{usage.gpus == 1 ? 'it' : 'them'}."
        elsif idle.positive?
          "#{idle} of its #{usage.gpus} GPUs sat unused, and its GPU use was about #{use}."
        else
          "Its GPU use was about #{use}."
        end
      end

      # Only from a measure that stands for the whole job, and only when the
      # suggestion is below what it asked for.
      def memory_unused
        return unless on?('memory_unused') && usage.memory_trusted && peak_unit && request_unit

        used = usage.memory_peak_node.to_f / usage.memory_per_node * 100
        size = Findings.memory_request(peak_unit * rules.memory_headroom)
        return unless used < rules.memory_plain && Jobs.memory_bytes(size) < request_unit

        finding('memory_unused', :plain,
                summary: memory_unused_words(used),
                evidence: memory_evidence, suggestion: unused_suggestion(size), unused: memory_unused_hours,
                next_step: unused_next_step(size),
                rule_text: memory_rule_text)
      end

      def unused_suggestion(size)
        memory_suggestion(size, unused_cpu_size)
      end

      def unused_next_step(size)
        replace = " #{REPLACE_LINE}" if directive_unknown?
        "For next time, #{memory_ask(size, unused_cpu_size)} still leaves room above the peak.#{replace} #{EDIT_NOTE}"
      end

      def memory_unused_words(used)
        "It used about #{Findings.rough_percent(used)} of the memory it asked for: at most " \
          "#{Findings.size(peak_unit)} of #{request_words}."
      end

      def memory_unused_hours
        spare = usage.memory_requested - usage.memory_peak
        with_billing({ memory_gb_hours: (spare.to_f / GIB * run_hours).round(2) }, spare.to_f / usage.memory_requested)
      end

      # Each number is credited to whoever set it, so a site that changed
      # only the headroom isn't said to have set the threshold too.
      def memory_rule_text
        "Memory unused: a peak under #{Findings.number(rules.memory_plain)}% of the request " \
          "#{credit(:memory_plain)}; the suggestion is the peak with headroom × " \
          "#{Findings.number(rules.memory_headroom)} #{credit(:memory_headroom)}, rounded up by ood-api."
      end

      def time_unused
        limit = usage.limit_seconds
        return unless on?('time_unused') && limit&.positive?

        used = usage.run_seconds.to_f / limit * 100
        strength = time_strength(used)
        suggested = (usage.run_seconds * rules.time_headroom / QUARTER_HOUR).ceil * QUARTER_HOUR
        return unless strength && suggested < limit

        finding('time_unused', strength, **time_words(used, Findings.clock(suggested)))
      end

      def time_strength(used)
        if used <= rules.time_strong then :strong
        elsif used <= rules.time_plain then :plain
        end
      end

      def time_words(used, time)
        limit = Findings.clock(usage.limit_seconds)
        {
          summary:    "It ran about #{Findings.spoken_time(usage.run_seconds)} of its " \
                      "#{Findings.limit_words(usage.limit_seconds)} limit. A shorter limit can help it start sooner.",
          evidence:   "Ran #{run_clock} of a #{limit} limit (#{Findings.percent(used)}), from #{usage.source}.",
          suggestion: { time: time },
          next_step:  "For next time, a limit of #{time} still leaves room. #{EDIT_NOTE}",
          rule_text:  "Time unused: at or under #{Findings.number(rules.time_plain)}% of the limit counts, and at " \
                      "or under #{Findings.number(rules.time_strong)}% ranks higher " \
                      "#{credit(:time_strong, :time_plain)}; the suggestion is the run time × " \
                      "#{Findings.number(rules.time_headroom)}#{time_headroom_credit}, rounded up to 15 minutes " \
                      "(Caltech's rule)."
        }
      end

      # The default 1.2 is part of Caltech's rule, credited at the end.
      def time_headroom_credit
        rules.from_site.include?(:time_headroom) ? " #{SITE_CREDIT}" : ''
      end

      # ---- interactive sessions ----

      def session_findings
        return [] unless on?('idle_session')

        [idle_gpu_session, idle_cores_session]
      end

      def idle_gpu_session
        return unless long_idle_gpu?

        finding('idle_session', :strong,
                summary:   "The session held #{Findings.plural(usage.gpus, 'GPU')} for about " \
                           "#{Findings.spoken_time(usage.run_seconds)} with about " \
                           "#{Findings.rough_percent(usage.gpu_percent)} use.",
                evidence:  "GPU utilization #{Findings.percent(usage.gpu_percent)} over #{run_clock}, " \
                           "from #{usage.source}.",
                unused:    gpu_unused_hours,
                next_step: "Next time, a session without a GPU when the work doesn't need one, or one ended " \
                           'once the GPU work is done, would use less.',
                rule_text: "Idle session: GPU at or under #{Findings.number(rules.idle_session_gpu)}% over more " \
                           "than #{Findings.number(rules.idle_session_hours)} hours " \
                           "#{credit(:idle_session_gpu, :idle_session_hours)}.")
      end

      def long_idle_gpu?
        gpu_job? && usage.gpu_percent && usage.gpu_percent <= rules.idle_session_gpu &&
          usage.run_seconds.to_f > rules.idle_session_hours * 3600
      end

      def idle_cores_session
        return unless !gpu_job? && usage.cpu_percent && usage.cores_asked.to_i >= SESSION_CORES &&
                      usage.run_seconds.to_i >= rules.min_run_seconds && cores_used <= SERIAL_CORES

        finding('idle_session', :plain,
                summary: "The session used #{cores_used_words}.", evidence: cpu_evidence, unused: cpu_unused,
                next_step: "Next time, a smaller number in the session form's \"Number of cores\" field is likely " \
                           'enough.',
                rule_text: "Idle session: #{SESSION_CORES} or more cores asked for and about one used #{OWN_CREDIT}.")
      end

      # ---- memory in the job's own unit ----

      # Neither the submit line nor a readable script named a memory option
      # (a script sbatch read from stdin is gone), so the job may have asked
      # per node or per CPU; both are given, and never --mem-per-gpu.
      def directive_unknown?
        usage.memory_directive.nil?
      end

      def memory_ask(size, cpu_size)
        return "#{memory_flag}=#{size}" unless directive_unknown?

        cpu_size ? "--mem=#{size} (or --mem-per-cpu=#{cpu_size} if the script asks per CPU)" : "--mem=#{size}"
      end

      def memory_suggestion(size, cpu_size)
        return { memory_key => size } unless directive_unknown? && cpu_size

        { mem: size, mem_per_cpu: cpu_size }
      end

      # The per-CPU figures for an unknown directive, from the request and
      # peak per CPU; nil when the cores or the peak per CPU aren't known.
      def request_cpu
        cores_per_node && usage.memory_per_node && (usage.memory_per_node / cores_per_node)
      end

      def unused_cpu_size
        return unless directive_unknown? && request_cpu && usage.memory_peak_cpu

        size = Findings.memory_request(usage.memory_peak_cpu * rules.memory_headroom)
        size if Jobs.memory_bytes(size) < request_cpu
      end

      # Never a per-CPU size at or below the request per CPU that died, which
      # the partition's cap would otherwise give.
      def oom_cpu_size
        need = oom_cpu_need
        return unless need
        return if over_cpu_cap?(need) && @max_mem_per_cpu <= request_cpu

        cap_per_cpu(need)
      end

      def oom_cpu_need
        return unless directive_unknown? && request_cpu

        figures = [request_cpu * 1.5, usage.memory_peak_cpu&.*(2)].compact
        Findings.memory_request(figures.max)
      end

      def per_cpu?
        usage.memory_directive == 'mem-per-cpu' && cores_per_node
      end

      # sbatch takes only one of --mem, --mem-per-cpu and --mem-per-gpu, so
      # a job that asked per GPU is told a size per GPU. Without a GPU count
      # there is no such size, and no memory suggestion at all.
      def per_gpu?
        usage.memory_directive == 'mem-per-gpu'
      end

      def cores_per_node
        return nil unless usage.cores_asked&.positive? && usage.nodes&.positive?

        usage.cores_asked.to_f / usage.nodes
      end

      def gpus_per_node
        return nil unless usage.gpus.to_i.positive? && usage.nodes&.positive?

        usage.gpus.to_f / usage.nodes
      end

      # What a per-node figure is divided by to give the job's unit; nil
      # when that unit can't be worked out.
      def unit_divisor
        if per_cpu? then cores_per_node
        elsif per_gpu? then gpus_per_node
        else 1
        end
      end

      def memory_key
        if per_cpu? then :mem_per_cpu
        elsif per_gpu? then :mem_per_gpu
        else :mem
        end
      end

      def memory_flag
        if per_cpu? then '--mem-per-cpu'
        elsif per_gpu? then '--mem-per-gpu'
        else '--mem'
        end
      end

      # With a trailing space, so it drops out of a sentence when empty.
      def unit_words
        if per_cpu? then 'per CPU '
        elsif per_gpu? && gpus_per_node then 'per GPU '
        elsif usage.nodes.to_i > 1 || per_gpu? then 'per node '
        else ''
        end
      end

      def beyond_node?(size)
        return false unless @node_memory_mb

        Jobs.memory_bytes(size) * unit_divisor > @node_memory_mb * MIB
      end

      def request_unit
        usage.memory_per_node && unit_divisor && (usage.memory_per_node / unit_divisor)
      end

      # The largest one node's peak, so a request is never cut below what
      # the busiest node used; nil when only an estimate is known.
      #
      # Per CPU it is the largest per-CPU figure over the nodes, not the
      # busiest node's total over the average CPUs per node.
      def peak_unit
        return usage.memory_peak_cpu if per_cpu?

        usage.memory_peak_node && unit_divisor && (usage.memory_peak_node / unit_divisor)
      end

      def request_words
        "#{Findings.size(request_unit)} #{unit_words}".strip
      end

      def memory_evidence
        "Memory #{request_evidence}, peak #{peak_words}, from #{usage.source}."
      end

      def request_evidence
        if request_unit then "requested #{request_words}#{" (#{memory_flag})" unless directive_unknown?}"
        elsif no_gpu_count? && usage.memory_per_node
          "requested #{Findings.size(usage.memory_per_node)} per node (--mem-per-gpu), with no GPU count recorded"
        else
          'request not recorded'
        end
      end

      def no_gpu_count?
        per_gpu? && !gpus_per_node
      end

      # In the request's unit, so the two read alike.
      def peak_words
        return "#{Findings.size(usage.memory_peak_node)} per node" if no_gpu_count? && usage.memory_peak_node
        return "#{Findings.size(usage.memory_peak)} for the whole job (an estimate)" if !peak_unit && usage.memory_peak
        return 'not recorded' unless peak_unit

        label = { 'one task' => " (one task's peak)", 'estimate' => ' (an estimate)' }[usage.memory_note]
        "#{"#{Findings.size(peak_unit)} #{unit_words}".strip}#{label}"
      end
    end
  end
end
