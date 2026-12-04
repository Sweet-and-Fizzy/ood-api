# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../../app/handlers/partition_access'

class HandlersPartitionAccessTest < Minitest::Test
  Access = Handlers::PartitionAccess

  def queue(**lists)
    OodCore::Job::QueueInfo.new(name: 'p', **lists)
  end

  def account(name, qos = [])
    OodCore::Job::AccountInfo.new(name: name, qos: qos)
  end

  def access(queue, fields: {}, accounts: [account('a'), account('b')])
    Access.access(queue, fields, accounts)
  end

  def test_a_partition_open_to_everyone_says_nothing
    assert_nil access(queue)
  end

  def test_allowed_accounts_are_named
    result = access(queue(allow_accounts: ['b', 'c']))

    assert result.open
    assert_equal ['b'], result.accounts
  end

  def test_denied_accounts_are_left_out
    assert_equal ['a'], access(queue(deny_accounts: ['b'])).accounts
  end

  def test_no_allowed_account_closes_the_partition
    result = access(queue(allow_accounts: ['c']))

    assert_equal false, result.open
    assert_equal :accounts, result.why
  end

  # The Dashboard's QoS rules: an account needs one of the allowed QoS, and
  # one whose every QoS is denied can't submit.
  def test_qos_lists_apply_to_each_account
    accounts = [account('a', ['normal']), account('b', ['gpu']), account('c', ['low'])]

    assert_equal ['b'], access(queue(allow_qos: ['gpu']), accounts: accounts).accounts
    assert_equal ['a', 'b'], access(queue(deny_qos: ['low']), accounts: accounts).accounts
  end

  # Slurm checks the job's QoS, so where the partition limits QoS the ones
  # each account may use are named.
  def test_qos_each_account_may_use_is_given_where_qos_is_limited
    accounts = [account('a', ['normal', 'gpu']), account('b', ['gpu', 'high'])]

    assert_equal({ 'a' => ['gpu'], 'b' => ['gpu'] }, access(queue(allow_qos: ['gpu']), accounts: accounts).qos)
    assert_equal({ 'a' => ['gpu'], 'b' => ['gpu'] },
                 access(queue(deny_qos: ['normal', 'high']), accounts: accounts).qos)
    assert_nil access(queue(allow_accounts: ['a']), accounts: accounts).qos
  end

  # Partitions that limit nothing need no further scheduler calls.
  def test_any_limited_reads_scontrols_fields
    open = { 'AllowAccounts' => 'ALL', 'AllowQos' => 'ALL', 'AllowGroups' => 'chem', 'RootOnly' => 'NO' }

    refute Access.any_limited?({ 'cpu' => open })
    assert Access.any_limited?({ 'cpu' => open, 'chem' => open.merge('AllowAccounts' => 'chem') })
    assert Access.any_limited?({ 'cpu' => open.merge('DenyQos' => 'low') })
    assert Access.any_limited?({ 'cpu' => open.merge('RootOnly' => 'YES') })
  end

  def test_root_only_partitions_are_closed
    assert_equal :root_only, access(queue, fields: { 'RootOnly' => 'YES' }).why
  end

  def test_without_the_users_accounts_the_lists_are_given
    result = access(queue(allow_accounts: ['c']), accounts: nil)

    assert_nil result.open
    assert_equal ['c'], result.allow_accounts
  end

  # A QoS list says nothing without the user's QoS.
  def test_without_the_users_accounts_qos_lists_say_nothing
    assert_nil access(queue(allow_qos: ['gpu']), accounts: nil)
  end

  def test_only_restricted_partitions_are_returned
    queues = [OodCore::Job::QueueInfo.new(name: 'open'),
              OodCore::Job::QueueInfo.new(name: 'chem', allow_accounts: ['a'])]

    assert_equal ['chem'], Access.for(queues, {}, [account('a')]).keys
  end

  def test_summary_as_data
    assert_equal({ you_can_submit: true, accounts: ['a'] },
                 Access.summary(Access::Access.new(open: true, accounts: ['a'])))
    assert_equal({ you_can_submit: true, accounts: ['a'], qos: { 'a' => ['gpu'] } },
                 Access.summary(Access::Access.new(open: true, accounts: ['a'], qos: { 'a' => ['gpu'] })))
    assert_equal({ you_can_submit: false, why: 'accounts' },
                 Access.summary(Access::Access.new(open: false, why: :accounts)))
    assert_equal({ allow_accounts: ['c'] }, Access.summary(Access::Access.new(allow_accounts: ['c'])))
  end
end
