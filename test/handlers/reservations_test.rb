# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../../app/handlers/reservations'

class HandlersReservationsTest < Minitest::Test
  include TestHelpers

  NOW = Time.new(2026, 12, 4, 12, 0, 0)
  MAINT = 'ReservationName=maint StartTime=2026-12-08T06:00:00 EndTime=2026-12-08T18:00:00 Duration=12:00:00 ' \
          'Nodes=hpc-c[1-2] NodeCnt=2 PartitionName=(null) Flags=MAINT,IGNORE_JOBS,SPEC_NODES Users=root ' \
          'Accounts=(null) State=INACTIVE'
  CHEM = 'ReservationName=chem_class StartTime=2026-12-05T09:00:00 EndTime=2026-12-05T12:00:00 Nodes=hpc-c1 ' \
         'PartitionName=cpu Flags=SPEC_NODES Users=(null) Accounts=chem State=INACTIVE'
  OTHER = 'ReservationName=bio_private StartTime=2026-12-04T13:00:00 EndTime=2026-12-06T13:00:00 Nodes=hpc-c1 ' \
          'PartitionName=cpu Flags=SPEC_NODES Users=alice Accounts=bio State=INACTIVE'

  def setup
    @adapter = mock('adapter')
    OodApi::ProcessUser.stubs(:name).returns('jesse')
  end

  # Stands in for the scheduler's commands.
  def answers(reservations: [MAINT, CHEM, OTHER], partition_nodes: 'hpc-c[1-2]')
    Handlers::SlurmCommand.stubs(:run).returns(nil)
    Handlers::SlurmCommand.stubs(:run).with(@adapter, 'scontrol', 'show', 'reservation', '-o')
                          .returns("#{reservations.join("\n")}\n")
    Handlers::SlurmCommand.stubs(:run).with(@adapter, 'sinfo', '-h', '-p', 'cpu', '-o', '%N')
                          .returns("#{partition_nodes}\n")
    { 'hpc-c[1-2]' => "hpc-c1\nhpc-c2\n", 'hpc-c1' => "hpc-c1\n", 'hpc-g1' => "hpc-g1\n" }.each do |list, names|
      Handlers::SlurmCommand.stubs(:run).with(@adapter, 'scontrol', 'show', 'hostnames', list).returns(names)
    end
  end

  def waiting_job(owner: 'jesse', status: :queued, **native)
    mock_job_info(id: '1', status: status, job_owner: owner,
                  native: { reason: 'ReqNodeNotAvail, Reserved for maintenance', partition: 'cpu', account: 'phys',
                            req_node: '', reservation: '' }.merge(native))
  end

  def test_a_maintenance_reservation_on_the_jobs_nodes_is_named
    answers
    found = Handlers::Reservations.for_job(@adapter, waiting_job(partition: 'gpu,cpu'), NOW)

    assert_equal ['maint'], found.map(&:name)
    assert found.first.maintenance
    assert_equal Time.new(2026, 12, 8, 6, 0, 0), found.first.start_time
    # 3 days 18 hours, less 5 minutes for the scheduler, in whole minutes.
    assert_equal (((3 * 24) + 18) * 3600) - 300, found.first.fits_within
  end

  # Another group's private reservation is theirs; one naming the job's
  # account is the user's business.
  def test_only_reservations_for_everyone_or_the_jobs_account_are_named
    answers

    assert_equal ['maint'], Handlers::Reservations.for_job(@adapter, waiting_job, NOW).map(&:name)
    assert_equal ['chem_class', 'maint'],
                 Handlers::Reservations.for_job(@adapter, waiting_job(account: 'chem'), NOW).map(&:name)
    assert_equal ['bio_private', 'maint'],
                 Handlers::Reservations.for_job(@adapter, waiting_job(owner: 'alice'), NOW).map(&:name)
  end

  # Users=-name is everyone but that user.
  def test_a_reservation_for_everyone_but_some_users_takes_in_the_rest
    answers(reservations: [OTHER.sub('Users=alice', 'Users=-jesse')])
    assert_empty Handlers::Reservations.for_job(@adapter, waiting_job, NOW)

    answers(reservations: [OTHER.sub('Users=alice', 'Users=-alice')])
    assert_equal ['bio_private'], Handlers::Reservations.for_job(@adapter, waiting_job, NOW).map(&:name)
  end

  # A job waiting for its own reservation isn't held back by it.
  def test_the_jobs_own_reservation_is_not_in_its_way
    answers
    assert_empty Handlers::Reservations.for_job(@adapter, waiting_job(reason: 'Reservation', account: 'chem',
                                                                      reservation: 'chem_class'), NOW)

    found = Handlers::Reservations.for_job(@adapter, waiting_job(account: 'chem', reservation: 'chem_class'), NOW)
    assert_equal ['maint'], found.map(&:name)
  end

  # Only the soonest reservation limits how long the job can run first.
  def test_only_the_soonest_reservation_gets_a_time_limit
    answers
    found = Handlers::Reservations.for_job(@adapter, waiting_job(account: 'chem'), NOW)

    assert_equal ['chem_class', 'maint'], found.map(&:name)
    assert_equal (21 * 3600) - 300, found.first.fits_within
    assert_nil found.last.fits_within
  end

  def test_a_reservation_on_the_jobs_partition_or_all_nodes_is_in_its_way
    Handlers::SlurmCommand.expects(:run).with(@adapter, 'scontrol', 'show', 'hostnames', anything).never
    Handlers::SlurmCommand.stubs(:run).with(@adapter, 'scontrol', 'show', 'reservation', '-o')
                          .returns("#{MAINT.sub('PartitionName=(null)', 'PartitionName=cpu')}\n" \
                                   "#{MAINT.sub('maint', 'all').sub('Nodes=hpc-c[1-2]', 'Nodes=ALL')}\n")

    assert_equal ['all', 'maint'], Handlers::Reservations.for_job(@adapter, waiting_job, NOW).map(&:name).sort
  end

  def test_nodes_the_job_asked_for_are_used_instead_of_its_partitions
    answers
    Handlers::SlurmCommand.expects(:run).with(@adapter, 'sinfo', '-h', '-p', 'cpu', '-o', '%N').never

    assert_empty Handlers::Reservations.for_job(@adapter, waiting_job(req_node: 'hpc-g1'), NOW)
  end

  # With a cluster named in the adapter, Slurm adds a CLUSTER line.
  def test_a_cluster_line_in_the_output_is_left_out
    answers
    Handlers::SlurmCommand.stubs(:run).with(@adapter, 'sinfo', '-h', '-p', 'cpu', '-o', '%N')
                          .returns("CLUSTER: hpc\nhpc-c[1-2]\n")

    assert_equal ['maint'], Handlers::Reservations.for_job(@adapter, waiting_job, NOW).map(&:name)
  end

  def test_a_reservation_on_other_nodes_is_not_named
    answers(reservations: [MAINT.sub('Nodes=hpc-c[1-2]', 'Nodes=hpc-g1')])

    assert_empty Handlers::Reservations.for_job(@adapter, waiting_job, NOW)
  end

  def test_a_reservation_in_place_now_has_no_time_limit_to_fit
    answers(reservations: [MAINT.sub('StartTime=2026-12-08T06:00:00', 'StartTime=2026-12-04T06:00:00')])
    found = Handlers::Reservations.for_job(@adapter, waiting_job, NOW).first

    assert_equal 'maint', found.name
    assert_nil found.fits_within
  end

  def test_an_ended_reservation_is_not_named
    ended = MAINT.sub('EndTime=2026-12-08T18:00:00', 'EndTime=2026-12-04T11:00:00')
                 .sub('StartTime=2026-12-08T06:00:00', 'StartTime=2026-12-04T06:00:00')
    answers(reservations: [ended])

    assert_empty Handlers::Reservations.for_job(@adapter, waiting_job, NOW)
  end

  def test_only_a_waiting_job_held_by_a_reservation_is_looked_at
    Handlers::SlurmCommand.expects(:run).never

    assert_empty Handlers::Reservations.for_job(@adapter, waiting_job(reason: 'Priority'), NOW)
    assert_empty Handlers::Reservations.for_job(@adapter, waiting_job(status: :running), NOW)
  end

  # PrivateData=reservations hides them; then nothing is said.
  def test_hidden_reservations_say_nothing
    Handlers::SlurmCommand.stubs(:run).returns("No reservations in the system\n")

    assert_empty Handlers::Reservations.for_job(@adapter, waiting_job, NOW)
  end

  def test_other_schedulers_other_users_jobs_and_failures_say_nothing
    assert_empty Handlers::Reservations.in_the_way(mock_cluster(adapter: 'pbspro'), waiting_job)
    assert_empty Handlers::Reservations.in_the_way(mock_cluster, waiting_job(owner: 'alice'))

    cluster = mock_cluster
    cluster.stubs(:job_adapter).returns(@adapter)
    Handlers::SlurmCommand.stubs(:run).raises(StandardError, 'boom')
    assert_empty Handlers::Reservations.in_the_way(cluster, waiting_job)
  end

  def test_summary_as_data
    answers
    found = Handlers::Reservations.for_job(@adapter, waiting_job, NOW).first

    assert_equal({ name: 'maint', start_time: Time.new(2026, 12, 8, 6).iso8601,
                   end_time: Time.new(2026, 12, 8, 18).iso8601, maintenance: true, longest_time_limit: 323_700 },
                 Handlers::Reservations.summary(found))
  end
end
