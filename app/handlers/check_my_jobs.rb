# frozen_string_literal: true

require_relative 'clusters'
require_relative 'errors'
require_relative 'findings'
require_relative 'job_usage'
require_relative 'jobs'
require_relative 'slurm_command'
require_relative '../mcp_tools/efficiency'
require_relative '../../lib/efficiency_settings'

module Handlers
  # The few things most worth changing across the user's recent finished
  # jobs, for someone who doesn't know what to ask. Repeats of one job are
  # one item, so forty runs of the same script are one thing to change, not
  # forty. A failure is always worth saying; a resource left unused is said
  # only when it is clear waste, adds up over the runs, or keeps happening,
  # so one slightly generous request isn't volunteered.
  module CheckMyJobs
    Result = Struct.new(:days, :looked_at, :capped, :clusters, :skipped, :items, :left_out, :sessions_left_out,
                        :now, keyword_init: true)

    MAX_DAYS = 30
    MAX_ITEMS = 5
    # Failures come first, but unused resources always get some room.
    MAX_FAILURE_ITEMS = 3
    SKIPPED = "job history isn't available"
    # Where the finding's closing sentence about the fix begins.
    FIX_SENTENCE = /\s(?:The script can be edited|A resubmit)/

    module_function

    # @param clusters [Array<OodCore::Cluster>] the site's clusters
    # @param cluster_id [String, nil] one cluster, or nil for every Slurm cluster the user can see
    # @param days [Integer, String, nil] how many days back to look; nil or blank for the default
    # @param queue [Boolean] also read each cluster's jobs still to finish, into `now`
    # @return [Result]
    def run(clusters:, user:, cluster_id: nil, days: Jobs::HISTORY_DAYS, include_sessions: false, queue: false) # rubocop:disable Metrics/ParameterLists
      Jobs.require_user!(user)
      days = check_days(days)
      result = Result.new(days: days, looked_at: 0, capped: {}, clusters: [], skipped: [], items: [], left_out: 0,
                          sessions_left_out: 0, now: {})
      chosen = targets(clusters, cluster_id)
      down = []
      groups = chosen.flat_map do |cluster|
        look_at(cluster, user, days, include_sessions, result)
      rescue AdapterError, NotSupportedError => e
        # sacct's own words can name the site's internals; the cluster is
        # named and the rest still answer.
        result.skipped << "#{cluster.id}: #{SKIPPED}"
        down << cluster if e.is_a?(SchedulerUnavailableError)
        []
      end
      # A scheduler that just timed out is not waited on a second time.
      chosen.each { |c| result.now[c.id.to_s] = down.include?(c) ? nil : in_queue(c, user) } if queue
      choose(groups.select(&:eligible?), result)
    end

    # The user's jobs the scheduler holds now that have not finished, from
    # the same list list_jobs reads; nil when the queue can't be read.
    def in_queue(cluster, user)
      jobs = Handlers.with_adapter(cluster, 'list jobs') { cluster.job_adapter.info_where_owner(user) }
      jobs.reject { |job| job.status.completed? }
    rescue Error
      nil
    end

    # The days a caller asked for, as a whole number within the limits;
    # the default for nothing given.
    def check_days(days)
      return Jobs::HISTORY_DAYS if days.nil? || days.to_s.strip.empty?

      days = Integer(days.to_s, 10)
      raise ValidationError, "days must be between 1 and #{MAX_DAYS}" unless days.between?(1, MAX_DAYS)

      days
    rescue ArgumentError, TypeError, EncodingError
      raise ValidationError, 'days must be a whole number'
    end

    # A cluster named is looked at whatever its scheduler, and says when it
    # keeps no Slurm history; otherwise only Slurm clusters are, since no
    # other scheduler here records what a job used.
    def targets(clusters, cluster_id)
      return [Clusters.get(clusters: clusters, id: cluster_id)] if cluster_id

      Clusters.list(clusters: clusters).select { |cluster| OodApi::Tools::Efficiency.slurm?(cluster) }
    end

    # The cluster's groups of the user's own finished jobs, from the most
    # recently submitted `check_max_jobs`.
    def look_at(cluster, user, days, include_sessions, result)
      raise NotSupportedError, 'not Slurm' unless OodApi::Tools::Efficiency.slurm?(cluster)

      ids, total = recent_ids(cluster, user, days)
      order = ids.each_with_index.to_h
      judged = OodApi::Tools::Efficiency.judge(cluster, ids, user: user)
      # Only once the jobs were looked at, so a cluster skipped after its
      # job list isn't also said to be capped.
      result.capped[cluster.id.to_s] = total if total > ids.size
      result.clusters << cluster.id.to_s
      result.looked_at += judged.size
      runs = judged.sort_by { |id, _| order[id] }.map(&:last)
      groups(cluster, include_sessions ? runs : without_sessions(runs, result), order)
    end

    def without_sessions(runs, result)
      sessions, runs = runs.partition { |run| run.usage.interactive }
      result.sessions_left_out += sessions.size
      runs
    end

    # The most recent `check_max_jobs` ids, and how many there were.
    def recent_ids(cluster, user, days)
      ids = SlurmCommand.recent_job_ids(Handlers.job_adapter(cluster), user, days)
      [ids.first(OodApi::EfficiencySettings.for(cluster.id).check_max_jobs), ids.size]
    end

    # Repeats of the same job: the same name, partition and cores, whatever
    # memory each asked for.
    def groups(cluster, runs, order)
      runs.group_by { |run| [run.usage.name, run.usage.partition, run.usage.cores_asked] }.map do |_, members|
        Group.new(cluster, members, order[members.first.usage.id])
      end
    end

    def choose(groups, result)
      failures, others = groups.sort_by(&:rank).partition(&:failed?)
      shown = failures.first(MAX_FAILURE_ITEMS)
      shown += others.first(MAX_ITEMS - shown.size)
      result.items = shown.map(&:item)
      result.left_out = groups.size - shown.size
      result
    end

    # One job's runs, most recently submitted first, and what is worth
    # saying about them together.
    class Group
      # What a plain finding's unused total is held to, by the setting.
      FLOORS = { core_hours: :check_core_hours, gpu_hours: :check_gpu_hours,
                 memory_gb_hours: :check_memory_gb_hours }.freeze

      attr_reader :runs

      # @param runs [Array<OodApi::Tools::Efficiency::Judged>]
      # @param recency [Integer] where its latest run is in the job list, 0 the latest
      def initialize(cluster, runs, recency)
        @cluster = cluster
        @runs = runs
        @recency = recency
        @rules = OodApi::EfficiencySettings.for(cluster.id, runs.first.usage.partition)
      end

      def item
        { cluster_id: @cluster.id.to_s, job_name: runs.first.usage.name, job_ids: runs.map { |run| run.usage.id },
          runs: runs.size, failed_ids: failed_runs.map { |run| run.usage.id }, findings: findings }
      end

      def findings
        @findings ||= failure_findings + next_time_findings
      end

      def eligible?
        findings.any?
      end

      # A failure a later run got through ranks with the rest when it has no
      # request to change, since there is nothing left to fix.
      def failed?
        failure_findings.any? { |finding| finding.rule != 'failed' || !fixed_since? }
      end

      # Failures by the work lost, then how many runs failed; the rest by
      # what was left unused, a group with only a shorter time limit to
      # suggest last in its tier; the most recent first among equals.
      def rank
        return [0, -work_lost, -failed_runs.size, @recency] if failed?

        tier = findings.first.strength == :strong ? 1 : 2
        time_only = findings.all? { |finding| finding.rule == 'time_unused' } ? 1 : 0
        [tier, time_only, -billing_hours, @recency]
      end

      private

      # Runs that ended on a failure. A run that completed though a step ran
      # out of memory didn't fail, but still gives the group its finding.
      def failed_runs
        @failed_runs ||= with_failure.reject { |run| run.usage.completed }
      end

      def with_failure
        @with_failure ||= runs.select { |run| run.findings.any?(&:failure) }
      end

      def completed_runs
        @completed_runs ||= runs.select { |run| run.usage.completed }
      end

      # Completed runs with no failure in them, whose requests are known to
      # be enough.
      def clean_runs
        completed_runs - with_failure
      end

      # Billing × run hours over the failed runs, or core-hours where the
      # cluster doesn't bill.
      def work_lost
        failed_runs.sum do |run|
          used = run.usage
          (used.billing || used.cores_asked || 0) * used.run_seconds.to_f / 3600
        end
      end

      def billing_hours
        findings.map { |finding| finding.unused[:billing_hours].to_f }.max
      end

      # One finding a failure rule, from the most recent run it ended.
      def failure_findings
        @failure_findings ||= ['out_of_memory', 'out_of_time', 'failed'].filter_map do |rule|
          found = with_failure.lazy.filter_map { |run| run.findings.find { |finding| finding.rule == rule } }.first
          found && for_the_latest_run(found)
        end
      end

      def for_the_latest_run(found)
        if fixed_since?
          found.rule == 'failed' ? latest_completed(found) : for_next_time(found)
        else
          found.rule == 'out_of_memory' ? with_completed_requests(found) : found
        end
      end

      # The latest run, whatever its state, completed with no failure in it.
      def fixed_since?
        latest = runs.first
        latest.usage.completed && !with_failure.include?(latest)
      end

      # A failure a later run already got through is advice for next time:
      # what that run completed with, and a script edit rather than a resubmit.
      def for_next_time(finding)
        used = runs.first.usage
        time = finding.rule == 'out_of_time'
        run = used.interactive ? 'session' : 'run'
        step = "The latest #{run}#{time ? limit_setting(used) : memory_setting(used)}"
        step += if setting?(used, time) then " completed; #{ask_at_least(used)}"
                elsif used.interactive then ' completed; the setting it used is the one to keep.'
                else ' completed; the setting it used is the one to keep; ' \
                  'the script can be edited to make sure it asks for that.'
                end
        step += " #{Findings::EDIT_NOTE}" if setting?(used, time) && !used.interactive
        Findings::Finding.new(**finding.to_h, next_step: step, suggestion: latest_suggestion(used, time))
      end

      # A failure with no request to change: only that a later run got through.
      def latest_completed(finding)
        run = runs.first.usage.interactive ? 'session' : 'run'
        Findings::Finding.new(**finding.to_h, next_step: "The latest #{run} completed.")
      end

      def ask_at_least(used)
        return 'at least that should be asked for on the session form.' if used.interactive

        'the script should ask for at least that.'
      end

      def setting?(used, time)
        time ? used.limit_seconds : used.memory_per_node
      end

      # What the latest run asked for, in the form the job wrote it: never
      # less than that, and empty when it isn't known.
      def latest_suggestion(used, time)
        return {} unless setting?(used, time)
        return { time: Findings.clock(used.limit_seconds) } if time

        per_node = Findings.size(used.memory_per_node)
        per_cpu = per_unit(used, used.cores_asked)
        case used.memory_directive
        when 'mem-per-cpu' then per_cpu ? { mem_per_cpu: per_cpu } : {}
        when 'mem-per-gpu' then (per_gpu = per_unit(used, used.gpus)) ? { mem_per_gpu: per_gpu } : {}
        when nil then { mem: per_node, mem_per_cpu: per_cpu }.compact
        else { mem: per_node }
        end
      end

      def per_unit(used, count)
        return unless count.to_i.positive? && used.nodes.to_i.positive?

        Findings.memory_request(used.memory_per_node.to_f * used.nodes / count)
      end

      def memory_setting(used)
        used.memory_per_node ? ", at #{request_words(used)}," : ''
      end

      def limit_setting(used)
        used.limit_seconds ? ", with a #{Findings.limit_words(used.limit_seconds)} limit," : ''
      end

      # A copy of the finding, saying at what request the job got through,
      # which is the best guide to what it needs.
      def with_completed_requests(finding)
        sizes = clean_runs.map(&:usage).select(&:memory_per_node).sort_by(&:memory_per_node)
                          .map { |used| request_words(used) }.uniq
        return finding if sizes.empty?

        listed = sizes.size == 1 ? sizes.first : "#{sizes[0..-2].join(', ')} and #{sizes.last}"
        Findings::Finding.new(**finding.to_h, next_step: before_offer(finding.next_step,
                                                                      "The runs at #{listed} completed."))
      end

      # The sentence about the fix stays last.
      def before_offer(next_step, sentence)
        at = next_step.index(FIX_SENTENCE)
        at ? "#{next_step[0...at]} #{sentence}#{next_step[at..]}" : "#{next_step} #{sentence}"
      end

      # The request in the form the job wrote it.
      def request_words(used)
        per_node = used.memory_per_node
        unit, count = { 'mem-per-cpu' => ['CPU', used.cores_asked], 'mem-per-gpu' => ['GPU', used.gpus] }
                      .fetch(used.memory_directive, [nil, nil])
        if unit && count.to_i.positive? && used.nodes.to_i.positive?
          "#{Findings.size(per_node.to_f * used.nodes / count)} per #{unit}"
        elsif used.nodes.to_i > 1 then "#{Findings.size(per_node)} per node"
        else
          Findings.size(per_node)
        end
      end

      # The rules worked out once for the group's completed runs, so the
      # suggestion fits every one of them, and kept when they are clear
      # waste, add up, or keep happening. A job that has run out of memory
      # or time isn't told to ask for less of it.
      def next_time_findings
        return [] if completed_runs.empty?

        found = Findings.for(group_usage, rules: @rules).reject(&:failure)
        found = found.reject { |finding| finding.rule == 'memory_unused' } if ran_out_of?('out_of_memory')
        found = found.reject { |finding| finding.rule == 'time_unused' } if ran_out_of?('out_of_time')
        found.filter_map { |finding| for_the_group(finding) }
      end

      # A copy of the finding with what was unused summed over the runs
      # that had it, or nil when that isn't worth saying.
      def for_the_group(finding)
        with = completed_runs.filter_map { |run| run.findings.find { |own| own.rule == finding.rule } }
        summed = Findings::Finding.new(**finding.to_h, unused: summed_unused(with))
        summed if worth_saying?(summed, with.size)
      end

      def ran_out_of?(rule)
        runs.any? { |run| run.findings.any? { |finding| finding.rule == rule } }
      end

      # The group as one job: the longest run for run time and limit; the
      # largest memory peak among the runs; and the latest run's request and
      # limit, which a change starts from. A peak from any run that isn't the
      # job's whole figure makes the group's untrustworthy too. CPU, GPU and
      # idle nodes are taken from the runs that used them best, so the group
      # gets a CPU, GPU or did-not-run finding only when even its best run
      # would, and one stalled run doesn't condemn forty busy ones.
      def group_usage
        longest = completed_runs.max_by { |run| run.usage.run_seconds.to_i }.usage
        latest = completed_runs.first.usage
        trusted = completed_runs.all? { |run| run.usage.memory_trusted }
        JobUsage.new(**longest.to_h,
                     memory_peak: largest(:memory_peak), memory_peak_node: largest(:memory_peak_node),
                     memory_peak_cpu: largest(:memory_peak_cpu),
                     memory_trusted: trusted,
                     memory_note: trusted ? nil : completed_runs.filter_map { |run| run.usage.memory_note }.first,
                     memory_requested: latest.memory_requested, memory_per_node: latest.memory_per_node,
                     memory_directive: latest.memory_directive, limit_seconds: latest.limit_seconds,
                     billing: latest.billing, **busiest_figures(longest))
      end

      # The busiest run's CPU use, its CPU time scaled to the longest run's
      # run time so the evidence's CPU time, cores and run time agree; the
      # most-used GPU run's GPU figures; and the run with the fewest idle
      # nodes. A figure no run recorded stays the longest run's.
      def busiest_figures(longest)
        used = completed_runs.map(&:usage)
        gpu = used.select(&:gpu_percent).max_by(&:gpu_percent)
        figures = used.min_by { |run| run.idle_nodes.to_i }.to_h.slice(:nodes, :idle_nodes)
        figures.merge!(gpu.to_h.slice(:gpus, :gpu_percent, :gpu_idle_count)) if gpu
        figures.merge(busiest_cpu(used, longest))
      end

      def busiest_cpu(used, longest)
        cpu = used.select(&:cpu_percent).max_by(&:cpu_percent)
        cpu ? { cpu_percent: cpu.cpu_percent, cpu_seconds: scaled_cpu_seconds(cpu, longest) } : {}
      end

      def scaled_cpu_seconds(busiest, longest)
        return busiest.cpu_seconds unless busiest.cpu_seconds && busiest.run_seconds.to_i.positive?

        busiest.cpu_seconds * longest.run_seconds.to_f / busiest.run_seconds
      end

      def largest(field)
        completed_runs.filter_map { |run| run.usage[field] }.max
      end

      def summed_unused(findings)
        findings.map(&:unused).each_with_object(Hash.new(0)) do |unused, sum|
          unused.each { |key, value| sum[key] += value }
        end.transform_values { |value| value.round(2) }
      end

      def worth_saying?(finding, runs_with_it)
        return true if finding.strength == :strong
        return true if runs_with_it >= @rules.check_repeat_jobs

        FLOORS.any? { |key, floor| finding.unused[key].to_f >= @rules[floor] }
      end
    end
  end
end
