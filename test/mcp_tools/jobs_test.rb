# frozen_string_literal: true

require_relative '../test_helper'
require 'tmpdir'
require_relative '../../app/mcp_tools/jobs'
require_relative '../support/sacct_fixtures'

class ListJobsToolTest < Minitest::Test
  include OodApi::Tools
  include TestHelpers

  def setup
    @cluster = mock_cluster(id: 'cluster1')
    @clusters = [@cluster]
    OodApi::SiteClusters.stubs(:all).returns(@clusters)
  end

  def test_lists_jobs
    jobs = [
      mock_job_info(id: '123', job_name: 'sim1', status: :running),
      mock_job_info(id: '456', job_name: 'sim2', status: :queued)
    ]
    adapter = mock('adapter')
    adapter.stubs(:info_where_owner).returns(jobs)
    @cluster.stubs(:job_adapter).returns(adapter)

    result = ListJobsTool.call(server_context: nil, cluster_id: 'cluster1')
    content = result.to_h
    refute content[:isError]
    text = content[:content].first[:text]
    assert_includes text, '2 job(s)'
    assert_includes text, '123'
    assert_includes text, 'sim1'
  end

  def test_a_waiting_job_says_why_and_when_it_should_start
    saved = ENV.fetch('TZ', nil)
    ENV['TZ'] = 'UTC'
    jobs = [
      mock_job_info(id: '13', job_name: 'long-fit', status: :queued,
                    native: { reason: 'BeginTime', start_time: '2026-11-28T20:59:35' }),
      mock_job_info(id: '14', job_name: 'held', status: :queued_held,
                    native: { reason: 'JobHeldUser', start_time: 'N/A' }),
      mock_job_info(id: '15', job_name: 'now', status: :running, native: { reason: 'None' })
    ]
    adapter = mock('adapter')
    adapter.stubs(:info_where_owner).returns(jobs)
    @cluster.stubs(:job_adapter).returns(adapter)
    Time.stubs(:now).returns(Time.utc(2026, 11, 28, 18, 53, 10))

    text = ListJobsTool.call(server_context: nil, cluster_id: 'cluster1').to_h[:content].first[:text]
    assert_includes text, '- 13: long-fit [queued] queue=batch reason=BeginTime, ' \
                          'expected start Sat 28 Nov 2026, 8:59 PM UTC, in 2h 06m'
    assert_includes text, '- 14: held [queued_held] queue=batch reason=JobHeldUser'
    refute_match(/15: now .*reason/, text)
  ensure
    saved ? ENV['TZ'] = saved : ENV.delete('TZ')
  end

  # A finished job stays in the scheduler's list for a few minutes; when it
  # ended, and how long ago, lets a question about "the last few minutes" be
  # answered from the list.
  def test_a_finished_job_says_when_it_ended
    saved = ENV.fetch('TZ', nil)
    ENV['TZ'] = 'UTC'
    jobs = [mock_job_info(id: '19', job_name: 'fit-curves', status: :completed,
                          native: { state: 'FAILED', end_time: '2026-11-28T16:08:48' })]
    adapter = mock('adapter')
    adapter.stubs(:info_where_owner).returns(jobs)
    @cluster.stubs(:job_adapter).returns(adapter)
    Time.stubs(:now).returns(Time.utc(2026, 11, 28, 16, 12, 50))

    text = ListJobsTool.call(server_context: nil, cluster_id: 'cluster1').to_h[:content].first[:text]
    assert_includes text, '- 19: fit-curves [completed (failed)] queue=batch ' \
                          'ended Sat 28 Nov 2026, 4:08 PM UTC, 4m ago'
    assert_match(/^Checked at: Sat 28 Nov 2026, 4:12 PM UTC$/, text)
  ensure
    saved ? ENV['TZ'] = saved : ENV.delete('TZ')
  end

  # A finished job leaves the queue minutes after it ends.
  def test_an_empty_queue_points_to_job_history_when_that_tool_is_on
    adapter = mock('adapter')
    adapter.stubs(:info_where_owner).returns([])
    @cluster.stubs(:job_adapter).returns(adapter)

    OodApi::Capabilities.stubs(:enabled?).returns(true)
    text = ListJobsTool.call(server_context: nil, cluster_id: 'cluster1').to_h[:content].first[:text]
    assert_includes text, 'if the cluster keeps job accounting, jobs that finished earlier are in list_historic_jobs'

    @cluster.stubs(:job_config).returns({ adapter: 'pbspro' })
    text = ListJobsTool.call(server_context: nil, cluster_id: 'cluster1').to_h[:content].first[:text]
    refute_includes text, 'list_historic_jobs'
    @cluster.stubs(:job_config).returns({ adapter: 'slurm' })

    OodApi::Capabilities.stubs(:enabled?).with('list_historic_jobs', :mcp).returns(false)
    text = ListJobsTool.call(server_context: nil, cluster_id: 'cluster1').to_h[:content].first[:text]
    refute_includes text, 'list_historic_jobs'
  end

  # With no user to ask about, the scheduler isn't asked: it would list
  # nobody's jobs, or for history everybody's.
  def test_no_user_means_no_query
    OodApi::ProcessUser.stubs(:name).returns(nil)
    adapter = mock('adapter')
    adapter.expects(:info_where_owner).never
    adapter.expects(:info_historic).never
    @cluster.stubs(:job_adapter).returns(adapter)

    listed = ListJobsTool.call(server_context: nil, cluster_id: 'cluster1').to_h
    history = ListHistoricJobsTool.call(server_context: nil, cluster_id: 'cluster1').to_h

    [listed, history].each do |result|
      assert result[:isError]
      assert_includes result[:content].first[:text], "can't tell which user it is running as"
    end
  end

  def test_empty_jobs
    adapter = mock('adapter')
    adapter.stubs(:info_where_owner).returns([])
    @cluster.stubs(:job_adapter).returns(adapter)

    result = ListJobsTool.call(server_context: nil, cluster_id: 'cluster1')
    text = result.to_h[:content].first[:text]
    assert_includes text, 'No jobs found'
  end

  def test_error_on_missing_cluster
    result = ListJobsTool.call(server_context: nil, cluster_id: 'nonexistent')
    content = result.to_h
    assert content[:isError]
    assert_includes content[:content].first[:text], 'Cluster not found'
  end

  def test_a_finished_job_shows_the_schedulers_word_after_completed
    jobs = [
      mock_job_info(id: '13', job_name: 'growth', status: :completed, native: { state: 'FAILED' }),
      mock_job_info(id: '15', job_name: 'fit', status: :running, native: { state: 'RUNNING' })
    ]
    adapter = mock('adapter')
    adapter.stubs(:info_where_owner).returns(jobs)
    @cluster.stubs(:job_adapter).returns(adapter)

    text = ListJobsTool.call(server_context: nil, cluster_id: 'cluster1').content.first[:text]

    assert_includes text, '- 13: growth [completed (failed)]'
    assert_includes text, '- 15: fit [running]'
  end
end

class GetJobToolTest < Minitest::Test
  include OodApi::Tools
  include TestHelpers

  def setup
    @cluster = mock_cluster(id: 'cluster1')
    @clusters = [@cluster]
    OodApi::SiteClusters.stubs(:all).returns(@clusters)
    # The jobs these tests describe are testuser's, mock_job_info's owner.
    OodApi::ProcessUser.stubs(:name).returns('testuser')
  end

  def test_gets_job
    job = mock_job_info(id: '123', job_name: 'sim1', status: :running, job_owner: 'drew')
    adapter = mock('adapter')
    adapter.stubs(:info).with('123').returns(job)
    @cluster.stubs(:job_adapter).returns(adapter)

    result = GetJobTool.call(server_context: nil, cluster_id: 'cluster1', job_id: '123')
    content = result.to_h
    refute content[:isError]
    text = content[:content].first[:text]
    assert_includes text, '123'
    assert_includes text, 'sim1'
    assert_includes text, 'drew'
  end

  def test_the_jobs_state_and_size_come_as_data
    job = mock_job_info(id: '123', status: :running, job_owner: 'testuser', wallclock_time: 353_000, procs: 64,
                        gpus: 4, allocated_nodes: [OodCore::Job::NodeInfo.new(name: 'g1'),
                                                   OodCore::Job::NodeInfo.new(name: 'g2')],
                        native: { state: 'RUNNING' })
    adapter = mock('adapter')
    adapter.stubs(:info).with('123').returns(job)
    @cluster.stubs(:job_adapter).returns(adapter)

    facts = GetJobTool.call(server_context: nil, cluster_id: 'cluster1', job_id: '123').structured_content

    assert_equal({ name: 'test-job', state: 'running', native_state: 'RUNNING', elapsed_seconds: 353_000,
                   nodes: 2, cpus: 64, gpus: 8, array: false }, facts)
  end

  # A request made with --gpus counts for the whole job, which squeue's
  # per-node figure leaves out; the controller's resources have it.
  def test_gpus_come_from_the_jobs_resources_however_they_were_asked_for
    job = mock_job_info(id: '123', status: :running, job_owner: 'testuser', wallclock_time: 60, procs: 16,
                        gpus: nil, native: { state: 'RUNNING', tres: 'cpu=16,mem=64G,node=2,billing=16,gres/gpu=8,' \
                                                                     'gres/gpu:a100=8' })
    adapter = mock('adapter')
    adapter.stubs(:info).with('123').returns(job)
    @cluster.stubs(:job_adapter).returns(adapter)

    facts = GetJobTool.call(server_context: nil, cluster_id: 'cluster1', job_id: '123').structured_content

    assert_equal 2, facts[:nodes]
    assert_equal 8, facts[:gpus], 'typed GPUs are not counted twice'
  end

  def test_a_finished_jobs_sizes_come_from_accounting
    job = mock_job_info(id: '123_4', status: :completed, job_owner: 'testuser', wallclock_time: 60, procs: 4,
                        gpus: 4, native: { state: 'COMPLETED', gres: 'billing=4,cpu=4,gres/gpu:a100=2,gres/gpu=2,' \
                                                                     'mem=8G,node=1' })

    facts = GetJobTool.facts(job)

    assert_equal [1, 2, true], facts.values_at(:nodes, :gpus, :array)
  end

  def test_a_waiting_array_task_has_no_elapsed_time_or_sizes_it_was_not_given
    job = mock_job_info(id: '123_4', status: :queued, job_owner: 'testuser', wallclock_time: 0,
                        native: { state: 'PENDING', array_task_id: '4' })
    adapter = mock('adapter')
    adapter.stubs(:info).with('123_4').returns(job)
    @cluster.stubs(:job_adapter).returns(adapter)

    facts = GetJobTool.call(server_context: nil, cluster_id: 'cluster1', job_id: '123_4').structured_content

    assert_equal({ name: 'test-job', state: 'queued', native_state: 'PENDING', elapsed_seconds: nil,
                   nodes: nil, cpus: nil, gpus: nil, array: true }, facts)
  end

  # A card needs the summary fast; the files, reservations and findings
  # are not looked at.
  def test_brief_gives_only_the_summary
    job = mock_job_info(id: '123', job_name: 'sim1', status: :completed, job_owner: 'testuser',
                        native: { state: 'FAILED', std_out: '/home/testuser/out.txt' })
    adapter = mock('adapter')
    adapter.stubs(:info).with('123').returns(job)
    @cluster.stubs(:job_adapter).returns(adapter)
    Handlers::Reservations.expects(:in_the_way).never
    Handlers::JobDetails.expects(:file_tail).never
    Efficiency.expects(:judge).never

    result = GetJobTool.call(server_context: nil, cluster_id: 'cluster1', job_id: '123', brief: true)

    assert_includes result.content.first[:text], 'Name: sim1'
    assert_equal 'FAILED', result.structured_content[:native_state]
  end

  def test_a_job_waiting_for_a_reservation_names_it
    job = mock_job_info(id: '123', status: :queued, job_owner: 'testuser',
                        native: { reason: 'ReqNodeNotAvail, Reserved for maintenance', partition: 'cpu' })
    adapter = mock('adapter')
    adapter.stubs(:info).with('123').returns(job)
    @cluster.stubs(:job_adapter).returns(adapter)
    now = Time.now
    start = Time.at(((now + (3 * 86_400) + 7200).to_i / 60) * 60)
    found = Handlers::Reservations::Reservation.new(name: 'maint', start_time: start, end_time: start + 43_200,
                                                    maintenance: true, fits_within: (3 * 86_400) + 3600)
    Handlers::Reservations.stubs(:in_the_way).returns([found])

    text = GetJobTool.call(server_context: nil, cluster_id: 'cluster1', job_id: '123').to_h[:content].first[:text]

    assert_match(/^Reservation in the way: maint \(maintenance\), from .* until .*\. A job that starts within 5 /, text)
    assert_match(/ time limit of at most 3d 01h \(--time=3-01:00\) would end before it begins\.$/, text)
  end

  def test_a_reservation_in_place_now_says_so
    now = Time.now
    found = Handlers::Reservations::Reservation.new(name: 'maint', start_time: now - 60, end_time: now + 3600,
                                                    maintenance: false)

    assert_match(/\AReservation in the way: maint, in place now until .*\.\z/, GetJobTool.reservation_text(found, now))
  end

  # Another user's job, which a scheduler may show to anyone, is described
  # from the scheduler alone: its script and output aren't opened.
  def test_another_users_job_is_described_without_reading_its_files
    OodApi::ProcessUser.stubs(:name).returns('jesse')
    job = mock_job_info(id: '31', job_owner: 'alice', status: :completed,
                        native: { state: 'FAILED', work_dir: '/home/alice/p', command: '/home/alice/p/run.sh' })
    adapter = mock('adapter')
    adapter.stubs(:info).returns(job)
    @cluster.stubs(:job_adapter).returns(adapter)
    Handlers::Files.expects(:read).never

    text = GetJobTool.call(server_context: nil, cluster_id: 'cluster1', job_id: '31').content.first[:text]

    assert_includes text, 'Owner: alice'
    refute_includes text, 'Last lines'
    assert_includes text, "This job belongs to alice, so its script and output files aren't read."
  end

  def test_error_on_missing_job
    job = OodCore::Job::Info.new(id: nil, status: OodCore::Job::Status.new(state: :undetermined))
    adapter = mock('adapter')
    adapter.stubs(:info).with('999').returns(job)
    @cluster.stubs(:job_adapter).returns(adapter)

    result = GetJobTool.call(server_context: nil, cluster_id: 'cluster1', job_id: '999')
    content = result.to_h
    assert content[:isError]
    assert_includes content[:content].first[:text], 'Job not found'
  end

  def test_a_running_job_shows_how_long_it_has_run_against_its_limit
    job = mock_job_info(id: '17', status: :running, wallclock_time: 4034, wallclock_limit: 28_800,
                        native: { state: 'RUNNING' })
    adapter = mock('adapter')
    adapter.stubs(:info).returns(job)
    @cluster.stubs(:job_adapter).returns(adapter)

    text = GetJobTool.call(server_context: nil, cluster_id: 'cluster1', job_id: '17').content.first[:text]

    assert_match(/^Run time so far: 1h 07m 14s$/, text)
    assert_match(/^Time limit: 8h 00m 00s$/, text)
    assert_match(/^Time left: 6h 52m 46s$/, text)
    assert_match(/^Checked at: \w{3} \d{1,2} \w{3} \d{4}, \d{1,2}:\d{2} [AP]M \S+$/, text)
    refute_match(/Wall time/, text)
  end

  # Times are given in the local zone (TZ when the caller sets it) with
  # their offset, so a reader never has to convert them.
  def test_times_are_in_the_local_zone_with_their_offset
    saved = ENV.fetch('TZ', nil)
    ENV['TZ'] = 'America/New_York'
    utc = Time.utc(2026, 11, 25, 19, 0, 0)
    job = mock_job_info(id: '17', status: :running, submission_time: utc, dispatch_time: utc + 60)
    adapter = mock('adapter')
    adapter.stubs(:info).returns(job)
    @cluster.stubs(:job_adapter).returns(adapter)

    text = GetJobTool.call(server_context: nil, cluster_id: 'cluster1', job_id: '17').content.first[:text]

    assert_match(/^Submitted: Wed 25 Nov 2026, 2:00 PM EST \(UTC-05:00\), .+ ago$/, text)
    assert_match(/^Started: Wed 25 Nov 2026, 2:01 PM EST \(UTC-05:00\), .+ ago$/, text)
    assert_match(/^Checked at: .+ E[SD]T \(UTC-0[45]:00\)$/, text)
  ensure
    saved ? ENV['TZ'] = saved : ENV.delete('TZ')
  end

  def test_a_waiting_job_has_not_started_whatever_its_dispatch_time_says
    estimate = Time.utc(2026, 11, 26, 0, 41)
    job = mock_job_info(id: '22', status: :queued, dispatch_time: estimate,
                        native: { state: 'PENDING', start_time: estimate.getlocal.strftime('%Y-%m-%dT%H:%M:%S') })
    adapter = mock('adapter')
    adapter.stubs(:info).returns(job)
    @cluster.stubs(:job_adapter).returns(adapter)

    text = GetJobTool.call(server_context: nil, cluster_id: 'cluster1', job_id: '22').content.first[:text]

    assert_match(%r{^Started: N/A$}, text)
    assert_match(/^Expected start: #{Regexp.escape(Handlers::JobDetails.clock_text(estimate))}, .+$/, text)
  end

  # Each time says how far it is from the answer's own time, so the reader
  # never subtracts timestamps.
  def test_a_waiting_job_says_how_long_until_it_should_start
    now = Time.utc(2026, 11, 28, 19, 55, 0)
    Time.stubs(:now).returns(now)
    job = mock_job_info(id: '17', status: :queued, submission_time: now - (3 * 3600),
                        native: { state: 'PENDING', start_time: (now + 7560).getlocal.strftime('%Y-%m-%dT%H:%M:%S') })
    adapter = mock('adapter')
    adapter.stubs(:info).returns(job)
    @cluster.stubs(:job_adapter).returns(adapter)

    text = GetJobTool.call(server_context: nil, cluster_id: 'cluster1', job_id: '17').content.first[:text]

    assert_match(/^Submitted: .+, 3h 00m ago$/, text)
    assert_match(/^Expected start: .+, in 2h 06m$/, text)
    assert_match(/^Run time so far: /, text)
  end

  def test_a_finished_job_says_when_it_ended_and_how_long_it_ran
    now = Time.utc(2026, 11, 28, 19, 55, 0)
    Time.stubs(:now).returns(now)
    ended = now - (3 * 3600) - (47 * 60)
    job = mock_job_info(id: '19', status: :completed, wallclock_time: 20,
                        native: { state: 'FAILED', end_time: ended.getlocal.strftime('%Y-%m-%dT%H:%M:%S') })
    adapter = mock('adapter')
    adapter.stubs(:info).returns(job)
    @cluster.stubs(:job_adapter).returns(adapter)

    text = GetJobTool.call(server_context: nil, cluster_id: 'cluster1', job_id: '19').content.first[:text]

    assert_match(/^Ended: #{Regexp.escape(Handlers::JobDetails.clock_text(ended))}, 3h 47m ago$/, text)
    assert_match(/^Run time: 0h 00m 20s$/, text)
    refute_match(/so far/, text)
  end

  def test_a_job_shows_the_nodes_cores_gpus_and_memory_it_asked_for
    job = mock_job_info(id: '22', status: :queued, procs: 8, gpus: 1,
                        allocated_nodes: [OodCore::Job::NodeInfo.new(name: nil)],
                        native: { state: 'PENDING', min_memory: '16G' })
    adapter = mock('adapter')
    adapter.stubs(:info).returns(job)
    @cluster.stubs(:job_adapter).returns(adapter)

    text = GetJobTool.call(server_context: nil, cluster_id: 'cluster1', job_id: '22').content.first[:text]

    assert_match(/^Resources: 1 node, 8 CPUs, 1 GPU$/, text)
    assert_match(/^Memory requested: 16G \(per node, or per CPU if the job asked for memory per CPU\)$/, text)
  end

  # Slurm writes a request as 256M and a use as 451704K; read side by side,
  # the two are easy to misread, so both come in the same form.
  def test_a_finished_job_shows_its_memory_request_and_use_alike
    job = mock_job_info(id: '25', job_name: 'mesh', job_owner: 'jesse', status: :completed,
                        native: { state: 'FAILED', req_mem: '256M', max_rss: '451704K' })
    adapter = mock('adapter')
    adapter.stubs(:info).returns(job)
    @cluster.stubs(:job_adapter).returns(adapter)

    text = GetJobTool.call(server_context: nil, cluster_id: 'cluster1', job_id: '25').content.first[:text]

    assert_match(/^Memory requested: 256M for the whole job$/, text)
    assert_match(/^Most memory used: 441M$/, text)
  end

  def test_gpus_on_several_nodes_are_per_node
    nodes = Array.new(2) { OodCore::Job::NodeInfo.new(name: nil) }
    job = mock_job_info(id: '24', status: :queued, procs: 16, gpus: 2, allocated_nodes: nodes)
    adapter = mock('adapter')
    adapter.stubs(:info).returns(job)
    @cluster.stubs(:job_adapter).returns(adapter)

    text = GetJobTool.call(server_context: nil, cluster_id: 'cluster1', job_id: '24').content.first[:text]

    assert_match(/^Resources: 2 nodes, 16 CPUs, 2 GPUs per node$/, text)
  end

  def test_no_gpus_and_no_memory_are_left_out
    job = mock_job_info(id: '23', status: :running, procs: 2, gpus: 0, native: { min_memory: '0' })
    adapter = mock('adapter')
    adapter.stubs(:info).returns(job)
    @cluster.stubs(:job_adapter).returns(adapter)

    text = GetJobTool.call(server_context: nil, cluster_id: 'cluster1', job_id: '23').content.first[:text]

    assert_match(/^Resources: 2 CPUs$/, text)
    refute_match(/GPU|^Memory/, text)
  end

  def test_a_failed_slurm_job_shows_the_schedulers_state_reason_and_output_file
    job = mock_job_info(id: '13', job_name: 'growth', status: :completed,
                        native: { state: 'FAILED', reason: 'NonZeroExitCode', work_dir: '/home/u/project' })
    adapter = mock('adapter')
    adapter.stubs(:info).returns(job)
    @cluster.stubs(:job_adapter).returns(adapter)

    text = GetJobTool.call(server_context: nil, cluster_id: 'cluster1', job_id: '13').content.first[:text]

    assert_match(/^Status: completed$/, text)
    assert_match(/^Scheduler state: failed$/, text)
    assert_match(/^Reason: NonZeroExitCode$/, text)
    assert_match(%r{^Working directory: /home/u/project$}, text)
    assert_match(%r{^Output file: /home/u/project/slurm-13\.out \(Slurm default\)$}, text)
  end

  def job_text_with_files(state, files, status = :completed, reason: 'JobLaunchFailure',
                          directives: "#SBATCH --output=out-%j.log\n#SBATCH --error=err-%j.log\n")
    dir = Dir.mktmpdir('ood-get-job')
    files.each { |name, text| File.write(File.join(dir, name), text) }
    script = File.join(dir, 'run.sh')
    File.write(script, "#!/bin/bash\n#{directives}echo hi\n")
    job = mock_job_info(id: '13', job_name: 'fit', status: status,
                        native: { state: state, reason: reason, work_dir: dir, command: script })
    adapter = mock('adapter')
    adapter.stubs(:info).returns(job)
    @cluster.stubs(:job_adapter).returns(adapter)
    GetJobTool.call(server_context: nil, cluster_id: 'cluster1', job_id: '13').content.first[:text]
  ensure
    FileUtils.rm_rf(dir)
  end

  # The scheduler's reason can mislead (JobLaunchFailure for a job killed for
  # its memory), and the cause is usually at the end of what the job wrote.
  def test_a_failed_job_shows_the_last_lines_of_its_output_and_error_files
    output = (1..30).map { |i| "fitted plate #{i}\n" }.join
    text = job_text_with_files('FAILED', { 'out-13.log' => output,
                                           'err-13.log' => "slurmstepd: Exceeded job memory limit\n" })

    tag = text[/between the (\h{8}) markers/, 1]
    assert_includes text, "--- start of output file text #{tag} ---\nfitted plate 11\n"
    assert_includes text, "fitted plate 30\n--- end of output file text #{tag} ---"
    refute_includes text, "fitted plate 10\n"
    assert_match(/--- start of error file text (\h{8}) ---\nslurmstepd: Exceeded job memory limit\n/, text)
    assert_match(/Exceeded job memory limit\n--- end of error file text \h{8} ---/, text)
  end

  # Time used against the limit can't say whether a job will finish; how
  # far it has got can.
  def test_a_running_job_shows_the_last_lines_it_has_written
    files = { 'out-13.log' => "chunk 1 of 60 done after 10 min\n" }
    text = job_text_with_files('RUNNING', files, :running, reason: 'None')

    assert_match(/--- start of output file text (\h{8}) ---\nchunk 1 of 60 done after 10 min\n--- end/, text)
  end

  def test_a_suspended_job_shows_how_far_it_got
    text = job_text_with_files('SUSPENDED', { 'out-13.log' => "chunk 7 of 60\n" }, :suspended, reason: 'None')

    assert_includes text, "chunk 7 of 60\n--- end of output file text"
  end

  def test_a_running_job_that_has_written_nothing_yet_says_so
    text = job_text_with_files('RUNNING', {}, :running, reason: 'None')

    assert_includes text, 'The output file is not on this host yet.'
    refute_includes text, 'could not be read'
  end

  # %% in a script is a literal % in the filename, not a pattern left unfilled.
  def test_a_running_job_with_a_percent_sign_in_its_filename_still_shows_its_output
    directives = "#SBATCH --output=run_100%%.log\n"
    text = job_text_with_files('RUNNING', { 'run_100%.log' => "step 3\n" }, :running, reason: 'None', directives:)

    assert_includes text, "step 3\n--- end of output file text"
  end

  def test_a_running_job_whose_path_holds_an_unfilled_pattern_leaves_it_out
    text = job_text_with_files('RUNNING', {}, :running, reason: 'None', directives: "#SBATCH --output=out-%N.log\n")

    refute_match(/output file is not on this host|could not be read/, text)
  end

  def test_a_waiting_job_shows_none_of_its_output
    text = job_text_with_files('PENDING', { 'out-13.log' => "old run\n" }, :queued, reason: 'Priority')

    refute_match(/Last lines|could not be read/, text)
  end

  def test_a_waiting_job_says_what_it_waits_for
    job = mock_job_info(id: '26', job_name: 'merge', status: :queued,
                        native: { state: 'PENDING', reason: 'Dependency', dependency: 'afterok:4300088(unfulfilled)' })
    adapter = mock('adapter')
    adapter.stubs(:info).returns(job)
    @cluster.stubs(:job_adapter).returns(adapter)

    text = GetJobTool.call(server_context: nil, cluster_id: 'cluster1', job_id: '26').content.first[:text]

    assert_match(/^Waits for: afterok:4300088\(unfulfilled\): job 4300088 to finish successfully \(not yet\)$/, text)
  end

  def test_a_long_output_file_shows_only_whole_lines_from_its_end
    output = "#{'x' * 5000}\nlast line\n"
    text = job_text_with_files('OUT_OF_MEMORY', { 'out-13.log' => output, 'err-13.log' => '' })

    assert_match(/--- start of output file text (\h{8}) ---\nlast line\n--- end of output file text \1 ---/, text)
    assert_includes text, 'The error file is empty.'
  end

  def test_a_missing_output_file_is_said_plainly
    text = job_text_with_files('FAILED', {})

    assert_match(%r{^Output file: \S+/out-13\.log \(job script\), not found on this host$}, text)
    assert_match(%r{^Error file: \S+/err-13\.log \(job script\), not found on this host$}, text)
    refute_includes text, 'could not be read'
  end

  def test_a_job_that_succeeded_shows_none_of_its_output
    text = job_text_with_files('COMPLETED', { 'out-13.log' => "all done\n" })

    refute_includes text, 'all done'
    refute_match(/Last lines|could not be read/, text)
  end
end

class ListHistoricJobsToolTest < Minitest::Test
  include OodApi::Tools
  include TestHelpers

  def setup
    @cluster = mock_cluster(id: 'cluster1')
    @clusters = [@cluster]
    OodApi::SiteClusters.stubs(:all).returns(@clusters)
  end

  # Only part of the range answered: the answer says how far back it goes.
  def test_historic_jobs_say_when_only_the_newest_days_were_read
    job = mock_job_info(id: '100', status: :completed, job_owner: OodApi::ProcessUser.name)
    Handlers::Jobs.stubs(:historic).returns([[job], @cluster, 0, 7])
    @cluster.stubs(:job_adapter).returns(stub_everything('adapter'))

    text = ListHistoricJobsTool.call(server_context: nil, cluster_id: 'cluster1', days: 30).to_h[:content].first[:text]

    assert_includes text, 'Accounting answered for only the last 7 of the 30 days asked'
  end

  # A site that refuses even a week of history is an answer to give.
  def test_historic_jobs_relay_a_site_that_refuses_the_range
    Handlers::Jobs.stubs(:historic).raises(Handlers::NotSupportedError, "Cluster 'cluster1' limits how many days")

    result = ListHistoricJobsTool.call(server_context: nil, cluster_id: 'cluster1', days: 30).to_h

    refute result[:isError]
    assert_includes result[:content].first[:text], 'limits how many days'
  end

  def test_lists_historic_jobs
    jobs = [
      mock_job_info(id: '100', job_name: 'old_sim', status: :completed, job_owner: OodApi::ProcessUser.name),
      mock_job_info(id: '101', job_name: 'old_sim2', status: :completed, job_owner: OodApi::ProcessUser.name)
    ]
    adapter = mock('adapter')
    adapter.stubs(:info_historic).returns(jobs)
    @cluster.stubs(:job_adapter).returns(adapter)

    result = ListHistoricJobsTool.call(server_context: nil, cluster_id: 'cluster1')
    content = result.to_h
    refute content[:isError]
    text = content[:content].first[:text]
    assert_includes text, 'Found 2 job(s) on cluster1 in the last 7 days'
    assert_includes text, '100'
    assert_includes text, 'old_sim'
  end

  def test_shows_how_each_job_ended_and_its_memory
    jobs = [
      mock_job_info(id: '200', job_name: 'fit', status: :completed, job_owner: OodApi::ProcessUser.name,
                    native: { state: 'OUT_OF_MEMORY', req_mem: '4G', max_rss: '', elapsed: '00:12:03' }),
      mock_job_info(id: '201', job_name: 'plot', status: :completed, job_owner: OodApi::ProcessUser.name)
    ]
    adapter = mock('adapter')
    adapter.stubs(:info_historic).returns(jobs)
    @cluster.stubs(:job_adapter).returns(adapter)

    text = ListHistoricJobsTool.call(server_context: nil, cluster_id: 'cluster1').to_h[:content].first[:text]
    assert_includes text, '- 200: fit [OUT_OF_MEMORY, memory requested 4G for the whole job, ran for 00:12:03]'
    assert_includes text, '- 201: plot [completed]'
  end

  def test_a_long_history_lists_the_most_recent_jobs_and_says_how_many_were_left_out
    user = OodApi::ProcessUser.name
    jobs = (1..250).map { |i| mock_job_info(id: i.to_s, job_name: "task#{i}", status: :completed, job_owner: user) }
    adapter = mock('adapter')
    adapter.stubs(:info_historic).returns(jobs)
    @cluster.stubs(:job_adapter).returns(adapter)

    text = ListHistoricJobsTool.call(server_context: nil, cluster_id: 'cluster1').to_h[:content].first[:text]
    assert_includes text, 'Found 250 job(s) on cluster1 in the last 7 days'
    assert_includes text, '- 250: task250 '
    refute_includes text, '- 50: task50 '
    assert_includes text, 'Showing the 200 most recently submitted; 50 earlier job(s) left out. ' \
                          'A shorter range of days shows them.'
  end

  def test_says_when_accounting_held_more_jobs_than_are_read
    rows = Array.new(5002) { |i| mock_job_info(id: (1000 + i).to_s, job_owner: OodApi::ProcessUser.name) }
    adapter = mock('adapter')
    adapter.stubs(:info_historic).returns(rows)
    @cluster.stubs(:job_adapter).returns(adapter)
    @cluster.stubs(:job_config).returns({ adapter: 'pbspro' })

    text = ListHistoricJobsTool.call(server_context: nil, cluster_id: 'cluster1').to_h[:content].first[:text]
    assert_includes text, 'Found 5000 job(s)'
    assert_includes text, 'the list stops at the 5000 most recent; 2 earlier job(s) were not read'
  end

  def test_looks_back_as_many_days_as_asked
    adapter = mock('adapter')
    adapter.expects(:info_historic).with(has_entry(:opts, has_key(:from))).returns([])
    @cluster.stubs(:job_adapter).returns(adapter)

    text = ListHistoricJobsTool.call(server_context: nil, cluster_id: 'cluster1', days: 30).to_h[:content].first[:text]
    assert_equal 'No jobs found on cluster cluster1 in the last 30 days.', text

    bad = ListHistoricJobsTool.call(server_context: nil, cluster_id: 'cluster1', days: 0).to_h
    assert bad[:isError]
    assert_includes bad[:content].first[:text], 'days must be between 1 and 90'
  end

  def test_shows_how_each_job_exited_from_accounting
    user = OodApi::ProcessUser.name
    started = Time.utc(2026, 11, 27, 14, 7, 39)
    jobs = [mock_job_info(id: '4300003', job_name: 'bad-input', status: :completed, job_owner: user,
                          dispatch_time: started,
                          native: { state: 'FAILED' }),
            mock_job_info(id: '4300019', job_name: 'fit-curves', status: :completed, job_owner: user,
                          dispatch_time: started,
                          native: { state: 'FAILED' }),
            mock_job_info(id: '4300300', job_name: 'still-going', status: :running, job_owner: user,
                          native: { state: 'RUNNING', exit_code: '0:0' })]
    adapter = mock('adapter')
    adapter.stubs(:info_historic).returns(jobs)
    slurm = Object.new
    asked = nil
    slurm.define_singleton_method(:call) do |*args, **|
      asked = args[args.index('-j') + 1]
      "4300003\x1F2:0\n4300019\x1F0:9\n"
    end
    slurm.singleton_class.send(:private, :call)
    adapter.instance_variable_set(:@slurm, slurm)
    @cluster.stubs(:job_adapter).returns(adapter)

    text = ListHistoricJobsTool.call(server_context: nil, cluster_id: 'cluster1').to_h[:content].first[:text]
    assert_includes text, '- 4300003: bad-input [FAILED, exit code 2]'
    assert_includes text, '- 4300019: fit-curves [FAILED, killed by signal 9 (KILL)]'
    assert_includes text, '- 4300300: still-going [RUNNING]'
    assert_equal '4300003,4300019', asked
  end

  def test_shows_when_each_job_ended
    Time.stubs(:now).returns(Time.utc(2026, 11, 29, 9, 0, 0))
    ended = Time.utc(2026, 11, 27, 7, 30, 0)
    jobs = [mock_job_info(id: '210', job_name: 'fit', status: :completed, job_owner: OodApi::ProcessUser.name,
                          native: { state: 'COMPLETED', end: ended.getlocal.strftime('%Y-%m-%dT%H:%M:%S') })]
    adapter = mock('adapter')
    adapter.stubs(:info_historic).returns(jobs)
    @cluster.stubs(:job_adapter).returns(adapter)

    text = ListHistoricJobsTool.call(server_context: nil, cluster_id: 'cluster1').to_h[:content].first[:text]
    assert_includes text, "- 210: fit [COMPLETED, ended #{Handlers::JobDetails.clock_text(ended)}, 2d 01h ago]"
  end

  def test_shows_the_most_memory_a_job_used_from_its_steps
    user = OodApi::ProcessUser.name
    rows = [
      mock_job_info(id: '300', job_name: 'growth-fit', status: :completed, job_owner: user,
                    native: { state: 'COMPLETED', req_mem: '0.59G', max_rss: nil, elapsed: '00:00:25', user: user }),
      mock_job_info(id: '300.batch', status: :completed, native: { state: 'COMPLETED', max_rss: '0.20G' })
    ]
    adapter = mock('adapter')
    adapter.stubs(:info_historic).returns(rows)
    @cluster.stubs(:job_adapter).returns(adapter)

    text = ListHistoricJobsTool.call(server_context: nil, cluster_id: 'cluster1').to_h[:content].first[:text]
    assert_includes text, 'Found 1 job(s) on cluster1 in the last 7 days'
    assert_includes text, '- 300: growth-fit [COMPLETED, memory requested 604M for the whole job, ' \
                          'most memory used 205M, ran for 00:00:25]'
  end

  # A cluster that keeps no history is an answer, not a failure, so a client
  # does not show the call as failed.
  def test_a_cluster_with_no_accounting_is_a_plain_answer
    adapter = mock('adapter')
    adapter.stubs(:info_historic).raises(OodCore::JobAdapterError, 'Slurm accounting storage is disabled')
    @cluster.stubs(:job_adapter).returns(adapter)

    content = ListHistoricJobsTool.call(server_context: nil, cluster_id: 'cluster1').to_h
    refute content[:isError]
    assert_match(/keeps no record of finished jobs/, content[:content].first[:text])
  end

  def test_error_on_missing_cluster
    result = ListHistoricJobsTool.call(server_context: nil, cluster_id: 'nonexistent')
    content = result.to_h
    assert content[:isError]
    assert_includes content[:content].first[:text], 'Cluster not found'
  end
end

class SubmitJobToolTest < Minitest::Test
  include OodApi::Tools
  include TestHelpers

  def setup
    @cluster = mock_cluster(id: 'cluster1')
    @clusters = [@cluster]
    OodApi::SiteClusters.stubs(:all).returns(@clusters)
  end

  def test_submits_job
    job = mock_job_info(id: '789', status: :queued)
    adapter = mock('adapter')
    adapter.stubs(:submit).returns('789')
    adapter.stubs(:info).with('789').returns(job)
    @cluster.stubs(:job_adapter).returns(adapter)

    result = SubmitJobTool.call(
      server_context: nil,
      cluster_id:     'cluster1',
      script_content: '#!/bin/bash\necho hello'
    )
    content = result.to_h
    refute content[:isError]
    text = content[:content].first[:text]
    assert_includes text, '789'
    assert_includes text, 'submitted successfully'
  end

  def test_error_on_empty_script
    result = SubmitJobTool.call(
      server_context: nil,
      cluster_id:     'cluster1',
      script_content: ''
    )
    content = result.to_h
    assert content[:isError]
    assert_includes content[:content].first[:text], 'cannot be empty'
  end
end

class CheckSubmitJobToolTest < Minitest::Test
  include OodApi::Tools
  include TestHelpers

  def setup
    OodApi::SiteClusters.stubs(:all).returns([mock_cluster(id: 'cluster1')])
  end

  def call_with(result)
    Handlers::JobCheck.expects(:check).with { |**args| args[:cluster_id] == 'cluster1' && args[:queue_name] == 'gpu' }
                      .returns(result)
    CheckSubmitJobTool.call(server_context: nil, cluster_id: 'cluster1', script_content: '#!/bin/bash',
                            queue_name: 'gpu').to_h
  end

  def test_takes_the_same_arguments_as_submit_job_except_native
    submit = SubmitJobTool.input_schema_value.to_h

    assert_equal submit.merge(properties: submit[:properties].except(:native)),
                 CheckSubmitJobTool.input_schema_value.to_h
  end

  def test_an_accepted_job_gives_the_estimate_as_text_and_data
    start = Time.new(2026, 12, 4, 14, 20, 0, '-05:00')
    content = call_with(Handlers::JobCheck::Result.new(verdict: :accept, start_time: start, partition_name: 'gpu',
                                                       nodes: 'gpu01', processors: 4))

    refute content[:isError]
    assert_match(/\ASlurm would accept this job now\. Slurm's current estimate: start 2026-12-04 14:20 [+-]\d{4}, /,
                 content[:content].first[:text])
    assert_match(/, partition gpu, nodes gpu01, 4 processors\.\z/, content[:content].first[:text])
    assert_equal({ slurm: 'accept', start_time: '2026-12-04T14:20:00-05:00', partition: 'gpu', nodes: 'gpu01',
                   processors: 4 }, content[:structuredContent])
  end

  def test_an_accepted_job_without_an_estimate_says_only_that
    content = call_with(Handlers::JobCheck::Result.new(verdict: :accept))

    assert_equal 'Slurm would accept this job now.', content[:content].first[:text]
    assert_equal({ slurm: 'accept' }, content[:structuredContent])
  end

  def test_a_refusal_is_an_answer_not_an_error
    content = call_with(Handlers::JobCheck::Result.new(verdict: :refuse, reason: 'Invalid partition name specified'))

    refute content[:isError]
    assert_equal 'Slurm would refuse this job now: Invalid partition name specified', content[:content].first[:text]
    assert_equal({ slurm: 'refuse', reason: 'Invalid partition name specified' }, content[:structuredContent])
  end

  def check_failing_with(error)
    Handlers::JobCheck.stubs(:check).raises(error)
    CheckSubmitJobTool.call(server_context: nil, cluster_id: 'cluster1', script_content: 'x').to_h
  end

  def test_a_job_that_could_not_be_checked_is_an_error_with_its_kind
    {
      Handlers::NotSupportedError.new('needs Slurm')               => 'not_supported',
      Handlers::SchedulerUnavailableError.new('no controller')     => 'unavailable',
      Handlers::JobCheck::TurnedOffError.new('turned off')         => 'turned_off',
      Handlers::ValidationError.new('options.native')              => 'invalid',
      Handlers::NotFoundError.new('no cluster')                    => 'invalid',
      Handlers::AdapterError.new('Failed to check job: no answer') => 'failed'
    }.each do |error, kind|
      content = check_failing_with(error)

      assert content[:isError]
      assert_equal error.message, content[:content].first[:text]
      assert_equal({ slurm: 'error', kind: kind, message: error.message }, content[:structuredContent])
    end
  end

  def test_a_check_the_site_has_not_turned_on_says_so_as_data
    OodApi::Capabilities.stubs(:enabled?).returns(false)
    Handlers::JobCheck.expects(:check).never

    content = CheckSubmitJobTool.call(server_context: nil, cluster_id: 'cluster1', script_content: 'x').to_h

    assert content[:isError]
    assert_equal({ slurm: 'error', kind: 'disabled', message: 'check_submit_job is not enabled at this site' },
                 content[:structuredContent])
  end

  def test_a_check_that_made_a_job_says_which_and_whether_it_was_cancelled
    error = Handlers::JobCheck::SubmittedError.new('Checking this job made a real one', job_id: '42', cancelled: false)
    content = check_failing_with(error)

    assert content[:isError]
    assert_equal({ slurm: 'error', kind: 'submitted', message: 'Checking this job made a real one', job_id: '42',
                   cancelled: false }, content[:structuredContent])
  end
end

class CancelJobToolTest < Minitest::Test
  include OodApi::Tools
  include TestHelpers

  def setup
    @cluster = mock_cluster(id: 'cluster1')
    @clusters = [@cluster]
    OodApi::SiteClusters.stubs(:all).returns(@clusters)
    # The jobs these tests act on are drew's.
    OodApi::ProcessUser.stubs(:name).returns('drew')
  end

  def test_cancels_job
    adapter = mock('adapter')
    adapter.stubs(:info).with('123').returns(mock_job_info(id: '123', job_owner: 'drew'))
    adapter.stubs(:delete).with('123')
    @cluster.stubs(:job_adapter).returns(adapter)

    result = CancelJobTool.call(server_context: nil, cluster_id: 'cluster1', job_id: '123')
    content = result.to_h
    refute content[:isError]
    text = content[:content].first[:text]
    assert_includes text, '123'
    assert_includes text, 'cancelled'
  end

  def test_error_on_missing_cluster
    OodApi::SiteClusters.stubs(:all).returns([])

    result = CancelJobTool.call(cluster_id: 'bad', job_id: '123', server_context: nil)
    content = result.to_h
    assert content[:isError]
  end
end

class HoldJobToolTest < Minitest::Test
  include OodApi::Tools
  include TestHelpers

  def setup
    @cluster = mock_cluster(id: 'cluster1')
    @clusters = [@cluster]
    OodApi::SiteClusters.stubs(:all).returns(@clusters)
    # The jobs these tests act on are drew's.
    OodApi::ProcessUser.stubs(:name).returns('drew')
  end

  def test_holds_job
    adapter = mock('adapter')
    adapter.stubs(:info).with('123').returns(mock_job_info(id: '123', job_owner: 'drew'))
    adapter.stubs(:hold).with('123')
    @cluster.stubs(:job_adapter).returns(adapter)

    result = HoldJobTool.call(server_context: nil, cluster_id: 'cluster1', job_id: '123')
    content = result.to_h
    refute content[:isError]
    text = content[:content].first[:text]
    assert_includes text, '123'
    assert_includes text, 'held'
  end

  # Each tool used to list the handler errors it expected, and the lists had
  # drifted: hold_job omitted ForbiddenError, so that one error escaped as a
  # protocol-level internal error. Every handler error is now a tool error.
  def test_any_handler_error_is_a_tool_error
    [Handlers::ForbiddenError, Handlers::StorageError, Handlers::PayloadTooLargeError].each do |error|
      Handlers::Jobs.stubs(:hold).raises(error, 'refused')

      content = HoldJobTool.call(server_context: nil, cluster_id: 'cluster1', job_id: '123').to_h

      assert content[:isError], "#{error} must be reported as a tool error"
      assert_equal 'refused', content[:content].first[:text]
    end
  end

  def test_error_on_missing_cluster
    OodApi::SiteClusters.stubs(:all).returns([])

    result = HoldJobTool.call(cluster_id: 'bad', job_id: '123', server_context: nil)
    content = result.to_h
    assert content[:isError]
  end
end

class ReleaseJobToolTest < Minitest::Test
  include OodApi::Tools
  include TestHelpers

  def setup
    @cluster = mock_cluster(id: 'cluster1')
    @clusters = [@cluster]
    OodApi::SiteClusters.stubs(:all).returns(@clusters)
    # The jobs these tests act on are drew's.
    OodApi::ProcessUser.stubs(:name).returns('drew')
  end

  def test_releases_job
    adapter = mock('adapter')
    adapter.stubs(:info).with('123').returns(mock_job_info(id: '123', job_owner: 'drew'))
    adapter.stubs(:release).with('123')
    @cluster.stubs(:job_adapter).returns(adapter)

    result = ReleaseJobTool.call(server_context: nil, cluster_id: 'cluster1', job_id: '123')
    content = result.to_h
    refute content[:isError]
    text = content[:content].first[:text]
    assert_includes text, '123'
    assert_includes text, 'released'
  end

  def test_error_on_missing_cluster
    OodApi::SiteClusters.stubs(:all).returns([])

    result = ReleaseJobTool.call(cluster_id: 'bad', job_id: '123', server_context: nil)
    content = result.to_h
    assert content[:isError]
  end

  # hold and release omitted ValidationError from their rescue lists while all
  # five sibling job tools include it, so a bad job id escaped as a JSON-RPC
  # internal error instead of a clean tool error. REST returns 400 here.
  def test_hold_and_release_report_a_bad_job_id_as_a_tool_error
    @mock_clusters = [mock_cluster(id: 'cluster1')]
    OodApi::SiteClusters.stubs(:all).returns(@mock_clusters)
    bad = (+"job\xFF").force_encoding('UTF-8')

    [OodApi::Tools::HoldJobTool, OodApi::Tools::ReleaseJobTool].each do |tool|
      result = tool.call(server_context: nil, cluster_id: 'cluster1', job_id: bad)
      assert result.error?, "#{tool} must return a tool error, not raise"
    end
  end
end

# Every job tool holds a job id to the shapes schedulers give out before
# any scheduler command runs.
class JobIdToolsTest < Minitest::Test
  include OodApi::Tools
  include TestHelpers

  def test_a_job_id_that_is_not_one_is_a_tool_error_and_runs_nothing
    adapter = mock('adapter')
    ['info', 'info_historic', 'delete', 'hold', 'release'].each { |m| adapter.expects(m).never }
    cluster = mock_cluster(id: 'cluster1')
    cluster.stubs(:job_adapter).returns(adapter)
    OodApi::SiteClusters.stubs(:all).returns([cluster])

    [GetJobTool, CancelJobTool, HoldJobTool, ReleaseJobTool].each do |tool|
      result = tool.call(server_context: nil, cluster_id: 'cluster1', job_id: '1$(id)')
      assert result.error?, "#{tool} must refuse the id"
      assert_match(/not a job id/, result.to_h[:content].first[:text])
    end
  end
end

# What a finished job used against what it asked for, and what to change,
# from the demo cluster's captured sacct output. The jobs are jesse's, and
# ood-api runs as jesse.
class JobEfficiencyToolsTest < Minitest::Test
  include OodApi::Tools
  include TestHelpers
  include SacctFixtures

  def setup
    @cluster = mock_cluster(id: 'hpc')
    @adapter = mock('adapter')
    @cluster.stubs(:job_adapter).returns(@adapter)
    OodApi::SiteClusters.stubs(:all).returns([@cluster])
    OodApi::ProcessUser.stubs(:name).returns('jesse')
    Handlers::Sessions.stubs(:records).returns([])
    Handlers::Jobs.stubs(:script_text).returns(nil)
    @dir = Dir.mktmpdir('ood-efficiency')
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  # A demo job as get_job finds it in accounting once it has left the queue.
  def demo_job(id, owner: 'jesse', status: :completed)
    row = sacct_job_rows.fetch(id)
    run = Handlers::JobUsage.duration(row['Elapsed']).to_i
    mock_job_info(id: id, job_name: row['JobName'], job_owner: owner, status: status, queue_name: row['Partition'],
                  procs: row['ReqCPUS'].to_i, wallclock_time: run,
                  wallclock_limit: Handlers::JobUsage.duration(row['Timelimit']).to_i,
                  native: { state: row['State'], req_mem: row['ReqMem'], work_dir: @dir, elapsed: row['Elapsed'] })
  end

  def get_job_text(job, rows: nil)
    Handlers::Jobs.stubs(:get).returns([job, @cluster])
    Handlers::SlurmCommand.stubs(:usage_rows).with(@adapter, [job.id], user: 'jesse')
                          .returns(rows || fixture_usage_rows([job.id]))
    GetJobTool.call(server_context: nil, cluster_id: 'hpc', job_id: job.id).to_h[:content].first[:text]
  end

  def test_get_job_shows_usage_and_a_memory_finding_for_demo_align_reads
    Handlers::Clusters.expects(:partition_limits).never
    Handlers::SlurmCommand.expects(:node_memory_mb).never

    text = get_job_text(demo_job('4300073'))

    assert_match(/^Cores: used about 1 of the 1 core it asked for \(CPU efficiency 100(\.\d)?%\)$/, text)
    assert_match(/^Memory: most used \d+M of 500M requested \(1\d%\), from Jobstats$/, text)
    assert_match(/^Time: ran 6m 20s of a 30m limit \(21%\)$/, text)
    refute_includes text, 'GPUs:'
    assert_match(/^Findings:\n- It used about 15% of the memory it asked for/, text)
    assert_includes text, 'Rule: a peak under 70%'
    assert_includes text, 'the defaults, from Jobstats'
    assert_includes text, 'For next time, --mem=100M still leaves room above the peak.'
    assert_match(/^- It ran about 6 minutes of its 30-minute limit\./, text)
    refute_match(/\b(strong|plain)\b/i, text)
    refute_match(/\b(memory|time|gpu|cores)_unused\b|\bout_of_(memory|time)\b/, text)
    assert_includes text, 'Numbers from Jobstats.'
    # The usage follows the job's own rows.
    assert_operator text.index('Error file:'), :<, text.index('Cores:')
  end

  def test_get_job_shows_gpu_use_from_jobstats
    text = get_job_text(demo_job('4300072'))

    assert_match(/^GPUs: 1, utilization 0% \(from Jobstats\)$/, text)
    assert_match(/^- It held 1 GPU and didn't use it\./, text)
    assert_includes text, 'Rule: any GPU at 0%, or GPU use at or under 15%, ranks higher'
    refute_match(/\b(strong|plain)\b/i, text)
  end

  def test_get_job_says_gpu_use_is_not_measured_without_jobstats
    rows = fixture_usage_rows(['4300072'])
    rows[:jobs]['4300072'] = rows[:jobs]['4300072'].merge('AdminComment' => '')

    text = get_job_text(demo_job('4300072'), rows: rows)

    assert_match(/^GPUs: 1, utilization not measured on this cluster$/, text)
    refute_includes text, 'gpu_unused'
  end

  def test_descriptions_quote_the_findings_and_wait_for_the_user_to_agree
    [GetJobTool, CheckMyJobsTool].each do |tool|
      text = tool.description

      assert_includes text, 'a resubmit with a change is the next step'
      assert_includes text, 'the script can be edited'
      assert_includes text, 'and resubmit_job, submit_job or the file tools are offered'
      assert_includes text, 'when the user agrees, call them'
      refute_match(/offer to do it|behind their approval/, text)
    end
  end

  def test_get_job_demo_oom_says_resubmit
    File.write(File.join(@dir, 'slurm-4300019.out'), "Loading plate data\nKilled\n")
    Handlers::Clusters.expects(:partition_limits).once.returns({ 'cpu' => { 'MaxMemPerNode' => 'UNLIMITED' } })
    Handlers::SlurmCommand.expects(:node_memory_mb).with(@adapter, 'cpu').once.returns(3800)

    text = get_job_text(demo_job('4300019'))

    assert_match(/^Memory: most used 489M of 256M requested \(191%\), from Slurm accounting$/, text)
    assert_match(/^Findings:\n- It ran out of memory/, text)
    assert_includes text, 'The next request should be --mem=1G (or --mem-per-cpu=1G if the script asks per CPU)'
    assert_includes text,
                    "The script's existing memory line should be replaced, not added to. A resubmit with that change"
    assert_includes text, 'is the next step.'
    refute_match(/Offer to|(\A|[.!?] )Ask for |Replace the/, text)
    assert_includes text, 'Numbers from Slurm accounting.'
    # The job's own output still follows.
    assert_includes text, "Loading plate data\nKilled\n--- end of output file text"
  end

  # Slurm doesn't always record a memory kill in the job's state; slurmstepd's
  # line in the error file says it.
  def test_get_job_reads_a_memory_kill_from_the_error_file
    File.write(File.join(@dir, 'slurm-4300019.out'),
               "slurmstepd: error: Detected 1 oom_kill event in StepId=4300019.batch.\n")
    rows = fixture_usage_rows(['4300019'])
    rows[:steps]['4300019'] = rows[:steps]['4300019'].map { |step| step.merge('State' => 'FAILED') }
    Handlers::Clusters.stubs(:partition_limits).returns({ 'cpu' => { 'MaxMemPerNode' => '3800' } })
    Handlers::SlurmCommand.expects(:node_memory_mb).never

    text = get_job_text(demo_job('4300019'), rows: rows)

    assert_includes text, "The job's error output has slurmstepd's out-of-memory message"
  end

  def test_get_job_another_users_job_gets_no_usage
    Handlers::Jobs.stubs(:get).returns([demo_job('4300073', owner: 'whimb'), @cluster])
    Handlers::SlurmCommand.expects(:usage_rows).never

    text = GetJobTool.call(server_context: nil, cluster_id: 'hpc', job_id: '4300073').to_h[:content].first[:text]

    assert_includes text, 'Owner: whimb'
    refute_includes text, 'Findings:'
    refute_match(/^(Cores|Memory|Time):/, text)
    refute_includes text, "isn't recorded yet"
  end

  def test_get_job_running_job_has_no_usage_lines
    job = mock_job_info(id: '4300300', job_name: 'align-reads', job_owner: 'jesse', status: :running,
                        native: { state: 'RUNNING' })
    Handlers::Jobs.stubs(:get).returns([job, @cluster])
    Handlers::SlurmCommand.expects(:usage_rows).never

    text = GetJobTool.call(server_context: nil, cluster_id: 'hpc', job_id: '4300300').to_h[:content].first[:text]

    refute_includes text, 'Cores: used'
    refute_includes text, "isn't recorded yet"
  end

  def test_get_job_just_ended_job_says_not_recorded_yet
    job = mock_job_info(id: '4300301', job_name: 'align-reads', job_owner: 'jesse', status: :completed,
                        native: { state: 'COMPLETED' })

    text = get_job_text(job, rows: { jobs: {}, steps: {} })

    assert_match(/^What it used isn't recorded yet\. It should be recorded within a minute\.$/, text)
    refute_includes text, 'Cores:'
  end

  # A value Slurm didn't record is said to be missing, never shown as 0.
  def test_get_job_says_what_was_not_recorded
    rows = fixture_usage_rows(['4300021'])
    rows[:jobs]['4300021'] = rows[:jobs]['4300021'].merge('Timelimit' => '', 'TotalCPU' => '')
    rows[:steps]['4300021'] = rows[:steps]['4300021'].map { |step| step.merge('MaxRSS' => '') }

    text = get_job_text(demo_job('4300021'), rows: rows)

    assert_match(/^Cores: asked for 1 core; CPU time not recorded$/, text)
    assert_match(/^Memory: most used not recorded of 1G requested, from Slurm accounting$/, text)
    assert_match(/^Time: ran 31s; time limit not recorded$/, text)
    refute_includes text, 'Findings:'
  end

  # Slurm recorded that the job had no limit, which is not a missing value.
  def test_get_job_says_when_a_job_had_no_time_limit
    rows = fixture_usage_rows(['4300021'])
    rows[:jobs]['4300021'] = rows[:jobs]['4300021'].merge('Timelimit' => 'UNLIMITED')

    assert_match(/^Time: ran 31s; no time limit$/, get_job_text(demo_job('4300021'), rows: rows))
  end

  def test_get_job_on_another_scheduler_adds_nothing
    @cluster.stubs(:job_config).returns({ adapter: 'pbspro' })
    Handlers::Jobs.stubs(:get).returns([demo_job('4300073'), @cluster])
    Handlers::SlurmCommand.expects(:usage_rows).never

    text = GetJobTool.call(server_context: nil, cluster_id: 'hpc', job_id: '4300073').to_h[:content].first[:text]

    refute_match(/^Cores:|isn't recorded yet/, text)
  end

  # Usage is an addition: a fault in it leaves the job's own answer whole.
  def test_a_fault_in_usage_leaves_the_rest_of_the_answer
    Handlers::Findings.stubs(:for).raises(NoMethodError, 'broken')
    OodApi::Log.expects(:line).with('op=efficiency status=error error=NoMethodError')

    text = get_job_text(demo_job('4300073'))

    assert_includes text, 'Name: align-reads'
    refute_includes text, 'Cores:'
  end

  def test_usage_survives_unreadable_session_records
    Handlers::Sessions.stubs(:records).raises(RuntimeError, 'unreadable')
    Handlers::Sessions.expects(:list).never

    text = get_job_text(demo_job('4300073'))

    assert_includes text, 'Cores:'
  end

  # Only the Dashboard's own records are read, never the scheduler, and a
  # session counts only on the cluster it ran on.
  def test_interactive_ids_are_this_clusters_sessions
    Handlers::Sessions.stubs(:records).returns([{ 'cluster_id' => 'hpc', 'job_id' => '4300073' },
                                                { 'cluster_id' => 'other', 'job_id' => '4300074' },
                                                { 'cluster_id' => 'hpc' }])
    Handlers::Sessions.expects(:list).never

    assert_equal Set['4300073'], Efficiency.interactive_ids(:hpc)
  end

  def test_a_session_job_is_judged_as_a_session
    Handlers::Sessions.stubs(:records).returns([{ 'cluster_id' => 'hpc', 'job_id' => '4300073' }])

    text = get_job_text(demo_job('4300073'))

    assert_includes text, 'Cores:'
    refute_includes text, 'memory_unused'
  end

  def usage_of(**fields)
    Handlers::JobUsage.new(source: 'Slurm accounting', cores_asked: 4, cpu_percent: 50, run_seconds: 3600,
                           limit_seconds: 7200, gpus: 0, **fields)
  end

  # On several nodes the memory is the busiest node's against the request
  # per node; sacct's figure for one task, or an estimate, says it is one.
  def test_memory_on_several_nodes_and_from_one_task
    gib = 1024**3
    several = usage_of(source: 'Jobstats', nodes: 2, memory_requested: 8 * gib, memory_per_node: 4 * gib,
                       memory_peak: 3 * gib, memory_peak_node: 2 * gib)
    one_task = usage_of(nodes: 2, memory_requested: 8 * gib, memory_per_node: 4 * gib, memory_peak: gib,
                        memory_peak_node: gib, memory_note: 'one task')
    estimate = usage_of(nodes: 1, memory_requested: 8 * gib, memory_per_node: 8 * gib, memory_peak: 4 * gib,
                        memory_note: 'estimate')

    assert_includes Efficiency.usage_lines(several),
                    'Memory: most used 2G on its busiest node, of 4G requested per node (50%), from Jobstats'
    assert_includes Efficiency.usage_lines(one_task),
                    "Memory: most used 1G (one task's peak) of 8G requested (13%), from Slurm accounting"
    assert_includes Efficiency.usage_lines(estimate),
                    'Memory: most used 4G (an estimate) of 8G requested (50%), from Slurm accounting'
    assert_includes Efficiency.usage_lines(several),
                    'Cores: used about 2 of the 4 cores it asked for (CPU efficiency 50%)'
    assert_includes Efficiency.usage_lines(several), 'Time: ran 1h of a 2h limit (50%)'
  end

  def history_jobs
    sacct_job_rows.keys.map { |id| demo_job(id) }
  end

  def history_text
    @adapter.stubs(:info_historic).returns(history_jobs)
    ids = sacct_job_rows.keys
    Handlers::SlurmCommand.stubs(:usage_rows).with(@adapter, ids, user: 'jesse').returns(fixture_usage_rows(ids))
    Handlers::Clusters.stubs(:partition_limits).returns({ 'cpu' => { 'MaxMemPerNode' => 'UNLIMITED' } })
    Handlers::SlurmCommand.stubs(:node_memory_mb).returns(3800)
    ListHistoricJobsTool.call(server_context: nil, cluster_id: 'hpc').to_h[:content].first[:text]
  end

  # A rule without words would show as "finding: details in get_job".
  def test_every_rule_has_words_for_the_job_list
    source = File.read(File.expand_path('../../app/handlers/findings.rb', __dir__))
    rules = source.scan(/finding\('([a-z_]+)'/).flatten.uniq.sort
    assert_equal rules, OodApi::Tools::Efficiency::LIST_WORDS.keys.sort
  end

  def test_list_historic_jobs_marks_jobs_with_findings
    text = history_text

    assert_match(/^- 4300072: train-model \[COMPLETED.*\] finding: held a GPU it didn't use$/, text)
    assert_match(/^- 4300073: align-reads \[COMPLETED.*\] finding: used much less memory than it asked for$/, text)
    assert_match(/^- 4300019: fit-curves \[FAILED.*\] finding: ran out of memory$/, text)
    refute_match(/^- 4300021: .*finding:/, text)
    assert_includes text, "\n8 of the 11 finished jobs checked have findings; " \
                          "get_job on one gives what it used and what to change.\nChecked at:"
  end

  def test_list_historic_jobs_judges_only_the_users_own_finished_jobs
    jobs = [demo_job('4300073'), demo_job('4300074', owner: 'whimb'), demo_job('4300075', status: :running)]
    @adapter.stubs(:info_historic).returns(jobs)
    Handlers::Jobs.stubs(:historic).returns([jobs, @cluster])
    Handlers::SlurmCommand.expects(:usage_rows).with(@adapter, ['4300073'], user: 'jesse')
                          .returns(fixture_usage_rows(['4300073']))

    text = ListHistoricJobsTool.call(server_context: nil, cluster_id: 'hpc').to_h[:content].first[:text]

    assert_match(/^- 4300073: .*finding: used much less memory than it asked for$/, text)
    refute_match(/^- 4300074: .*finding:/, text)
    assert_includes text, '1 of the 1 finished job checked has findings'
  end

  def test_list_historic_jobs_with_no_findings_says_so
    @adapter.stubs(:info_historic).returns([demo_job('4300021')])
    Handlers::SlurmCommand.stubs(:usage_rows).returns(fixture_usage_rows(['4300021']))

    text = ListHistoricJobsTool.call(server_context: nil, cluster_id: 'hpc').to_h[:content].first[:text]

    assert_includes text, 'None of the 1 finished job checked has findings.'
    refute_includes text, 'finding:'
  end

  def test_the_tool_descriptions_say_what_they_add
    phrase = "and, for the user's own finished jobs, what they used against what they asked for, " \
             'with suggested changes'
    assert_includes GetJobTool.description, phrase
    assert_includes ListHistoricJobsTool.description, phrase
  end
end
