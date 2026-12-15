# frozen_string_literal: true

require 'securerandom'
require_relative 'base'
require_relative '../handlers/job_check'
require_relative '../handlers/resubmit'

module OodApi
  module Tools
    # What both resubmit tools take.
    RESUBMIT_SCHEMA = {
      type:       'object',
      properties: {
        cluster_id: { type: 'string', description: 'Cluster identifier' },
        job_id:     { type: 'string', description: 'The finished job to run again' },
        changes:    {
          type:                 'object',
          description:          'Only what changes, each at most twice the original job\'s',
          properties:           {
            time:          { type: 'integer', description: 'Time limit in seconds' },
            memory:        { type: 'string', description: 'Memory such as 16G, in the form the job asked for it ' \
                                                          '(per node, per CPU or per GPU)' },
            cpus_per_task: { type: 'integer' }, ntasks: { type: 'integer' }, nodes: { type: 'integer' },
            gpus:          { type: 'integer', description: 'GPUs, in the form the job asked for them' }
          },
          additionalProperties: false
        }
      },
      required:   ['cluster_id', 'job_id', 'changes']
    }.freeze

    # Shared by the two tools: a refusal carries its kind.
    module ResubmitResponses
      def refused(error)
        kind = error.respond_to?(:kind) ? error.kind : Handlers::JobCheck.error_kind(error)
        message = error.message.to_s.scrub
        MCP::Tool::Response.new([{ type: 'text', text: message }], error:              true,
                                                                   structured_content: { kind: kind, message: message })
      end

      def plan_text(plan)
        changes = plan.changes.map do |name, values|
          from, to = values.map { |value| amount(name, value) }
          "#{name.to_s.tr('_', ' ')} #{from} to #{to}"
        end.join(', ')
        tag = SecureRandom.hex(4)
        ["Job #{plan.job.id} on #{plan.cluster.id} would run again with #{changes}.",
         *submitted_lines(plan),
         "The script #{plan.verified ? 'matches' : 'could not be checked against'} Slurm's own copy.",
         *(unless plan.to_h[:environment_kept]
             'It first ran with the environment it was submitted from, such as a terminal\'s loaded modules ' \
               'and variables, which Slurm did not keep, so the rerun starts without it.'
           end),
         'Files the script writes itself are written again.',
         "The script, between the #{tag} markers:",
         "--- start of script #{tag} ---", plan.script_text.chomp, "--- end of script #{tag} ---"].join("\n")
      end

      def amount(name, value)
        case name
        when :memory then value >= 1024 && (value % 1024).zero? ? "#{value / 1024}G" : "#{value}M"
        when :time then Handlers::JobDetails.span(value)
        else value
        end
      end

      def submitted_lines(plan)
        fields = plan.submitted_with
        native = fields[:native]
        ["Working directory: #{plan.record[:workdir]}",
         "Partition: #{fields[:partition] || 'the default'}, time limit " \
         "#{Handlers::JobDetails.span(fields[:time_limit].to_i)}#{", account #{fields[:account]}" if fields[:account]}",
         *("Extra sbatch options kept from the first submission: #{native.join(' ')}" if native.any?),
         "Options added: #{fields[:sbatch_options].join(' ')}",
         "Output file: #{fields[:output_path]}",
         "Jobs like this were run again #{plan.reruns[:made]} of the #{plan.reruns[:allowed]} times a week this " \
         'site allows.']
      end
    end

    # MCP tool: what a resubmission would run, without running it.
    class CheckResubmitJobTool < Base
      extend ResubmitResponses

      tool_name 'check_resubmit_job'
      annotations(read_only_hint: true, destructive_hint: false, idempotent_hint: true, open_world_hint: false)
      description 'Show what resubmit_job would run for one of the user\'s finished jobs, without running it: the ' \
                  'script, the working directory, the changes, the files written, and whether the environment it ' \
                  'first ran with is kept.'
      input_schema(RESUBMIT_SCHEMA)

      def self.run(cluster_id:, job_id:, changes:, **_params)
        plan = audited('check_resubmit_job', cluster: cluster_id, job_id: job_id, changes: changes.to_json) do
          Handlers::Resubmit.plan(clusters: SiteClusters.all, cluster_id: cluster_id, job_id: job_id,
                                  changes: changes)
        end
        MCP::Tool::Response.new([{ type: 'text', text: plan_text(plan) }], structured_content: plan.to_h)
      rescue Handlers::Error => e
        refused(e)
      end
    end

    # MCP tool: run one of the user's finished jobs again with more resources.
    class ResubmitJobTool < Base
      extend ResubmitResponses

      tool_name 'resubmit_job'
      # It runs a script as the user, as submit_job does.
      annotations(read_only_hint: false, destructive_hint: true, idempotent_hint: false, open_world_hint: true)
      input = RESUBMIT_SCHEMA.merge(
        properties: RESUBMIT_SCHEMA[:properties].merge(
          plan_id: { type: 'string', description: 'The plan_id check_resubmit_job gave for these changes' }
        ),
        required:   [*RESUBMIT_SCHEMA[:required], 'plan_id']
      )
      description 'Run one of the user\'s finished jobs again with only its time, memory, CPUs per task, tasks, ' \
                  'nodes or GPUs changed, each, and the core-hours and GPU-hours, at most twice the original\'s, ' \
                  'a few times a week. The script and everything else are ' \
                  'what it was submitted with, as ood-api or Slurm kept them; when neither did, it says so, and ' \
                  'submit_job is the way. Call check_resubmit_job first, show the user what it gives, and pass its ' \
                  'plan_id; a plan that has changed since is refused.'
      input_schema(input)

      def self.run(cluster_id:, job_id:, changes:, plan_id: nil, **_params)
        info, cluster, plan = audited('resubmit_job', cluster: cluster_id, job_id: job_id,
                                                      changes: changes.to_json) do
          Handlers::Resubmit.submit(clusters: SiteClusters.all, cluster_id: cluster_id, job_id: job_id,
                                    changes: changes, plan_id: plan_id)
        end
        Handlers::Audit.emit_event(op: 'resubmit_job_submitted', user: current_user, source: 'mcp',
                                   cluster: cluster.id, **Handlers::Resubmit.audit_fields(plan, info))
        text = "Job #{job_id} is running again as job #{info.id} on #{cluster.id}.\nStatus: #{info.status}"
        MCP::Tool::Response.new([{ type: 'text', text: text }],
                                structured_content: plan.to_h.except(:script).merge(new_job_id: info.id.to_s))
      rescue Handlers::Error => e
        refused(e)
      end
    end
  end
end
