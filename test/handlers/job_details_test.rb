# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../../app/handlers/job_details'

class HandlersJobDetailsTest < Minitest::Test
  include TestHelpers

  def setup
    @dir = File.join(Dir.tmpdir, "ood-job-details-#{Process.pid}-#{SecureRandom.hex(4)}")
    FileUtils.mkdir_p(@dir)
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def script(text)
    path = File.join(@dir, 'run.sbatch')
    File.write(path, text)
    path
  end

  def failed_job(native = {})
    mock_job_info(id: '13', job_name: 'growth', job_owner: 'jesse', status: :completed,
                  dispatch_time: Time.utc(2026, 11, 28, 16, 8, 28),
                  native: { state: 'FAILED', reason: 'NonZeroExitCode', work_dir: @dir }.merge(native))
  end

  def test_a_failed_slurm_job_reports_its_state_reason_and_the_output_file_its_script_names
    path = script("#!/bin/bash\n#SBATCH --job-name=growth\n#SBATCH --output=logs/%x-%j.out\npython3 analyse.py\n")
    details = Handlers::JobDetails.of(failed_job(command: path), 'slurm')

    assert_equal 'failed', details[:native_state]
    assert_equal 'NonZeroExitCode', details[:reason]
    assert_equal @dir, details[:work_dir]
    assert_equal path, details[:script]
    assert_equal File.join(@dir, 'logs/growth-13.out'), details[:output_path]
    assert_equal 'job script', details[:output_source]
    assert_equal details[:output_path], details[:error_path]
    assert_equal 'same as output, from the job script', details[:error_source]
  end

  # Another user's job is described from what the scheduler says; its
  # script is not opened.
  def test_another_users_script_is_not_read
    path = script("#!/bin/bash\n#SBATCH --output=logs/%j.out\n")
    Handlers::Files.expects(:read).never

    details = Handlers::JobDetails.of(failed_job(command: path), 'slurm', read_files: false)

    assert_equal [path, File.join(@dir, 'slurm-13.out')], details.values_at(:script, :output_path)
  end

  def test_a_job_is_the_users_own_only_when_its_owner_is_the_account_this_runs_as
    OodApi::ProcessUser.stubs(:name).returns('jesse')
    assert Handlers::JobDetails.own?(failed_job)
    refute Handlers::JobDetails.own?(mock_job_info(id: '1', job_owner: 'alice'))
    refute Handlers::JobDetails.own?(mock_job_info(id: '1', job_owner: nil))
    OodApi::ProcessUser.stubs(:name).returns(nil)
    refute Handlers::JobDetails.own?(failed_job)
  end

  def test_short_and_separate_forms_are_read_and_lines_after_the_first_command_are_not
    path = script("#!/bin/sh\n#SBATCH -o /scratch/out-%u.txt\n#SBATCH -eerr-%%-%j.txt\n\n" \
                  "srun hostname\n#SBATCH --output=ignored.out\n")
    details = Handlers::JobDetails.of(failed_job(command: path, user: 'jesse'), 'slurm')

    assert_equal '/scratch/out-jesse.txt', details[:output_path]
    assert_equal File.join(@dir, 'err-%-13.txt'), details[:error_path]
    assert_equal 'job script', details[:error_source]
  end

  # The Dashboard sends the script on standard input and names the files on
  # the sbatch command line, which accounting keeps.
  def test_files_named_on_the_sbatch_command_line_come_first
    path = script("#!/bin/bash\n#SBATCH --output=from-script.out\nsleep 1\n")
    line = "/usr/bin/sbatch -D #{@dir} -J fit -o #{@dir}/logs/fit-%j.out -e #{@dir}/logs/fit-%j.err -p cpu --parsable"
    details = Handlers::JobDetails.of(failed_job(command: path, submit_line: line), 'slurm')

    assert_equal File.join(@dir, 'logs/fit-13.out'), details[:output_path]
    assert_equal 'sbatch command line', details[:output_source]
    assert_equal File.join(@dir, 'logs/fit-13.err'), details[:error_path]
    assert_equal 'sbatch command line', details[:error_source]
  end

  def test_the_script_a_job_was_submitted_from_is_found_in_its_working_directory
    path = script("#!/bin/bash\n#SBATCH --output=logs/%x-%j.out\nsleep 1\n")
    details = Handlers::JobDetails.of(failed_job(submit_line: 'sbatch --parsable -p cpu run.sbatch'), 'slurm')

    assert_equal path, details[:script]
    assert_equal File.join(@dir, 'logs/growth-13.out'), details[:output_path]
    assert_equal 'job script', details[:output_source]
  end

  # An option's value, such as an output file the job has since written, is
  # not the script, and words after the script are the script's arguments.
  def test_option_values_and_script_arguments_are_not_taken_for_the_script_or_its_options
    path = script("#!/bin/bash\n#SBATCH --output=from-script.out\nsleep 1\n")
    File.write(File.join(@dir, 'out.log'), "done\n")

    details = Handlers::JobDetails.of(failed_job(submit_line: 'sbatch -o out.log run.sbatch'), 'slurm')
    assert_equal path, details[:script]
    assert_equal File.join(@dir, 'out.log'), details[:output_path]
    assert_equal 'sbatch command line', details[:output_source]

    details = Handlers::JobDetails.of(failed_job(submit_line: 'sbatch run.sbatch -o results.csv'), 'slurm')
    assert_equal path, details[:script]
    assert_equal File.join(@dir, 'from-script.out'), details[:output_path]
    assert_equal 'job script', details[:output_source]
  end

  # sbatch finds a relative script from where it ran, which -D hides.
  def test_a_relative_script_is_unknown_when_the_command_changed_directory
    script("#!/bin/bash\nsleep 1\n")
    details = Handlers::JobDetails.of(failed_job(submit_line: "sbatch -D #{@dir} run.sbatch"), 'slurm')

    assert_nil details[:script]
    assert_equal File.join(@dir, 'slurm-13.out'), details[:output_path]
  end

  def test_a_file_tail_is_utf8_and_keeps_a_whole_first_line
    path = File.join(@dir, 'exact.out')
    first = "Error: CUDA out of memory\n"
    File.binwrite(path, "#{first}#{'x' * (Handlers::JobDetails::TAIL_BYTES - first.bytesize - 1)}\n")
    assert Handlers::JobDetails.file_tail(path).start_with?(first)

    File.binwrite(path, "#{'y' * 5000}\nok \xE2\x96\x88\xE2\x96\x88 done\n".b)
    tail = Handlers::JobDetails.file_tail(path)
    assert_equal Encoding::UTF_8, tail.encoding
    assert_equal "ok \u2588\u2588 done\n", tail
  end

  # What --wrap runs is the job's command, not sbatch's options, and
  # accounting keeps it unquoted.
  def test_options_inside_a_wrapped_command_are_not_read
    line = 'sbatch -J fit --output=train-%j.out --wrap=ls -o other.out; echo "unbalanced'
    details = Handlers::JobDetails.of(failed_job(submit_line: line), 'slurm')

    assert_nil details[:script]
    assert_equal File.join(@dir, 'train-13.out'), details[:output_path]
    assert_equal 'same as output, from the sbatch command line', details[:error_source]
  end

  def test_with_no_output_named_slurms_default_is_given_and_said_to_be_the_default
    details = Handlers::JobDetails.of(failed_job(command: script("#!/bin/bash\nsleep 1\n")), 'slurm')

    assert_equal File.join(@dir, 'slurm-13.out'), details[:output_path]
    assert_equal 'Slurm default', details[:output_source]
    assert_equal 'Slurm default', details[:error_source]
  end

  def test_an_array_task_uses_slurms_array_default
    details = Handlers::JobDetails.of(failed_job(array_job_id: '40', array_task_id: '3'), 'slurm')

    assert_equal File.join(@dir, 'slurm-40_3.out'), details[:output_path]
  end

  def test_a_script_the_site_does_not_allow_reading_falls_back_to_the_default
    Handlers::Files.stubs(:read).raises(Handlers::ForbiddenError, 'Access denied')
    details = Handlers::JobDetails.of(failed_job(command: script("#SBATCH --output=secret.out\n")), 'slurm')

    assert_equal File.join(@dir, 'slurm-13.out'), details[:output_path]
    assert_equal 'Slurm default', details[:output_source]
  end

  def test_empty_values_are_left_out_and_other_schedulers_get_no_output_files
    details = Handlers::JobDetails.of(failed_job(reason: 'None', command: '(null)'), 'pbspro')

    assert_equal({ native_state: 'failed', work_dir: @dir }, details)
  end

  def test_a_waiting_job_reports_the_schedulers_expected_start
    waiting = mock_job_info(id: '22', status: :queued, native: { state: 'PENDING', reason: 'Resources',
                                                               start_time: '2026-11-25T19:00:00' })

    assert_equal Time.local(2026, 11, 25, 19).iso8601, Handlers::JobDetails.of(waiting, 'slurm')[:expected_start]

    unknown = mock_job_info(id: '23', status: :queued, native: { state: 'PENDING', start_time: 'N/A' })
    running = mock_job_info(id: '24', status: :running, native: { state: 'RUNNING', start_time: '2026-11-25T19:00:00' })

    assert_nil Handlers::JobDetails.of(unknown, 'slurm')[:expected_start]
    assert_nil Handlers::JobDetails.of(running, 'slurm')[:expected_start]
  end

  def test_a_finished_job_reports_when_it_ended_from_squeue_or_sacct
    squeue = failed_job(end_time: '2026-11-28T16:08:48')
    sacct = failed_job(end: '2026-11-28T16:08:48')
    running = mock_job_info(id: '24', status: :running, native: { end_time: '2026-11-28T16:38:48' })

    assert_equal Time.local(2026, 11, 28, 16, 8, 48).iso8601, Handlers::JobDetails.of(squeue, 'slurm')[:ended]
    assert_equal Time.local(2026, 11, 28, 16, 8, 48).iso8601, Handlers::JobDetails.of(sacct, 'slurm')[:ended]
    assert_nil Handlers::JobDetails.of(failed_job(end_time: 'Unknown'), 'slurm')[:ended]
    assert_nil Handlers::JobDetails.of(running, 'slurm')[:ended]
  end

  def test_a_slurm_exit_code_in_words
    assert_equal 'exit code 2', Handlers::JobDetails.exit_text('2:0')
    assert_equal 'exit code 0', Handlers::JobDetails.exit_text('0:0')
    assert_equal 'killed by signal 9 (KILL)', Handlers::JobDetails.exit_text('0:9')
    assert_equal 'killed by signal 15 (TERM)', Handlers::JobDetails.exit_text('0:15')
    assert_equal 'ended by Slurm (code 125)', Handlers::JobDetails.exit_text('0:125')
    assert_nil Handlers::JobDetails.exit_text('')
    assert_nil Handlers::JobDetails.exit_text('n/a')
    assert_equal 'killed by signal 9 (KILL)', Handlers::JobDetails.of(failed_job(exit_code: '0:9'), 'pbspro')[:exit]
  end

  # Slurm records 0:0 for a job cancelled before it ran, which would read
  # as success. A job cancelled while queued gets the cancel time as its
  # start, so having a start time isn't proof that it ran.
  def test_a_job_that_never_ran_has_no_zero_exit_code
    cancelled_at = Time.utc(2026, 11, 28, 14, 59, 35)
    never = mock_job_info(id: '6', status: :completed, dispatch_time: nil,
                          native: { state: 'CANCELLED by 1000', exit_code: '0:0' })
    cancelled_waiting = mock_job_info(id: '7', status: :completed, dispatch_time: cancelled_at, wallclock_time: 0,
                                      native: { state: 'CANCELLED by 1000', exit_code: '0:0' })
    ran = mock_job_info(id: '8', status: :completed, dispatch_time: cancelled_at, wallclock_time: 20,
                        native: { state: 'COMPLETED', exit_code: '0:0' })

    assert_nil Handlers::JobDetails.of(never, 'slurm')[:exit]
    assert_nil Handlers::JobDetails.of(cancelled_waiting, 'slurm')[:exit]
    assert_equal 'exit code 0', Handlers::JobDetails.of(ran, 'slurm')[:exit]
  end

  # A prolog or launch failure can leave a nonzero code on a job that never
  # ran, and it may be the only sign of what went wrong.
  def test_a_nonzero_exit_code_is_kept_for_a_job_that_never_ran
    prolog = mock_job_info(id: '9', status: :completed, dispatch_time: nil,
                           native: { state: 'FAILED', exit_code: '1:0' })

    assert_equal 'exit code 1', Handlers::JobDetails.of(prolog, 'slurm')[:exit]
  end

  def test_a_user_id_in_the_state_is_given_as_a_name
    Etc.stubs(:getpwuid).with(51_234).returns(Struct.new(:name).new('JSmith'))
    Etc.stubs(:getpwuid).with(51_235).raises(ArgumentError, "can't find user for 51235")

    assert_equal 'CANCELLED by JSmith', Handlers::JobDetails.state_words('CANCELLED by 51234')
    assert_equal 'CANCELLED by user id 51235', Handlers::JobDetails.state_words('CANCELLED by 51235')
    assert_equal 'FAILED', Handlers::JobDetails.state_words('FAILED')
    assert_nil Handlers::JobDetails.state_words('')
    assert_equal 'cancelled by JSmith',
                 Handlers::JobDetails.of(failed_job(state: 'CANCELLED by 51234'), 'slurm')[:native_state]
  end

  def test_a_time_reads_as_a_person_would_write_it
    saved = ENV.fetch('TZ', nil)
    ENV['TZ'] = 'America/New_York'
    now = Time.utc(2026, 11, 29, 2, 0, 0)
    assert_equal 'Sat 28 Nov 2026, 5:12 PM EST (UTC-05:00)',
                 Handlers::JobDetails.clock_text(Time.utc(2026, 11, 28, 22, 12, 4))
    assert_equal 'Sat 28 Nov 2026, 5:12 PM EST (UTC-05:00), 3h 47m ago',
                 Handlers::JobDetails.when_text('2026-11-28T22:12:04+00:00', now)
  ensure
    saved ? ENV['TZ'] = saved : ENV.delete('TZ')
  end

  def test_a_time_says_how_far_it_is_from_now
    now = Time.utc(2026, 11, 28, 19, 55, 0)
    {
      30 => 'within the next minute', -30 => 'within the last minute', 0 => 'within the last minute',
      60 => 'in 1m', -240 => '4m ago', 7560 => 'in 2h 06m', -13_620 => '3h 47m ago',
      -((2 * 86_400) + 3600) => '2d 01h ago'
    }.each do |offset, words|
      assert_equal words, Handlers::JobDetails.relative(now + offset, now), "offset #{offset}"
    end
    assert_equal "#{Handlers::JobDetails.clock_text(now + 60)}, in 1m",
                 Handlers::JobDetails.when_text((now + 60).iso8601, now)
  end

  # squeue prints the estimate in local time with no zone; the answer says
  # which zone, by its offset.
  def test_the_expected_start_is_read_in_the_local_zone_and_carries_its_offset
    saved = ENV.fetch('TZ', nil)
    ENV['TZ'] = 'America/New_York'
    waiting = mock_job_info(id: '22', status: :queued, native: { state: 'PENDING', start_time: '2026-11-25T19:00:00' })

    assert_equal '2026-11-25T19:00:00-05:00', Handlers::JobDetails.of(waiting, 'slurm')[:expected_start]
  ensure
    saved ? ENV['TZ'] = saved : ENV.delete('TZ')
  end

  def test_a_job_with_no_native_data_has_no_details
    assert_empty Handlers::JobDetails.of(mock_job_info(id: '1'), 'slurm')
  end

  def test_memory_figures_come_in_one_form
    sizes = ['451704K', '256M', '1536M', '16G', '0.59G', '512K', '2T', 'Unknown', '600'].map { |raw| Handlers::JobDetails.memory_size(raw) }

    assert_equal ['441M', '256M', '1.5G', '16G', '604M', '512K', '2048G', 'Unknown', '600'], sizes
  end

  # sacct's ReqMem is the whole job's total from Slurm 21.08 on (2 nodes
  # at 200M read 400M); before that it carries a c or n suffix.
  def test_a_finished_jobs_request_says_what_it_counts
    text = ->(raw) { Handlers::JobDetails.memory_text(req_mem: raw) }

    assert_equal '400M for the whole job', text.call('400M')
    assert_equal '300M per CPU', text.call('300Mc')
    assert_equal '4G per node', text.call('4Gn')
    assert_nil text.call('0n')
    assert_nil text.call('0')
    assert_nil Handlers::JobDetails.memory_per(req_mem: '0n')
  end

  def test_figures_on_a_unit_boundary_move_up
    assert_equal '1G', Handlers::JobDetails.memory_size('1048064K')
    assert_equal '1M', Handlers::JobDetails.memory_size('1023.8K')
  end

  # squeue's figure alone doesn't say which; the controller's does.
  def test_a_queued_jobs_request_is_per_whatever_the_controller_said
    assert_equal '16G (per node, or per CPU if the job asked for memory per CPU)',
                 Handlers::JobDetails.memory_text(min_memory: '16G')
    assert_equal '300M per CPU', Handlers::JobDetails.memory_text(min_memory: '300M', memory_per: 'CPU')
    assert_equal '8G per node', Handlers::JobDetails.memory_text(min_memory: '8G', memory_per: 'node')
  end

  def test_a_dependency_is_put_in_words
    words = lambda do |raw|
      text = Handlers::JobDetails.dependency_text(raw)
      text&.split(': ', 2)&.last
    end

    assert_equal 'job 4300088 to finish successfully (not yet)', words.call('afterok:4300088(unfulfilled)')
    assert_equal 'jobs 1, 2 to end (not yet)', words.call('afterany:1:2(unfulfilled)')
    assert_equal 'job 5 to start, then 10 minutes (met)', words.call('after:5+10(fulfilled)')
    assert_equal 'jobs 1, 2 to start, then up to 30 minutes (not yet)', words.call('after:1+10:2+30(unfulfilled)')
    assert_equal 'job 1 to fail (can no longer be met) and job 2 to end (met)',
                 words.call('afternotok:1(failed),afterany:2(fulfilled)')
    assert_equal 'job 1 to finish successfully or job 2 to finish successfully', words.call('afterok:1?afterok:2')
    assert_equal 'the matching array tasks of jobs 7, 8 to finish successfully (not yet)',
                 words.call('aftercorr:7:8(unfulfilled)')
    assert_equal 'no other job of the same name and user running (not yet)', words.call('singleton(unfulfilled)')
  end

  def test_a_dependency_that_does_not_parse_is_given_as_written
    assert_equal 'afterwhat:9(unfulfilled)', Handlers::JobDetails.dependency_text('afterwhat:9(unfulfilled)')
    assert_nil Handlers::JobDetails.dependency_text('(null)')
    assert_nil Handlers::JobDetails.dependency_text('')
  end

  def test_only_a_waiting_job_says_what_it_waits_for
    native = { state: 'RUNNING', dependency: 'afterok:1(fulfilled)' }
    running = mock_job_info(id: '14', status: :running, native: native)
    queued = mock_job_info(id: '15', status: :queued, native: native)

    assert_nil Handlers::JobDetails.of(running, 'slurm')[:dependency]
    assert_match(/job 1 to finish successfully/, Handlers::JobDetails.of(queued, 'slurm')[:dependency])
  end

  # The controller's paths hold an -o given to sbatch and fill every pattern.
  def test_the_controllers_output_paths_win_over_the_script
    job = mock_job_info(id: '16', status: :running,
                        native: { work_dir: @dir, command: script("#SBATCH --output=train.log\n"),
                                  std_out: '/home/u/run2.log', std_err: '/home/u/run2.err' })

    details = Handlers::JobDetails.of(job, 'slurm')

    assert_equal ['/home/u/run2.log', 'from the scheduler'], details.values_at(:output_path, :output_source)
    assert_equal ['/home/u/run2.err', 'from the scheduler'], details.values_at(:error_path, :error_source)
  end

  # Slurm before 21.08 prints the controller's paths with their patterns.
  def test_the_controllers_output_path_has_its_patterns_filled_in
    job = mock_job_info(id: '17', status: :running, native: { work_dir: @dir, std_out: '/home/u/slurm-%j.out' })

    assert_equal '/home/u/slurm-17.out', Handlers::JobDetails.of(job, 'slurm')[:output_path]
  end

  # The controller's paths are absolute, so they don't need the working directory.
  def test_the_controllers_output_path_is_given_without_a_working_directory
    job = mock_job_info(id: '18', status: :running, native: { std_out: '/home/u/out.log' })

    assert_equal ['/home/u/out.log', 'from the scheduler'],
                 Handlers::JobDetails.of(job, 'slurm').values_at(:output_path, :output_source)
  end
end
