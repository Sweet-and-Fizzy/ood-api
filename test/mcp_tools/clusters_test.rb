# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../../app/mcp_tools/clusters'

class ListClustersToolTest < Minitest::Test
  include OodApi::Tools
  include TestHelpers

  def setup
    @clusters = [mock_cluster(id: 'cluster1'), mock_cluster(id: 'cluster2', title: 'Cluster Two')]
    OodApi::SiteClusters.stubs(:all).returns(@clusters)
  end

  def test_lists_clusters
    result = ListClustersTool.call(server_context: nil)
    content = result.to_h
    refute content[:isError]
    text = content[:content].first[:text]
    assert_includes text, 'cluster1'
    assert_includes text, 'cluster2'
    assert_includes text, '2 cluster(s)'
  end

  def test_shows_cluster_details
    result = ListClustersTool.call(server_context: nil)
    text = result.to_h[:content].first[:text]
    assert_includes text, 'adapter=slurm'
    assert_includes text, 'login=login1.example.edu'
  end
end

class ListClustersToolErrorTest < Minitest::Test
  include OodApi::Tools
  include TestHelpers

  def test_returns_error_on_adapter_error
    OodApi::SiteClusters.stubs(:all).returns([])
    Handlers::Clusters.stubs(:list).raises(Handlers::AdapterError, 'Adapter connection failed')

    result = ListClustersTool.call(server_context: nil)
    content = result.to_h
    assert content[:isError]
    assert_includes content[:content].first[:text], 'Adapter connection failed'
  end

  def test_returns_error_when_the_sites_clusters_cannot_be_found
    OodApi::SiteClusters.stubs(:all).raises(Handlers::ConfigurationError, 'No cluster configuration at /x')

    content = ListClustersTool.call(server_context: nil).to_h

    assert content[:isError]
    assert_includes content[:content].first[:text], 'No cluster configuration at /x'
  end
end

class ListAccountsToolTest < Minitest::Test
  include OodApi::Tools
  include TestHelpers

  def setup
    @adapter = mock('adapter')
    @cluster = mock_cluster(id: 'cluster1')
    @cluster.stubs(:job_adapter).returns(@adapter)
    OodApi::SiteClusters.stubs(:all).returns([@cluster])
  end

  def test_returns_accounts
    account = OodCore::Job::AccountInfo.new(name: 'PAS1234', qos: ['normal'])
    @adapter.stubs(:accounts).returns([account])

    result = ListAccountsTool.call(server_context: nil, cluster_id: 'cluster1')
    refute result.to_h[:isError]
    assert_match(/PAS1234/, result.to_h[:content].first[:text])
  end

  def test_returns_error_for_missing_cluster
    OodApi::SiteClusters.stubs(:all).returns([])
    result = ListAccountsTool.call(server_context: nil, cluster_id: 'bad')
    assert result.to_h[:isError]
  end
end

class ListQueuesToolTest < Minitest::Test
  include OodApi::Tools
  include TestHelpers

  def setup
    @adapter = mock('adapter')
    @cluster = mock_cluster(id: 'cluster1')
    @cluster.stubs(:job_adapter).returns(@adapter)
    OodApi::SiteClusters.stubs(:all).returns([@cluster])
  end

  def test_returns_queues
    queue = OodCore::Job::QueueInfo.new(name: 'batch')
    @adapter.stubs(:queues).returns([queue])

    result = ListQueuesTool.call(server_context: nil, cluster_id: 'cluster1')
    refute result.to_h[:isError]
    assert_match(/batch/, result.to_h[:content].first[:text])
  end

  # ood_core keeps only a partition's name and access lists; its limits come
  # from scontrol through the adapter's own command runner.
  def test_slurm_partitions_show_their_limits
    @adapter.expects(:queues).never
    lines = [
      'PartitionName=cpu Default=YES QoS=N/A DefaultTime=01:00:00 MaxTime=2-00:00:00 State=UP TotalCPUs=4 ' \
      'TotalNodes=1 DefMemPerCPU=512 MaxMemPerNode=UNLIMITED TRES=cpu=4,mem=2600M,node=1,billing=4',
      'PartitionName=gpu Default=NO QoS=gpu DefaultTime=01:00:00 MaxTime=1-00:00:00 State=UP TotalCPUs=4 ' \
      'TotalNodes=1 DefMemPerCPU=512 MaxMemPerNode=2600 TRES=cpu=4,mem=2600M,node=1,billing=4,gres/gpu=2',
      'PartitionName=long Default=NO QoS=N/A DefaultTime=NONE MaxTime=UNLIMITED State=DOWN TotalCPUs=8 TotalNodes=2',
      'PartitionName=bigmem DefMemPerNode=64000 MaxMemPerCPU=8000 MaxMemPerNode=UNLIMITED DefMemPerCPU=0',
      'PartitionName=scratch State='
    ]
    seen = nil
    slurm = Object.new
    slurm.define_singleton_method(:call) do |*args, **|
      seen = args
      "#{lines.join("\n")}\n"
    end
    slurm.singleton_class.send(:private, :call)
    @adapter.instance_variable_set(:@slurm, slurm)

    text = ListQueuesTool.call(server_context: nil, cluster_id: 'cluster1').to_h[:content].first[:text]

    assert_equal ['scontrol', 'show', 'partition', '-o'], seen
    assert_includes text, '- cpu: default partition, time limit 2 days (1 hour if a job asks for none), 1 node, ' \
                          '4 CPUs, 512 MB per CPU by default, up'
    assert_includes text, '- gpu: time limit 1 day (1 hour if a job asks for none), 1 node, 4 CPUs, 2 GPUs, ' \
                          '512 MB per CPU by default, at most 2600 MB per node, QoS gpu, up'
    assert_includes text, '- long: time limit none (unlimited), 2 nodes, 8 CPUs, down'
    assert_includes text, '- bigmem: 64000 MB per node by default, at most 8000 MB per CPU'
    assert_match(/^- scratch$/, text)
  end

  def stub_partitions(lines)
    slurm = Object.new
    slurm.define_singleton_method(:call) { |*_args, **| "#{lines.join("\n")}\n" }
    slurm.singleton_class.send(:private, :call)
    @adapter.instance_variable_set(:@slurm, slurm)
  end

  def queue(name, **lists)
    OodCore::Job::QueueInfo.new(name: name, **lists)
  end

  def account(name, qos = [])
    OodCore::Job::AccountInfo.new(name: name, qos: qos)
  end

  # Who may submit comes from ood_core's lists and the user's accounts, and
  # is said only for partitions that limit it.
  def test_partitions_say_who_may_submit
    stub_partitions(['PartitionName=cpu State=UP', 'PartitionName=chem State=UP AllowAccounts=chem,chem2',
                     'PartitionName=bio State=UP AllowAccounts=bio', 'PartitionName=gpu State=UP AllowQos=gpu',
                     'PartitionName=admin RootOnly=YES'])
    @adapter.stubs(:queues).returns([queue('cpu'), queue('chem', allow_accounts: ['chem', 'chem2']),
                                     queue('bio', allow_accounts: ['bio']), queue('gpu', allow_qos: ['gpu']),
                                     queue('admin')])
    @adapter.stubs(:accounts).returns([account('chem', ['normal']), account('chem2'),
                                       account('phys', ['normal', 'gpu'])])

    text = ListQueuesTool.call(server_context: nil, cluster_id: 'cluster1').to_h[:content].first[:text]

    assert_includes text, "- cpu: up\n"
    assert_includes text, '- chem: up, you can submit here with accounts chem, chem2'
    assert_includes text, '- bio: up, not open to your accounts'
    assert_includes text, '- gpu: up, you can submit here with account phys (QoS gpu)'
    assert_includes text, '- admin: only root can submit here'
  end

  # A cluster whose partitions limit nothing asks for nothing more.
  def test_open_partitions_ask_for_no_accounts
    stub_partitions(['PartitionName=cpu State=UP AllowAccounts=ALL AllowQos=ALL'])
    @adapter.expects(:queues).never
    @adapter.expects(:accounts).never

    text = ListQueuesTool.call(server_context: nil, cluster_id: 'cluster1').to_h[:content].first[:text]

    assert_equal "Queues on cluster1:\n- cpu: up", text
  end

  # Without the user's accounts, the partition's own lists are given.
  def test_partitions_give_their_lists_when_the_accounts_are_unknown
    stub_partitions(['PartitionName=chem State=UP AllowAccounts=chem',
                     'PartitionName=open State=UP DenyAccounts=guest,old'])
    @adapter.stubs(:queues).returns([queue('chem', allow_accounts: ['chem']),
                                     queue('open', deny_accounts: ['guest', 'old'])])
    @adapter.stubs(:accounts).raises(OodCore::JobAdapterError, 'sacctmgr failed')

    text = ListQueuesTool.call(server_context: nil, cluster_id: 'cluster1').to_h[:content].first[:text]

    assert_includes text, '- chem: up, only for account chem'
    assert_includes text, '- open: up, not for accounts guest, old'
  end

  def test_other_schedulers_list_names_only
    @adapter.stubs(:queues).returns([OodCore::Job::QueueInfo.new(name: 'batch')])

    text = ListQueuesTool.call(server_context: nil, cluster_id: 'cluster1').to_h[:content].first[:text]

    assert_equal "Queues on cluster1:\n- batch", text
  end

  def test_slurm_time_in_words
    assert_equal '2 days', ListQueuesTool.slurm_time('2-00:00:00')
    assert_equal '1 day 12 hours', ListQueuesTool.slurm_time('1-12:00:00')
    assert_equal '15 minutes', ListQueuesTool.slurm_time('00:15:00')
    assert_equal '1 hour 30 minutes', ListQueuesTool.slurm_time('1:30:00')
    assert_equal 'none (unlimited)', ListQueuesTool.slurm_time('UNLIMITED')
    assert_equal 'odd', ListQueuesTool.slurm_time('odd')
  end

  def test_returns_error_for_missing_cluster
    OodApi::SiteClusters.stubs(:all).returns([])
    result = ListQueuesTool.call(server_context: nil, cluster_id: 'bad')
    assert result.to_h[:isError]
  end
end

class GetClusterInfoToolTest < Minitest::Test
  include OodApi::Tools
  include TestHelpers

  def setup
    @adapter = mock('adapter')
    @cluster = mock_cluster(id: 'cluster1')
    @cluster.stubs(:job_adapter).returns(@adapter)
    OodApi::SiteClusters.stubs(:all).returns([@cluster])
  end

  def test_returns_cluster_info
    info = OodCore::Job::ClusterInfo.new(
      active_nodes: 10, total_nodes: 20,
      active_processors: 100, total_processors: 200,
      active_gpus: 4, total_gpus: 8
    )
    @adapter.stubs(:cluster_info).returns(info)

    result = GetClusterInfoTool.call(server_context: nil, cluster_id: 'cluster1')
    refute result.to_h[:isError]
    text = result.to_h[:content].first[:text]
    assert_includes text, 'Nodes: 10/20 active'
    assert_includes text, 'CPUs: 100/200 active'
    assert_includes text, 'GPUs: 4/8 active'
  end

  def test_returns_error_for_missing_cluster
    OodApi::SiteClusters.stubs(:all).returns([])
    result = GetClusterInfoTool.call(server_context: nil, cluster_id: 'bad')
    assert result.to_h[:isError]
  end

  def test_returns_error_for_not_implemented
    @adapter.stubs(:cluster_info).raises(NotImplementedError, 'not supported')

    result = GetClusterInfoTool.call(server_context: nil, cluster_id: 'cluster1')
    assert result.to_h[:isError]
  end
end

class GetClusterToolTest < Minitest::Test
  include OodApi::Tools
  include TestHelpers

  def setup
    @clusters = [mock_cluster(id: 'cluster1'), mock_cluster(id: 'cluster2')]
    OodApi::SiteClusters.stubs(:all).returns(@clusters)
  end

  def test_gets_cluster_by_id
    result = GetClusterTool.call(server_context: nil, cluster_id: 'cluster1')
    content = result.to_h
    refute content[:isError]
    text = content[:content].first[:text]
    assert_includes text, 'cluster1'
    assert_includes text, 'Adapter: slurm'
  end

  def test_returns_error_for_missing_cluster
    result = GetClusterTool.call(server_context: nil, cluster_id: 'nonexistent')
    content = result.to_h
    assert content[:isError]
    assert_includes content[:content].first[:text], 'Cluster not found'
  end
end

# A cluster whose configured adapter can't be loaded: each tool says so as a
# tool error naming the cluster, rather than failing the whole MCP request.
class UnloadableAdapterToolTest < Minitest::Test
  include OodApi::Tools
  include TestHelpers

  def setup
    @cluster = mock_cluster(id: 'localhost', adapter: 'localhost')
    @cluster.stubs(:job_adapter).raises(LoadError, "Could not load 'localhost'.")
    OodApi::SiteClusters.stubs(:all).returns([@cluster])
  end

  def test_tools_that_reach_the_adapter_give_a_tool_error
    [ListAccountsTool, ListQueuesTool, GetClusterInfoTool].each do |tool|
      result = tool.call(server_context: nil, cluster_id: 'localhost').to_h

      assert result[:isError], tool.tool_name
      assert_includes result[:content].first[:text],
                      "Cluster 'localhost' has an unsupported or misconfigured job adapter", tool.tool_name
    end
  end

  # get_cluster_info builds the adapter inside with_adapter, which passes
  # the error on as it is.
  def test_the_message_is_not_wrapped_twice
    text = GetClusterInfoTool.call(server_context: nil, cluster_id: 'localhost').to_h[:content].first[:text]

    assert_match(/\ACluster 'localhost' has an unsupported or misconfigured job adapter/, text)
  end

  def test_a_missing_adapter_name_is_a_tool_error_too
    @cluster.stubs(:job_adapter).raises(OodCore::AdapterNotSpecified, 'adapter not specified')

    result = ListAccountsTool.call(server_context: nil, cluster_id: 'localhost').to_h

    assert result[:isError]
    assert_includes result[:content].first[:text], "Cluster 'localhost' has an unsupported or misconfigured job adapter"
  end
end
