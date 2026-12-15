# frozen_string_literal: true

require 'securerandom'
require_relative 'base'
require_relative '../../lib/site_clusters'
require_relative '../handlers/jobs'
require_relative '../handlers/job_details'
require_relative '../handlers/job_check'
require_relative '../handlers/reservations'
require_relative 'efficiency'

module OodApi
  module Tools
    # MCP tool: list the user's active jobs on a cluster.
    class ListJobsTool < Base
      tool_name 'list_jobs'
      annotations(read_only_hint: true, destructive_hint: false, idempotent_hint: true, open_world_hint: false)
      description 'List the current user\'s jobs on a cluster that are queued, held or running, and those ' \
                  'that ended in the last few minutes, with why each waiting job is waiting, when the ' \
                  'scheduler expects it to start, and when each finished job ended'
      input_schema({
        type:       'object',
        properties: {
          cluster_id: { type: 'string', description: 'Cluster identifier' }
        },
        required:   ['cluster_id']
      })

      def self.run(cluster_id:, **_params)
        jobs, _cluster = audited('list_jobs', cluster: cluster_id) do
          Handlers::Jobs.list(
            clusters:   SiteClusters.all,
            cluster_id: cluster_id,
            user:       scheduler_user
          )
        end
        now = Time.now
        if jobs.empty?
          text = "No jobs found on cluster #{cluster_id} for user #{current_user}.#{history_hint(cluster_id)}"
        else
          lines = jobs.map do |j|
            timing = Handlers::JobDetails.timing_text(j, now)
            "- #{j.id}: #{j.job_name || '(unnamed)'} [#{status_text(j)}] queue=#{j.queue_name}" \
              "#{" #{timing}" if timing}"
          end
          text = "Found #{jobs.size} job(s) on #{cluster_id}:\n#{lines.join("\n")}\nChecked at: #{Handlers::JobDetails.clock_text(now)}"
        end
        text_response(text)
      end

      # Slurm's queue holds a finished job for only a few minutes, so an
      # empty list says nothing about jobs that ran earlier. Job history is
      # read from Slurm's accounting only.
      def self.history_hint(cluster_id)
        return '' unless enabled?('list_historic_jobs')

        cluster = SiteClusters.all.find { |c| c.id.to_s == cluster_id.to_s }
        return '' unless cluster&.job_config&.dig(:adapter).to_s == 'slurm'

        ' The queue lists only jobs that are waiting, running or ended in the last few minutes; ' \
          'if the cluster keeps job accounting, jobs that finished earlier are in list_historic_jobs.'
      end

      # A finished job's portable status is "completed" whether it succeeded,
      # failed, timed out or ran out of memory, so the scheduler's own word
      # follows it.
      def self.status_text(job)
        Handlers::JobDetails.status_text(job.status, job.native.is_a?(Hash) ? job.native[:state] : nil)
      end
    end

    # MCP tool: describe one job.
    class GetJobTool < Base
      tool_name 'get_job'
      annotations(read_only_hint: true, destructive_hint: false, idempotent_hint: true, open_world_hint: false)
      description 'Get details for a specific job on a cluster: its status and the scheduler\'s own state, ' \
                  'why it ended or is waiting, on Slurm the reservation holding a waiting job back, its working ' \
                  'directory and script, and, on Slurm, the files ' \
                  'its output and errors were written to, with their last lines for a job that is running ' \
                  'or suspended (its progress so far) or failed, and, for the user\'s own finished jobs, what ' \
                  'they used against what they asked for, with suggested changes. When a finding says a resubmit ' \
                  'with a change is the next step, or that the script can be edited, and resubmit_job, submit_job or ' \
                  'the file tools are offered, say in one sentence that you can do it; when the user agrees, call ' \
                  'them, which show an approval card; resubmit_job reruns a finished job with only that change. ' \
                  'Sessions are never resubmitted or edited. brief gives only the ' \
                  'summary, without the files, reservations and findings'
      input_schema({
        type:       'object',
        properties: {
          cluster_id: { type: 'string', description: 'Cluster identifier' },
          job_id:     { type: 'string', description: 'Job identifier' },
          brief:      { type: 'boolean', description: 'Only the summary, which is quicker (default false)' }
        },
        required:   ['cluster_id', 'job_id']
      })

      def self.run(cluster_id:, job_id:, brief: false, **_params)
        job, cluster = audited('get_job', cluster: cluster_id,
                                          job_id:  job_id) do
          Handlers::Jobs.get(
            clusters:   SiteClusters.all,
            cluster_id: cluster_id,
            job_id:     job_id
          )
        end
        own = Handlers::JobDetails.own?(job)
        details = Handlers::JobDetails.of(job, cluster.job_config[:adapter], read_files: own && !brief)
        return facts_response(describe(job, cluster, details), job) if brief

        tails = {}
        gone = []
        output = own ? recent_output(job, details, tails, gone) : [not_read_line(job)]
        rows = [describe(job, cluster, details, gone), *reservation_lines(job, cluster),
                *usage_lines(job, cluster, tails[details[:error_path]])]
        facts_response([rows.join("\n"), *output].join("\n\n"), job)
      end

      def self.facts_response(text, job)
        MCP::Tool::Response.new([{ type: 'text', text: text }], structured_content: facts(job))
      end

      # The job's state and size as data, for a client that shows them
      # without reading the text. Nodes and GPUs are the job's totals, from
      # its trackable resources (the controller's, or accounting's ReqTRES
      # for a finished job), which count a GPU request however it was made.
      # A count the scheduler doesn't give is nil.
      TRES_GPUS = %r{(?:\A|,)gres/gpu=(\d+)(?:,|\z)}
      TRES_NODES = /(?:\A|,)node=(\d+)(?:,|\z)/

      def self.facts(job)
        native = job.native.is_a?(Hash) ? job.native : {}
        waiting = job.status.queued? || job.status.queued_held?
        nodes, gpus = sizes(job, native)
        { name: Handlers::JobDetails.value(job.job_name), state: job.status.to_s,
          native_state: Handlers::JobDetails.value(native[:state]),
          elapsed_seconds: (count(job.wallclock_time) unless waiting), nodes: nodes, cpus: count(job.procs),
          gpus: gpus, array: array?(job, native) }
      end

      # Without the resources listed, squeue's per-node GPU request times
      # the nodes.
      def self.sizes(job, native)
        tres = (native[:tres] || native[:gres]).to_s
        nodes = count(tres[TRES_NODES, 1]) || count(job.allocated_nodes&.size)
        return [nodes, count(tres[TRES_GPUS, 1])] if tres.include?('=')

        per_node = count(job.gpus)
        [nodes, per_node && (per_node * (nodes || 1))]
      end

      def self.array?(job, native)
        !Handlers::JobDetails.value(native[:array_task_id]).nil? || job.id.to_s.include?('_')
      end

      # A count the scheduler gave, or nil for none.
      def self.count(value)
        value.to_i if value.to_i.positive?
      end

      # The reservation a waiting Slurm job's reason points at, when it is
      # one that affects everyone or names the job's account or user.
      def self.reservation_lines(job, cluster, now = Time.now)
        Handlers::Reservations.in_the_way(cluster, job, now).map { |found| reservation_text(found, now) }
      end

      def self.reservation_text(found, now)
        named = "Reservation in the way: #{found.name}#{' (maintenance)' if found.maintenance}"
        ending = found.end_time ? " until #{Handlers::JobDetails.clock_text(found.end_time)}" : ''
        return "#{named}, in place now#{ending}." if found.start_time <= now

        text = "#{named}, from #{Handlers::JobDetails.when_text(found.start_time, now)}#{ending}."
        return text unless found.fits_within

        "#{text} A job that starts within 5 minutes with a time limit of at most " \
          "#{Handlers::JobDetails.span(found.fits_within)} (--time=#{slurm_limit(found.fits_within)}) would end " \
          'before it begins.'
      end

      # Seconds as Slurm's days-hours:minutes.
      def self.slurm_limit(seconds)
        minutes = seconds / 60
        hours, minutes = minutes.divmod(60)
        days, hours = hours.divmod(24)
        format('%<d>d-%<h>02d:%<m>02d', d: days, h: hours, m: minutes)
      end

      def self.not_read_line(job)
        owner = job.job_owner.to_s.empty? ? 'another user' : job.job_owner
        "This job belongs to #{owner}, so its script and output files aren't read."
      end

      # What the user's own finished job used and what to change, after its
      # rows. The error file's end, already read for a failed job, can show a
      # memory kill Slurm didn't record in the job's state.
      def self.usage_lines(job, cluster, error_tail)
        user = scheduler_user
        return [] unless Efficiency.slurm?(cluster) && Efficiency.own_finished_ids([job], user).any?

        Efficiency.safely([]) do
          id = job.id.to_s
          judged = Efficiency.judge(cluster, [id], user: user, error_tails: { id => error_tail })[id]
          next [Efficiency::NOT_YET] unless judged

          Efficiency.usage_lines(judged.usage) + Efficiency.finding_lines(judged.findings)
        end
      end

      # The last lines of a job's output and error files: for a running or
      # suspended job, where it has got to, which its time used and limit
      # alone can't say; for one that ended without succeeding, the cause,
      # usually there, where the scheduler's own reason can mislead (Slurm
      # reports a job killed for using too much memory by some sites'
      # settings as JobLaunchFailure). A running job's path still holding a
      # pattern this can't fill in (%N, %t) is left out, not reported missing;
      # a literal % in a filename, written %% in the script, is kept.
      # Each tail read is kept in `tails` by its path, and the path of a
      # finished job's file that isn't there goes in `gone`.
      def self.recent_output(job, details, tails = {}, gone = [])
        going = going?(job)
        return [] unless going || failed?(job, details)

        paths = [[:output, details[:output_path]], [:error, details[:error_path]]].select(&:last)
        paths = paths.reject { |_kind, path| path.match?(/%\d*[A-Za-z]/) } if going
        paths.uniq(&:last).filter_map do |kind, path|
          file_tail_text(kind, path, going: going, tails: tails, gone: gone)
        end
      end

      def self.going?(job)
        job.status.running? || job.status.suspended?
      end

      def self.failed?(job, details)
        state = details[:native_state]
        job.status.completed? && state && state != 'completed'
      end

      # nil when a finished job's file isn't there, which its row says.
      def self.file_tail_text(kind, path, going: false, tails: {}, gone: [])
        tail = tails[path] = Handlers::JobDetails.file_tail(path)
        return "The #{kind} file is empty." if tail.strip.empty?

        # The marker carries a random tag, so text the job wrote can't close
        # it early and have what follows read as this tool's own words.
        tag = SecureRandom.hex(4)
        "Last lines of the #{kind} file, as the job wrote them, between the #{tag} markers:\n" \
          "--- start of #{kind} file text #{tag} ---\n#{tail.chomp}\n--- end of #{kind} file text #{tag} ---"
      rescue Handlers::NotFoundError
        if going
          "The #{kind} file is not on this host yet. The job may not have written it, or it may write it " \
            'somewhere only its compute node can see.'
        else
          gone << path
          nil
        end
      rescue Handlers::Error => e
        "The #{kind} file could not be read: #{e.message}."
      end

      # One line for each thing known about the job; unknown details are left out.
      # A file in `gone` is marked on its row.
      def self.describe(job, cluster, details, gone = [])
        rows = [
          ['Job', job.id], ['Cluster', cluster.id], ['Name', job.job_name || '(unnamed)'],
          ['Owner', job.job_owner], ['Status', job.status],
          ['Scheduler state', details[:native_state]], ['Reason', details[:reason]],
          ['Waits for', details[:dependency]], ['Exit', details[:exit]],
          ['Queue', job.queue_name], ['Resources', resources(job)], ['Memory requested', details[:memory]],
          ['Most memory used', details[:memory_used]],
          *times(job, details),
          ['Working directory', details[:work_dir]], ['Script', details[:script]],
          ['Output file', file_line(details, :output, gone)], ['Error file', file_line(details, :error, gone)]
        ]
        rows.to_h.compact.map { |label, value| "#{label}: #{value}" }.join("\n")
      end

      # What the job asked for, or holds once running: nodes, cores and GPUs,
      # leaving out any the scheduler gives no count for.
      # Slurm counts CPUs, which are hardware threads where a core has more
      # than one, and reports a GPU request per node.
      def self.resources(job)
        nodes = job.allocated_nodes&.size.to_i
        counts = [[nodes, 'node', ''], [job.procs, 'CPU', ''], [job.gpus, 'GPU', nodes > 1 ? ' per node' : '']]
        parts = counts.filter_map do |count, unit, per|
          "#{count.to_i} #{unit}#{'s' unless count.to_i == 1}#{per}" if count.to_i.positive?
        end
        parts.empty? ? nil : parts.join(', ')
      end

      # When it was submitted and started, for a pending job when the
      # scheduler expects it to start, for a finished one when it ended, and
      # how long it has run against its limit. Each time says how long ago or
      # how far ahead it is, and the time of the answer comes last. Every
      # time is written as a person reads it in this process's local time
      # zone, which a caller can set with TZ, naming the zone and, unless
      # it is UTC, its offset.
      def self.times(job, details, now = Time.now)
        stamp = ->(time) { time && Handlers::JobDetails.when_text(time, now) }
        [
          ['Submitted', stamp.call(job.submission_time) || 'N/A'],
          ['Started', stamp.call(started(job)) || 'N/A'],
          ['Expected start', stamp.call(details[:expected_start])],
          ['Ended', stamp.call(details[:ended])],
          [job.status.completed? ? 'Run time' : 'Run time so far',
           job.wallclock_time ? duration(job.wallclock_time) : 'N/A'],
          *limit_rows(job),
          ['Checked at', Handlers::JobDetails.clock_text(now)]
        ]
      end

      # A waiting job has not started. ood_core fills a waiting Slurm job's
      # dispatch time with the scheduler's estimate, which is given as the
      # expected start instead.
      def self.started(job)
        return nil if job.status.queued? || job.status.queued_held?

        job.dispatch_time
      end

      # The time limit and, while the job runs, the time left before it.
      def self.limit_rows(job)
        limit = job.wallclock_limit
        return [] unless limit&.positive?

        used = job.wallclock_time
        left = job.status.running? && used ? duration([limit - used, 0].max) : nil
        [['Time limit', duration(limit)], ['Time left', left]]
      end

      # Seconds as 1h 07m 14s.
      def self.duration(seconds)
        seconds = seconds.to_i
        hours, rest = seconds.divmod(3600)
        format('%<h>dh %<m>02dm %<s>02ds', h: hours, m: rest / 60, s: rest % 60)
      end

      def self.file_line(details, kind, gone = [])
        path = details[:"#{kind}_path"]
        path && "#{path} (#{details[:"#{kind}_source"]})#{', not found on this host' if gone.include?(path)}"
      end
    end

    # MCP tool: list the user's jobs from a cluster's job accounting.
    class ListHistoricJobsTool < Base
      tool_name 'list_historic_jobs'
      annotations(read_only_hint: true, destructive_hint: false, idempotent_hint: true, open_world_hint: false)
      description "List the user's jobs from a cluster's job accounting over the last few days, finished " \
                  "ones and any still queued or running, with each one's state in the scheduler's own words " \
                  '(such as OUT_OF_MEMORY or TIMEOUT), the memory it asked for and the most it used, how long ' \
                  'it ran and when it ended, where the scheduler reports them, and, for the user\'s own ' \
                  'finished jobs, what they used against what they asked for, with suggested changes. Needs ' \
                  'the cluster to keep job accounting.'
      input_schema({
        type:       'object',
        properties: {
          cluster_id: { type: 'string', description: 'Cluster identifier' },
          days:       { type: 'integer', minimum: 1, maximum: Handlers::Jobs::MAX_HISTORY_DAYS,
                        description: 'How many days back to look, counting from now ' \
                                     "(default #{Handlers::Jobs::HISTORY_DAYS})" }
        },
        required:   ['cluster_id']
      })

      def self.run(cluster_id:, days: nil, **_params)
        now = Time.now
        days = Handlers::Jobs.history_days(days)
        jobs, cluster, left_out, days_read = audited('list_historic_jobs', cluster: cluster_id) do
          Handlers::Jobs.historic(
            clusters:   SiteClusters.all,
            cluster_id: cluster_id,
            user:       scheduler_user,
            days:       days
          )
        end
        text_response(historic_text(jobs, cluster, days_read || days, now, left_out: left_out) +
                      days_read_note(days, days_read))
      rescue Handlers::NotSupportedError => e
        # A cluster that keeps no history is an answer, not a failure: the
        # assistant can say so and look elsewhere.
        text_response(e.message)
      end

      # The most jobs listed in one answer; a long window at a busy site can
      # hold thousands.
      HISTORY_LINES = 200

      def self.historic_text(jobs, cluster, days, now, left_out: 0)
        cluster_id = cluster.id
        window = "in the last #{days} day#{'s' unless days == 1}"
        return "No jobs found on cluster #{cluster_id} #{window}." if jobs.empty?

        shown = jobs.last(HISTORY_LINES)
        Handlers::Jobs.with_accounting(Handlers.job_adapter(cluster), shown.select { |j| j.status.completed? })
        judged = judge(shown, cluster)
        lines = shown.map { |j| historic_line(j, now) + Efficiency.list_note(judged[j.id.to_s]) }
        not_shown = jobs.size - shown.size
        note = if not_shown.positive?
                 "\nShowing the #{shown.size} most recently submitted; #{not_shown} earlier job(s) left out. " \
                   'A shorter range of days shows them.'
               end
        note = "#{note}#{cut_note(left_out)}"
        summary = Efficiency.list_summary(judged)
        "Found #{jobs.size} job(s) on #{cluster_id} #{window}:\n#{lines.join("\n")}#{note}\n" \
          "#{"#{summary}\n" if summary}Checked at: #{Handlers::JobDetails.clock_text(now)}"
      end

      # When an older part of the range could not be read, how far back the
      # answer reaches.
      def self.days_read_note(days, days_read)
        return '' unless days_read

        "\nAccounting answered for only the last #{days_read} of the #{days} days asked; earlier days could " \
          'not be read, so jobs from then are missing.'
      end

      def self.cut_note(left_out)
        return '' unless left_out.to_i.positive?

        "\nAccounting held more jobs in this range than are read: the list stops at the " \
          "#{Handlers::Jobs::HISTORY_JOBS} most recent; #{left_out} earlier job(s) were not read."
      end

      # Usage and findings for the shown jobs the user owns that have
      # finished, from one look at accounting.
      def self.judge(shown, cluster)
        user = scheduler_user
        return {} unless Efficiency.slurm?(cluster)

        ids = Efficiency.own_finished_ids(shown, user)
        Efficiency.safely({}) { Efficiency.judge(cluster, ids, user: user) }
      end

      # One job: its id and name, then how it ended in the scheduler's own
      # words, since ood_core reports a job that ran out of memory, timed out
      # or failed all as completed, and when it ended.
      def self.historic_line(job, now = Time.now)
        native = job.native.is_a?(Hash) ? job.native : {}
        state = Handlers::JobDetails.state_words(native[:state]).to_s
        details = [state.empty? ? job.status.to_s : state]
        requested = Handlers::JobDetails.memory_text(native)
        details << "memory requested #{requested}" if requested
        used = Handlers::JobDetails.memory_size(native[:max_rss])
        details << "most memory used #{used}" if used
        elapsed = native[:elapsed].to_s.strip
        details << "ran for #{elapsed}" unless elapsed.empty?
        details.concat(ending(job, native, now))
        "- #{job.id}: #{job.job_name || '(unnamed)'} [#{details.join(', ')}]".scrub('?')
      end

      # How and when a finished job ended; nothing for one still going.
      def self.ending(job, native, now)
        return [] unless job.status.completed?

        ended = Handlers::JobDetails.ended(job, native)
        [Handlers::JobDetails.exit_for(job, native),
         ended && "ended #{Handlers::JobDetails.when_text(ended, now)}"].compact
      end
    end

    # MCP tool: submit a batch job.
    class SubmitJobTool < Base
      tool_name 'submit_job'
      # A job script is arbitrary code run as the user on a compute node: it
      # can delete data and reach the network. Clients use these hints to
      # decide what needs approval, so it is marked accordingly.
      annotations(read_only_hint: false, destructive_hint: true, idempotent_hint: false, open_world_hint: true)
      description 'Submit a batch job to a cluster. The script runs as the user with full access to ' \
                  'their files and the cluster network, so confirm it with the user before submitting.'
      input_schema({
        type:       'object',
        properties: {
          cluster_id:     { type: 'string', description: 'Cluster identifier' },
          script_content: { type: 'string', description: 'Job script content (bash)' },
          workdir:        { type: 'string', description: 'Working directory for the job' },
          job_name:       { type: 'string', description: 'Name for the job' },
          queue_name:     { type: 'string', description: 'Queue/partition to submit to' },
          accounting_id:  { type: 'string', description: 'Account or project to charge' },
          wall_time:      { type: 'integer', description: 'Wall time limit in seconds' },
          output_path:    { type: 'string', description: 'Path for stdout output' },
          error_path:     { type: 'string', description: 'Path for stderr output' },
          native:         { description: 'Raw scheduler arguments. Disabled unless the site sets ' \
                                         'OOD_API_ALLOW_NATIVE=true.' },
          after:          { type: 'array', items: { type: 'string' },
    description: 'Job IDs that must start before this job' },
          afterok:        { type: 'array', items: { type: 'string' },
    description: 'Job IDs that must complete successfully' },
          afternotok:     { type: 'array', items: { type: 'string' },
    description: 'Job IDs that must complete with errors' },
          afterany:       { type: 'array', items: { type: 'string' },
    description: 'Job IDs that must complete (any status)' }
        },
        required:   ['cluster_id', 'script_content']
      })

      # Same fields as the REST twin: the scheduler writes these paths as the
      # user, so an audit record that omits them names nothing that was
      # written. Extracted to keep `call` within the method-length limit.
      def self.audit_fields(cluster_id, script_content, options)
        native = options[:native]
        { **Handlers::Jobs.script_audit(script_content),
          **options.slice(:output_path, :error_path, :workdir),
          cluster: cluster_id,
          native:  native.is_a?(Array) ? native.join(' ') : native }
      end

      # The optional arguments, which are passed through to the handler as
      # they are. Anything else a client sends is dropped here.
      OPTIONS = [:workdir, :job_name, :queue_name, :accounting_id, :wall_time, :output_path, :error_path,
                 :native, :after, :afterok, :afternotok, :afterany].freeze

      def self.run(cluster_id:, script_content:, **params)
        options = params.slice(*OPTIONS)
        job_info, cluster = audited('submit_job', **audit_fields(cluster_id, script_content, options)) do
          Handlers::Jobs.submit(clusters: SiteClusters.all, cluster_id: cluster_id,
                                script_content: script_content, **options)
        end
        text = "Job submitted successfully.\nJob ID: #{job_info.id}\nCluster: #{cluster.id}\nStatus: #{job_info.status}"
        text_response(text)
      end
    end

    # MCP tool: ask Slurm whether it would accept a job, without submitting it.
    class CheckSubmitJobTool < Base
      tool_name 'check_submit_job'
      # sbatch --test-only makes no job and changes nothing. Not idempotent:
      # a check that finds a site's sbatch made a job turns checks off.
      annotations(read_only_hint: true, destructive_hint: false, idempotent_hint: false, open_world_hint: false)
      description 'Ask Slurm whether it would accept a batch job now, without submitting it. Takes the same ' \
                  "arguments as submit_job, except native, and gives Slurm's start estimate, or the reason Slurm " \
                  'would refuse it. Slurm judges the options and #SBATCH lines, not the rest of the script.'
      input_schema(SubmitJobTool.input_schema_value.to_h.then do |schema|
        schema.merge(properties: schema[:properties].except(:native))
      end)

      def self.run(cluster_id:, script_content:, **params)
        options = params.slice(*SubmitJobTool::OPTIONS)
        result = audited('check_submit_job', **SubmitJobTool.audit_fields(cluster_id, script_content, options)) do
          Handlers::JobCheck.check(clusters: SiteClusters.all, cluster_id: cluster_id,
                                   script_content: script_content, **options)
        end
        MCP::Tool::Response.new([{ type: 'text', text: text(result) }],
                                structured_content: Handlers::JobCheck.summary(result))
      rescue Handlers::Error => e
        # The kind lets a client tell a job made by mistake from a check that
        # could not be made, without reading the message.
        MCP::Tool::Response.new([{ type: 'text', text: e.message }], error:              true,
                                                                     structured_content: Handlers::JobCheck.error_summary(e))
      end

      def self.refuse_disabled
        refused = super
        MCP::Tool::Response.new(refused.content, error:              true,
                                                 structured_content: { slurm: 'error', kind: 'disabled',
                                                      message: refused.content.first[:text] })
      end

      def self.text(result)
        return "Slurm would refuse this job now: #{result.reason}" if result.verdict == :refuse

        estimate = [("start #{result.start_time.strftime('%Y-%m-%d %H:%M %z')}" if result.start_time),
                    ("partition #{result.partition_name}" if result.partition_name),
                    ("nodes #{result.nodes}" if result.nodes),
                    ("#{result.processors} processors" if result.processors)].compact
        return 'Slurm would accept this job now.' if estimate.empty?

        "Slurm would accept this job now. Slurm's current estimate: #{estimate.join(', ')}."
      end
    end

    # MCP tool: cancel a job.
    class CancelJobTool < Base
      tool_name 'cancel_job'
      annotations(read_only_hint: false, destructive_hint: true, idempotent_hint: true, open_world_hint: false)
      description 'Cancel a running or queued job on a cluster'
      input_schema({
        type:       'object',
        properties: {
          cluster_id: { type: 'string', description: 'Cluster identifier' },
          job_id:     { type: 'string', description: 'Job identifier to cancel' }
        },
        required:   ['cluster_id', 'job_id']
      })

      def self.run(cluster_id:, job_id:, **_params)
        result = audited('cancel_job', cluster: cluster_id,
                                       job_id:  job_id) do
          Handlers::Jobs.cancel(
            clusters:   SiteClusters.all,
            cluster_id: cluster_id,
            job_id:     job_id
          )
        end
        text = "Job #{result[:job_id]} has been cancelled."
        text_response(text)
      end
    end

    # MCP tool: hold a queued job.
    class HoldJobTool < Base
      tool_name 'hold_job'
      annotations(read_only_hint: false, destructive_hint: false, idempotent_hint: true, open_world_hint: false)
      description 'Put a queued job on hold'
      input_schema({
        type:       'object',
        properties: {
          cluster_id: { type: 'string', description: 'Cluster identifier' },
          job_id:     { type: 'string', description: 'Job ID to hold' }
        },
        required:   ['cluster_id', 'job_id']
      })

      def self.run(cluster_id:, job_id:, **_params)
        audited('hold_job', cluster: cluster_id, job_id: job_id) do
          Handlers::Jobs.hold(clusters: SiteClusters.all, cluster_id: cluster_id, job_id: job_id)
        end
        text_response("Job #{job_id} held.")
      end
    end

    # MCP tool: release a held job.
    class ReleaseJobTool < Base
      tool_name 'release_job'
      annotations(read_only_hint: false, destructive_hint: false, idempotent_hint: true, open_world_hint: false)
      description 'Release a held job back to the queue'
      input_schema({
        type:       'object',
        properties: {
          cluster_id: { type: 'string', description: 'Cluster identifier' },
          job_id:     { type: 'string', description: 'Job ID to release' }
        },
        required:   ['cluster_id', 'job_id']
      })

      def self.run(cluster_id:, job_id:, **_params)
        audited('release_job', cluster: cluster_id, job_id: job_id) do
          Handlers::Jobs.release(clusters: SiteClusters.all, cluster_id: cluster_id, job_id: job_id)
        end
        text_response("Job #{job_id} released.")
      end
    end
  end
end
