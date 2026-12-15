# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../../app/handlers/resubmit'

class ResubmitTest < Minitest::Test
  include TestHelpers

  SCRIPT = "#!/bin/bash\n#SBATCH --mem=4G\n#SBATCH --cpus-per-task=4\n#SBATCH --gres=gpu:a100:2\npython train.py\n"
  SUBMITTED = Time.at(1_800_000_000)

  def setup
    @root = File.join(Dir.mktmpdir('submitted'), 'submitted')
    Handlers::SubmittedJobs.instance_variable_set(:@root, @root)
    OodApi::ProcessUser.stubs(:name).returns('testuser')
    @cluster = mock_cluster(id: 'cluster1')
    @adapter = mock('adapter')
    @cluster.stubs(:job_adapter).returns(@adapter)
    @clusters = [@cluster]
    Handlers::SlurmCommand.stubs(:run).returns(nil)
    Handlers::SlurmCommand.stubs(:recent_rows).returns([])
    OodApi::SiteConfig.stubs(:settings).returns({})
    stand_in_for_submission_checks
  end

  # The path checks need real directories; the tests' are made up. The
  # stand-in builds the script as a submission would and records what it
  # was given.
  def stand_in_for_submission_checks
    cluster = @cluster
    test = self
    @real_prepare = Handlers::Jobs.method(:prepare_submission)
    Handlers::Jobs.define_singleton_method(:prepare_submission) do |script_content:, workdir: nil, **options|
      options = options.except(:clusters, :cluster_id)
      test.instance_variable_set(:@prepared_with, options.merge(script_content: script_content, workdir: workdir))
      [cluster, Handlers::Jobs.build_script(script_content, workdir, options), {}]
    end
  end

  def teardown
    Handlers::Jobs.define_singleton_method(:prepare_submission, @real_prepare)
    Handlers::SubmittedJobs.instance_variable_set(:@root, SUBMITTED_JOBS_ROOT)
    FileUtils.rm_rf(File.dirname(@root))
  end

  # The submit line ood_core gave sbatch for a kept job, as Slurm records it.
  def recorded_line(extra = '')
    Handlers::SlurmCommand.stubs(:usage_rows).returns(
      { jobs: { '789' => { 'SubmitLine' => "/usr/bin/sbatch -D /home/t/fit -J fit -o /home/t/fit/out.txt #{extra} " \
                                           '--parsable' } }, steps: {} }
    )
  end

  def keep(job_id = '789', script: SCRIPT, extra: {}, **options)
    Handlers::SubmittedJobs.keep(cluster_id: 'cluster1', job_id: job_id, script: script, workdir: '/home/t/fit',
                                 options: { job_name: 'fit', output_path: '/home/t/fit/out.txt', **options },
                                 extra: extra, now: SUBMITTED + 2)
  end

  def finished(id = '789', status: :completed, **attrs)
    job = mock_job_info(id: id, status: status, job_name: 'fit', procs: 4, wallclock_limit: 3600,
                        submission_time: SUBMITTED,
                        native: { tres: 'cpu=4,mem=4G,node=1,gres/gpu=2', work_dir: '/home/t/fit' }, **attrs)
    Handlers::Jobs.stubs(:get).with(has_entry(job_id: id)).returns([job, @cluster])
    job
  end

  def plan(changes, id = '789')
    Handlers::Resubmit.plan(clusters: @clusters, cluster_id: 'cluster1', job_id: id, changes: changes)
  end

  def refusal(changes, id = '789')
    assert_raises(Handlers::Resubmit::Refused) { plan(changes, id) }.kind
  end

  def test_the_changes_are_given_in_the_original_form
    keep
    finished

    planned = plan({ 'memory' => '8G', 'gpus' => 4 })

    assert_equal ['--time=0-01:00:00', '--partition=batch', '--mem=8192M', '--gres=gpu:a100:4'], planned.flags
    assert_equal({ memory: [4096, 8192], gpus: [2, 4] }, planned.changes)
    assert_equal 7200, plan({ 'time' => 7200 }).options[:wall_time]
    assert_equal '/home/t/fit/out.%j.txt', planned.options[:output_path], 'the earlier run\'s output is kept'
    assert_equal SCRIPT, planned.to_h[:script]
  end

  def test_each_change_is_at_most_twice_the_original
    keep
    finished

    assert_equal 'over_limit', refusal({ 'cpus_per_task' => 9 })
    assert_equal 'over_limit', refusal({ 'ntasks' => 3 }), 'one task by default'
    refute_nil plan({ 'cpus_per_task' => 8 })
  end

  # Doubling time and CPUs together is four times the core-hours.
  def test_the_cost_is_at_most_twice_the_jobs
    keep
    finished

    assert_equal 'over_limit', refusal({ 'time' => 7200, 'cpus_per_task' => 8 })
  end

  def test_the_sites_caps_on_one_rerun_hold
    keep
    finished
    OodApi::SiteConfig.stubs(:settings).returns({ resubmit: { max_core_hours: 6, max_gpu_hours: 100 } })

    assert_equal 'over_limit', refusal({ 'time' => 7200 }), '8 core-hours'
    refute_nil plan({ 'memory' => '8G' })
  end

  # A rerun as Slurm records it: the time and partition this app gives last.
  def rerun_row(id, state = 'COMPLETED', dir: '/home/t/fit', name: 'fit')
    { 'JobID' => id, 'State' => state, 'WorkDir' => dir, 'JobName' => name,
      'SubmitLine' => "/usr/bin/sbatch -D #{dir} -J #{name} --time=0-01:00:00 --partition=batch --mem=8192M " \
                      '--parsable' }
  end

  # Reruns are counted from Slurm's accounting, not the kept records, so
  # removing a record doesn't reset the count.
  def test_reruns_a_week_are_counted_from_slurm
    keep
    finished
    others = [rerun_row('1', dir: '/home/t/other'), rerun_row('2', name: 'other'),
              rerun_row('3').merge('SubmitLine' => 'sbatch -D /home/t/fit -J fit job.sh')]
    Handlers::SlurmCommand.stubs(:recent_rows).returns([*others, rerun_row('4'), rerun_row('5')])

    assert_equal({ made: 2, allowed: 3 }, plan({ 'time' => 7200 }).reruns, 'only reruns of jobs alike count')

    Handlers::SlurmCommand.stubs(:recent_rows).returns([rerun_row('4'), rerun_row('5'), rerun_row('6')])
    assert_equal 'over_limit', refusal({ 'time' => 7200 })

    OodApi::SiteConfig.stubs(:settings).returns({ resubmit: { max_reruns: 0 } })
    Handlers::SlurmCommand.stubs(:recent_rows).returns([])
    assert_equal 'over_limit', refusal({ 'time' => 7200 }), 'a site can turn reruns off'
  end

  def test_a_rerun_still_waiting_blocks_another
    keep
    finished
    Handlers::SlurmCommand.stubs(:recent_rows).returns([rerun_row('790', 'PENDING')])

    assert_equal 'resubmission_active', refusal({ 'time' => 7200 })
  end

  # With no answer from sacct the count is unknown, so nothing is run.
  def test_without_slurms_accounting_nothing_is_rerun
    keep
    finished
    Handlers::SlurmCommand.unstub(:recent_rows)

    assert_raises(Handlers::AdapterError) { plan({ 'time' => 7200 }) }
  end

  def test_only_slurm_jobs_are_rerun
    keep
    finished
    @cluster.stubs(:job_config).returns({ adapter: 'pbspro' })

    assert_equal 'unsupported', refusal({ 'time' => 7200 })
  end

  def test_the_partitions_ceilings_hold
    keep
    finished
    Handlers::Clusters.stubs(:partition_limits).returns(
      { 'batch' => { 'MaxNodes' => '1', 'MaxCPUsPerNode' => '6', 'MaxMemPerNode' => '6000' } }
    )

    assert_equal 'partition_limit', refusal({ 'nodes' => 2 })
    assert_equal 'partition_limit', refusal({ 'cpus_per_task' => 8 })
    assert_equal 'partition_limit', refusal({ 'memory' => '8G' })
    refute_nil plan({ 'memory' => '5G' })
  end

  # Without MaxMemPerNode, the largest node is the most memory there is.
  def test_memory_past_the_largest_node_is_refused
    keep
    finished
    Handlers::SlurmCommand.stubs(:largest_node_memory_mb).returns(6000)

    assert_equal 'partition_limit', refusal({ 'memory' => '8G' })
  end

  def test_jobs_it_cannot_rerun_are_refused
    finished
    assert_equal 'script_unavailable', refusal({ 'time' => 7200 }), 'no kept copy'

    keep(afterok: ['700'])
    assert_equal 'has_dependencies', refusal({ 'time' => 7200 })

    finished('791', status: :running)
    assert_equal 'still_active', refusal({ 'time' => 7200 }, '791')

    finished('792_3')
    assert_equal 'array', refusal({ 'time' => 7200 }, '792_3')

    finished('793', job_owner: 'someone')
    assert_equal 'forbidden', refusal({ 'time' => 7200 }, '793')
  end

  # Slurm can give an id again; a record kept long before this job's
  # submission is another job's.
  def test_a_record_from_another_submission_is_not_used
    keep
    finished(submission_time: SUBMITTED + 86_400)

    assert_equal 'script_unavailable', refusal({ 'time' => 7200 })
  end

  def test_only_the_listed_changes_are_taken
    keep
    finished

    assert_equal 'invalid', refusal({ 'native' => ['--wrap=x'] })
    assert_equal 'invalid', refusal({ 'time' => '2h' })
    assert_equal 'invalid', refusal({ 'memory' => '8 gigs' })
    assert_equal 'invalid', refusal({})
  end

  def test_a_script_that_differs_from_slurms_copy_is_refused
    keep
    finished
    Handlers::SlurmCommand.stubs(:run).returns("Batch Script for 789\n----\n#!/bin/bash\necho other\n")
    assert_equal 'script_changed', refusal({ 'time' => 7200 })

    Handlers::SlurmCommand.stubs(:run).returns("Batch Script for 789\n----\n#{SCRIPT}")
    recorded_line
    assert plan({ 'time' => 7200 }).verified

    # As Slurm 22.05 prints it, with a blank line after the script.
    Handlers::SlurmCommand.stubs(:run).returns("Batch Script for 789\n#{'-' * 80}\n#{SCRIPT}\n")
    assert plan({ 'time' => 7200 }).verified
  end

  # Dropping a script's first lines changes the job; only the whole of it
  # matches.
  def test_a_kept_script_that_is_only_the_end_of_slurms_is_refused
    keep(script: SCRIPT.lines.drop(2).join)
    finished
    Handlers::SlurmCommand.stubs(:run).returns("Batch Script for 789\n----\n#{SCRIPT}")

    assert_equal 'script_changed', refusal({ 'time' => 7200 })
  end

  # The kept time, partition and options are the user's file; the time and
  # partition Slurm recorded are what run, and kept options leave the plan
  # unverified.
  def test_the_time_and_partition_are_slurms_whatever_the_record_says
    keep(wall_time: 2_592_000, queue_name: 'bigmem', native: ['--cpus-per-task=1000'])
    finished
    Handlers::SlurmCommand.stubs(:run).returns("Batch Script for 789\n----\n#{SCRIPT}")

    planned = plan({ 'memory' => '8G' })

    assert_equal 3600, planned.options[:wall_time]
    assert_equal 'batch', planned.options[:queue_name]
    assert_equal ['--time=0-01:00:00', '--partition=batch'], planned.flags.first(2)
    refute planned.verified, 'kept sbatch options are not something Slurm can confirm'
    assert_equal ['--cpus-per-task=1000'], planned.to_h[:native]
  end

  def test_a_gres_list_keeps_its_other_resources
    keep(script: "#!/bin/bash\n#SBATCH --gres=gpu:a100:2,nvme:100\nrun\n")
    finished

    assert_equal '--gres=gpu:a100:4,nvme:100', plan({ 'gpus' => 4 }).flags.last
  end

  def test_cpus_and_gpus_tied_to_tasks_are_not_changed
    keep(script: "#!/bin/bash\n#SBATCH --gpus-per-task=1\n#SBATCH --ntasks=2\nrun\n")
    finished

    assert_equal 'unsupported', refusal({ 'ntasks' => 4 })
    refute_nil plan({ 'time' => 7200 })
  end

  def test_a_record_rewritten_into_another_shape_is_not_used
    path = keep
    finished
    record = JSON.parse(File.read(path))
    File.write(path, JSON.generate(record.merge('options' => 'x')))

    assert_equal 'script_unavailable', refusal({ 'time' => 7200 })
  end

  def test_a_time_past_the_partitions_limit_is_refused
    keep
    finished
    Handlers::Clusters.stubs(:partition_limits).returns({ 'batch' => { 'MaxTime' => '01:30:00' } })

    assert_equal 'partition_limit', refusal({ 'time' => 7200 })
  end

  def test_the_rerun_is_submitted_from_the_kept_fields_and_kept_itself
    keep
    finished
    @adapter.expects(:submit).with do |script|
      script.native == ['--time=0-01:00:00', '--partition=batch', '--mem=8192M']
    end.returns('800')
    @adapter.stubs(:info).with('800').returns(mock_job_info(id: '800', status: :queued))
    shown = plan({ 'memory' => '8G' }).id

    info, = Handlers::Resubmit.submit(clusters: @clusters, cluster_id: 'cluster1', job_id: '789',
                                      changes: { 'memory' => '8G' }, plan_id: shown)

    assert_equal '/home/t/fit', @prepared_with[:workdir]
    assert_equal SCRIPT.b, @prepared_with[:script_content].b
    kept = Handlers::SubmittedJobs.find(cluster_id: 'cluster1', job_id: '800')
    assert_nil kept[:chain]
    assert_equal '789', kept[:resubmitted_from]
    assert_equal ['--mem=8192M'], kept[:flags]
    refute_nil info
  end

  # What runs is what was shown: a plan that changed since is refused.
  def test_a_rerun_needs_the_plan_it_was_shown
    keep
    finished
    @adapter.expects(:submit).never

    error = assert_raises(Handlers::Resubmit::Refused) do
      Handlers::Resubmit.submit(clusters: @clusters, cluster_id: 'cluster1', job_id: '789',
                                changes: { 'memory' => '8G' }, plan_id: plan({ 'memory' => '6G' }).id)
    end
    assert_equal 'plan_changed', error.kind
    assert_raises(Handlers::Resubmit::Refused) do
      Handlers::Resubmit.submit(clusters: @clusters, cluster_id: 'cluster1', job_id: '789',
                                changes: { 'memory' => '8G' }, plan_id: nil)
    end
  end

  # sacct gives no limit as 0; with none there is no cost to bound.
  def test_a_job_with_no_time_limit_is_not_rerun
    keep
    finished(wallclock_limit: 0)

    assert_equal 'unsupported', refusal({ 'memory' => '8G' })
  end

  # A job cancelled while waiting was given no CPUs; its cost is what it
  # asked for.
  def test_the_cost_of_a_job_that_never_ran_is_what_it_asked_for
    keep(script: "#!/bin/bash\n#SBATCH --cpus-per-task=64\nrun\n")
    finished(procs: 0, native: { req_cpus: '64', work_dir: '/home/t/fit' })

    assert_equal 'over_limit', refusal({ 'cpus_per_task' => 128, 'time' => 7200 }), '256 core-hours, from 64'
    assert_equal 128.0, plan({ 'cpus_per_task' => 128 }).reserved[:core_hours]
  end

  # --- jobs submitted some other way, from what Slurm kept ---

  def slurm_kept(submit_line, script: SCRIPT)
    Handlers::SlurmCommand.stubs(:run).returns("Batch Script for 789\n----\n#{script}")
    Handlers::SlurmCommand.stubs(:usage_rows).returns(
      { jobs: { '789' => { 'WorkDir' => '/home/t/fit', 'SubmitLine' => submit_line } }, steps: {} }
    )
  end

  # The Dashboard hands sbatch the script on standard input.
  def test_a_dashboard_job_is_rerun_from_slurms_records
    finished
    slurm_kept('sbatch -D /home/t/fit -J fit -A proj --export NONE --parsable')

    planned = plan({ 'time' => 7200 })

    assert_equal 'slurm', planned.to_h[:source]
    assert planned.to_h[:environment_kept]
    assert planned.verified
    assert_equal({ job_name: 'fit', accounting_id: 'proj' }, planned.record[:options])
    assert_equal ['--export=NONE', '--time=0-02:00:00', '--partition=batch'], planned.flags
  end

  # sbatch in a terminal passes the terminal's environment, which Slurm
  # doesn't keep.
  def test_a_terminal_job_says_its_environment_was_not_kept
    finished
    slurm_kept('sbatch --mem=4G -c 2 job.sh', script: "#!/bin/bash\n#SBATCH -o run.log\nrun\n")

    planned = plan({ 'memory' => '8G' })

    refute planned.to_h[:environment_kept]
    assert_equal({ memory: [4096, 8192] }, planned.changes)
    assert_equal ['--cpus-per-task=2', '--time=0-01:00:00', '--partition=batch', '--mem=8192M'], planned.flags,
                 'the change replaces the submit line\'s memory'
    assert_equal 'run.%j.log', planned.options[:output_path], 'the script\'s own output file, kept apart'
  end

  def test_a_submit_line_with_an_option_not_read_here_is_refused
    finished
    slurm_kept('sbatch --begin=now+1hour job.sh')
    assert_equal 'unsupported', refusal({ 'time' => 7200 })

    slurm_kept('sbatch --mem=$(id) job.sh')
    assert_equal 'unsupported', refusal({ 'time' => 7200 })
  end

  def test_without_slurms_script_or_submit_line_there_is_nothing_to_rerun
    finished
    slurm_kept('sbatch job.sh')
    Handlers::SlurmCommand.stubs(:run).returns("Batch Script for 789\n----\nNONE\n")
    assert_equal 'script_unavailable', refusal({ 'time' => 7200 })

    slurm_kept('')
    assert_equal 'script_unavailable', refusal({ 'time' => 7200 })
  end

  # A rerun's record keeps the options added apart, and a record whose
  # added options are not ones this gives is not used.
  def test_kept_added_options_are_only_ones_this_gives
    assert Handlers::Resubmit::SlurmRecord.allowed_flags?(['--mem=8192M', '--gres=gpu:a100:4', '--export=NONE'])
    refute Handlers::Resubmit::SlurmRecord.allowed_flags?(['--output=/home/t/.ssh/authorized_keys'])
    refute Handlers::Resubmit::SlurmRecord.allowed_flags?(['--export=ALL,LD_PRELOAD=/tmp/x.so'])

    keep(extra: { flags: ['--chdir=/tmp'] })
    finished
    assert_equal 'script_unavailable', refusal({ 'time' => 7200 })
  end

  # Options with no value are kept bare, and a rerun of the rerun reads them.
  def test_a_rerun_with_a_bare_option_can_be_rerun
    assert Handlers::Resubmit::SlurmRecord.allowed_flags?(['--exclusive', '--requeue', '--mem=4G'])
    refute Handlers::Resubmit::SlurmRecord.allowed_flags?(['--qos']), 'an option that takes a value needs one'
    refute Handlers::Resubmit::SlurmRecord.allowed_flags?(['--mem='])

    keep(extra: { flags: ['--exclusive'] })
    finished
    refute_nil plan({ 'time' => 7200 })
  end

  # --export=ALL would hand the job this app's own environment.
  def test_only_an_export_of_nothing_is_taken
    finished
    slurm_kept('sbatch --export=ALL job.sh')

    assert_equal 'unsupported', refusal({ 'time' => 7200 })
  end

  # Words the options don't account for would be dropped, so the job is
  # refused instead.
  def test_a_submit_line_with_words_left_over_is_refused
    finished
    ['sbatch job.sh a1 a2', 'sbatch --wrap=hostname --mem=2G',
     'sbatch --job-name=my job --mem 4G job.sh'].each do |line|
      slurm_kept(line)
      assert_equal 'unsupported', refusal({ 'time' => 7200 }), line
    end
  end

  # A record's file can say anything; where it came from is decided here.
  def test_a_kept_record_claiming_to_be_slurms_is_still_a_kept_one
    keep(extra: { source: 'slurm', flags: ['--mem=4G'] })
    finished
    Handlers::SlurmCommand.stubs(:run).returns("Batch Script for 789\n----\n#{SCRIPT}")

    planned = plan({ 'time' => 7200 })

    assert_equal 'kept', planned.to_h[:source]
    refute planned.verified, 'kept added options are not something Slurm can confirm'
  end

  # A rerun's added options are on the submit line Slurm recorded for it.
  def test_kept_options_slurm_recorded_are_confirmed
    keep(extra: { flags: ['--mem=512M'] })
    finished
    Handlers::SlurmCommand.stubs(:run).returns("Batch Script for 789\n----\n#{SCRIPT}")
    recorded_line('--mem=512M')
    assert plan({ 'time' => 7200 }).verified

    recorded_line
    refute plan({ 'time' => 7200 }).verified, 'an option Slurm did not record'
    assert Handlers::Resubmit.in_order?(['--a', '--b'], ['x', '--a', 'y', '--b'])
    refute Handlers::Resubmit.in_order?(['--b', '--a'], ['x', '--a', 'y', '--b'])

    Handlers::SlurmCommand.stubs(:usage_rows).returns(
      { jobs: { '789' => { 'SubmitLine' => '/usr/bin/sbatch -D /home/t/fit -J fit -o /home/t/fit/other.txt ' \
                                           '--mem=512M --parsable' } }, steps: {} }
    )
    refute plan({ 'time' => 7200 }).verified, 'an output file Slurm did not record'
  end

  # A change replaces a kept option of the same name rather than follow it.
  def test_a_changed_option_replaces_the_kept_one
    keep(extra: { flags: ['--mem=512M'] })
    finished

    assert_equal ['--time=0-01:00:00', '--partition=batch', '--mem=1024M'], plan({ 'memory' => '1G' }).flags
  end

  # --- the limits, against what a job could do to get round them ---

  # A record naming another path to the same directory runs, and is
  # counted, where Slurm says the job ran.
  def test_a_rerun_runs_in_slurms_directory_not_the_records
    real = Dir.mktmpdir('fit')
    link = "#{real}-link"
    File.symlink(real, link)
    Handlers::SubmittedJobs.keep(cluster_id: 'cluster1', job_id: '789', script: SCRIPT, workdir: link,
                                 options: { job_name: 'fit' }, now: SUBMITTED + 2)
    finished(native: { tres: 'cpu=4,mem=4G,node=1,gres/gpu=2', work_dir: real })

    assert_equal real, plan({ 'time' => 7200 }).record[:workdir]
  ensure
    FileUtils.rm_rf([real, link].compact)
  end

  # GPUs asked for without a count are taken as per node, so more nodes
  # count as more GPUs.
  def test_gpus_of_an_unknown_form_grow_with_the_nodes
    keep(script: "#!/bin/bash\n#SBATCH --cpus-per-task=4\n#SBATCH --gres=gpu:a100\nrun\n")
    finished(native: { tres: 'cpu=4,node=1,gres/gpu=1', work_dir: '/home/t/fit' })

    assert_equal 2.0, plan({ 'nodes' => 2 }).reserved[:gpu_hours]
    assert_equal 'over_limit', refusal({ 'nodes' => 2, 'cpus_per_task' => 2, 'time' => 7200 })
  end

  # A shorter time doesn't pay for a job many times as wide.
  def test_cpus_and_gpus_together_grow_at_most_twice
    keep
    finished

    assert_equal 'over_limit', refusal({ 'time' => 900, 'cpus_per_task' => 8, 'ntasks' => 2 })
  end

  # Past the partition's memory a CPU, Slurm gives the job more CPUs.
  def test_memory_that_brings_more_cpus_counts_them
    keep
    finished
    Handlers::Clusters.stubs(:partition_limits).returns({ 'batch' => { 'MaxMemPerCPU' => '1024' } })

    assert_equal 8.0, plan({ 'memory' => '8G' }).reserved[:core_hours]
    assert_equal 'over_limit', refusal({ 'memory' => '8G', 'time' => 7200 })
  end

  # A rerun this app made that sacct doesn't list yet still counts.
  def test_a_kept_rerun_sacct_has_not_caught_up_with_counts
    keep
    keep('790', extra: { resubmitted_from: '789' })
    finished
    @adapter.stubs(:info).with('790').returns(mock_job_info(id: '790', status: :queued))

    assert_equal 'resubmission_active', refusal({ 'time' => 7200 })

    @adapter.stubs(:info).with('790').returns(mock_job_info(id: '790', status: :completed))
    assert_equal 1, plan({ 'time' => 7200 }).reruns[:made]
  end

  def test_sacct_is_asked_only_about_jobs_of_the_name
    keep
    finished
    Handlers::SlurmCommand.unstub(:recent_rows)
    asked = nil
    Handlers::SlurmCommand.stubs(:call!).with do |_adapter, command, *args|
      asked = args if command == 'sacct' && args.include?('-u')
    end
                          .returns('')

    plan({ 'time' => 7200 })
    assert_equal 'fit', asked[asked.index('--name') + 1]
    # Ended at now, as job history is, so a site's cap of a week holds it.
    assert_equal ['-S', 'now-7days', '-E', 'now'], asked[asked.index('-S'), 4]
  end

  def test_a_cluster_that_will_not_answer_for_a_week_says_so
    keep
    finished
    Handlers::SlurmCommand.stubs(:recent_rows)
                          .raises(Handlers::AdapterError, 'sacct: error: Too wide of a date range in query')

    error = assert_raises(Handlers::Resubmit::Refused) { plan({ 'time' => 7200 }) }
    assert_equal 'unsupported', error.kind
    assert_includes error.message, 'does not answer for a week'
    refute_includes error.message, '21.08'
  end

  def test_a_slurm_that_keeps_no_submit_lines_says_so
    keep
    finished
    Handlers::SlurmCommand.stubs(:recent_rows).raises(Handlers::AdapterError, 'sacct gave no answer').then.returns([])

    assert_equal 'unsupported', refusal({ 'time' => 7200 })
  end

  # Memory a GPU or a CPU, and CPUs for all of a node's tasks, are what a
  # node must hold.
  def test_what_a_node_must_hold_is_within_the_partition
    keep(script: "#!/bin/bash\n#SBATCH --mem-per-gpu=2G\n#SBATCH --gpus-per-node=2\n#SBATCH -c 4\nrun\n")
    finished
    Handlers::Clusters.stubs(:partition_limits).returns(
      { 'batch' => { 'MaxMemPerNode' => '6000', 'MaxCPUsPerNode' => '6' } }
    )

    assert_equal 'partition_limit', refusal({ 'memory' => '4G' }), '8G a node'
    assert_equal 'partition_limit', refusal({ 'ntasks' => 2 }), '8 CPUs a node'
  end
end
