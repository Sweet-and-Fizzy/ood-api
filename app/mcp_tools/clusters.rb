# frozen_string_literal: true

require_relative 'base'
require_relative '../../lib/site_clusters'
require_relative '../handlers/clusters'

module OodApi
  module Tools
    # MCP tool: list the clusters that accept jobs.
    class ListClustersTool < Base
      tool_name 'list_clusters'
      annotations(read_only_hint: true, destructive_hint: false, idempotent_hint: true, open_world_hint: false)
      description 'List all available HPC clusters that allow job submission'
      input_schema({ type: 'object', properties: {} })

      def self.run(**_params)
        clusters = audited('list_clusters') do
          Handlers::Clusters.list(clusters: SiteClusters.all)
        end
        lines = clusters.map do |c|
          title = c.metadata.title || c.id.to_s
          adapter = c.job_config[:adapter]
          host = c.login&.host
          "- #{c.id} (#{title}): adapter=#{adapter}, login=#{host}"
        end
        text = "Found #{clusters.size} cluster(s):\n#{lines.join("\n")}"
        text_response(text)
      end
    end

    # MCP tool: describe one cluster.
    class GetClusterTool < Base
      tool_name 'get_cluster'
      annotations(read_only_hint: true, destructive_hint: false, idempotent_hint: true, open_world_hint: false)
      description 'Get details for a specific HPC cluster by ID'
      input_schema({
        type:       'object',
        properties: {
          cluster_id: { type: 'string', description: 'Cluster identifier' }
        },
        required:   ['cluster_id']
      })

      def self.run(cluster_id:, **_params)
        cluster = audited('get_cluster', cluster: cluster_id) do
          Handlers::Clusters.get(clusters: SiteClusters.all, id: cluster_id)
        end
        title = cluster.metadata.title || cluster.id.to_s
        adapter = cluster.job_config[:adapter]
        host = cluster.login&.host
        text = "Cluster: #{cluster.id}\nTitle: #{title}\nAdapter: #{adapter}\nLogin host: #{host}"
        text_response(text)
      end
    end

    # MCP tool: list the accounts the user can charge on a cluster.
    class ListAccountsTool < Base
      tool_name 'list_accounts'
      annotations(read_only_hint: true, destructive_hint: false, idempotent_hint: true, open_world_hint: false)
      description 'List accounts available for job submission on a cluster'
      input_schema({
        type:       'object',
        properties: {
          cluster_id: { type: 'string', description: 'Cluster identifier' }
        },
        required:   ['cluster_id']
      })

      def self.run(cluster_id:, **_params)
        accounts = audited('list_accounts', cluster: cluster_id) do
          Handlers::Clusters.accounts(clusters: SiteClusters.all, id: cluster_id)
        end
        if accounts.empty?
          text = "No accounts found on cluster #{cluster_id}."
        else
          lines = accounts.map { |a| "- #{a.name} (QoS: #{a.qos.join(', ')})" }
          text = "Accounts on #{cluster_id}:\n#{lines.join("\n")}"
        end
        text_response(text)
      end
    end

    # MCP tool: report a cluster's current node, core and GPU usage.
    class GetClusterInfoTool < Base
      tool_name 'get_cluster_info'
      annotations(read_only_hint: true, destructive_hint: false, idempotent_hint: true, open_world_hint: false)
      description 'Get resource utilization info for a cluster (nodes, CPUs, GPUs)'
      input_schema({
        type:       'object',
        properties: {
          cluster_id: { type: 'string', description: 'Cluster identifier' }
        },
        required:   ['cluster_id']
      })

      def self.run(cluster_id:, **_params)
        info = audited('cluster_info', cluster: cluster_id) do
          Handlers::Clusters.info(clusters: SiteClusters.all, id: cluster_id)
        end
        text = "Nodes: #{info.active_nodes}/#{info.total_nodes} active\n" \
               "CPUs: #{info.active_processors}/#{info.total_processors} active\n" \
               "GPUs: #{info.active_gpus}/#{info.total_gpus} active"
        text_response(text)
      end
    end

    # MCP tool: list a cluster's queues or partitions.
    class ListQueuesTool < Base
      tool_name 'list_queues'
      annotations(read_only_hint: true, destructive_hint: false, idempotent_hint: true, open_world_hint: false)
      description 'List queues/partitions available on a cluster, with each Slurm partition\'s time limit ' \
                  'and default time, size, GPUs, memory defaults and limits, and QoS, and, where a partition ' \
                  'limits who may submit, whether the user can and with which of their accounts'
      input_schema({
        type:       'object',
        properties: {
          cluster_id: { type: 'string', description: 'Cluster identifier' }
        },
        required:   ['cluster_id']
      })

      def self.run(cluster_id:, **_params)
        names, limits, access = audited('list_queues', cluster: cluster_id) do
          Handlers::Clusters.queues_with_limits(clusters: SiteClusters.all, id: cluster_id)
        end
        if names.empty?
          text = "No queues found on cluster #{cluster_id}."
        else
          lines = names.map { |name| "- #{[name, *partition_text(limits[name], access[name])].join(': ')}" }
          text = "Queues on #{cluster_id}:\n#{lines.join("\n")}"
        end
        text_response(text)
      end

      # One partition's limits in words, such as "default partition, time
      # limit 2 days (1 hour if a job asks for none), 1 node, 4 CPUs,
      # 512 MB per CPU by default, up, you can submit here with account
      # chem"; nil when Slurm gave nothing.
      def self.partition_text(fields, access = nil)
        return nil unless fields

        parts = [
          ('default partition' if fields['Default'] == 'YES'),
          time_limits(fields['MaxTime'], fields['DefaultTime']),
          *size_text(fields),
          memory_text(fields),
          ("QoS #{fields['QoS']}" unless ['N/A', nil, ''].include?(fields['QoS'])),
          fields['State']&.downcase,
          access_text(access)
        ]
        parts = parts.compact.reject(&:empty?)
        parts.empty? ? nil : [parts.join(', ')]
      end

      # Who may submit, for a partition that limits it. These are the
      # partition's settings; association and QoS limits can still refuse a
      # job.
      def self.access_text(access)
        return nil unless access
        return "you can submit here with #{allowed_accounts(access)}" if access.open
        return 'only root can submit here' if access.why == :root_only
        return 'not open to your accounts' if access.why == :accounts

        account_lists(access)
      end

      # "account chem", or "accounts chem (QoS gpu), phys (QoS gpu, high)"
      # where the partition limits QoS, since a job must then ask for one
      # of those unless it is the account's default.
      def self.allowed_accounts(access)
        names = access.accounts.map do |name|
          qos = access.qos && access.qos[name]
          qos ? "#{name} (QoS #{qos.join(', ')})" : name
        end
        "#{plural('account', names)} #{names.join(', ')}"
      end

      def self.account_lists(access)
        allowed = access.allow_accounts
        return "only for #{plural('account', allowed)} #{allowed.join(', ')}" if allowed

        "not for #{plural('account', access.deny_accounts)} #{access.deny_accounts.join(', ')}"
      end

      def self.plural(word, list)
        list.size == 1 ? word : "#{word}s"
      end

      def self.size_text(fields)
        gpus = fields['TRES'].to_s[%r{gres/gpu=(\d+)}, 1]
        [count(fields['TotalNodes'], 'node'), count(fields['TotalCPUs'], 'CPU'), count(gpus, 'GPU')]
      end

      def self.time_limits(max, default)
        return nil unless max

        text = "time limit #{slurm_time(max)}"
        return text if default.nil? || default == max || default.start_with?('NONE')

        "#{text} (#{slurm_time(default)} if a job asks for none)"
      end

      MEMORY_FIELDS = {
        'DefMemPerCPU' => '%s MB per CPU by default', 'DefMemPerNode' => '%s MB per node by default',
        'MaxMemPerCPU' => 'at most %s MB per CPU', 'MaxMemPerNode' => 'at most %s MB per node'
      }.freeze

      # Slurm writes UNLIMITED, or 0, for a memory setting it doesn't apply.
      def self.memory_text(fields)
        parts = MEMORY_FIELDS.filter_map do |key, words|
          value = fields[key].to_s
          format(words, value) if value.match?(/\A\d+\z/) && value.to_i.positive?
        end
        parts.empty? ? nil : parts.join(', ')
      end

      def self.count(value, unit)
        n = value.to_s[/\A\d+\z/] && value.to_i
        n&.positive? ? "#{n} #{unit}#{'s' unless n == 1}" : nil
      end

      # Slurm's [days-]hours:minutes:seconds, or UNLIMITED, in words.
      def self.slurm_time(text)
        return 'none (unlimited)' if text.to_s.casecmp?('UNLIMITED')

        match = text.to_s.match(/\A(?:(\d+)-)?(\d+):(\d+)(?::(\d+))?\z/)
        return text unless match

        days, hours, minutes = match.captures.first(3).map(&:to_i)
        words = { 'day' => days, 'hour' => hours, 'minute' => minutes }.filter_map do |unit, n|
          "#{n} #{unit}#{'s' unless n == 1}" if n.positive?
        end
        words.empty? ? 'none' : words.join(' ')
      end
    end
  end
end
