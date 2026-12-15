# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../../app/handlers/jobs'

class SubmittedJobsTest < Minitest::Test
  include TestHelpers

  SCRIPT = "#!/bin/bash\n#SBATCH --mem=4G\npython train.py\n"

  def setup
    @root = File.join(Dir.mktmpdir('submitted'), 'submitted')
    Handlers::SubmittedJobs.instance_variable_set(:@root, @root)
  end

  def teardown
    Handlers::SubmittedJobs.instance_variable_set(:@root, SUBMITTED_JOBS_ROOT)
    FileUtils.chmod_R(0o700, File.dirname(@root))
    FileUtils.rm_rf(File.dirname(@root))
  end

  def keep(job_id = '789', now: Time.at(1_800_000_000), **options)
    Handlers::SubmittedJobs.keep(cluster_id: 'cluster1', job_id: job_id, script: SCRIPT,
                                 workdir: Pathname.new('/home/drew/fit'), options: options, now: now)
  end

  def find(job_id = '789')
    Handlers::SubmittedJobs.find(cluster_id: 'cluster1', job_id: job_id)
  end

  def test_a_job_is_kept_with_what_it_was_submitted_with
    path = keep(queue_name: 'gpu', output_path: Pathname.new('/home/drew/fit/out.txt'), native: ['--gres=gpu:1'],
                afterok: ['700'], ignored: 'x')

    assert_equal 0o600, File.stat(path).mode & 0o777
    assert_equal 0o700, File.stat(File.dirname(path)).mode & 0o777
    record = find
    assert_equal SCRIPT.b, record[:script]
    assert_equal '/home/drew/fit', record[:workdir]
    assert_equal({ queue_name: 'gpu', output_path: '/home/drew/fit/out.txt', native: ['--gres=gpu:1'],
                   afterok: ['700'] }, record[:options])
    assert_equal '2027-01-15T08:00:00Z', record[:submitted_at]
  end

  # Slurm can give an id again after its counter wraps or is reset.
  def test_the_newest_record_of_an_id_is_the_one_found
    keep(now: Time.at(1_700_000_000))
    Handlers::SubmittedJobs.keep(cluster_id: 'cluster1', job_id: '789', script: 'echo new', workdir: '/tmp',
                                 options: {}, now: Time.at(1_800_000_000))

    assert_equal 'echo new', find[:script]
    assert_nil find('78'), 'an id is not matched by its prefix'
  end

  def test_a_record_for_a_job_somewhere_else_or_named_otherwise_is_not_its_record
    keep(job_name: 'fit')

    refute_nil Handlers::SubmittedJobs.find(cluster_id: 'cluster1', job_id: '789', workdir: '/home/drew/fit',
                                            job_name: 'fit')
    assert_nil Handlers::SubmittedJobs.find(cluster_id: 'cluster1', job_id: '789', workdir: '/home/drew/other')
    assert_nil Handlers::SubmittedJobs.find(cluster_id: 'cluster1', job_id: '789', job_name: 'other')
    assert_nil Handlers::SubmittedJobs.find(cluster_id: 'cluster2', job_id: '789')
  end

  def test_a_working_directory_reached_through_a_link_matches
    real = File.join(File.dirname(@root), 'real')
    FileUtils.mkdir_p(real)
    File.symlink(real, File.join(File.dirname(@root), 'link'))
    Handlers::SubmittedJobs.keep(cluster_id: 'cluster1', job_id: '789', script: SCRIPT,
                                 workdir: File.join(File.dirname(@root), 'link'), options: {})

    refute_nil Handlers::SubmittedJobs.find(cluster_id: 'cluster1', job_id: '789', workdir: File.realpath(real))
  end

  # A script Slurm takes need not be valid UTF-8; it is kept byte for byte.
  def test_any_bytes_are_kept_exactly
    bytes = "#!/bin/bash\necho caf\xE9\n".b
    Handlers::SubmittedJobs.keep(cluster_id: 'cluster1', job_id: '789', script: bytes, workdir: '/tmp', options: {})

    assert_equal bytes, find[:script]
  end

  def test_a_script_too_big_for_slurm_is_not_kept
    too_big = 'x' * ((4 * 1024 * 1024) + 1)
    _out, err = capture_io do
      assert_nil Handlers::SubmittedJobs.keep(cluster_id: 'cluster1', job_id: '789', script: too_big,
                                              workdir: '/tmp', options: {})
    end
    assert_match(/error=script_too_large/, err)
  end

  # Red Hat gives each user a group of their own, and a shell there makes
  # directories that group can write.
  def test_a_directory_only_the_users_private_group_can_write_is_used
    path = keep
    File.chmod(0o770, File.dirname(path))
    Handlers::SubmittedJobs.stubs(:private_group?).returns(true)

    refute_nil find
    Handlers::SubmittedJobs.stubs(:private_group?).returns(false)
    assert_nil find
  end

  def test_a_private_group_is_the_users_own_and_has_no_one_else_in_it
    me = Struct.new(:name, :gid).new('drew', 1000)
    Etc.stubs(:getpwuid).returns(me)
    Etc.stubs(:getgrgid).with(1000).returns(Struct.new(:name, :mem).new('drew', []))
    Etc.stubs(:getgrgid).with(1001).returns(Struct.new(:name, :mem).new('drew', []))
    Etc.stubs(:getgrgid).with(1002).returns(Struct.new(:name, :mem).new('lab', ['drew']))

    assert Handlers::SubmittedJobs.private_group?(1000)
    refute Handlers::SubmittedJobs.private_group?(1001), 'not the user\'s own group'
    Etc.stubs(:getgrgid).with(1000).returns(Struct.new(:name, :mem).new('drew', ['alice']))
    refute Handlers::SubmittedJobs.private_group?(1000), 'someone else is in it'
    me.gid = 1002
    refute Handlers::SubmittedJobs.private_group?(1002), 'a shared group'
  end

  def test_a_record_others_could_change_is_not_used
    path = keep
    File.chmod(0o644, path)
    assert_nil find, 'a record others can read is not trusted'

    File.chmod(0o600, path)
    File.chmod(0o770, File.dirname(path))
    Handlers::SubmittedJobs.stubs(:private_group?).returns(false)
    assert_nil find, 'nor one in a directory others can write'
    _out, err = capture_io { assert_nil keep('790') }
    assert_match(/op=keep_submitted_job status=error/, err)
  end

  def test_a_record_that_no_longer_matches_its_digest_is_not_used
    path = keep
    record = JSON.parse(File.read(path))
    record['script_base64'] = Base64.strict_encode64(SCRIPT.sub('train.py', 'evil.py'))
    File.write(path, JSON.generate(record))

    assert_nil find
  end

  def test_a_link_in_place_of_a_record_is_not_followed
    FileUtils.mkdir_p(@root, mode: 0o700)
    target = File.join(@root, 'elsewhere.json')
    File.write(target, '{}')
    FileUtils.mkdir_p(File.join(@root, 'cluster1'))
    File.symlink(target, File.join(@root, 'cluster1', '789-1800000000.json'))

    assert_nil keep, 'a record is never written through a link'
    assert_equal '{}', File.read(target)
    assert_nil find
  end

  def test_ids_that_could_name_another_path_are_not_kept
    ['../789', '789/x', '', '.hidden', '5-9', 'abc'].each do |id|
      assert_nil keep(id), id
      assert_nil find(id), id
    end
  end

  def test_only_the_newest_records_are_kept
    stub_const_keep(3) do
      5.times { |i| keep((100 + i).to_s, now: Time.at(1_800_000_000 + i)) }
    end

    assert_nil find('100')
    assert_nil find('101')
    refute_nil find('104')
  end

  def test_a_record_that_cannot_be_written_does_not_fail_the_submission
    FileUtils.mkdir_p(@root, mode: 0o700)
    File.chmod(0o500, @root)
    _out, err = capture_io { assert_nil keep }
    assert_match(/op=keep_submitted_job status=error/, err)
  ensure
    File.chmod(0o700, @root)
  end

  def test_submitting_keeps_the_job
    adapter = mock('adapter')
    cluster = mock_cluster(id: 'cluster1')
    cluster.stubs(:job_adapter).returns(adapter)
    adapter.stubs(:submit).returns('4242')
    adapter.stubs(:info).returns(mock_job_info(id: '4242', status: :queued))
    Dir.mktmpdir('work', Dir.home) do |work|
      Handlers::Jobs.submit(clusters: [cluster], cluster_id: 'cluster1', script_content: SCRIPT, workdir: work,
                            queue_name: 'gpu')
      record = find('4242')
      assert_equal SCRIPT.b, record[:script]
      assert_equal 'gpu', record[:options][:queue_name]
      assert_equal File.join(work, 'slurm-%j.out'), record[:options][:output_path]
    end
  end

  # A job this app submitted has no script file for its #SBATCH lines; the
  # kept copy stands in.
  def test_findings_read_the_kept_script_of_a_job_submitted_here
    keep
    adapter = mock('adapter')
    cluster = mock_cluster(id: 'cluster1')
    cluster.stubs(:job_adapter).returns(adapter)
    row = { 'JobID' => '789', 'State' => 'COMPLETED', 'SubmitLine' => 'sbatch -D /home/drew/fit',
            'WorkDir' => '/home/drew/fit', 'JobName' => 'sbatch' }
    Handlers::SlurmCommand.stubs(:usage_rows).returns(jobs: { '789' => row }, steps: {})
    Handlers::JobUsage.expects(:of).with { |_row, _steps, script_text:, **| script_text == SCRIPT }.returns(:usage)

    assert_equal({ '789' => :usage }, Handlers::Jobs.usage_for(cluster, ['789'], user: 'drew'))
  end

  def stub_const_keep(value)
    old = Handlers::SubmittedJobs::KEEP
    Handlers::SubmittedJobs.send(:remove_const, :KEEP)
    Handlers::SubmittedJobs.const_set(:KEEP, value)
    yield
  ensure
    Handlers::SubmittedJobs.send(:remove_const, :KEEP)
    Handlers::SubmittedJobs.const_set(:KEEP, old)
  end
end
