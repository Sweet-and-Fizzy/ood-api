# frozen_string_literal: true

require 'set'
require_relative 'base'
require_relative 'files'
require_relative '../../lib/site_clusters'
require_relative '../handlers/clusters'
require_relative '../handlers/findings'
require_relative '../handlers/job_usage'
require_relative '../handlers/jobs'
require_relative '../handlers/sessions'
require_relative '../handlers/slurm_command'
require_relative '../../lib/efficiency_settings'
require_relative '../../lib/log'

module OodApi
  module Tools
    # What the user's own finished jobs used against what they asked for,
    # and the findings on it, as the job tools write them. Only Slurm keeps
    # the figures, and only the user's own jobs are looked at: no script is
    # read and no sacct call made for anyone else's.
    module Efficiency
      NOT_YET = "What it used isn't recorded yet. It should be recorded within a minute."

      # A job's usage and the findings on it.
      Judged = Struct.new(:usage, :findings)

      module_function

      def slurm?(cluster)
        cluster.job_config&.dig(:adapter).to_s == 'slurm'
      end

      # The ids of the finished jobs among `jobs` that `user` owns.
      def own_finished_ids(jobs, user)
        return [] if user.to_s.empty?

        jobs.select { |job| job.status.completed? && job.job_owner.to_s == user.to_s }.map { |job| job.id.to_s }
      end

      # One sacct look at all of `job_ids`, then the findings on each job it
      # knows. A job sacct gives another owner for is left out too.
      #
      # @param error_tails [Hash{String => String}] the end of a job's error file, by id
      # @return [Hash{String => Judged}]
      def judge(cluster, job_ids, user:, error_tails: {})
        return {} if job_ids.empty?

        usage = Handlers::Jobs.usage_for(cluster, job_ids, interactive_ids: interactive_ids(cluster.id), user: user)
        limits = PartitionLimits.new(cluster)
        usage.each_with_object({}) do |(id, used), judged|
          next unless used.owner.to_s == user.to_s

          judged[id] = Judged.new(used, findings(cluster, used, limits, error_tails[id]))
        end
      end

      # The partition's limits matter only to a finding that suggests a
      # request, so they are looked up only for a job that has one: MaxTime
      # for out of time, MaxMemPerCPU and the node's memory (which may cost a
      # sinfo call) for out of memory.
      def findings(cluster, usage, limits, error_tail)
        rules = OodApi::EfficiencySettings.for(cluster.id, usage.partition)
        found = Handlers::Findings.for(usage, rules: rules, error_tail: error_tail)
        rules_found = found.map(&:rule)
        return found unless rules_found.include?('out_of_memory') || rules_found.include?('out_of_time')

        partition = usage.partition
        memory = rules_found.include?('out_of_memory')
        Handlers::Findings.for(usage, rules: rules, error_tail: error_tail, max_time: limits.max_time(partition),
                                      node_memory_mb: (limits.node_memory_mb(partition) if memory),
                                      max_mem_per_cpu: (limits.max_mem_per_cpu(partition) if memory))
      end

      # Job ids of the Dashboard's sessions on this cluster, from its own
      # records only: the scheduler is not asked. Anything unreadable means
      # no sessions are known, and jobs are judged on their names alone.
      #
      # @return [Set<String>]
      def interactive_ids(cluster_id)
        Handlers::Sessions.records.each_with_object(Set.new) do |record, ids|
          job_id = record['job_id'].to_s
          ids << job_id if record['cluster_id'].to_s == cluster_id.to_s && !job_id.empty?
        end
      rescue StandardError
        Set.new
      end

      # What the job used, a line each for cores, memory, time and, when it
      # had any, GPUs. Plain words first, then the exact figures.
      def usage_lines(usage)
        [cores_line(usage), memory_line(usage), time_line(usage), gpu_line(usage)].compact
      end

      def cores_line(usage)
        asked = usage.cores_asked
        return "Cores: asked for #{asked ? plural(asked, 'core') : 'not recorded'}; CPU time not recorded" \
          unless asked && usage.cpu_percent

        used = asked * usage.cpu_percent / 100
        words = used < 0.5 ? 'almost none' : "about #{used.round}"
        "Cores: used #{words} of the #{plural(asked, 'core')} it asked for " \
          "(CPU efficiency #{Handlers::Findings.percent(usage.cpu_percent)})"
      end

      # On several nodes, the busiest node against the request per node,
      # which is what the job could have run out of. sacct's figure on
      # several nodes, or for a step of several tasks, isn't the job's, and
      # says so.
      def memory_line(usage)
        peak, asked, per_node = memory_figures(usage)
        used = peak ? "#{size(peak)}#{MEMORY_NOTES[usage.memory_note]}" : 'not recorded'
        used += ' on its busiest node,' if per_node
        share = peak && asked ? " (#{Handlers::Findings.rough_percent(peak * 100.0 / asked)})" : ''
        "Memory: most used #{used} of #{asked ? size(asked) : 'not recorded'} requested#{' per node' if per_node}" \
          "#{share}, from #{usage.source}"
      end

      # [peak, request, whether they are one node's]
      def memory_figures(usage)
        if usage.nodes.to_i > 1 && usage.memory_note.nil? && usage.memory_peak_node && usage.memory_per_node
          [usage.memory_peak_node, usage.memory_per_node, true]
        else
          [usage.memory_peak, usage.memory_requested, false]
        end
      end

      MEMORY_NOTES = { 'one task' => " (one task's peak)", 'estimate' => ' (an estimate)' }.freeze

      def time_line(usage)
        run = usage.run_seconds
        return 'Time: run time not recorded' unless run

        limit = usage.limit_seconds
        return "Time: ran #{short_time(run)}; no time limit" if usage.limit_unlimited
        return "Time: ran #{short_time(run)}; time limit not recorded" unless limit&.positive?

        "Time: ran #{short_time(run)} of a #{short_time(limit)} limit " \
          "(#{Handlers::Findings.rough_percent(run * 100.0 / limit)})"
      end

      # sacct alone never measures a GPU; Jobstats does, when it ran.
      def gpu_line(usage)
        gpus = usage.gpus.to_i
        return nil unless gpus.positive?

        if usage.gpu_percent
          "GPUs: #{gpus}, utilization #{Handlers::Findings.percent(usage.gpu_percent)} (from #{usage.source})"
        elsif usage.source == 'Jobstats'
          "GPUs: #{gpus}, utilization not recorded"
        else
          "GPUs: #{gpus}, utilization not measured on this cluster"
        end
      end

      # A bullet a finding, under a header only when there is one: what it
      # found in plain words, the figures, what to do, then the rule and
      # where the numbers came from.
      def finding_lines(findings)
        return [] if findings.empty?

        ['Findings:', *findings.map { |finding| finding_line(finding) }]
      end

      # The bullet opens with what was found in plain words. Strength only
      # orders the findings, and the rule's name stays out of the text:
      # written beside them, the model turned both into headings such as
      # "Out of Memory (Strong)".
      def finding_line(finding)
        rule = finding.rule_text.to_s.sub(/\A[^:]*:\s*/, '')
        parts = [finding.summary, finding.evidence, finding.next_step, "Rule: #{rule}",
                 "Numbers from #{finding.source}."]
        "- #{parts.compact.join(' ')}"
      end

      # A finding in a few words, for list_historic_jobs' one line a job.
      LIST_WORDS = {
        'out_of_memory' => 'ran out of memory',
        'out_of_time'   => 'ran out of time',
        'failed'        => 'failed',
        'did_not_run'   => 'did almost no work',
        'cores_unused'  => 'used fewer cores than it asked for',
        'gpu_unused'    => "held a GPU it didn't use",
        'memory_unused' => 'used much less memory than it asked for',
        'time_unused'   => 'used much less time than its limit',
        'idle_session'  => 'sat mostly idle as an interactive session'
      }.freeze

      # What list_historic_jobs adds to a job's line: its first finding.
      def list_note(judged)
        first = judged&.findings&.first
        first ? " finding: #{LIST_WORDS.fetch(first.rule, 'details in get_job')}" : ''
      end

      # The line after the list, once any job was judged.
      def list_summary(judged)
        return nil if judged.empty?

        checked = judged.size
        flagged = judged.count { |_id, job| job.findings.any? }
        jobs = "finished #{checked == 1 ? 'job' : 'jobs'} checked"
        return "None of the #{checked} #{jobs} has findings." if flagged.zero?

        "#{flagged} of the #{checked} #{jobs} #{flagged == 1 ? 'has' : 'have'} findings; " \
          'get_job on one gives what it used and what to change.'
      end

      # Usage is an addition to an answer, so a failure here leaves the rest
      # of the answer as it was, with a line in the PUN log.
      def safely(fallback)
        yield
      rescue StandardError => e
        OodApi::Log.line("op=efficiency status=error error=#{e.class}")
        fallback
      end

      # 6m 20s, 30m, 2h, 1h 5m.
      def short_time(seconds)
        hours, rest = seconds.to_i.divmod(3600)
        parts = [[hours, 'h'], [rest / 60, 'm'], [rest % 60, 's']].reject { |count, _| count.zero? }
        parts.empty? ? '0s' : parts.map(&:join).join(' ')
      end

      def size(bytes)
        Handlers::Findings.size(bytes)
      end

      def plural(count, word)
        Handlers::Findings.plural(count, word)
      end

      # What a partition limits a job to: the most memory a node can give, the
      # longest time limit, the most memory per CPU. Each partition's
      # scontrol limits are looked up at most once in one answer.
      class PartitionLimits
        # A MaxTime in minutes, minutes:seconds, hours:minutes:seconds,
        # days-hours, days-hours:minutes or days-hours:minutes:seconds.
        TIME = /\A(?:(?<days>\d+)-(?<h>\d+)(?::(?<m>\d+)(?::(?<s>\d+))?)?|(?<a>\d+)(?::(?<b>\d+)(?::(?<c>\d+))?)?)\z/

        def initialize(cluster)
          @cluster = cluster
          @found = {}
        end

        # In MB: the partition's MaxMemPerNode when it sets one, otherwise its
        # smallest node.
        def node_memory_mb(partition)
          return @found[partition] if @found.key?(partition)

          @found[partition] = megabytes(partition, 'MaxMemPerNode') ||
                              Handlers::SlurmCommand.node_memory_mb(Handlers.job_adapter(@cluster), partition)
        end

        # In seconds; nil for UNLIMITED or a value not understood.
        def max_time(partition)
          seconds(limit(partition, 'MaxTime'))
        end

        # In bytes; nil when the partition sets none.
        def max_mem_per_cpu(partition)
          megabytes(partition, 'MaxMemPerCPU')&.*(1024**2)
        end

        # A count limit such as MaxNodes or MaxCPUsPerNode; nil when the
        # partition sets none.
        def count(partition, key)
          megabytes(partition, key)
        end

        # In MB: the partition's MaxMemPerNode when it sets one, otherwise
        # its largest node, the most any job there can have on a node.
        def most_node_memory_mb(partition)
          megabytes(partition, 'MaxMemPerNode') ||
            Handlers::SlurmCommand.largest_node_memory_mb(Handlers.job_adapter(@cluster), partition)
        end

        private

        def limit(partition, key)
          @limits ||= Handlers::Clusters.partition_limits(@cluster)
          @limits.dig(partition.to_s, key).to_s
        end

        # Slurm writes UNLIMITED, or 0, for a limit it doesn't apply.
        def megabytes(partition, key)
          value = limit(partition, key)
          value.match?(/\A\d+\z/) && value.to_i.positive? ? value.to_i : nil
        end

        def seconds(text)
          match = TIME.match(text)
          return unless match

          parts = match[:days] ? match.values_at(:days, :h, :m, :s) : [nil, *match.values_at(:a, :b, :c)]
          # Days-hours counts hours; a bare number or hours-less pair counts minutes.
          units = match[:days] || match[:c] ? [86_400, 3600, 60, 1] : [0, 60, 1, 0]
          total = parts.zip(units).sum { |part, unit| part.to_i * unit }
          total.positive? ? total : nil
        end
      end
    end

    # MCP tool: the few things most worth changing across the user's recent
    # finished jobs.
    class CheckMyJobsTool < Base
      tool_name 'check_my_jobs'
      annotations(read_only_hint: true, destructive_hint: false, idempotent_hint: true, open_world_hint: false)
      description "Look over the user's finished jobs from the last few days and report the few things most " \
                  'worth changing: jobs that failed, and resources asked for but unused, with ' \
                  'the suggested change, and then the jobs still queued or running. Read-only. Use it when the ' \
                  "user asks how their jobs are doing or doesn't know what to ask. When a finding says a " \
                  'resubmit with a change is the next step, or that the script can be edited, and resubmit_job, ' \
                  'submit_job or the file tools are offered, say in one sentence that you can do it; when the user ' \
                  'agrees, call them, which show an approval card; resubmit_job reruns a finished job with only ' \
                  'that change. Sessions are never resubmitted or edited.'
      input_schema({
        type:       'object',
        properties: {
          cluster_id:       { type:        'string',
                              description: 'Cluster identifier; every cluster the user can see when left out' },
          days:             { type: 'integer', minimum: 1, maximum: 30,
                              description: 'How many days back to look, counting from now (default 7)' },
          include_sessions: { type:        'boolean',
                              description: 'Look at interactive sessions too (default false)' }
        }
      })

      def self.run(cluster_id: nil, days: nil, include_sessions: false, **_params)
        # The handler builds on Efficiency, so it is loaded once this file is.
        require_relative '../handlers/check_my_jobs'
        result = audited('check_my_jobs', cluster: cluster_id) do
          Handlers::CheckMyJobs.run(clusters: SiteClusters.all, cluster_id: cluster_id, user: scheduler_user,
                                    days: days, include_sessions: include_sessions == true, queue: true)
        end
        text_response(answer(result, result.days))
      end

      def self.answer(result, days)
        where = result.clusters.empty? ? '' : " on #{result.clusters.join(', ')}"
        opening = "Looked at #{Handlers::Findings.plural(result.looked_at, 'finished job')}#{where} over the last " \
                  "#{Handlers::Findings.plural(days, 'day')}."
        notes = [opening, *capped_lines(result), *skipped_line(result), *sessions_line(result)]
        return [[*notes, nothing(result)].join("\n"), *now_lines(result)].join("\n\n") if result.items.empty?

        blocks = result.items.map { |item| item_lines(item).join("\n") }
        [notes.join("\n"), *blocks, closing(result), *now_lines(result)].join("\n\n")
      end

      NOW_SHOWN = 5

      # What the scheduler holds now, so a question about how the jobs are
      # doing hears about the ones still to finish.
      def self.now_lines(result)
        now = result.now.to_h
        return [] if now.empty?

        idle, busy = now.partition { |_, jobs| jobs&.empty? }
        lines = busy.map { |cluster, jobs| cluster_now(cluster, jobs) }
        lines.unshift("Now: nothing queued or running on #{idle.map(&:first).join(', ')}.") unless idle.empty?
        [lines.join("\n")]
      end

      def self.cluster_now(cluster, jobs)
        return "Now on #{cluster}: the queue could not be read." unless jobs

        queue_line(cluster, jobs)
      end

      def self.queue_line(cluster, jobs)
        clock = Time.now
        # Running jobs first, as squeue orders by partition before state.
        first = jobs.each_with_index.sort_by { |job, i| [job.status.running? || job.status.suspended? ? 0 : 1, i] }
        shown = first.first(NOW_SHOWN).map do |job, _|
          timing = Handlers::JobDetails.timing_text(job, clock)
          "#{McpText.line(now_id(job))} (#{McpText.line(job.job_name || 'unnamed')}) " \
            "#{now_status(job)}#{", #{timing}" if timing}"
        end
        more = jobs.size - shown.size
        tail = more.positive? ? "; and #{more} more, which list_jobs lists" : ''
        "Now on #{cluster}: #{shown.join('; ')}#{tail}."
      end

      # A pending array is one row, which its range names, as 4300100_[1-100].
      def self.now_id(job)
        task = job.native.is_a?(Hash) ? job.native[:array_job_task_id].to_s : ''
        task.include?('_') ? task : job.id.to_s
      end

      def self.now_status(job)
        if job.status.running? then 'running'
        elsif job.status.queued_held? then 'held'
        elsif job.status.queued? then 'waiting'
        else job.status.to_s
        end
      end

      def self.nothing(result)
        result.looked_at.zero? ? 'There were no finished jobs to look at.' : 'Nothing in them stands out to change.'
      end

      def self.capped_lines(result)
        result.capped.map do |cluster, total|
          most = OodApi::EfficiencySettings.for(cluster).check_max_jobs
          "On #{cluster} it looked at the #{most} most recent of #{total}."
        end
      end

      def self.skipped_line(result)
        result.skipped.empty? ? [] : ["Not looked at: #{result.skipped.join('; ')}."]
      end

      def self.sessions_line(result)
        count = result.sessions_left_out
        return [] unless count.positive?

        ["#{Handlers::Findings.plural(count, 'interactive session')} left out; include_sessions looks at them too."]
      end

      def self.item_lines(item)
        runs = item[:runs]
        header = "#{Handlers::Findings.plural(runs, 'run')} of #{item[:job_name]} on #{item[:cluster_id]} " \
                 "(#{runs == 1 ? 'job' : 'jobs'} #{item[:job_ids].join(', ')})"
        failed = item[:failed_ids]
        failed_line = if runs > 1 && failed.size == runs then 'All of them failed.'
                      elsif runs > 1 && failed.any? then "#{failed.size} of them failed: #{failed.join(', ')}."
                      end
        [header, failed_line, *Efficiency.finding_lines(item[:findings])].compact
      end

      def self.closing(result)
        more = result.left_out
        left = if more.positive?
                 "#{more} more #{more == 1 ? 'group' : 'groups'} of similar runs (same name, partition and cores) " \
                   "#{more == 1 ? 'has' : 'have'} findings not shown here. "
               end
        "#{left}get_job gives the detail for one job."
      end
    end
  end
end
