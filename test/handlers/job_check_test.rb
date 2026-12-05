# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../../app/handlers/job_check'
require 'ood_core/job/adapters/slurm'
require 'tmpdir'
require 'fileutils'

# The check runs a real ood_core Slurm adapter, so the arguments are the ones
# its `submit` builds; sbatch is a script that records them and answers as
# Slurm would.
class HandlersJobCheckTest < Minitest::Test
  include TestHelpers

  SCRIPT = "#!/bin/bash\n#SBATCH --nodes=1\n\n# set up\n#SBATCH --mem=1G\necho hi\nrm -rf data\n"
  ESTIMATE = 'sbatch: Job 4300021 to start at 2026-12-04T13:02:04 using 4 processors on nodes hpc-c1 in partition cpu'

  def setup
    OodApi::ProcessUser.stubs(:name).returns('drew')
    Handlers::JobCheck.reset!
    @dir = Dir.mktmpdir('job_check')
    @home = File.join(@dir, 'home')
    FileUtils.mkdir_p(@home)
    @args_file = File.join(@dir, 'args')
    @env_file = File.join(@dir, 'env')
    @stdin_file = File.join(@dir, 'stdin')
  end

  def teardown
    Handlers::JobCheck.reset!
    FileUtils.remove_entry(@dir)
  end

  # An sbatch that records its arguments, SLURM_CONF and script, then
  # prints `stdout` and `stderr` and exits with `status`.
  def fake_sbatch(stdout: '', stderr: '', status: 0)
    path = File.join(@dir, 'sbatch')
    File.binwrite(File.join(@dir, 'out'), stdout.b)
    File.binwrite(File.join(@dir, 'err'), stderr.b)
    File.binwrite(path, <<~SH.b)
      #!/bin/sh
      printf '%s\\n' "$@" > '#{@args_file}'
      printf '%s\\n%s\\n%s' "$SLURM_CONF" "$TZ" "$SLURM_TIME_FORMAT" > '#{@env_file}'
      cat > '#{@stdin_file}'
      cat '#{@dir}/out'
      cat '#{@dir}/err' >&2
      exit #{status}
    SH
    File.chmod(0o755, path)
    path
  end

  def cluster_with(sbatch, **config)
    adapter = OodCore::Job::Factory.build_slurm(bin_overrides: { 'sbatch' => sbatch }, **config)
    adapter.stubs(:info).returns(mock_job_info(id: '1', job_owner: 'drew'))
    cluster = mock_cluster(id: 'hpc')
    cluster.stubs(:job_adapter).returns(adapter)
    [cluster, adapter]
  end

  def check(cluster, script: SCRIPT, **options)
    Dir.stub(:home, @home) do
      Handlers::JobCheck.check(clusters: [cluster], cluster_id: 'hpc', script_content: script, **options)
    end
  end

  def recorded_args
    File.read(@args_file).lines.map(&:chomp)
  end

  def test_an_accepted_job_gives_slurms_estimate
    cluster, = cluster_with(fake_sbatch(stderr: ESTIMATE))
    result = check(cluster, queue_name: 'cpu', wall_time: 600)

    assert_equal :accept, result.verdict
    assert_equal Time.new(2026, 12, 4, 13, 2, 4), result.start_time
    assert_equal 'cpu', result.partition_name
    assert_equal 'hpc-c1', result.nodes
    assert_equal 4, result.processors
  end

  # The check gives sbatch what a submission gives it, in the same order,
  # with --test-only first.
  def test_the_check_gives_sbatch_the_submissions_arguments_with_test_only_first
    options = { queue_name: 'cpu', accounting_id: 'proj1', wall_time: 600, job_name: 'demo', afterok: ['4300001'] }
    config = { cluster: 'hpc', conf: '/etc/slurm/site.conf' }
    cluster, adapter = cluster_with(fake_sbatch(stdout: '4300050'), **config)
    adapter.stubs(:info).returns(mock_job_info(id: '4300050'))
    Dir.stub(:home, @home) do
      Handlers::Jobs.submit(clusters: [cluster], cluster_id: 'hpc', script_content: SCRIPT, **options)
    end
    submitted = recorded_args

    cluster, = cluster_with(fake_sbatch(stderr: ESTIMATE), **config)
    check(cluster, **options)
    checked = recorded_args

    assert_equal '--test-only', checked.first
    assert_equal submitted, checked.drop(1)
    assert_equal ['-M', 'hpc'], checked.last(2)
    assert_equal '/etc/slurm/site.conf', File.read(@env_file).lines.first.chomp
  end

  # sbatch judges only the #SBATCH lines, so it is given those under a
  # plain shebang, and `exit 0`: a job made anyway runs nothing.
  def test_sbatch_is_given_only_the_scripts_header
    cluster, = cluster_with(fake_sbatch(stderr: ESTIMATE))
    check(cluster, script: SCRIPT.sub('#!/bin/bash', '#!/bin/bash /home/drew/run.sh'))

    assert_equal "#!/bin/sh\n#SBATCH --nodes=1\n\n# set up\n#SBATCH --mem=1G\nexit 0\n", File.read(@stdin_file)
  end

  def test_a_script_without_a_shebang_keeps_its_lines
    cluster, = cluster_with(fake_sbatch(stderr: ESTIMATE))
    check(cluster, script: "#SBATCH --nodes=1\necho hi\n")

    assert_equal "#SBATCH --nodes=1\nexit 0\n", File.read(@stdin_file)
  end

  # sbatch refuses DOS line breaks, so the header keeps them.
  def test_a_script_with_dos_line_breaks_keeps_them
    cluster, = cluster_with(fake_sbatch(stderr: ESTIMATE))
    check(cluster, script: "#!/bin/bash\r\n#SBATCH -N1\r\necho hi\r\n")

    assert_equal "#!/bin/sh\r\n#SBATCH -N1\r\nexit 0\r\n", File.read(@stdin_file)
  end

  # A bracket in a dependency would be read as a file pattern by a submit
  # host's shell, and could become sbatch's script.
  def test_dependencies_must_be_plain_job_ids
    cluster, = cluster_with(fake_sbatch(stderr: ESTIMATE))

    assert_raises(Handlers::ValidationError) { check(cluster, afterok: ['1[01]']) }
    refute File.exist?(@args_file)
    check(cluster, afterok: ['4300001', '4300002_3', 4_300_004])
  end

  # Raw scheduler arguments can give sbatch other work (--wrap, a script
  # path), so a job with them is not checked.
  def test_a_job_with_native_arguments_is_not_checked
    ENV['OOD_API_ALLOW_NATIVE'] = 'true'
    cluster, = cluster_with(fake_sbatch(stderr: ESTIMATE))

    assert_raises(Handlers::ValidationError) { check(cluster, native: ['--wrap=make']) }
    refute File.exist?(@args_file)
  ensure
    ENV.delete('OOD_API_ALLOW_NATIVE')
  end

  # A test-only success always has an estimate, so one without is a job
  # some wrapper made: checks stop, though there is no id to cancel.
  def test_a_success_without_an_estimate_counts_as_a_job_made
    cluster, adapter = cluster_with(fake_sbatch(stderr: "Job 123 queued\n"))
    adapter.expects(:delete).never

    err = assert_raises(Handlers::AdapterError) { check(cluster) }
    assert_match(/look for it with squeue/, err.message)
    assert Handlers::JobCheck.off?('hpc')
  end

  def test_a_refusal_gives_the_controllers_reason
    cluster, = cluster_with(fake_sbatch(stderr: "sbatch: error: invalid partition specified: nosuch\n" \
                                                "allocation failure: Invalid partition name specified\n",
                                        status: 1))
    result = check(cluster, queue_name: 'nosuch')

    assert_equal :refuse, result.verdict
    assert_equal 'Invalid partition name specified', result.reason
  end

  def test_a_refusal_from_sbatch_alone_gives_sbatchs_reason
    cluster, = cluster_with(fake_sbatch(stderr: "sbatch: fatal: Invalid numeric value for --nodes.\n", status: 1))

    assert_equal 'Invalid numeric value for --nodes.', check(cluster).reason
  end

  def test_a_controller_that_cannot_be_reached_is_not_a_refusal
    ["allocation failure: Unable to contact slurm controller (connect failure)\n",
     "allocation failure: Zero Bytes were transmitted or received\n",
     "sbatch: error: hpc can't be reached now, or it is an invalid entry for --cluster.\n"].each do |stderr|
      cluster, = cluster_with(fake_sbatch(stderr: stderr, status: 1))

      assert_raises(Handlers::SchedulerUnavailableError, stderr) { check(cluster) }
    end
  end

  def test_a_failure_that_is_not_slurms_is_not_a_refusal
    cluster, = cluster_with(fake_sbatch(stderr: "ssh: connect to host submit1 port 22: No route to host\n",
                                        status: 255))

    err = assert_raises(Handlers::AdapterError) { check(cluster) }
    assert_match(/No route to host/, err.message)
  end

  # The estimate is asked for as seconds since 1970, which mean the same in
  # any zone; this host's zone is not UTC here, so a misread would show.
  def test_the_estimate_is_asked_for_as_seconds_since_1970
    cluster, = cluster_with(fake_sbatch(stderr: ESTIMATE.sub('2026-12-04T13:02:04', '1796428720')))
    result = in_zone('America/Los_Angeles') { check(cluster) }

    assert_equal '%s', File.read(@env_file).split("\n", -1).last
    assert_equal Time.at(1_796_428_720), result.start_time
  end

  # A site's own sbatch wrapper may run sbatch over ssh, where the format does
  # not reach it: the time it prints is read in this host's zone, as before.
  def test_a_time_with_no_zone_is_read_in_this_hosts_zone
    cluster, = cluster_with(fake_sbatch(stderr: ESTIMATE))
    result = in_zone('America/Los_Angeles') { check(cluster) }

    assert_equal '2026-12-04 13:02:04 -0800', result.start_time.strftime('%F %T %z')
  end

  # ssh does not pass variables on, and `export` fails in csh, so on a
  # submit host sbatch is run through env.
  def test_through_a_submit_host_the_format_is_set_on_the_far_side
    ssh = File.join(@dir, 'ssh')
    File.write(ssh, <<~SH)
      #!/bin/sh
      printf '%s\\n' "$@" > '#{@args_file}'
      cat > /dev/null
      echo '#{ESTIMATE.sub('2026-12-04T13:02:04', '1796428720')}' >&2
    SH
    File.chmod(0o755, ssh)
    cluster, = cluster_with(fake_sbatch, submit_host: 'submit1')

    path = ENV.fetch('PATH')
    ENV['PATH'] = "#{@dir}:#{path}"
    result = begin
      check(cluster)
    ensure
      ENV['PATH'] = path
    end

    args = recorded_args
    host_at = args.index('submit1')
    assert_equal ['env', 'SLURM_TIME_FORMAT=%s'], args[host_at + 1, 2]
    assert args[host_at + 3].end_with?('/sbatch')
    assert_equal '--test-only', args[host_at + 4]
    assert_equal Time.at(1_796_428_720), result.start_time
  end

  def test_a_long_number_is_a_sites_own_format_not_seconds
    cluster, = cluster_with(fake_sbatch(stderr: ESTIMATE.sub('2026-12-04T13:02:04', '20261204130204')))

    assert_nil check(cluster).start_time
  end

  # A made job whose id could not be read was never sent a cancel, and says
  # so as false rather than nothing.
  def test_a_made_job_with_no_id_is_reported_as_not_cancelled
    cluster, = cluster_with(fake_sbatch(stdout: "queued, thanks\n"))

    err = assert_raises(Handlers::JobCheck::SubmittedError) { check(cluster) }
    assert_equal({ kind: 'submitted', job_id: nil, cancelled: false },
                 Handlers::JobCheck.error_summary(err).slice(:kind, :job_id, :cancelled))
  end

  def test_an_adapter_that_cannot_be_built_is_a_failed_check
    cluster = mock_cluster(id: 'hpc')
    cluster.stubs(:job_adapter).raises(LoadError, 'cannot load such file -- ood_core/job/adapters/pbs')

    err = assert_raises(Handlers::AdapterError) { check(cluster) }
    assert_match(/misconfigured job adapter/, err.message)
    assert_equal 'failed', Handlers::JobCheck.error_summary(err)[:kind]
  end

  def in_zone(zone)
    previous = ENV.fetch('TZ', nil)
    ENV['TZ'] = zone
    yield
  ensure
    ENV['TZ'] = previous
  end

  # A site's sbatch wrapper that drops --test-only makes a real job. That
  # job is cancelled, the event is logged, and checks stop for the cluster.
  def test_a_check_that_makes_a_job_cancels_it_and_turns_checks_off
    cluster, adapter = cluster_with(fake_sbatch(stdout: "4300099\n"))
    adapter.expects(:delete).with('4300099')
    Handlers::Audit.expects(:emit_event).with do |fields|
      fields[:op] == 'check_submit_job_submitted' && fields[:job_id] == '4300099' && fields[:cancelled]
    end

    err = assert_raises(Handlers::JobCheck::SubmittedError) { check(cluster) }
    assert_match(/Checking this job made a real one/, err.message)
    assert_match(/Job 4300099 was sent a cancel/, err.message)
    assert_equal({ slurm: 'error', kind: 'submitted', message: err.message, job_id: '4300099', cancelled: true },
                 Handlers::JobCheck.error_summary(err))
    assert Handlers::JobCheck.off?('hpc')

    err = assert_raises(Handlers::JobCheck::TurnedOffError) { check(cluster) }
    assert_match(/Checking jobs is turned off for cluster 'hpc'/, err.message)
    assert_equal 'turned_off', Handlers::JobCheck.error_summary(err)[:kind]
  end

  # Any output a test-only run never gives counts as a job made, on either
  # stream. Only an id sbatch plainly gave is cancelled: a number in other
  # text could be one of the user's real jobs.
  def test_any_output_a_check_never_gives_counts_as_a_job_made
    [[{ stdout: "4300101;hpc\n" }, '4300101'],
     [{ stdout: "Balance: 100 SU\n100\n" }, nil],
     [{ stderr: "Submitted batch job 4300102\n" }, '4300102'],
     [{ stdout: "something\n" }, nil]].each do |output, id|
      Handlers::JobCheck.reset!
      cluster, adapter = cluster_with(fake_sbatch(**output))
      id ? adapter.expects(:delete).with(id) : adapter.expects(:delete).never

      err = assert_raises(Handlers::AdapterError) { check(cluster) }
      assert_match(id ? /Job #{id} was sent a cancel/ : /look for it with squeue/, err.message)
      assert Handlers::JobCheck.off?('hpc'), output.inspect
    end
  end

  def test_output_with_bytes_that_are_not_utf8_is_still_caught
    cluster, = cluster_with(fake_sbatch(stdout: "\xFFok\n".b))

    assert_raises(Handlers::AdapterError) { check(cluster) }
    assert Handlers::JobCheck.off?('hpc')
  end

  def test_a_job_made_is_reported_even_when_the_audit_log_fails
    cluster, adapter = cluster_with(fake_sbatch(stdout: "4300099\n"))
    adapter.expects(:delete).with('4300099')
    Handlers::Audit.stubs(:emit_event).raises(Errno::EACCES)

    err = assert_raises(Handlers::AdapterError) { check(cluster) }
    assert_match(/Job 4300099 was sent a cancel/, err.message)
  end

  # A number a wrapper printed may name a job the check didn't make.
  def test_another_users_job_is_never_cancelled
    cluster, adapter = cluster_with(fake_sbatch(stdout: "4300100\n"))
    adapter.stubs(:info).returns(mock_job_info(id: '4300100', job_owner: 'alice'))
    adapter.expects(:delete).never

    err = assert_raises(Handlers::AdapterError) { check(cluster) }
    assert_match(/Job 4300100 could not be cancelled/, err.message)
  end

  def test_a_job_that_could_not_be_cancelled_is_named
    cluster, adapter = cluster_with(fake_sbatch(stdout: "Submitted batch job 4300100\n"))
    adapter.expects(:delete).raises(OodCore::JobAdapterError, 'scancel failed')

    err = assert_raises(Handlers::AdapterError) { check(cluster) }
    assert_match(/Job 4300100 could not be cancelled; cancel it/, err.message)
  end

  # Slurm's estimate names a job number even though no job is made.
  def test_the_placeholder_job_number_in_an_estimate_is_not_a_job_made
    cluster, adapter = cluster_with(fake_sbatch(stderr: ESTIMATE))
    adapter.expects(:delete).never

    check(cluster)

    refute Handlers::JobCheck.off?('hpc')
  end

  def test_other_schedulers_are_not_supported
    cluster = mock_cluster(id: 'hpc', adapter: 'pbspro')
    cluster.stubs(:job_adapter).returns(mock('adapter'))

    assert_raises(Handlers::NotSupportedError) { check(cluster) }
  end

  # The checks a submission makes run first; a refused path is refused here too.
  def test_the_submissions_path_checks_apply
    cluster, = cluster_with(fake_sbatch(stderr: ESTIMATE))

    assert_raises(Handlers::ForbiddenError) { check(cluster, output_path: File.join(@home, '.ssh', 'authorized_keys')) }
    refute File.exist?(@args_file)
  end
end
