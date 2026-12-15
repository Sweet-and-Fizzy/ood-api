# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../support/sacct_fixtures'
require_relative '../../app/handlers/job_usage'
require_relative '../../app/handlers/findings'

class HandlersJobUsageTest < Minitest::Test
  include SacctFixtures

  SEP = Handlers::SlurmCommand::SEPARATOR

  def setup
    @adapter = Object.new
    @cluster = Struct.new(:job_adapter, :id).new(@adapter, :cluster1)
    # The jobs in these tests are jesse's, and ood-api runs as jesse.
    OodApi::ProcessUser.stubs(:name).returns('jesse')
  end

  # Usage for a demo job, through usage_for with sacct answering from the
  # captured output.
  def demo_usage(id)
    Handlers::Files.stubs(:read).raises(Handlers::NotFoundError, 'File not found')
    stub_sacct(jobs:  sacct_output('demo_hpc_jobs.txt', JOB_COLUMNS, ids: [id]),
               steps: sacct_output('demo_hpc_steps.txt', STEP_COLUMNS, ids: [id]))
    Handlers::Jobs.usage_for(@cluster, [id]).fetch(id)
  end

  # Answers the jobs call (with or without SubmitLine) and the steps call.
  def stub_sacct(jobs:, steps:, jobs_without_submit_line: nil)
    Handlers::SlurmCommand.stubs(:run).with { |_adapter, command| command == 'sacct' }.returns(nil)
    Handlers::SlurmCommand.stubs(:run).with { |_a, _c, *args| jobs_call?(args, submit_line: true) }.returns(jobs)
    Handlers::SlurmCommand.stubs(:run).with { |_a, _c, *args| jobs_call?(args, submit_line: false) }
                          .returns(jobs_without_submit_line)
    Handlers::SlurmCommand.stubs(:run).with { |_a, _c, *args| !args.include?('-X') }.returns(steps)
  end

  def jobs_call?(args, submit_line:)
    args.include?('-X') && args.last.include?('SubmitLine') == submit_line
  end

  def job_row(**fields)
    {
      'JobID' => '7', 'State' => 'COMPLETED', 'ReqMem' => '4G', 'ReqCPUS' => '4', 'AllocCPUS' => '4',
      'NNodes' => '1', 'Elapsed' => '01:00:00', 'Timelimit' => '02:00:00',
      'ReqTRES' => 'billing=4,cpu=4,mem=4G,node=1', 'AllocTRES' => 'billing=4,cpu=4,mem=4G,node=1',
      'Partition' => 'cpu', 'User' => 'jesse', 'JobName' => 'fit-curves', 'AdminComment' => '',
      'SubmitLine' => 'sbatch run.sh', 'TotalCPU' => '02:00:00'
    }.merge(fields.transform_keys(&:to_s))
  end

  def step(id, ntasks, maxrss, state: 'COMPLETED')
    { 'JobID' => id, 'State' => state, 'NTasks' => ntasks.to_s, 'MaxRSS' => maxrss.to_s, 'TotalCPU' => '00:01:00' }
  end

  def line(*values)
    "#{values.join(SEP)}\n"
  end

  def job_line(id, state: 'COMPLETED', name: 'run', submit_line: 'sbatch run.sh', work_dir: '/home/jesse')
    line(id, state, '1G', '1', '1', '1', '00:10:00', '01:00:00', 'billing=1,cpu=1,mem=1G,node=1',
         'billing=1,cpu=1,mem=1G,node=1', 'cpu', 'jesse', name, '', work_dir, submit_line)
  end

  def alice_line(id, **fields)
    job_line(id, **fields).sub("#{SEP}jesse#{SEP}", "#{SEP}alice#{SEP}")
  end

  def test_demo_oom_job_keeps_its_step_state_and_peak
    usage = demo_usage('4300019')
    assert_equal 'FAILED', usage.state
    assert_includes usage.step_states, 'CANCELLED BY 0'
    assert_equal 512_909_312, usage.memory_peak
    assert_equal 256 * (1024**2), usage.memory_requested
  end

  def test_demo_align_reads_from_jobstats
    usage = demo_usage('4300073')
    assert_equal 'Jobstats', usage.source
    assert usage.memory_trusted
    assert_in_delta 100.0, usage.cpu_percent, 1.0
    assert_equal 'mem', usage.memory_directive
  end

  def test_demo_train_model_counts_one_gpu_measured_idle
    usage = demo_usage('4300072')
    assert_equal [1, 0.0, 1], [usage.gpus, usage.gpu_percent, usage.gpu_idle_count]
  end

  def test_memory_is_untrusted_when_any_step_ran_several_tasks
    usage = Handlers::JobUsage.of(job_row(ReqMem: '4G', NNodes: '1'),
                                  [step('7.batch', 1, 300 * (1024**2)), step('7.0', 8, 200 * (1024**2))])
    refute usage.memory_trusted
    assert_equal 'estimate', usage.memory_note
    assert_equal 1900 * (1024**2), usage.memory_peak
    assert_nil usage.memory_peak_node
  end

  def concurrent_farm_steps
    gib = 1024**3
    [step('7.batch', 1, 20 * gib), step('7.extern', 1, 1000)] + (0..3).map { |i| step("7.#{i}", 1, 10 * gib) }
  end

  def test_concurrent_single_task_steps_are_summed_and_capped_at_the_request
    usage = Handlers::JobUsage.of(job_row(ReqMem: '48G', SubmitLine: 'sbatch --mem=48G farm.sh'), concurrent_farm_steps)
    assert usage.memory_trusted
    assert_equal 48 * (1024**3), usage.memory_peak
    assert_equal 48 * (1024**3), usage.memory_peak_node
    rules = OodApi::EfficiencySettings::Rules.new(*OodApi::EfficiencySettings::DEFAULTS.values, Set.new, Set.new)
    findings = Handlers::Findings.for(usage, rules: rules)
    refute_includes findings.map(&:rule), 'memory_unused'
  end

  def test_concurrent_steps_below_the_request_give_the_sum
    gib = 1024**3
    usage = Handlers::JobUsage.of(job_row(ReqMem: '96G'), concurrent_farm_steps)
    assert usage.memory_trusted
    assert_equal 60 * gib, usage.memory_peak_node
  end

  def test_estimate_sums_across_steps
    steps = [step('7.batch', 1, 300 * (1024**2)), step('7.0', 4, 100 * (1024**2)), step('7.1', 2, 50 * (1024**2))]
    usage = Handlers::JobUsage.of(job_row(ReqMem: '4G'), steps)
    assert_equal 'estimate', usage.memory_note
    assert_equal 800 * (1024**2), usage.memory_peak
  end

  def test_one_node_trusted_peak_is_the_node_peak
    usage = Handlers::JobUsage.of(job_row(NNodes: '1'), [step('7.batch', 1, 300 * (1024**2))])
    assert_equal 300 * (1024**2), usage.memory_peak_node
  end

  def test_extern_step_is_ignored_for_trust
    usage = Handlers::JobUsage.of(job_row(NNodes: '1'),
                                  [step('7.extern', 1, 1000), step('7.batch', 1, 300 * (1024**2))])
    assert usage.memory_trusted
  end

  def test_request_per_cpu_is_multiplied_out
    assert_equal 8 * 2000 * (1024**2),
                 Handlers::JobUsage.of(job_row(ReqMem: '2000Mc', ReqCPUS: '8'), []).memory_requested
  end

  def test_cores_asked_is_reqcpus_when_allocation_is_larger
    usage = Handlers::JobUsage.of(job_row(ReqCPUS: '1', AllocCPUS: '2', TotalCPU: '01:00:00',
                                          Elapsed: '01:00:00'), [])
    assert_equal [1, 2], [usage.cores_asked, usage.cores_allocated]
    assert_in_delta 100.0, usage.cpu_percent
  end

  def test_gpus_count_untyped_gres_once
    usage = Handlers::JobUsage.of(job_row(AllocTRES: 'billing=4,cpu=1,gres/gpu=1,gres/gpu:a100=1,mem=512M,node=1'),
                                  [])
    assert_equal 1, usage.gpus
    assert_equal 4, usage.billing
  end

  def test_mem_per_cpu_directive_from_submit_line_or_script
    assert_equal 'mem-per-cpu',
                 Handlers::JobUsage.of(job_row(SubmitLine: 'sbatch --mem-per-cpu=2G run.sh'), []).memory_directive
    assert_equal 'mem-per-cpu',
                 Handlers::JobUsage.of(job_row(SubmitLine: 'sbatch run.sh'), [],
                                       script_text: "#!/bin/bash\n#SBATCH --mem-per-cpu=2G\n").memory_directive
  end

  def test_mem_per_gpu_directive_from_submit_line_or_script
    assert_equal 'mem-per-gpu',
                 Handlers::JobUsage.of(job_row(SubmitLine: 'sbatch --mem-per-gpu=8G run.sh'), []).memory_directive
    assert_equal 'mem-per-gpu',
                 Handlers::JobUsage.of(job_row(SubmitLine: 'sbatch run.sh'), [],
                                       script_text: "#!/bin/bash\n#SBATCH --mem-per-gpu 8G\n").memory_directive
  end

  def test_missing_values_are_nil_not_zero
    usage = Handlers::JobUsage.of(job_row(TotalCPU: '', Elapsed: '00:00:00', ReqMem: ''), [])
    assert_nil usage.cpu_percent
    assert_nil usage.memory_peak
    assert_nil usage.gpu_percent
    assert_nil usage.memory_requested
  end

  def test_array_ranges_are_not_sent_to_sacct
    Handlers::SlurmCommand.expects(:run).with { |_a, _c, *args| args[0] == '-j' && args[1] == '123_4' }
                          .at_least_once.returns(nil)
    Handlers::SlurmCommand.expects(:run).with { |_a, _c, *args| args[1].to_s.include?('[') }.never
    assert_equal({}, Handlers::Jobs.usage_for(@cluster, ['123_4', '123_[5-100]']))
  end

  def test_array_task_steps_attach_to_their_task
    jobs = job_line('123_4') + job_line('123_5')
    steps = line('123_4', 'COMPLETED', '', '', '00:01:00') + line('123_4.batch', 'COMPLETED', '1', '1000', '00:01:00') +
            line('123_5', 'COMPLETED', '', '', '00:02:00') + line('123_5.batch', 'COMPLETED', '1', '2000', '00:02:00')
    stub_sacct(jobs: jobs, steps: steps)
    usage = Handlers::Jobs.usage_for(@cluster, ['123_4', '123_5'])
    assert_equal [1000, 2000], [usage['123_4'].memory_peak, usage['123_5'].memory_peak]
    assert_equal [60.0, 120.0], [usage['123_4'].cpu_seconds, usage['123_5'].cpu_seconds]
  end

  def test_the_exit_code_comes_from_the_jobs_own_row_in_the_steps_call
    steps = line('9', 'FAILED', '', '', '00:00:00', '2:0') + line('9.batch', 'FAILED', '1', '1000', '00:00:00', '2:0')
    stub_sacct(jobs: job_line('9', state: 'FAILED'), steps: steps)
    assert_equal '2:0', Handlers::Jobs.usage_for(@cluster, ['9']).fetch('9').exit_code
  end

  def test_usage_rows_falls_back_without_submit_line
    old = line('9', 'COMPLETED', '1G', '1', '1', '1', '00:10:00', '01:00:00', 'billing=1', 'billing=1', 'cpu',
               'jesse', 'run', '', '/home/jesse')
    stub_sacct(jobs: '', jobs_without_submit_line: old, steps: line('9.batch', 'COMPLETED', '1', '1000', '00:01:00'))
    usage = Handlers::Jobs.usage_for(@cluster, ['9']).fetch('9')
    assert_nil usage.memory_directive
    assert_equal 1000, usage.memory_peak
  end

  def test_failing_sacct_gives_no_usage_and_no_error
    Handlers::SlurmCommand.stubs(:run).returns(nil)
    assert_equal({}, Handlers::Jobs.usage_for(@cluster, ['1', '2']))
    assert_equal({ jobs: {}, steps: {} }, Handlers::SlurmCommand.usage_rows(@adapter, ['1'], user: 'jesse'))
  end

  def test_pending_and_running_rows_are_skipped
    stub_sacct(jobs: job_line('1', state: 'PENDING') + job_line('2', state: 'RUNNING') + job_line('3'), steps: '')
    assert_equal ['3'], Handlers::Jobs.usage_for(@cluster, ['1', '2', '3']).keys
  end

  def with_portal(value)
    old = ENV.fetch('OOD_PORTAL', nil)
    value ? ENV['OOD_PORTAL'] = value : ENV.delete('OOD_PORTAL')
    yield
  ensure
    old ? ENV['OOD_PORTAL'] = old : ENV.delete('OOD_PORTAL')
  end

  def test_interactive_by_name_or_session_id
    with_portal(nil) do
      assert Handlers::JobUsage.of(job_row(JobName: 'ondemand/sys/dashboard/sys/jupyter'), []).interactive
    end
    refute Handlers::JobUsage.of(job_row, []).interactive
    stub_sacct(jobs: job_line('5'), steps: '')
    assert Handlers::Jobs.usage_for(@cluster, ['5'], interactive_ids: Set['5']).fetch('5').interactive
  end

  def test_session_name_uses_the_portal_name
    with_portal('myportal') do
      assert Handlers::JobUsage.of(job_row(JobName: 'myportal/sys/jupyter'), []).interactive
      refute Handlers::JobUsage.of(job_row(JobName: 'ondemand/sys/jupyter'), []).interactive
    end
    with_portal(nil) { assert Handlers::JobUsage.of(job_row(JobName: 'ondemand/sys/x'), []).interactive }
  end

  def test_an_empty_portal_name_is_unset
    with_portal('') do
      assert Handlers::JobUsage.of(job_row(JobName: 'ondemand/sys/jupyter'), []).interactive
      refute Handlers::JobUsage.of(job_row(JobName: '/sys/jupyter'), []).interactive
    end
  end

  def test_session_work_directory_marks_a_session
    dir = '/home/u/ondemand/data/sys/dashboard/batch_connect/sys/jupyter/output/0f1e2d3c-4b5a-6978-8a9b-0c1d2e3f4a5b'
    assert Handlers::JobUsage.of(job_row(WorkDir: dir), []).interactive
    assert Handlers::JobUsage.of(job_row(WorkDir: "#{dir}/"), []).interactive
    refute Handlers::JobUsage.of(job_row(WorkDir: "#{dir}/x"), []).interactive
    refute Handlers::JobUsage.of(job_row(WorkDir: '/home/u/batch_connect/output/notauuid'), []).interactive
  end

  # salloc and srun --pty run no batch script, so they have no batch step:
  # an idle shell is idle by design, as an OnDemand session is.
  def test_a_job_with_no_batch_step_is_interactive
    salloc = [step('7.extern', 1, '1M'), step('7.0', 1, '200M')]
    assert Handlers::JobUsage.of(job_row(SubmitLine: 'salloc -c 4 --mem=8G'), salloc).interactive
    batch = [step('7.batch', 1, '200M'), step('7.extern', 1, '1M'), step('7.0', 1, '200M')]
    refute Handlers::JobUsage.of(job_row, batch).interactive
    refute Handlers::JobUsage.of(job_row, []).interactive
  end

  def test_the_demo_jobs_are_not_interactive
    ['4300019', '4300072', '4300073'].each { |id| refute demo_usage(id).interactive, id }
  end

  def test_ids_go_to_sacct_in_batches_of_two_hundred
    ids = (1..450).map(&:to_s)
    sizes = []
    Handlers::SlurmCommand.stubs(:run).with do |_a, _c, *args|
      sizes << args[1].split(',').size if args.include?('-X')
      true
    end.returns(nil)
    Handlers::SlurmCommand.usage_rows(@adapter, ids, user: 'jesse')
    # Each batch is asked with SubmitLine, then again without it when that gave nothing.
    assert_equal [200, 200, 200, 200, 50, 50], sizes
  end

  def test_duplicate_job_rows_from_a_requeue_keep_the_last
    stub_sacct(jobs: job_line('8', state: 'NODE_FAIL') + job_line('8', state: 'COMPLETED'), steps: '')
    assert_equal 'COMPLETED', Handlers::Jobs.usage_for(@cluster, ['8']).fetch('8').state
  end

  # A job id sacct gives for another user (an id reused after the counter
  # wrapped, or a site that shows everyone's accounting) is left out before
  # its script would be read, and doesn't push out the user's own row.
  def test_another_users_rows_are_left_out_before_any_script_is_read
    jobs = alice_line('6', submit_line: 'sbatch /home/alice/run.sh') + job_line('8', state: 'COMPLETED') +
           alice_line('8', state: 'FAILED', submit_line: 'sbatch /home/alice/x.sh')
    stub_sacct(jobs: jobs, steps: '')
    Handlers::Files.stubs(:read).returns("#!/bin/bash\n")
    Handlers::Files.expects(:read).with { |path:, **| path.start_with?('/home/alice') }.never

    usage = Handlers::Jobs.usage_for(@cluster, ['6', '8'], user: 'jesse')

    assert_equal ['8'], usage.keys
    assert_equal 'COMPLETED', usage['8'].state
  end

  # With no user to keep rows for, every row would be kept, so none are
  # asked for.
  def test_no_usage_is_looked_up_without_a_user
    Handlers::SlurmCommand.expects(:run).never
    Handlers::Files.expects(:read).never

    [nil, ''].each do |user|
      assert_equal({}, Handlers::Jobs.usage_for(@cluster, ['6'], user: user))
      assert_equal({ jobs: {}, steps: {} }, Handlers::SlurmCommand.usage_rows(@adapter, ['6'], user: user))
    end
  end

  def test_multi_node_memory_is_one_tasks_peak
    usage = Handlers::JobUsage.of(job_row(NNodes: '2', ReqMem: '8G'), [step('7.batch', 1, 300 * (1024**2))])
    refute usage.memory_trusted
    assert_equal 'one task', usage.memory_note
    assert_equal 300 * (1024**2), usage.memory_peak
    assert_equal 300 * (1024**2), usage.memory_peak_node
    assert_equal 4 * (1024**3), usage.memory_per_node
  end

  def test_request_per_node_is_multiplied_out
    assert_equal 2 * (1024**3), Handlers::JobUsage.of(job_row(ReqMem: '1024Mn', NNodes: '2'), []).memory_requested
  end

  def test_older_maxrss_with_a_suffix_is_read
    usage = Handlers::JobUsage.of(job_row, [step('7.batch', 1, '2048K', state: 'OUT_OF_MEMORY')])
    assert_equal 2 * (1024**2), usage.memory_peak
    assert_equal 'OUT_OF_MEMORY', usage.memory_peak_step_state
  end

  def test_time_limits_and_cpu_time_formats
    usage = Handlers::JobUsage.of(job_row(Timelimit: '1-00:00:00', TotalCPU: '1-01:02:03.500'), [])
    assert_equal 86_400, usage.limit_seconds
    assert_in_delta 90_123.5, usage.cpu_seconds
    unlimited = Handlers::JobUsage.of(job_row(Timelimit: 'UNLIMITED'), [])
    assert_nil unlimited.limit_seconds
    assert unlimited.limit_unlimited
    refute Handlers::JobUsage.of(job_row(Timelimit: ''), []).limit_unlimited
    assert_nil Handlers::JobUsage.of(job_row(Timelimit: 'Partition_Limit'), []).limit_seconds
  end

  def test_completed_and_state_case
    usage = Handlers::JobUsage.of(job_row(State: 'CANCELLED by 12'), [])
    assert_equal 'CANCELLED BY 12', usage.state
    refute usage.completed
    assert Handlers::JobUsage.of(job_row, []).completed
  end

  def test_submit_line_mem_overrides_script_mem_per_cpu
    usage = Handlers::JobUsage.of(job_row(SubmitLine: 'sbatch --mem=4G run.sh'), [],
                                  script_text: "#!/bin/bash\n#SBATCH --mem-per-cpu=2G\n")
    assert_equal 'mem', usage.memory_directive
  end

  def test_wrapped_command_is_not_read_for_directives
    usage = Handlers::JobUsage.of(job_row(SubmitLine: 'sbatch --wrap "srun --mem-per-cpu=1G x"'), [])
    assert_nil usage.memory_directive
  end

  def test_directive_is_nil_when_nothing_names_one
    dashboard = '/usr/bin/sbatch -D /x -J fit -p cpu -t 00:30:00 --export NONE --parsable'
    assert_nil Handlers::JobUsage.of(job_row(SubmitLine: dashboard), []).memory_directive
    assert_nil Handlers::JobUsage.of(job_row(SubmitLine: dashboard), [], script_text: "#!/bin/bash\necho hi\n")
                                 .memory_directive
    assert_nil Handlers::JobUsage.of(job_row(SubmitLine: nil), []).memory_directive
  end

  def test_pre_2108_req_mem_suffix_names_the_directive
    assert_equal 'mem-per-cpu', Handlers::JobUsage.of(job_row(ReqMem: '12Gc', SubmitLine: nil), []).memory_directive
    assert_equal 'mem', Handlers::JobUsage.of(job_row(ReqMem: '12Gn', SubmitLine: nil), []).memory_directive
    assert_equal 'mem', Handlers::JobUsage.of(job_row(ReqMem: '12Gc', SubmitLine: 'sbatch --mem=12G x'), [])
                                          .memory_directive
  end

  def test_a_summary_without_nodes_falls_back_to_sacct
    empty = "JS1:#{Base64.strict_encode64(Zlib.gzip(JSON.generate(nodes: {}, total_time: 10)))}"
    usage = Handlers::JobUsage.of(job_row(AdminComment: empty), [step('7.batch', 1, 1000)])
    assert_equal 'Slurm accounting', usage.source
    assert_nil usage.idle_nodes
  end

  def test_jobstats_counts_idle_nodes_and_sums_memory
    nodes = {
      'n1' => { cpus: 2, total_time: 100.0, total_memory: 1000, used_memory: 400 },
      'n2' => { cpus: 2, total_time: 0, total_memory: 1000, used_memory: 100 }
    }
    comment = "JS1:#{Base64.strict_encode64(Zlib.gzip(JSON.generate(nodes: nodes, total_time: 50, gpus: 0)))}"
    usage = Handlers::JobUsage.of(job_row(AdminComment: comment, NNodes: '2'), [])
    assert_equal [1, 2000, 500, 50, 100.0], [usage.idle_nodes, usage.memory_requested, usage.memory_peak,
                                             usage.run_seconds, usage.cpu_seconds]
    assert_equal 400, usage.memory_peak_node
    assert_nil usage.gpu_percent
  end

  def jobstats_comment(nodes)
    "JS1:#{Base64.strict_encode64(Zlib.gzip(JSON.generate(nodes: nodes, total_time: 7200, gpus: 0)))}"
  end

  def per_cpu_row(nodes)
    job_row(AdminComment: jobstats_comment(nodes), NNodes: nodes.size.to_s, ReqCPUS: '17', AllocCPUS: '17',
            ReqMem: '68G', SubmitLine: 'sbatch -n 17 --mem-per-cpu=4G mpi.sh')
  end

  def test_jobstats_peak_per_cpu_is_the_largest_over_the_nodes
    gib = 1024**3
    usage = Handlers::JobUsage.of(per_cpu_row(
                                    'a' => { cpus: 1, total_time: 7000.0, total_memory: 4 * gib,
used_memory: (3.5 * gib).to_i },
                                    'b' => { cpus: 16, total_time: 110_000.0, total_memory: 64 * gib,
used_memory: 16 * gib }
                                  ), [])
    assert_in_delta 3.5 * gib, usage.memory_peak_cpu, 1
  end

  def test_jobstats_peak_per_cpu_is_unknown_when_a_node_has_no_cpus
    nodes = { 'a' => { cpus: 0, total_time: 10.0, total_memory: 100, used_memory: 50 },
              'b' => { cpus: 4, total_time: 10.0, total_memory: 100, used_memory: 50 } }
    assert_nil Handlers::JobUsage.of(per_cpu_row(nodes), []).memory_peak_cpu
  end

  def test_sacct_peak_per_cpu_is_the_node_peak_over_the_cpus_per_node
    usage = Handlers::JobUsage.of(job_row(ReqCPUS: '4'), [step('7.batch', 1, 2 * (1024**3))])
    assert_in_delta 0.5 * (1024**3), usage.memory_peak_cpu, 1
  end

  def test_usage_for_reads_an_absolute_script_for_directives
    stub_sacct(jobs: job_line('6', submit_line: 'sbatch /home/jesse/run.sh'), steps: '')
    Handlers::Files.expects(:read).with(path: '/home/jesse/run.sh', max_size: Handlers::JobDetails::SCRIPT_LIMIT)
                   .returns("#!/bin/bash\n#SBATCH --mem-per-cpu=1G\n")
    assert_equal 'mem-per-cpu', Handlers::Jobs.usage_for(@cluster, ['6']).fetch('6').memory_directive
  end

  def test_usage_for_reads_a_shared_script_once
    lines = (1..50).map { |task| job_line("7_#{task}", submit_line: 'sbatch /home/jesse/run.sh') }.join("\n")
    stub_sacct(jobs: lines, steps: '')
    Handlers::Files.expects(:read).once.returns("#!/bin/bash\n#SBATCH --mem-per-cpu=1G\n")
    usage = Handlers::Jobs.usage_for(@cluster, (1..50).map { |task| "7_#{task}" })
    assert_equal 50, usage.size
    assert_equal ['mem-per-cpu'], usage.values.map(&:memory_directive).uniq
  end

  def test_usage_for_rereads_a_script_on_the_next_call
    stub_sacct(jobs: job_line('6', submit_line: 'sbatch /home/jesse/run.sh'), steps: '')
    Handlers::Files.expects(:read).twice.returns("#!/bin/bash\n")
    2.times { Handlers::Jobs.usage_for(@cluster, ['6']) }
  end

  def test_usage_for_reads_a_relative_script_from_the_work_dir
    stub_sacct(jobs: job_line('6', submit_line: 'sbatch run.sh', work_dir: '/home/jesse/proj'), steps: '')
    Handlers::Files.expects(:read).with(path: '/home/jesse/proj/run.sh', max_size: Handlers::JobDetails::SCRIPT_LIMIT)
                   .returns("#!/bin/bash\n#SBATCH --mem-per-cpu=1G\n")
    assert_equal 'mem-per-cpu', Handlers::Jobs.usage_for(@cluster, ['6']).fetch('6').memory_directive
  end

  def test_a_script_moved_by_chdir_is_not_read
    stub_sacct(jobs: job_line('6', submit_line: 'sbatch -D /elsewhere run.sh', work_dir: '/elsewhere'), steps: '')
    Handlers::Files.expects(:read).never
    assert_nil Handlers::Jobs.usage_for(@cluster, ['6']).fetch('6').memory_directive
  end

  def test_recorded_zero_cpu_time_is_zero_percent
    usage = Handlers::JobUsage.of(job_row(TotalCPU: '00:00:00', Elapsed: '01:00:00', ReqCPUS: '1'), [])
    assert_in_delta 0.0, usage.cpu_percent
    assert_in_delta 0.0, Handlers::JobUsage.of(job_row(TotalCPU: '00:00.000'), []).cpu_percent
    assert_nil Handlers::JobUsage.of(job_row(TotalCPU: 'n/a'), []).cpu_percent
  end

  def test_usage_for_survives_an_unreadable_script
    stub_sacct(jobs: job_line('6', submit_line: 'sbatch /home/jesse/run.sh'), steps: '')
    Handlers::Files.stubs(:read).raises(Handlers::NotFoundError, 'File not found')
    assert_nil Handlers::Jobs.usage_for(@cluster, ['6']).fetch('6').memory_directive
  end

  def test_node_memory_is_the_smallest_node
    Handlers::SlurmCommand.expects(:run).with(@adapter, 'sinfo', '-h', '-p', 'cpu', '-o', '%m')
                          .returns("192000\n64000+\n")
    assert_equal 64_000, Handlers::SlurmCommand.node_memory_mb(@adapter, 'cpu')
  end

  def test_node_memory_is_nil_when_unknown
    Handlers::SlurmCommand.stubs(:run).returns(nil)
    assert_nil Handlers::SlurmCommand.node_memory_mb(@adapter, 'cpu')
    assert_nil Handlers::SlurmCommand.node_memory_mb(@adapter, 'bad name;')
  end

  def test_the_exit_code_is_kept_as_slurm_gives_it
    assert_equal '2:0', Handlers::JobUsage.of(job_row(State: 'FAILED', ExitCode: '2:0'), []).exit_code
  end
end
