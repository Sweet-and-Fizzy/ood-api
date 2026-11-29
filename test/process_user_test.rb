# frozen_string_literal: true

require_relative 'test_helper'
require_relative '../lib/process_user'

class ProcessUserTest < Minitest::Test
  def setup
    OodApi::ProcessUser.reset!
    @saved = { 'USER' => ENV.fetch('USER', nil), 'LOGNAME' => ENV.fetch('LOGNAME', nil) }
  end

  def teardown
    @saved.each { |key, value| value ? ENV[key] = value : ENV.delete(key) }
    OodApi::ProcessUser.reset!
  end

  # A process started without USER, as `docker exec -u` or a service
  # manager starts it, still knows whose it is.
  def test_the_account_comes_from_the_process_uid_without_user_set
    ENV.delete('USER')
    ENV.delete('LOGNAME')
    Etc.stubs(:getpwuid).with(Process.uid).returns(Struct.new(:name).new('jesse'))

    assert_equal 'jesse', OodApi::ProcessUser.name
  end

  # USER can be left over from another account, as after `su` without a
  # login shell; the uid is what the operating system enforces.
  def test_the_uid_wins_over_a_stale_user
    ENV['USER'] = 'root'
    Etc.stubs(:getpwuid).with(Process.uid).returns(Struct.new(:name).new('jesse'))

    assert_equal 'jesse', OodApi::ProcessUser.name
  end

  def test_user_then_logname_when_the_uid_has_no_account
    Etc.stubs(:getpwuid).raises(ArgumentError, "can't find user")
    ENV['USER'] = 'jesse'
    assert_equal 'jesse', OodApi::ProcessUser.name

    ENV.delete('USER')
    ENV['LOGNAME'] = 'jesse2'
    assert_equal 'jesse2', OodApi::ProcessUser.name
  end

  # Nothing to go on: no name for the scheduler, "unknown" for audit lines.
  def test_no_name_when_nothing_gives_one
    Etc.stubs(:getpwuid).returns(nil)
    ENV.delete('USER')
    ENV.delete('LOGNAME')

    assert_nil OodApi::ProcessUser.name
    assert_equal 'unknown', OodApi::ProcessUser.label
  end

  def test_a_name_from_the_uid_is_kept
    Etc.expects(:getpwuid).with(Process.uid).once.returns(Struct.new(:name).new('jesse'))

    assert_equal 'jesse', OodApi::ProcessUser.name
    ENV['USER'] = 'someone-else'
    assert_equal 'jesse', OodApi::ProcessUser.name
  end

  # A directory service that was briefly unreachable is asked again.
  def test_a_failed_uid_lookup_is_tried_again
    ENV.delete('USER')
    ENV.delete('LOGNAME')
    Etc.stubs(:getpwuid).raises(ArgumentError, "can't find user").then.returns(Struct.new(:name).new('jesse'))

    assert_nil OodApi::ProcessUser.name
    assert_equal 'jesse', OodApi::ProcessUser.name
  end
end
