# frozen_string_literal: true

require 'ood_core'
require_relative 'errors'
require_relative 'slurm_command'
require_relative 'partition_access'

module Handlers
  # Looks up the site's clusters and what their schedulers report: accounts,
  # queues and current utilisation.
  module Clusters
    def self.list(clusters:)
      clusters.select { |cluster| offered?(cluster) }
    end

    # A cluster the site marks `hidden` is left out of the Dashboard's
    # cluster lists, so it is not offered here either.
    def self.offered?(cluster)
      cluster.job_allow? && !cluster.metadata.hidden
    end

    def self.get(clusters:, id:)
      cluster = clusters.find { |c| c.id.to_s == id.to_s && offered?(c) }
      raise NotFoundError, 'Cluster not found' unless cluster

      cluster
    end

    # ood_core's base adapter defines `accounts` and `queues` as returning [],
    # where `cluster_info` and `info_historic` raise NotImplementedError. So an
    # adapter that cannot answer returns an empty list indistinguishable from
    # "you genuinely have no accounts" — a PBS site got 200 [] where the API
    # documented 501, and no client could tell the two apart.
    #
    # Checking the owning module identifies the inherited no-op exactly, rather
    # than inferring it from an empty result, so a Slurm site with no accounts
    # still correctly gets 200 [].
    def self.adapter_implements?(adapter, method)
      # Only the inherited-base case is treated as unsupported. Anything we
      # cannot introspect — a test double, an adapter using method_missing —
      # is assumed to implement it, so this can never turn a working endpoint
      # into a 501.
      owner = adapter.class.instance_method(method).owner
      owner != OodCore::Job::Adapter
    rescue NameError
      true
    end

    def self.require_adapter_support!(cluster, method, operation)
      return if adapter_implements?(Handlers.job_adapter(cluster), method)

      raise NotSupportedError,
            "#{operation} is not supported by the '#{cluster.id}' adapter"
    end

    def self.accounts(clusters:, id:)
      cluster = get(clusters: clusters, id: id)
      require_adapter_support!(cluster, :accounts, 'list accounts')
      Handlers.with_adapter(cluster, 'list accounts') { Handlers.job_adapter(cluster).accounts }
    end

    def self.queues(clusters:, id:)
      cluster = get(clusters: clusters, id: id)
      require_adapter_support!(cluster, :queues, 'list queues')
      Handlers.with_adapter(cluster, 'list queues') { Handlers.job_adapter(cluster).queues }
    end

    # Queue names and, on Slurm, each partition's limits, from one scontrol
    # call when it answers, and who may submit to the partitions that
    # restrict it; ood_core's own queue list otherwise.
    # @return [Array(Array<String>, Hash{String => Hash}, Hash{String => PartitionAccess::Access})]
    def self.queues_with_limits(clusters:, id:)
      cluster = get(clusters: clusters, id: id)
      limits = partition_limits(cluster)
      return [limits.keys, limits, partition_access(cluster, limits)] unless limits.empty?

      [queues(clusters: [cluster], id: id).map(&:name), {}, {}]
    end

    # Who may submit to each partition, from ood_core's queue list and the
    # user's accounts, asked for only when some partition limits it.
    # Without the accounts, the partitions' own account lists are given
    # instead; without the queue list, nothing.
    def self.partition_access(cluster, limits, queues = nil)
      return {} unless PartitionAccess.any_limited?(limits)

      adapter = Handlers.job_adapter(cluster)
      queues ||= adapter.queues
      accounts = begin
        adapter.accounts
      rescue StandardError
        nil
      end
      PartitionAccess.for(queues, limits, accounts.nil? || accounts.empty? ? nil : accounts)
    rescue StandardError
      {}
    end

    # ood_core's queues and, on Slurm, who may submit to the partitions
    # that restrict it.
    # @return [Array(Array<OodCore::Job::QueueInfo>, Hash{String => PartitionAccess::Access})]
    def self.queues_with_access(clusters:, id:)
      cluster = get(clusters: clusters, id: id)
      list = queues(clusters: [cluster], id: id)
      limits = partition_limits(cluster)
      [list, limits.empty? ? {} : partition_access(cluster, limits, list)]
    end

    # What Slurm says about each partition beyond its name, by name:
    # its time limits, whether it is the default, its state, its size and
    # GPUs, its memory defaults and limits, and the QoS it applies. ood_core
    # keeps only the name and access lists. Empty for other schedulers or
    # when scontrol can't be asked.
    def self.partition_limits(cluster)
      out = SlurmCommand.run(Handlers.job_adapter(cluster), 'scontrol', 'show', 'partition', '-o')
      out.to_s.lines.filter_map do |line|
        fields = line.split.filter_map { |token| token.split('=', 2) if token.include?('=') }.to_h
        fields['PartitionName'] && [fields['PartitionName'], fields]
      end.to_h
    end

    def self.info(clusters:, id:)
      cluster = get(clusters: clusters, id: id)
      Handlers.with_adapter(cluster, 'get cluster info') { Handlers.job_adapter(cluster).cluster_info }
    end
  end
end
