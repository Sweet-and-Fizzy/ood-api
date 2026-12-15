# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../support/sacct_fixtures'
require_relative '../../app/handlers/check_my_jobs'

# The few things most worth changing across a user's recent jobs. ood-api
# runs as jesse, and the jobs are jesse's.
class HandlersCheckMyJobsTest < Minitest::Test
  include TestHelpers
  include SacctFixtures

  MIB = 1024**2
  GIB = 1024**3
  # The demo's jobs, most recently submitted first; jobs submitted in the
  # same second keep sacct's order.
  DEMO_IDS = ['4300111', '4300109', '4300073', '4300074', '4300075', '4300076', '4300072', '4300060', '4300058',
              '4300021', '4300019'].freeze

  def setup
    @cluster = mock_cluster(id: 'hpc')
    @adapter = mock('adapter')
    @cluster.stubs(:job_adapter).returns(@adapter)
    @adapter.stubs(:info_where_owner).returns([])
    @clusters = [@cluster]
    Handlers::Sessions.stubs(:records).returns([])
    Handlers::Jobs.stubs(:script_text).returns(nil)
    Handlers::Clusters.stubs(:partition_limits).returns({ 'cpu' => { 'MaxMemPerNode' => 'UNLIMITED' } })
    Handlers::SlurmCommand.stubs(:node_memory_mb).returns(3800)
  end

  def rules(off: [], **values)
    OodApi::EfficiencySettings::Rules.new(*OodApi::EfficiencySettings::DEFAULTS.merge(values).values, off, Set.new)
  end

  # A finished job as usage_for gives it, from Slurm accounting: one node,
  # one task a step, so its memory figures are trustworthy.
  def usage(id, name: 'sim', state: 'COMPLETED', run: 3600, limit: 7200, cores: 1, cpu: 95, request: GIB, # rubocop:disable Metrics/ParameterLists
            peak: 900 * MIB, gpus: 0, gpu: nil, **fields)
    Handlers::JobUsage.new(
      id: id, owner: 'jesse', name: name, source: 'Slurm accounting', state: state, step_states: [state],
      completed: state == 'COMPLETED', run_seconds: run, limit_seconds: limit, cores_asked: cores,
      cores_allocated: cores, cpu_seconds: cores * run * cpu / 100.0, cpu_percent: cpu, nodes: 1,
      memory_requested: request, memory_per_node: request, memory_peak: peak, memory_peak_node: peak,
      memory_peak_cpu: peak / cores.to_f,
      memory_trusted: true, memory_directive: 'mem', gpus: gpus, gpu_percent: gpu,
      gpu_idle_count: gpu&.zero? ? gpus : 0, billing: 1, partition: 'cpu', interactive: false
    ).tap { |made| fields.each { |field, value| made[field] = value } }
  end

  # The cluster's recent jobs, most recently submitted first.
  def history(*usages, cluster: @cluster)
    ids = usages.map(&:id)
    Handlers::SlurmCommand.stubs(:recent_job_ids).with(cluster.job_adapter, 'jesse', 7).returns(ids)
    Handlers::Jobs.stubs(:usage_for).with(cluster, ids, anything).returns(usages.to_h { |u| [u.id, u] })
  end

  def check(**options)
    Handlers::CheckMyJobs.run(clusters: @clusters, cluster_id: 'hpc', user: 'jesse', days: 7, **options)
  end

  def rule_names(item)
    item[:findings].map(&:rule)
  end

  # The demo's own sacct output: the job list, then usage_rows' answer.
  def demo_history
    Handlers::SlurmCommand.stubs(:call!)
                          .with(@adapter, 'sacct', '-X', '-n', '-P', '--delimiter', SacctFixtures::UNIT_SEPARATOR,
                                '-u', 'jesse', '-S', 'now-7days', '-E', 'now', '-o', 'JobID,Submit')
                          .returns(sacct_output('demo_hpc_recent_ids.txt', SacctFixtures::RECENT_COLUMNS))
    Handlers::SlurmCommand.stubs(:usage_rows).with(@adapter, DEMO_IDS, user: 'jesse')
                          .returns(fixture_usage_rows(DEMO_IDS))
  end

  def test_the_demo_history_gives_the_agreed_story
    demo_history

    result = Handlers::CheckMyJobs.run(clusters: @clusters, cluster_id: 'hpc', user: 'jesse', days: 7)

    assert_equal([['fit-curves', 'out_of_memory'], ['train-model', 'gpu_unused'], ['align-reads', 'memory_unused']],
                 result.items.map { |i| [i[:job_name], i[:findings].first.rule] })
    assert_equal ['4300019', '4300021', '4300058', '4300060', '4300109', '4300111'], result.items.first[:job_ids].sort
    assert_equal 'The latest run, at 1G, completed; the script should ask for at least that. ' \
                 'The script can be edited for that.', result.items.first[:findings].first.next_step
    assert_equal ['4300073', '4300074', '4300075', '4300076'], result.items.last[:job_ids].sort
    assert_equal 11, result.looked_at
    assert_equal ['hpc'], result.clusters
    assert_empty result.capped
    assert_empty result.skipped
    assert_equal 0, result.left_out
  end

  def test_finding_text_states_facts_without_instructions_to_the_assistant
    demo_history

    steps = Handlers::CheckMyJobs.run(clusters: @clusters, cluster_id: 'hpc', user: 'jesse', days: 7)
                                 .items.flat_map { |i| i[:findings].map(&:next_step) }

    refute_empty steps
    steps.each do |step|
      refute_match(/Offer to|(\A|[.!?] )Ask for |Replace the/, step)
    end
  end

  def test_a_failure_group_names_its_failed_runs
    demo_history

    result = check
    item = result.items.first

    assert_equal ['4300109', '4300058', '4300019'], item[:failed_ids]
    assert_equal 6, item[:runs]
    # The dashboard's script isn't visible, so both forms.
    assert_equal({ mem: '1G', mem_per_cpu: '1G' }, item[:findings].first.suggestion)
  end

  # A later run already got through, so the failure is for next time: the
  # item names what the latest run completed with and offers a script edit.
  def test_a_failure_a_later_run_fixed_is_not_offered_a_resubmit
    history(usage('103', name: 'sim', request: GIB, peak: 700 * MIB),
            usage('102', name: 'sim', state: 'OUT_OF_MEMORY', request: 256 * MIB, peak: 256 * MIB))

    step = check.items.first[:findings].first.next_step

    assert_equal 'The latest run, at 1G, completed; the script should ask for at least that. ' \
                 'The script can be edited for that.', step
    refute_match(/resubmit/i, step)
  end

  def test_a_timeout_a_later_run_fixed_is_not_offered_a_resubmit
    history(usage('103', name: 'sim', limit: 4 * 3600),
            usage('102', name: 'sim', state: 'TIMEOUT', run: 3600, limit: 3600))

    step = check.items.first[:findings].first.next_step

    assert_equal 'The latest run, with a 4-hour limit, completed; the script should ask for at least that. ' \
                 'The script can be edited for that.', step
    assert_equal({ time: '4:00:00' }, check.items.first[:findings].first.suggestion)
    refute_match(/resubmit/i, step)
  end

  def test_a_timeout_never_asks_for_the_nodes_memory
    Handlers::Clusters.stubs(:partition_limits).returns({ 'cpu' => { 'MaxTime' => '1-00:00:00' } })
    Handlers::SlurmCommand.expects(:node_memory_mb).never
    history(usage('102', name: 'sim', state: 'TIMEOUT', run: 3600, limit: 3600))

    assert_match(/no longer than 24:00:00/, check.items.first[:findings].first.next_step)
  end

  def test_a_timeout_at_the_partitions_longest_limit_is_not_offered_more_time
    Handlers::Clusters.stubs(:partition_limits).returns({ 'cpu' => { 'MaxMemPerNode' => 'UNLIMITED',
                                                                     'MaxTime'       => '2-00:00:00' } })
    history(usage('102', name: 'sim', state: 'TIMEOUT', run: 2 * 86_400, limit: 2 * 86_400))

    step = check.items.first[:findings].first.next_step

    assert_match(/longest limit \(48:00:00\)/, step)
    refute_match(/resubmit/i, step)
  end

  def test_a_timeout_is_offered_no_more_than_the_partitions_longest_limit
    Handlers::Clusters.stubs(:partition_limits).returns({ 'cpu' => { 'MaxTime' => '1-00:00:00' } })
    history(usage('102', name: 'sim', state: 'TIMEOUT', run: 3600, limit: 3600))

    assert_match(/no longer than 24:00:00/, check.items.first[:findings].first.next_step)
  end

  def test_an_unlimited_partition_leaves_the_timeout_advice_alone
    Handlers::Clusters.stubs(:partition_limits).returns({ 'cpu' => { 'MaxTime' => 'UNLIMITED' } })
    history(usage('102', name: 'sim', state: 'TIMEOUT', run: 3600, limit: 3600))

    assert_includes check.items.first[:findings].first.next_step, 'A resubmit with a longer limit is the next step.'
  end

  def test_the_partitions_longest_limit_is_read_in_each_slurm_format
    { '2880' => '48:00:00', '48:00:00' => '48:00:00', '1-12' => '36:00:00', '10:30' => '0:10:30' }.each do |text, clock|
      Handlers::Clusters.stubs(:partition_limits).returns({ 'cpu' => { 'MaxTime' => text } })
      history(usage('102', name: 'sim', state: 'TIMEOUT', run: 60, limit: 60))

      assert_match(/no longer than #{clock}/, check.items.first[:findings].first.next_step, text)
    end
  end

  def test_the_partition_is_asked_once_for_all_its_limits
    Handlers::Clusters.expects(:partition_limits).once.returns({ 'cpu' => { 'MaxTime'      => '1-00:00:00',
                                                                            'MaxMemPerCPU' => '4096' } })
    Handlers::SlurmCommand.stubs(:node_memory_mb).returns(64_000)
    history(usage('102', name: 'a', state: 'TIMEOUT', run: 60, limit: 60),
            usage('103', name: 'b', state: 'OUT_OF_MEMORY', request: 8 * GIB, peak: 8 * GIB, cores: 2,
                         memory_directive: 'mem-per-cpu'))

    steps = check.items.map { |item| item[:findings].first.next_step }.join("\n")

    assert_match(/no longer than 24:00:00/, steps)
    assert_match(/already asks for the partition's most memory per CPU \(4G\)/, steps)
  end

  def test_a_failed_limits_lookup_leaves_the_advice_as_before
    Handlers::Clusters.stubs(:partition_limits).returns({})
    history(usage('102', name: 'sim', state: 'TIMEOUT', run: 3600, limit: 3600))

    assert_includes check.items.first[:findings].first.next_step, 'A resubmit with a longer limit is the next step.'
  end

  def test_a_failure_whose_latest_run_failed_is_still_offered_a_resubmit
    history(usage('103', name: 'sim', state: 'OUT_OF_MEMORY', request: 512 * MIB, peak: 512 * MIB),
            usage('102', name: 'sim', request: GIB, peak: 700 * MIB))

    step = check.items.first[:findings].first.next_step

    assert_match(/A resubmit with that change is the next step\.\z/, step)
    assert_match(/The runs at 1G completed\./, step)
  end

  def test_the_latest_run_sentences_are_statements
    [[usage('102', name: 'sim', request: GIB, peak: 700 * MIB), nil],
     [usage('102', name: 'sim', request: GIB, peak: 700 * MIB, interactive: true), true]].each do |latest, sessions|
      history(usage('103', name: 'sim', state: 'OUT_OF_MEMORY', request: 256 * MIB, peak: 256 * MIB,
                           interactive: sessions || false), latest)
      step = check(include_sessions: sessions || false).items.first[:findings].first.next_step

      refute_match(/(?:\A|[.;:,]\s+)(?:ask\sfor|keep\sthe|make\ssure|check\sthe|use\sa)\b/i, step)
    end
  end

  def test_a_clean_run_goes_before_a_resubmit_there
    history(usage('103', name: 'sim', state: 'OUT_OF_MEMORY', request: 2 * GIB, peak: 2 * GIB),
            usage('102', name: 'sim', request: GIB, peak: 700 * MIB))

    step = check.items.first[:findings].first.next_step

    assert_match(/The runs at 1G completed\. A resubmit there with that change is the next step\.\z/, step)
  end

  def test_a_clean_run_goes_before_the_script_edit_note
    group = Handlers::CheckMyJobs::Group.allocate
    step = group.send(:before_offer, 'For next time, --mem=2G is the request to make. ' \
                                     'The script can be edited for that.',
                      'The runs at 1G completed.')

    assert_equal 'For next time, --mem=2G is the request to make. The runs at 1G completed. ' \
                 'The script can be edited for that.', step
  end

  def test_a_session_failure_a_later_run_fixed_gets_neither_offer
    history(usage('103', name: 'sim', request: GIB, peak: 700 * MIB, interactive: true),
            usage('102', name: 'sim', state: 'OUT_OF_MEMORY', request: 256 * MIB, peak: 256 * MIB, interactive: true))

    step = check(include_sessions: true).items.first[:findings].first.next_step

    refute_match(/resubmit|can be edited/i, step)
    assert_match(/The latest session, at 1G, completed/, step)
  end

  # The failed run's grow figure (512M x 1.5 or peak x 2) is below what the
  # latest run asked for; the suggestion must not push back under it.
  def test_a_failure_a_later_run_fixed_suggests_no_less_than_the_latest_request
    history(usage('103', name: 'sim', request: 2 * GIB, peak: 700 * MIB),
            usage('102', name: 'sim', state: 'OUT_OF_MEMORY', request: 256 * MIB, peak: 256 * MIB))

    finding = check.items.first[:findings].first

    assert_equal({ mem: '2G' }, finding.suggestion)
    assert_match(/The latest run, at 2G, completed/, finding.next_step)
  end

  def fixed_failure_suggestion(**latest)
    history(usage('103', name: 'sim', peak: 700 * MIB, **latest),
            usage('102', name: 'sim', state: 'OUT_OF_MEMORY', request: 256 * MIB, peak: 256 * MIB,
                         cores: latest.fetch(:cores, 1), gpus: latest.fetch(:gpus, 0)))
    check.items.first[:findings].first.suggestion
  end

  # 10G over 3 CPUs is 3.33G a CPU; sbatch takes a size a person writes, never
  # below what the run asked for.
  def test_a_fixed_per_cpu_failure_suggests_a_rounded_size_not_below_the_request
    assert_equal({ mem_per_cpu: '4G' },
                 fixed_failure_suggestion(request: 10 * GIB, cores: 3, memory_directive: 'mem-per-cpu'))
  end

  def test_a_fixed_per_gpu_failure_suggests_a_rounded_size
    assert_equal({ mem_per_gpu: '4G' },
                 fixed_failure_suggestion(request: 10 * GIB, gpus: 3, memory_directive: 'mem-per-gpu'))
  end

  def test_a_fixed_failure_with_an_unknown_directive_gives_both_forms
    assert_equal({ mem: '10G', mem_per_cpu: '4G' },
                 fixed_failure_suggestion(request: 10 * GIB, cores: 3, memory_directive: nil))
  end

  def test_a_fixed_failure_with_no_unit_count_gives_no_per_unit_size
    assert_equal({}, fixed_failure_suggestion(request: 10 * GIB, cores: 0, memory_directive: 'mem-per-cpu'))
    assert_equal({}, fixed_failure_suggestion(request: 10 * GIB, gpus: 0, memory_directive: 'mem-per-gpu'))
  end

  def test_a_fixed_failure_with_no_figure_for_the_latest_run_keeps_its_setting
    history(usage('103', name: 'sim', request: GIB, peak: 700 * MIB, memory_per_node: nil),
            usage('102', name: 'sim', state: 'OUT_OF_MEMORY', request: 256 * MIB, peak: 256 * MIB))

    finding = check.items.first[:findings].first

    assert_equal 'The latest run completed; the setting it used is the one to keep; ' \
                 'the script can be edited to make sure it asks for that.',
                 finding.next_step
    assert_empty finding.suggestion
  end

  def test_recent_job_ids_are_plain_ids_most_recent_first
    out = ["4300019\x1F2026-11-28T16:08:25\n", "4300111\x1F2026-11-29T20:51:24\n",
           "123_[1-5]\x1F2026-11-29T21:00:00\n", "4300058\x1F2026-11-28T19:53:23\n", "\n"].join
    Handlers::SlurmCommand.expects(:call!)
                          .with(@adapter, 'sacct', '-X', '-n', '-P', '--delimiter', "\x1F", '-u', 'jesse',
                                '-S', 'now-3days', '-E', 'now', '-o', 'JobID,Submit')
                          .returns(out)

    assert_equal ['4300111', '4300058', '4300019'], Handlers::SlurmCommand.recent_job_ids(@adapter, 'jesse', 3)
  end

  def test_recent_job_ids_refuse_a_missing_user
    Handlers::SlurmCommand.expects(:call!).never

    assert_raises(Handlers::ConfigurationError) { Handlers::SlurmCommand.recent_job_ids(@adapter, ' ', 7) }
  end

  # sacct that fails gives nothing, which is not the same as no jobs.
  def test_recent_job_ids_say_when_sacct_gave_no_answer
    Handlers::SlurmCommand.stubs(:call!).returns(nil)

    assert_raises(Handlers::AdapterError) { Handlers::SlurmCommand.recent_job_ids(@adapter, 'jesse', 7) }
  end

  def id_query(from, till = nil)
    [@adapter, 'sacct', '-X', '-n', '-P', '--delimiter', "\x1F", '-u', 'jesse', '-S', from,
     *(till ? ['-E', till] : []), '-o', 'JobID,Submit']
  end

  # A site that refuses a range this wide: the range is read in week-long
  # pieces, newest first and each with an end, and a job seen in two pieces
  # is listed once.
  def test_recent_job_ids_read_a_refused_range_in_pieces
    order = sequence('pieces')
    command = Handlers::SlurmCommand
    command.expects(:call!).with(*id_query('now-20days', 'now')).in_sequence(order)
           .raises(Handlers::AdapterError, 'sacct: error: Too wide of a date range in query')
    command.expects(:call!).with(*id_query('now-7days', 'now')).in_sequence(order)
           .returns("4300111\x1F2026-11-29T20:51:24\n")
    command.expects(:call!).with(*id_query('now-14days', 'now-7days')).in_sequence(order)
           .returns("4300058\x1F2026-11-22T19:53:23\n4300111\x1F2026-11-29T20:51:24\n")
    command.expects(:call!).with(*id_query('now-20days', 'now-14days')).in_sequence(order)
           .returns("4300019\x1F2026-11-14T16:08:25\n")

    assert_equal ['4300111', '4300058', '4300019'], command.recent_job_ids(@adapter, 'jesse', 20)
  end

  # Any other failure, or a refusal of a range no wider than a piece, is
  # still a failure: nothing would be gained by splitting.
  # sacct's own words reach the check for a refusal: ood_core raises them
  # from its private command runner.
  def test_a_failed_command_raises_with_what_it_said
    slurm = Object.new
    slurm.define_singleton_method(:call) { |*| raise OodCore::Job::Adapters::Slurm::Batch::Error, 'sacct: error: nope' }
    slurm.singleton_class.send(:private, :call)
    adapter = Object.new
    adapter.instance_variable_set(:@slurm, slurm)

    error = assert_raises(Handlers::AdapterError) { Handlers::SlurmCommand.call!(adapter, 'sacct') }
    assert_equal 'sacct: error: nope', error.message
    assert_nil Handlers::SlurmCommand.run(adapter, 'sacct')
  end

  def test_recent_job_ids_do_not_split_a_week_or_another_failure
    Handlers::SlurmCommand.expects(:call!).once
                          .raises(Handlers::AdapterError, 'sacct: error: Too wide of a date range in query')
    assert_raises(Handlers::AdapterError) { Handlers::SlurmCommand.recent_job_ids(@adapter, 'jesse', 7) }

    Handlers::SlurmCommand.unstub(:call!)
    Handlers::SlurmCommand.expects(:call!).once.raises(Handlers::AdapterError, 'slurmdbd: connection refused')
    assert_raises(Handlers::AdapterError) { Handlers::SlurmCommand.recent_job_ids(@adapter, 'jesse', 30) }
  end

  def test_failures_rank_by_work_lost
    quick = (1..3).map do |n|
      usage("10#{n}", name: 'quick', state: 'OUT_OF_MEMORY', run: 20, request: 256 * MIB, peak: 256 * MIB)
    end
    long = usage('100', name: 'long-sim', state: 'TIMEOUT', run: 6 * 3600, limit: 6 * 3600)
    history(*quick, long)

    result = check

    assert_equal([['long-sim', 'out_of_time'], ['quick', 'out_of_memory']],
                 result.items.map { |i| [i[:job_name], i[:findings].first.rule] })
  end

  def test_one_slightly_oversized_job_is_not_volunteered
    history(usage('200', run: 3600, limit: 4500, peak: 600 * MIB))

    result = check

    assert_equal 1, result.looked_at
    assert_empty result.items
    assert_equal 0, result.left_out
  end

  def test_forty_oversized_runs_are_one_item
    runs = (1..40).map { |n| usage((3000 + n).to_s, name: 'align', run: 3600, limit: 4500, peak: 300 * MIB) }
    history(*runs.reverse)

    result = check

    assert_equal 1, result.items.size
    item = result.items.first
    assert_equal 40, item[:runs]
    assert_equal runs.map(&:id).sort, item[:job_ids].sort
    assert_equal ['memory_unused'], rule_names(item)
    # The unused memory is the group's, summed over its runs.
    assert_in_delta 40 * (1024 - 300) / 1024.0, item[:findings].first.unused[:memory_gb_hours], 0.2
  end

  def test_a_group_with_a_memory_failure_is_not_told_to_ask_for_less
    completed = (1..3).map { |n| usage("40#{n}", run: 3600, limit: 4500, peak: 400 * MIB) }
    failed = usage('404', state: 'OUT_OF_MEMORY', run: 1800, limit: 4500, peak: GIB)
    history(failed, *completed.reverse)

    result = check

    assert_equal 1, result.items.size
    assert_equal ['out_of_memory'], rule_names(result.items.first)
    assert_match(/runs at 1G completed/, result.items.first[:findings].first.next_step)
  end

  # A run that completed though a step ran out of memory, as when an srun
  # step dies and the script carries on.
  def completed_with_oom_step(id)
    usage(id, request: 4 * GIB, peak: 100 * MIB, step_states: ['COMPLETED', 'OUT_OF_MEMORY'])
  end

  # Neither run failed, and neither got through at 4G without a memory
  # kill, so 4G is not named as a request that worked.
  def test_completed_runs_with_an_out_of_memory_step_are_not_failed_or_good_requests
    history(completed_with_oom_step('602'), completed_with_oom_step('601'))

    item = check.items.first

    assert_equal ['out_of_memory'], rule_names(item)
    assert_empty item[:failed_ids]
    refute_match(/runs at 4G completed/, item[:findings].first.next_step)
  end

  def test_a_failed_run_and_a_completed_run_with_an_out_of_memory_step_at_the_same_request
    failed = usage('612', state: 'OUT_OF_MEMORY', request: 4 * GIB, peak: 4 * GIB)
    history(failed, completed_with_oom_step('611'))

    item = check.items.first

    assert_equal ['out_of_memory'], rule_names(item)
    assert_equal ['612'], item[:failed_ids]
    refute_match(/runs at 4G completed/, item[:findings].first.next_step)
  end

  def test_a_group_with_a_timeout_is_not_told_to_ask_for_less_time
    completed = (1..3).map { |n| usage("45#{n}", run: 3600, limit: 4 * 3600) }
    timed_out = usage('454', state: 'TIMEOUT', run: 4 * 3600, limit: 4 * 3600)
    history(timed_out, *completed.reverse)

    item = check.items.first

    assert_includes rule_names(item), 'out_of_time'
    refute_includes rule_names(item), 'time_unused'
  end

  def test_group_suggestion_uses_the_largest_peak_and_longest_run
    runs = [usage('501', run: 3600, limit: 8 * 3600, peak: 100 * MIB),
            usage('502', run: 3 * 3600, limit: 8 * 3600, peak: 200 * MIB),
            usage('503', run: 2 * 3600, limit: 8 * 3600, peak: 300 * MIB)]
    history(*runs.reverse)

    item = check.items.first
    found = item[:findings].to_h { |finding| [finding.rule, finding] }

    assert_equal({ mem: '400M' }, found['memory_unused'].suggestion)
    assert_equal({ time: '3:45:00' }, found['time_unused'].suggestion)
  end

  def test_one_stalled_run_does_not_give_a_busy_group_a_cores_finding
    runs = (1..39).map { |i| usage((100 + i).to_s, name: 'sweep', cores: 16, cpu: 95) }
    runs << usage('99', name: 'sweep', cores: 16, cpu: 6, run: 3 * 3600, limit: 4 * 3600)
    history(*runs)

    assert_empty check.items.flat_map { |item| rule_names(item) } & ['cores_unused', 'did_not_run']
  end

  def test_a_group_that_always_uses_one_core_of_sixteen_is_strongly_cores_unused
    runs = (1..4).map { |i| usage((200 + i).to_s, name: 'serial', cores: 16, cpu: 5.0 + (i * 0.25)) }
    history(*runs)

    found = check.items.first[:findings].find { |finding| finding.rule == 'cores_unused' }

    assert_equal :strong, found.strength
    assert_equal({ cpus: 1 }, found.suggestion)
  end

  def test_a_cores_finding_quotes_the_busiest_run_with_numbers_that_agree
    runs = [usage('301', name: 'mix', cores: 16, cpu: 30, run: 3 * 3600, limit: 4 * 3600),
            usage('302', name: 'mix', cores: 16, cpu: 10, run: 3 * 3600, limit: 4 * 3600),
            usage('303', name: 'mix', cores: 16, cpu: 20, run: 3 * 3600, limit: 4 * 3600)]
    history(*runs)

    found = check.items.first[:findings].find { |finding| finding.rule == 'cores_unused' }

    assert_includes found.evidence, '30%'
    assert_includes found.evidence, Handlers::Findings.clock(16 * 3 * 3600 * 0.3)
  end

  def test_one_idle_gpu_run_does_not_give_a_busy_gpu_group_a_gpu_finding
    runs = (1..5).map { |i| usage((400 + i).to_s, name: 'train', gpus: 1, gpu: 80) }
    runs << usage('399', name: 'train', gpus: 1, gpu: 0, run: 3 * 3600, limit: 4 * 3600)
    history(*runs)

    refute_includes check.items.flat_map { |item| rule_names(item) }, 'gpu_unused'
  end

  def test_sessions_are_left_out_unless_asked
    session = usage('600', name: 'ondemand/sys/dashboard/sys/jupyter', run: 10 * 3600, limit: 12 * 3600,
                           gpus: 1, gpu: 5, interactive: true)
    history(session)

    assert_empty check.items

    item = check(include_sessions: true).items.first
    assert_equal ['idle_session'], rule_names(item)
    assert_equal ['600'], item[:job_ids]
  end

  def test_a_cluster_without_history_is_skipped_with_a_generic_reason
    broken = mock_cluster(id: 'broken')
    broken_adapter = mock('broken_adapter')
    broken.stubs(:job_adapter).returns(broken_adapter)
    other = mock_cluster(id: 'pbs', adapter: 'pbspro')
    @clusters = [broken, @cluster, other]
    Handlers::SlurmCommand.stubs(:recent_job_ids).with(broken_adapter, 'jesse', 7)
                          .raises(Handlers::AdapterError, 'sacct: error: slurmdbd: connection refused')
    history(usage('700', name: 'oom', state: 'OUT_OF_MEMORY', run: 20, request: 256 * MIB, peak: 256 * MIB))

    result = Handlers::CheckMyJobs.run(clusters: @clusters, user: 'jesse')

    assert_equal ['hpc'], result.clusters
    assert_equal ["broken: job history isn't available"], result.skipped
    assert_equal(['oom'], result.items.map { |i| i[:job_name] })
  end

  def test_a_named_cluster_on_another_scheduler_says_it_has_no_history_here
    @clusters = [mock_cluster(id: 'pbs', adapter: 'pbspro')]
    Handlers::SlurmCommand.expects(:recent_job_ids).never

    result = Handlers::CheckMyJobs.run(clusters: @clusters, cluster_id: 'pbs', user: 'jesse')

    assert_equal ["pbs: job history isn't available"], result.skipped
    assert_empty result.clusters
  end

  def test_at_most_five_items_and_three_failures
    failures = (1..6).map do |n|
      usage("80#{n}", name: "fail-#{n}", state: 'OUT_OF_MEMORY', run: 20, request: 256 * MIB, peak: 256 * MIB)
    end
    plain = (1..3).flat_map do |n|
      (1..3).map { |r| usage("9#{n}#{r}", name: "big-#{n}", run: 3600, limit: 4500, peak: 300 * MIB) }
    end
    history(*failures, *plain)

    result = check

    assert_equal 5, result.items.size
    assert_equal(3, result.items.count { |i| i[:findings].first.failure })
    assert_equal 4, result.left_out
  end

  def test_capped_history_is_reported
    OodApi::EfficiencySettings.stubs(:for).returns(rules(check_max_jobs: 2))
    runs = (1..5).map { |n| usage("95#{n}") }.reverse
    Handlers::SlurmCommand.stubs(:recent_job_ids).returns(runs.map(&:id))
    Handlers::Jobs.expects(:usage_for).with(@cluster, ['955', '954'], anything)
                  .returns(runs.first(2).to_h { |u| [u.id, u] })

    result = check

    assert_equal 2, result.looked_at
    assert_equal({ 'hpc' => 5 }, result.capped)
  end

  # A cluster whose usage can't be read after its job list is skipped, and
  # not also said to be capped.
  def test_a_cluster_failing_after_its_job_list_is_not_said_to_be_capped
    OodApi::EfficiencySettings.stubs(:for).returns(rules(check_max_jobs: 2))
    Handlers::SlurmCommand.stubs(:recent_job_ids).returns(['5', '4', '3'])
    Handlers::Jobs.stubs(:usage_for).raises(Handlers::AdapterError, 'sacct: error: slurmdbd: connection refused')

    result = check

    assert_empty result.capped
    assert_equal ["hpc: job history isn't available"], result.skipped
    refute_includes result.clusters, 'hpc'
  end

  def test_another_users_jobs_are_not_looked_at
    history(usage('990', owner: 'whimb', state: 'OUT_OF_MEMORY', run: 20, request: 256 * MIB, peak: 256 * MIB))

    result = check

    assert_equal 0, result.looked_at
    assert_empty result.items
  end

  def test_days_are_checked
    assert_raises(Handlers::ValidationError) { check(days: 31) }
    assert_raises(Handlers::ValidationError) { check(days: 0) }
    assert_raises(Handlers::ValidationError) { check(days: (+"7\xFF ").force_encoding(Encoding::UTF_8)) }
  end

  def test_no_days_means_the_default
    assert_equal Handlers::Jobs::HISTORY_DAYS, Handlers::CheckMyJobs.check_days(nil)
    assert_equal Handlers::Jobs::HISTORY_DAYS, Handlers::CheckMyJobs.check_days(' ')
  end

  def test_a_job_that_failed_on_its_own_exit_is_a_failure_item
    history(usage('104', name: 'sim', cpu: 99),
            usage('103', name: 'bad-input', state: 'FAILED', run: 0, exit_code: '2:0'))

    item = check.items.first

    assert_equal 'bad-input', item[:job_name]
    assert_equal ['103'], item[:failed_ids]
    assert_equal ['failed'], rule_names(item)
    assert_equal 'It failed with exit code 2.', item[:findings].first.summary
  end

  def test_a_failed_job_a_later_run_got_through_says_so
    history(usage('104', name: 'sim', cpu: 99),
            usage('103', name: 'sim', state: 'FAILED', run: 60, exit_code: '1:0'))

    finding = check.items.first[:findings].first

    assert_equal 'failed', finding.rule
    assert_equal 'The latest run completed.', finding.next_step
    assert_empty finding.suggestion
  end

  def test_a_fixed_failure_ranks_below_clear_waste
    history(usage('105', name: 'big', cores: 16, cpu: 5),
            usage('104', name: 'sim', cpu: 99),
            usage('103', name: 'sim', state: 'FAILED', run: 60, exit_code: '1:0'))

    assert_equal(['big', 'sim'], check.items.map { |item| item[:job_name] })
  end
end

# The check_my_jobs tool's answer, from the demo history.
class CheckMyJobsToolTest < Minitest::Test
  include OodApi::Tools
  include TestHelpers
  include SacctFixtures

  def setup
    @cluster = mock_cluster(id: 'hpc')
    @adapter = mock('adapter')
    @cluster.stubs(:job_adapter).returns(@adapter)
    @adapter.stubs(:info_where_owner).returns([])
    OodApi::SiteClusters.stubs(:all).returns([@cluster])
    OodApi::ProcessUser.stubs(:name).returns('jesse')
    Handlers::Sessions.stubs(:records).returns([])
    Handlers::Jobs.stubs(:script_text).returns(nil)
    Handlers::Clusters.stubs(:partition_limits).returns({ 'cpu' => { 'MaxMemPerNode' => 'UNLIMITED' } })
    Handlers::SlurmCommand.stubs(:node_memory_mb).returns(3800)
  end

  def demo_ids
    HandlersCheckMyJobsTest::DEMO_IDS
  end

  def tool_text(**params)
    CheckMyJobsTool.call(server_context: nil, **params).to_h[:content].first[:text]
  end

  def test_the_answer_lists_each_item_with_its_runs_and_findings
    Handlers::SlurmCommand.stubs(:recent_job_ids).with(@adapter, 'jesse', 7).returns(demo_ids)
    Handlers::SlurmCommand.stubs(:usage_rows).with(@adapter, demo_ids, user: 'jesse')
                          .returns(fixture_usage_rows(demo_ids))

    text = tool_text(cluster_id: 'hpc')

    assert text.start_with?("Looked at 11 finished jobs on hpc over the last 7 days.\n")
    assert_includes text, '6 runs of fit-curves on hpc (jobs 4300111, 4300109, 4300060, 4300058, 4300021, 4300019)'
    assert_includes text, '3 of them failed: 4300109, 4300058, 4300019.'
    assert_includes text, '1 run of train-model on hpc (job 4300072)'
    assert_includes text, '4 runs of align-reads on hpc'
    assert_match(/^Findings:\n- It ran out of memory: .* Rule: /, text)
    assert_match(/^- It used about 15% of the memory it asked for: .* Rule: /, text)
    # Strength orders the items; it is not written beside them.
    refute_match(/\b(strong|plain)\b/i, text)
    refute_match(/\b(memory|time|gpu|cores)_unused\b|\bout_of_(memory|time)\b/, text)
    assert text.end_with?("get_job gives the detail for one job.\n\nNow: nothing queued or running on hpc.")
    refute_includes text, 'looked at the'
  end

  def test_nothing_eligible_is_said_plainly
    Handlers::SlurmCommand.stubs(:recent_job_ids).returns(['4300021'])
    Handlers::SlurmCommand.stubs(:usage_rows).returns(fixture_usage_rows(['4300021']))

    text = tool_text(cluster_id: 'hpc', days: 3)

    assert_equal "Looked at 1 finished job on hpc over the last 3 days.\nNothing in them stands out to change." \
                 "\n\nNow: nothing queued or running on hpc.",
                 text
  end

  def test_a_capped_and_a_skipped_cluster_are_said
    broken = mock_cluster(id: 'broken')
    broken.stubs(:job_adapter).returns(mock('broken_adapter', info_where_owner: []))
    OodApi::SiteClusters.stubs(:all).returns([@cluster, broken])
    OodApi::EfficiencySettings.stubs(:for).returns(
      OodApi::EfficiencySettings::Rules.new(*OodApi::EfficiencySettings::DEFAULTS.merge(check_max_jobs: 2).values,
                                            [], Set.new)
    )
    Handlers::SlurmCommand.stubs(:recent_job_ids).with(@adapter, 'jesse', 7).returns(demo_ids)
    Handlers::SlurmCommand.stubs(:recent_job_ids).with(broken.job_adapter, 'jesse', 7)
                          .raises(Handlers::AdapterError, 'sacct: error: slurmdbd: connection refused')
    Handlers::SlurmCommand.stubs(:usage_rows).with(@adapter, demo_ids.first(2), user: 'jesse')
                          .returns(fixture_usage_rows(demo_ids.first(2)))

    text = tool_text

    assert_includes text, 'On hpc it looked at the 2 most recent of 11.'
    assert_includes text, "broken: job history isn't available"
    refute_includes text, 'slurmdbd'
  end

  def test_no_jobs_at_all_is_said_plainly
    Handlers::SlurmCommand.stubs(:recent_job_ids).returns([])

    assert_equal "Looked at 0 finished jobs on hpc over the last 7 days.\nThere were no finished jobs to look at." \
                 "\n\nNow: nothing queued or running on hpc.",
                 tool_text(cluster_id: 'hpc')
  end

  def test_groups_beyond_five_are_counted
    result = Handlers::CheckMyJobs::Result.new(looked_at: 9, capped: {}, clusters: ['hpc'], skipped: [], items: [
                                                 { cluster_id: 'hpc', job_name: 'a', job_ids: ['1'], runs: 1,
                                                   failed_ids: ['1'], findings: [] }
                                               ], left_out: 4, sessions_left_out: 1)

    text = CheckMyJobsTool.answer(result, 7)

    assert_includes text, '1 interactive session left out; include_sessions looks at them too.'
    assert text.end_with?('4 more groups of similar runs (same name, partition and cores) have findings not shown ' \
                          'here. get_job gives the detail for one job.')
    refute_includes text, 'Now'
    result.left_out = 1
    assert_includes CheckMyJobsTool.answer(result, 7),
                    '1 more group of similar runs (same name, partition and cores) has findings not shown here.'
  end

  def test_days_out_of_range_is_an_error
    result = CheckMyJobsTool.call(server_context: nil, days: 60).to_h

    assert result[:isError]
    assert_includes result[:content].first[:text], 'days must be between 1 and 30'
  end

  def queued(id, name, status, **native)
    OodCore::Job::Info.new(id: id, job_name: name, status: status, native: native)
  end

  def test_the_answer_ends_with_the_jobs_queued_or_running_now
    Handlers::SlurmCommand.stubs(:recent_job_ids).returns([])
    start = (Time.now + 3600).strftime('%Y-%m-%dT%H:%M:%S')
    waiting = queued('4300020', 'growth-report', :queued, reason: 'BeginTime', start_time: start)
    @adapter.stubs(:info_where_owner).with('jesse').returns(
      [queued('4300030', 'train', :running), waiting, queued('4300031', 'tidy', :queued_held),
       queued('4300019', 'done', :completed)]
    )

    now = tool_text(cluster_id: 'hpc').split("\n\n").last

    assert_match(/\ANow on hpc: 4300030 \(train\) running; 4300020 \(growth-report\) waiting, reason=BeginTime, /,
                 now)
    assert_includes now, '; 4300031 (tidy) held.'
    refute_includes now, '4300019'
  end

  def test_a_long_queue_is_cut_short_and_an_unreadable_one_is_said
    other = mock_cluster(id: 'other')
    other.stubs(:job_adapter).returns(mock('other_adapter'))
    other.job_adapter.stubs(:info_where_owner).raises(OodCore::JobAdapterError, 'squeue: timed out')
    OodApi::SiteClusters.stubs(:all).returns([@cluster, other])
    OodApi::Tools::Efficiency.stubs(:slurm?).returns(true)
    Handlers::SlurmCommand.stubs(:recent_job_ids).returns([])
    waiting = (1..5).map { |n| queued("60#{n}", "w#{n}", :queued) }
    running = (1..2).map { |n| queued("50#{n}", "r#{n}", :running) }
    @adapter.stubs(:info_where_owner).returns(waiting + running)

    now = tool_text.split("\n\n").last

    assert_includes now, 'Now on hpc: 501 (r1) running; 502 (r2) running; 601 (w1) waiting; '
    assert_includes now, '603 (w3) waiting; and 2 more, which list_jobs lists.'
    assert_includes now, 'Now on other: the queue could not be read.'
    refute_includes now, 'timed out'
  end

  def test_a_pending_array_is_named_by_its_range
    Handlers::SlurmCommand.stubs(:recent_job_ids).returns([])
    @adapter.stubs(:info_where_owner).returns([queued('4300100', 'sweep', :queued,
                                                      array_job_task_id: '4300100_[1-100]')])

    assert_includes tool_text(cluster_id: 'hpc'), 'Now on hpc: 4300100_[1-100] (sweep) waiting.'
  end

  def test_a_scheduler_that_timed_out_is_not_asked_again
    Handlers::SlurmCommand.stubs(:recent_job_ids).raises(Handlers::SchedulerUnavailableError, 'timed out')
    @adapter.expects(:info_where_owner).never

    assert_includes tool_text(cluster_id: 'hpc'), 'Now on hpc: the queue could not be read.'
  end

  def test_the_tool_says_when_to_use_it
    assert_includes CheckMyJobsTool.description, "Use it when the user asks how their jobs are doing or doesn't " \
                                                 'know what to ask.'
  end
end
