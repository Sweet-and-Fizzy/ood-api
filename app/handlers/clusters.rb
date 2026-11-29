# frozen_string_literal: true

require 'ood_core'
require_relative 'errors'
require_relative 'slurm_command'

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
      return if adapter_implements?(cluster.job_adapter, method)

      raise NotSupportedError,
            "#{operation} is not supported by the '#{cluster.id}' adapter"
    end

    def self.accounts(clusters:, id:)
      cluster = get(clusters: clusters, id: id)
      require_adapter_support!(cluster, :accounts, 'list accounts')
      Handlers.with_adapter(cluster, 'list accounts') { cluster.job_adapter.accounts }
    end

    def self.queues(clusters:, id:)
      cluster = get(clusters: clusters, id: id)
      require_adapter_support!(cluster, :queues, 'list queues')
      Handlers.with_adapter(cluster, 'list queues') { cluster.job_adapter.queues }
    end

    # Queue names and, on Slurm, each partition's limits, from one scontrol
    # call when it answers; ood_core's own queue list otherwise.
    # @return [Array(Array<String>, Hash{String => Hash})]
    def self.queues_with_limits(clusters:, id:)
      cluster = get(clusters: clusters, id: id)
      limits = partition_limits(cluster)
      return [limits.keys, limits] unless limits.empty?

      [queues(clusters: [cluster], id: id).map(&:name), {}]
    end

    # What Slurm says about each partition beyond its name, by name:
    # its time limits, whether it is the default, its state, its size and
    # GPUs, its memory defaults and limits, and the QoS it applies. ood_core
    # keeps only the name and access lists. Empty for other schedulers or
    # when scontrol can't be asked.
    def self.partition_limits(cluster)
      out = SlurmCommand.run(cluster.job_adapter, 'scontrol', 'show', 'partition', '-o')
      out.to_s.lines.filter_map do |line|
        fields = line.split.filter_map { |token| token.split('=', 2) if token.include?('=') }.to_h
        fields['PartitionName'] && [fields['PartitionName'], fields]
      end.to_h
    end

    def self.info(clusters:, id:)
      cluster = get(clusters: clusters, id: id)
      Handlers.with_adapter(cluster, 'get cluster info') { cluster.job_adapter.cluster_info }
    end
  end
end
