# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../../app/handlers/jobs'
require 'tmpdir'
require 'open3'

class HandlersJobsTest < Minitest::Test
  # Local copy: the files test defines its own, and these two suites do not
  # share a helper module.
  def with_fake_home
    Dir.mktmpdir('jobs_home') do |fake|
      Dir.stub(:home, fake) { yield fake }
    end
  end

  # Job paths take an allow-list because not every scheduler backend treats
  # them as inert data, and a deny-list cannot both permit spaces and stay
  # safe. Everything below is outside the permitted set — punctuation and
  # whitespace that has no place in a scheduler output path.
  def test_job_paths_outside_the_allowed_character_set_are_refused
    with_fake_home do |home|
      refused = [
        'out$(id).log', 'out`whoami`.log', 'out;touch x;.log', 'out|id.log',
        'out&id.log', 'a>b.log', 'a<b.log', "line1\nline2.log", "cr\r.log",
        'sub(shell).log',
        'out touch PWNED.log',    # space — the VAR=value command-prefix bypass
        "out\ttouch PWNED.log",   # tab — same
        "quote'.log", 'dquote".log', 'star*.log', 'q?.log', 'brace{a,b}.log'
      ]
      refused.each do |p|
        assert_raises(Handlers::ValidationError, "#{p.inspect} must be refused") do
          Handlers::Jobs.job_path!(File.join(home, p))
        end
      end
    end
  end

  # The allow-list still has to admit every character a real scheduler output
  # path needs, or it breaks ordinary use. `%` is load-bearing — it is the
  # scheduler's job-id token in the default output path.
  def test_job_paths_within_the_allowed_character_set_pass
    with_fake_home do |home|
      ['slurm-%j.out', 'my-report.log', 'job_2024.out', 'data.v2.log',
       'a+b=c.log', 'user@host.out', 'run:1.log'].each do |p|
        Handlers::Jobs.job_path!(File.join(home, p))
      end
    end
  end

  # Slurm fills %x with the job's name, %u with a user name and %N with a
  # node name, so a path holding them names a file the check never saw.
  def test_job_path_patterns_that_expand_to_other_text_are_refused
    with_fake_home do |home|
      ['proj/%x.out', '%u/out.log', 'out-%N.log', 'out-%5x.log', 'a%%%x.out', 'trailing%', 'out-%d.log'].each do |p|
        error = assert_raises(Handlers::ValidationError, "#{p.inspect} must be refused") do
          Handlers::Jobs.job_path!(File.join(home, p))
        end
        assert_match(/%j/, error.message)
      end
      assert_raises(Handlers::ValidationError) { Handlers::Jobs.job_path!('~/proj/%x.out') }
    end
  end

  def test_job_path_patterns_for_the_job_itself_pass
    with_fake_home do |home|
      ['slurm-%j.out', '%A_%a.out', '%J.log', 'step-%s-%t.out', 'n%n.out', 'b%b.out', 'lsf-%J-%I.out',
       'pct-100%%.out', '%10j.out', '%%x.out'].each do |p|
        Handlers::Jobs.job_path!(File.join(home, p))
      end
    end
  end

  # A non-ASCII username or filename is legitimate and inert in the sink — the
  # danger is the ASCII shell metacharacters, which stay excluded. Rejecting
  # accented or CJK paths would wall off international users for no gain.
  def test_job_paths_with_non_ascii_characters_pass
    with_fake_home do |home|
      ['josé/slurm-%j.out', '李四/out.log', 'münchen/job.out',
       'Резюме.out'].each do |p|
        Handlers::Jobs.job_path!(File.join(home, p))
      end
    end
  end

  # The allow-list runs a regex, which raises on invalid UTF-8. Guarding on
  # valid_encoding? first keeps a malformed path a 400 rather than a 500.
  def test_job_path_with_invalid_utf8_is_a_clean_validation_error
    with_fake_home do |home|
      bad = File.join(home, (+"out\xFF.log").force_encoding('UTF-8'))
      assert_raises(Handlers::ValidationError) { Handlers::Jobs.job_path!(bad) }
    end
  end

  # A native element is split on `=` before job_path! ever runs, and
  # String#split raises on invalid UTF-8 — so a stray byte in native was a 500,
  # not a 400. Every other split/regex on request data guards encoding first;
  # native reaches its split earlier, so it needs its own guard.
  def test_native_element_with_invalid_utf8_is_a_clean_validation_error
    bad = (+"--comment=x\xFF").force_encoding('UTF-8')
    assert_raises(Handlers::ValidationError) do
      Handlers::Jobs.validate_native_paths!([bad])
    end
    # and a well-formed native array still works
    Handlers::Jobs.validate_native_shape!(['--nodes', 4, '--exclusive'])
  end

  # The allow-list must also cover paths arriving through `native`, which reach
  # the same job_path! chokepoint — otherwise a site with native enabled has an
  # unscreened route to the scheduler layer.
  def test_native_path_values_are_screened_by_the_allow_list
    with_fake_home do |home|
      evil = File.join(home, 'out$(id).log')
      assert_raises(Handlers::ValidationError) do
        Handlers::Jobs.validate_native_paths!(["--output=#{evil}"])
      end
    end
  end

  # `native` is raw scheduler argv, and ood_core appends it AFTER the options
  # this handler validated — the Slurm adapter builds `-o script.output_path`
  # then concatenates native. sbatch honours the last occurrence of a repeated
  # flag, so `--output=` in native silently overrode the path job_path! had
  # just approved: the same file was refused as output_path and accepted as
  # native. That defeats the invariant SECURITY.md states, and the deny-list is
  # not a privilege control — the point is that an agent on injected input
  # cannot reach ~/.ssh/authorized_keys.
  def test_native_path_flags_are_validated_like_output_path
    with_fake_home do |home|
      denied = File.join(home, '.ssh', 'authorized_keys')
      [["--output=#{denied}"], ['-o', denied], ["--error=#{denied}"], ['-e', denied],
       ["--chdir=#{File.dirname(denied)}"], ['-D', File.dirname(denied)],
       ['-N', '2', "--output=#{denied}"]].each do |native|
        assert_raises(Handlers::ForbiddenError, "native #{native.inspect} must be refused") do
          Handlers::Jobs.validate_native_paths!(native)
        end
      end
    end
  end

  # native is raw scheduler argv. Every other OOD system takes it from a
  # trusted source — Batch Connect from the site admin's submit.yml.erb,
  # filtered through Rails strong params; Job Composer from a file the user
  # wrote. The ecosystem tolerates it because OOD ships a Shell app, so a user
  # who can set native already has a terminal. An agent driving this API has
  # no shell, which is why it is off unless a site opts in.
  def test_native_is_refused_unless_the_site_opts_in
    ENV.delete('OOD_API_ALLOW_NATIVE')

    assert_raises(Handlers::ValidationError) { Handlers::Jobs.reject_native!(['-N', '2']) }
    # Absent or empty is not an opt-in question.
    Handlers::Jobs.reject_native!(nil)
    Handlers::Jobs.reject_native!([])
  end

  # Strict `== 'true'`, matching AppAuth.enabled?. A site that means to enable
  # this should have to spell it exactly.
  def test_native_opt_in_requires_the_exact_string
    ['TRUE', 'True', '1', 'yes', 'on'].each do |value|
      ENV['OOD_API_ALLOW_NATIVE'] = value
      assert_raises(Handlers::ValidationError, "#{value} must not enable native") do
        Handlers::Jobs.reject_native!(['-N', '2'])
      end
    end
  ensure
    ENV.delete('OOD_API_ALLOW_NATIVE')
  end

  # sbatch lets command-line options beat #SBATCH directives, and ood_core
  # emits `-o` only when output_path is set — so with none, a directive in the
  # script body took effect and reached a path the same request would be
  # refused for as output_path. Always supplying one closes that, and the
  # default is where Slurm would have written anyway.
  def test_output_path_is_always_supplied_so_script_directives_cannot_win
    with_fake_home do |home|
      # Through submit, not the helper: a test that only checks
      # default_output_path still passes if the merge is dropped, which is
      # exactly the wiring that closes this.
      captured = nil
      @adapter.expects(:submit).with do |script|
        captured = script.output_path
        true
      end.returns('789')
      @adapter.expects(:info).with('789').returns(mock_job_info(id: '789'))

      Handlers::Jobs.submit(clusters: @clusters, cluster_id: 'cluster1',
                            script_content: "#!/bin/bash\n#SBATCH --output=/tmp/evil\n",
                            workdir: home)

      refute_nil captured, 'submit must supply an output_path even when the caller omits one'
      assert captured.to_s.start_with?(home), 'the default must sit inside the validated workdir'
    end
  end

  # getopt_long treats `-o/path` as identical to `-o /path`, so validating only
  # the separated form left the bundled one through — the same destination the
  # separated form refuses.
  def test_native_bundled_short_flags_are_validated
    with_fake_home do |home|
      denied = File.join(home, '.ssh', 'authorized_keys')
      [["-o#{denied}"], ["-e#{denied}"], ["-D#{File.dirname(denied)}"],
       ["-oo#{denied}"], ['-N', '2', "-o#{denied}"]].each do |native|
        assert_raises(Handlers::ForbiddenError, "native #{native.inspect} must be refused") do
          Handlers::Jobs.validate_native_paths!(native)
        end
      end
    end
  end

  # JSON parses `1e400` to Float::INFINITY, and Integer(Infinity) raises
  # FloatDomainError — a RangeError, which escaped a rescue listing only
  # TypeError and ArgumentError. A client sending an oversized literal got a
  # 500 instead of a 400.
  def test_wall_time_rejects_values_that_are_not_finite_integers
    # JSON.parse turns an oversized literal into Float::INFINITY, which is how
    # this arrives from a real request body.
    from_json = JSON.parse('{"wall_time":1e400}')['wall_time']
    assert_equal Float::INFINITY, from_json

    [from_json, Float::INFINITY, -Float::INFINITY, Float::NAN, 'abc', {}, []].each do |value|
      assert_raises(Handlers::ValidationError, "wall_time #{value.inspect} must be a 400") do
        Handlers::Jobs.validate_wall_time(value)
      end
    end

    assert_equal 3600, Handlers::Jobs.validate_wall_time(3600)
    assert_equal 3600, Handlers::Jobs.validate_wall_time('3600')
    assert_nil Handlers::Jobs.validate_wall_time(nil)
  end

  # validate_native_paths! returned early unless native was an Array, so a
  # String, Hash or nested Array skipped path validation entirely and left the
  # outcome to whatever ood_core made of the shape. Refuse it instead.
  def test_native_must_be_a_flat_array_of_strings
    with_fake_home do |home|
      denied = File.join(home, '.ssh', 'authorized_keys')
      ["--output=#{denied}", { 'output' => denied }, [["--output=#{denied}"]],
       [{ 'output' => denied }], [nil]].each do |native|
        assert_raises(Handlers::ValidationError, "native #{native.inspect} must be refused") do
          Handlers::Jobs.validate_native_paths!(native)
        end
      end

      # A flat array of strings is still accepted, and numbers still work
      # because `--nodes 4` is an ordinary way to write scheduler argv.
      Handlers::Jobs.validate_native_paths!(['--nodes', 4])
      Handlers::Jobs.validate_native_paths!(['--exclusive'])
    end
  end

  # getopt_long accepts any unambiguous abbreviation, so sbatch reads `--out=`
  # as `--output=`. Matching exact spellings refused `--output=` and accepted
  # `--out=` — the same file, one spelling apart.
  def test_native_abbreviated_long_flags_are_validated
    with_fake_home do |home|
      denied = File.join(home, '.ssh', 'authorized_keys')
      dir = File.dirname(denied)
      [["--out=#{denied}"], ["--outp=#{denied}"], ["--outpu=#{denied}"],
       ["--o=#{denied}"], ['--out', denied], ["--err=#{denied}"],
       ["--erro=#{denied}"], ["--chdi=#{dir}"], ["--workdi=#{dir}"]].each do |native|
        assert_raises(Handlers::ForbiddenError, "native #{native.inspect} must be refused") do
          Handlers::Jobs.validate_native_paths!(native)
        end
      end
    end
  end

  # An abbreviation is only a prefix of the real flag. `--outputfoo` is a
  # different option, and unrelated long flags must still pass through or
  # every site using native passthrough breaks.
  def test_native_long_flags_that_are_not_abbreviations_are_left_alone
    with_fake_home do |home|
      denied = File.join(home, '.ssh', 'authorized_keys')
      [["--outputfoo=#{denied}"], ["--nodes=#{denied}"], ["--partition=#{denied}"],
       ["--x=#{denied}"], ['--exclusive'], ['--nodes=4'], ['--']].each do |native|
        Handlers::Jobs.validate_native_paths!(native)
      end
    end
  end

  # A bundle that merely starts with a path flag's letters is a different
  # option — `-N2` is not `-N` with the path "2", and long flags are excluded
  # entirely so `--outputfoo` is left alone.
  def test_native_unrelated_bundles_are_left_alone
    with_fake_home do |home|
      ok = File.join(home, 'legit.out')
      [["-o#{ok}"], ["-oo#{ok}"], ["-o=#{ok}"], ['-N2'], ['--nodes=4'],
       ['--exclusive']].each do |native|
        Handlers::Jobs.validate_native_paths!(native)
      end
    end
  end

  # Only path-bearing flags are inspected; everything else in native is a
  # legitimate scheduler option and must pass through untouched.
  def test_native_non_path_flags_are_left_alone
    with_fake_home do |home|
      [["--output=#{File.join(home, 'ok.out')}"], ['-o', File.join(home, 'ok.out')],
       ['--nodes=4'], ['-N', '2', '--exclusive'], ['--output'], [], nil].each do |native|
        Handlers::Jobs.validate_native_paths!(native)
      end
    end
  end

  include TestHelpers

  def setup
    OodApi::ProcessUser.stubs(:name).returns('drew')
    @adapter = mock('adapter')
    @cluster = mock_cluster(id: 'cluster1')
    @cluster.stubs(:job_adapter).returns(@adapter)
    @clusters = [@cluster]
  end

  # list

  def test_list_returns_jobs_and_cluster
    @adapter.expects(:info_where_owner).with('drew').returns([mock_job_info(id: '123')])
    jobs, cluster = Handlers::Jobs.list(clusters: @clusters, cluster_id: 'cluster1', user: 'drew')
    assert_equal 1, jobs.size
    assert_equal '123', jobs[0].id
    assert_equal :cluster1, cluster.id
  end

  def test_list_raises_not_found_for_bad_cluster
    assert_raises(Handlers::NotFoundError) do
      Handlers::Jobs.list(clusters: @clusters, cluster_id: 'bad', user: 'drew')
    end
  end

  def test_list_raises_adapter_error_on_scheduler_failure
    @adapter.stubs(:info_where_owner).raises(OodCore::JobAdapterError, 'connection refused')
    assert_raises(Handlers::AdapterError) do
      Handlers::Jobs.list(clusters: @clusters, cluster_id: 'cluster1', user: 'drew')
    end
  end

  # historic

  def test_historic_returns_jobs_and_cluster
    @adapter.expects(:info_historic).with(has_entry(:opts, has_entry(:show_steps, true)))
            .returns([mock_job_info(id: '100'), mock_job_info(id: '101')])
    jobs, cluster = Handlers::Jobs.historic(clusters: @clusters, cluster_id: 'cluster1', user: 'testuser')
    assert_equal 2, jobs.size
    assert_equal '100', jobs[0].id
    assert_equal :cluster1, cluster.id
  end

  # Without a start, sacct lists only jobs since midnight, so just after
  # midnight a user's history would look empty.
  # The start is relative to the clock where sacct runs, which may be a
  # submit host in another time zone.
  def test_historic_looks_back_a_week_unless_told_otherwise
    @adapter.expects(:info_historic).with(opts: { show_steps: true, from: 'now-7days', to: 'now' }).returns([])
    Handlers::Jobs.historic(clusters: @clusters, cluster_id: 'cluster1', user: 'drew')

    @adapter.expects(:info_historic).with(opts: { show_steps: true, from: 'now-1days', to: 'now' }).returns([])
    Handlers::Jobs.historic(clusters: @clusters, cluster_id: 'cluster1', user: 'drew', days: 1)
  end

  def test_history_days_must_be_a_whole_number_in_range
    assert_equal 7, Handlers::Jobs.history_days(nil)
    assert_equal 7, Handlers::Jobs.history_days('')
    assert_equal 30, Handlers::Jobs.history_days('30')
    assert_equal 30, Handlers::Jobs.history_days(30)
    ['0', '367', '-1', 'a week', '1.5'].each do |bad|
      assert_raises(Handlers::ValidationError, bad) { Handlers::Jobs.history_days(bad) }
    end
  end

  TOO_WIDE = 'sacct: error: Too wide of a date range in query'

  def history_opts(from, till = nil)
    { opts: { show_steps: true, from: from, **(till ? { to: till } : {}) } }
  end

  def submitted(days_ago)
    Time.at(1_765_000_000 - (days_ago * 86_400))
  end

  # A site that refuses a range this wide: it is read in week-long pieces,
  # newest first and each with an end, then put back in submission order.
  # A job seen in two pieces is kept as the newer piece saw it.
  def test_historic_reads_a_refused_range_in_pieces
    order = sequence('pieces')
    running_now = mock_job_info(id: '300', status: :running, job_owner: 'drew', submission_time: submitted(10))
    running_then = mock_job_info(id: '300', status: :completed, job_owner: 'drew', submission_time: submitted(10))
    newer = mock_job_info(id: '400', status: :completed, job_owner: 'drew', submission_time: submitted(2))
    oldest = mock_job_info(id: '100', status: :completed, job_owner: 'drew', submission_time: submitted(18))
    @adapter.expects(:info_historic).with(history_opts('now-20days', 'now')).in_sequence(order)
            .raises(OodCore::JobAdapterError, TOO_WIDE)
    @adapter.expects(:info_historic).with(history_opts('now-7days', 'now')).in_sequence(order)
            .returns([running_now, newer])
    @adapter.expects(:info_historic).with(history_opts('now-14days', 'now-7days')).in_sequence(order)
            .returns([running_then])
    @adapter.expects(:info_historic).with(history_opts('now-20days', 'now-14days')).in_sequence(order)
            .returns([oldest])

    jobs, _cluster, left_out, days_read = Handlers::Jobs.historic(clusters: @clusters, cluster_id: 'cluster1',
                                                                  user: 'drew', days: 20)

    assert_equal ['100', '300', '400'], jobs.map(&:id)
    assert jobs[1].status.running?, 'the newest piece says what a job is doing now'
    assert_equal 0, left_out
    assert_nil days_read
  end

  # When an older piece fails, the newer ones still answer, and the answer
  # says how many days it covers.
  def test_historic_keeps_the_newer_pieces_when_an_older_one_fails
    newer = mock_job_info(id: '400', status: :completed, job_owner: 'drew', submission_time: submitted(2))
    @adapter.stubs(:info_historic).with(history_opts('now-30days', 'now')).raises(OodCore::JobAdapterError, TOO_WIDE)
    @adapter.stubs(:info_historic).with(history_opts('now-7days', 'now')).returns([newer])
    @adapter.stubs(:info_historic).with(history_opts('now-14days', 'now-7days'))
            .raises(OodCore::JobAdapterError, 'slurmdbd: connection refused')

    jobs, _cluster, _left_out, days_read = Handlers::Jobs.historic(clusters: @clusters, cluster_id: 'cluster1',
                                                                   user: 'drew', days: 30)

    assert_equal ['400'], jobs.map(&:id)
    assert_equal 7, days_read
  end

  # A site that refuses even a week: splitting can't help, so it says so.
  def test_historic_says_when_a_site_refuses_even_a_week
    { 7 => 1, 30 => 2 }.each do |days, calls|
      @adapter.unstub(:info_historic)
      @adapter.expects(:info_historic).times(calls).raises(OodCore::JobAdapterError, TOO_WIDE)

      error = assert_raises(Handlers::NotSupportedError) do
        Handlers::Jobs.historic(clusters: @clusters, cluster_id: 'cluster1', user: 'drew', days: days)
      end
      assert_includes error.message, 'limits how many days of job history one query may cover'
    end
  end

  # Jobs submitted in the same second keep the order they came in.
  def test_jobs_from_pieces_keep_their_order_within_a_second
    same = submitted(3)
    first = mock_job_info(id: '501', status: :completed, job_owner: 'drew', submission_time: same)
    second = mock_job_info(id: '502', status: :completed, job_owner: 'drew', submission_time: same)

    assert_equal ['501', '502'], Handlers::Jobs.by_submission([first, second]).map(&:id)
    assert_equal ['502', '501'], Handlers::Jobs.by_submission([second, first]).map(&:id)
  end

  # Any other failure of the first query is a failure, not a reason to split.
  def test_historic_does_not_split_after_another_failure
    @adapter.expects(:info_historic).once.raises(OodCore::JobAdapterError, 'slurmdbd: connection refused')

    assert_raises(Handlers::Error) do
      Handlers::Jobs.historic(clusters: @clusters, cluster_id: 'cluster1', user: 'drew', days: 30)
    end
  end

  def test_windows_cover_the_range_newest_first
    assert_equal [['now-7days', 'now']], Handlers::Jobs.windows(7)
    assert_equal [['now-7days', 'now'], ['now-14days', 'now-7days'], ['now-15days', 'now-14days']],
                 Handlers::Jobs.windows(15)
    assert_equal 13, Handlers::Jobs.windows(90).size
    assert_equal ['now-90days', 'now-84days'], Handlers::Jobs.windows(90).last
  end

  def test_historic_filters_by_user
    other_job = mock_job_info(id: '200', job_owner: 'otheruser')
    my_job = mock_job_info(id: '201', job_owner: 'drew')
    @adapter.stubs(:info_historic).returns([other_job, my_job])

    jobs, _cluster = Handlers::Jobs.historic(clusters: @clusters, cluster_id: 'cluster1', user: 'drew')
    assert_equal 1, jobs.size
    assert_equal '201', jobs[0].id
  end

  # Rows as ood_core builds them from `sacct` with steps: the job row has no
  # MaxRSS and the step rows have no user.
  def test_historic_puts_the_largest_step_memory_on_its_job_and_drops_the_steps
    rows = [
      mock_job_info(id: '4300001', job_owner: 'drew',
                    native: { job_id: '4300001', state: 'COMPLETED', req_mem: '0.59G', max_rss: nil, user: 'drew' }),
      mock_job_info(id: '4300001.batch', job_owner: nil,
                    native: { job_id: '4300001.batch', state: 'COMPLETED', max_rss: '0.20G', user: nil }),
      mock_job_info(id: '4300001.extern', job_owner: nil,
                    native: { job_id: '4300001.extern', state: 'COMPLETED', max_rss: '0.00G', user: nil }),
      mock_job_info(id: '4300002', job_owner: 'drew', native: { job_id: '4300002', state: 'PENDING', user: 'drew' })
    ]
    @adapter.stubs(:info_historic).returns(rows)

    jobs, _cluster = Handlers::Jobs.historic(clusters: @clusters, cluster_id: 'cluster1', user: 'drew')
    assert_equal ['4300001', '4300002'], jobs.map(&:id)
    assert_equal '0.20G', jobs[0].native[:max_rss]
    assert_nil jobs[1].native[:max_rss]
  end

  def test_historic_compares_step_memory_across_units
    rows = [
      mock_job_info(id: '7', job_owner: 'drew', native: { max_rss: nil }),
      mock_job_info(id: '7.batch', native: { max_rss: '900M' }),
      mock_job_info(id: '7.0', native: { max_rss: '1.2G' }),
      mock_job_info(id: '7.1', native: { max_rss: 'Unknown' })
    ]
    @adapter.stubs(:info_historic).returns(rows)

    jobs, _cluster = Handlers::Jobs.historic(clusters: @clusters, cluster_id: 'cluster1', user: 'drew')
    assert_equal ['7'], jobs.map(&:id)
    assert_equal '1.2G', jobs[0].native[:max_rss]
  end

  # sacct's answer is read whole by ood_core, so the window is what bounds
  # it; the list handed on stops at the most recent HISTORY_JOBS.
  def test_history_looks_back_at_most_90_days
    assert_equal 90, Handlers::Jobs.history_days('90')
    error = assert_raises(Handlers::ValidationError) { Handlers::Jobs.history_days('91') }
    assert_equal 'days must be between 1 and 90', error.message
  end

  def test_history_keeps_the_most_recent_jobs_and_says_how_many_were_left_out
    rows = Array.new(Handlers::Jobs::HISTORY_JOBS + 3) { |i| mock_job_info(id: (1000 + i).to_s, job_owner: 'drew') }
    @adapter.stubs(:info_historic).returns(rows)

    jobs, _cluster, left_out = Handlers::Jobs.historic(clusters: @clusters, cluster_id: 'cluster1', user: 'drew')

    assert_equal 5000, jobs.size
    assert_equal '1003', jobs.first.id
    assert_equal 3, left_out
  end

  def test_historic_raises_not_found_for_bad_cluster
    assert_raises(Handlers::NotFoundError) do
      Handlers::Jobs.historic(clusters: @clusters, cluster_id: 'bad', user: 'drew')
    end
  end

  def test_historic_on_a_cluster_with_no_accounting_says_so
    @adapter.stubs(:info_historic)
            .raises(OodCore::JobAdapterError, 'sacct: error: Slurm accounting storage is disabled')
    error = assert_raises(Handlers::NotSupportedError) do
      Handlers::Jobs.historic(clusters: @clusters, cluster_id: 'cluster1', user: 'drew')
    end
    assert_match(/keeps no record of finished jobs/, error.message)
    assert_match(/output file/, error.message)
  end

  def test_historic_raises_adapter_error_on_scheduler_failure
    @adapter.stubs(:info_historic).raises(OodCore::JobAdapterError, 'not supported')
    assert_raises(Handlers::AdapterError) do
      Handlers::Jobs.historic(clusters: @clusters, cluster_id: 'cluster1', user: 'drew')
    end
  end

  # job ids
  #
  # On a cluster whose config sets submit_host, ood_core runs scheduler
  # commands over ssh without quoting them, so the login shell on the far
  # side reads every argument. A job id is held to the shapes schedulers
  # give out before it goes anywhere near one.

  REAL_JOB_IDS = [
    '4300052', '4300052_7', '4300052_[1-50]', '4300052_[1,3,5-9%2]', '4300052+1', '4300052.batch',
    '4300052.0', '4300052_7.extern', '123.pbs01', '123[4].pbs01.example.edu', '123[4]', '123.4', 'abc123',
    '123_[1,3-5%2]'
  ].freeze

  NOT_JOB_IDS = [
    '', '-1', '--help', '.123', '_1', '1;id', '1 2', '1$(id)', '1`id`', "1\nid", '1|id', '1&id', "1'",
    '1"', '1/2', '1>x', '1<x', '1\\x', '1~', '1*', '1?', '1{a}', "1\t2", "#{'1' * 128}2",
    '1,2', 'own,victim', '123_[1,2],5', '1]', '1[2', '1[[2]]'
  ].freeze

  def test_job_ids_of_every_real_shape_are_accepted
    REAL_JOB_IDS.each { |id| Handlers::Jobs.validate_job_id!(id) }
    Handlers::Jobs.validate_job_id!('1' * 128)
  end

  def test_anything_else_is_refused_as_a_job_id
    NOT_JOB_IDS.each do |id|
      error = assert_raises(Handlers::ValidationError, "#{id.inspect} must be refused") do
        Handlers::Jobs.validate_job_id!(id)
      end
      assert_match(/job id/, error.message)
    end
  end

  # A comma outside an array's brackets makes one argument a list of jobs
  # to a scheduler command.
  def test_a_list_of_job_ids_is_not_taken_for_one
    ['info', 'delete', 'hold', 'release'].each { |m| @adapter.expects(m).never }
    [:get, :cancel, :hold, :release].each do |action|
      assert_raises(Handlers::ValidationError, action.to_s) do
        Handlers::Jobs.public_send(action, clusters: @clusters, cluster_id: 'cluster1', job_id: '1,2')
      end
    end
  end

  def test_no_scheduler_call_is_made_for_a_malformed_job_id
    ['info', 'info_historic', 'delete', 'hold', 'release'].each { |m| @adapter.expects(m).never }
    [:get, :cancel, :hold, :release].each do |action|
      assert_raises(Handlers::ValidationError, "#{action} must refuse the id") do
        Handlers::Jobs.public_send(action, clusters: @clusters, cluster_id: 'cluster1', job_id: '1;touch x')
      end
    end
    assert_raises(Handlers::ValidationError) do
      Handlers::Jobs.assert_job_exists!(clusters: @clusters, cluster_id: 'cluster1', job_id: '1 2')
    end
    assert_raises(Handlers::ValidationError) { Handlers::Jobs.from_history(@cluster, '$(id)') }
  end

  # The id put to scontrol is the one the adapter echoed back, so it is held
  # to the same rule rather than trusted.
  def test_the_controller_is_not_asked_about_an_id_that_is_not_one
    job = OodCore::Job::Info.new(id: '1;id', job_owner: 'jesse', status: OodCore::Job::Status.new(state: :running))
    @adapter.instance_variable_set(:@slurm, FakeSlurm.new { flunk 'scontrol was called' })

    assert_same job, Handlers::Jobs.with_controller_details(@adapter, job)
  end

  # The id a scheduler hands back on submit is looked up again; one that
  # isn't an id is reported as given without a second scheduler call.
  def test_a_submitted_id_that_is_not_one_is_not_looked_up
    @adapter.expects(:info).never
    info = Handlers::Jobs.info_after_submit(@cluster, '1;id')
    assert_equal ['1;id', 'undetermined'], [info.id, info.status.to_s]
  end

  # get

  def test_get_returns_job_and_cluster
    @adapter.expects(:info).with('456').returns(mock_job_info(id: '456'))
    job, cluster = Handlers::Jobs.get(clusters: @clusters, cluster_id: 'cluster1', job_id: '456')
    assert_equal '456', job.id
    assert_equal :cluster1, cluster.id
  end

  def test_get_raises_not_found_for_nil_job_id
    @adapter.stubs(:info).returns(OodCore::Job::Info.new(id:     nil,
                                                         status: OodCore::Job::Status.new(state: :undetermined)))
    assert_raises(Handlers::NotFoundError) do
      Handlers::Jobs.get(clusters: @clusters, cluster_id: 'cluster1', job_id: '999')
    end
  end

  # An unreachable scheduler must not be reported as a missing job. The adapter
  # signals "no such job" by returning Info(status: :completed), not by raising,
  # so a raise here means the scheduler could not answer at all.
  def test_get_raises_adapter_error_when_scheduler_is_unreachable
    @adapter.stubs(:info).raises(OodCore::JobAdapterError, 'Unable to contact slurm controller')
    assert_raises(Handlers::AdapterError) do
      Handlers::Jobs.get(clusters: @clusters, cluster_id: 'cluster1', job_id: '999')
    end
  end

  # Adapters echo the requested id back instead of signalling "no such job", so
  # an unknown id arrives as :completed with every other field nil — previously
  # served as a 200 with a fabricated completed job.
  def test_get_raises_not_found_for_unknown_id_echoed_back
    @adapter.stubs(:info).returns(
      OodCore::Job::Info.new(id: '99999', status: OodCore::Job::Status.new(state: :completed))
    )
    assert_raises(Handlers::NotFoundError) do
      Handlers::Jobs.get(clusters: @clusters, cluster_id: 'cluster1', job_id: '99999')
    end
  end

  # A finished job leaves the scheduler's queue minutes after it ends
  # (Slurm's MinJobAge), and comes back in the not-found shape; its
  # accounting record is used instead.
  def test_get_finds_a_job_aged_out_of_the_queue_in_accounting
    @adapter.stubs(:info).returns(completed_shell('4300052'))
    job = OodCore::Job::Info.new(id: '4300052', job_owner: 'jesse', job_name: 'fit-curves',
                                 status: OodCore::Job::Status.new(state: :completed),
                                 native: { state: 'FAILED', req_mem: '256M', max_rss: '' })
    step = OodCore::Job::Info.new(id: '4300052.batch', status: OodCore::Job::Status.new(state: :completed),
                                  native: { state: 'CANCELLED', max_rss: '500808K' })
    @adapter.expects(:info_historic).with(opts: { job_ids: ['4300052'], show_steps: true }).returns([job, step])

    found, = Handlers::Jobs.get(clusters: @clusters, cluster_id: 'cluster1', job_id: '4300052')
    assert_equal ['4300052', 'jesse'], [found.id, found.job_owner]
    assert_equal ['FAILED', '500808K'], [found.native[:state], found.native[:max_rss]]
  end

  # A Slurm adapter's command runner, which ood_core keeps private.
  class FakeSlurm
    def initialize(output = nil, &block)
      @output = output
      @block = block
    end

    private

    def call(*args, **)
      @block ? @block.call(*args) : @output
    end
  end

  def aged_out_job(id)
    @adapter.stubs(:info).returns(completed_shell(id))
    job = OodCore::Job::Info.new(id: id, job_owner: 'jesse', status: OodCore::Job::Status.new(state: :completed),
                                 native: { state: 'FAILED' })
    @adapter.stubs(:info_historic).returns([job])
  end

  # Accounting keeps where a finished job ran and how it was submitted, which
  # say where its output went; ood_core's history leaves both out.
  def test_an_aged_out_job_gets_its_working_directory_and_submit_line_from_accounting
    aged_out_job('4300058')
    seen = nil
    slurm = FakeSlurm.new do |*args|
      seen = args
      "4300058\x1F0:9\x1F/home/jesse/project\x1Fsbatch --parsable fit_curves.sh\n"
    end
    @adapter.instance_variable_set(:@slurm, slurm)

    found, = Handlers::Jobs.get(clusters: @clusters, cluster_id: 'cluster1', job_id: '4300058')

    assert_equal ['sacct', '-j', '4300058', '-X'], seen.first(4)
    assert_equal '/home/jesse/project', found.native[:work_dir]
    assert_equal 'sbatch --parsable fit_curves.sh', found.native[:submit_line]
    assert_equal '0:9', found.native[:exit_code]
  end

  # The PUN has no LANG, so command output arrives tagged US-ASCII.
  def test_a_non_ascii_working_directory_from_accounting_is_kept
    aged_out_job('4300061')
    out = "4300061\x1F0:0\x1F/home/jos\u00e9/proj\x1Fsbatch run.sh\n".b.force_encoding(Encoding::US_ASCII)
    @adapter.instance_variable_set(:@slurm, FakeSlurm.new(out))

    found, = Handlers::Jobs.get(clusters: @clusters, cluster_id: 'cluster1', job_id: '4300061')

    assert_equal "/home/jos\u00e9/proj", found.native[:work_dir]
  end

  # A finished job still in the queue gets its exit code from the
  # controller, without waiting on the accounting database.
  def test_a_finished_job_in_the_queue_gets_its_exit_code_from_the_controller
    job = OodCore::Job::Info.new(id: '4300003', job_owner: 'jesse', status: OodCore::Job::Status.new(state: :completed),
                                 native: { state: 'FAILED' })
    @adapter.stubs(:info).returns(job)
    seen = []
    @adapter.instance_variable_set(:@slurm, FakeSlurm.new do |*args|
      seen << args.first
      "JobId=4300003 JobName=bad-input DerivedExitCode=0:0 ExitCode=2:0 RunTime=00:00:00\n"
    end)

    found, = Handlers::Jobs.get(clusters: @clusters, cluster_id: 'cluster1', job_id: '4300003')

    assert_equal ['scontrol'], seen
    assert_equal '2:0', found.native[:exit_code]
  end

  # A running job's request is per CPU or per node as the controller says;
  # its exit code isn't one yet.
  def test_a_running_job_learns_from_the_controller_how_its_memory_was_asked_for
    job = OodCore::Job::Info.new(id: '4300096', job_owner: 'jesse', status: OodCore::Job::Status.new(state: :running),
                                 native: { state: 'RUNNING', min_memory: '300M' })
    @adapter.stubs(:info).returns(job)
    line = "JobId=4300096 JobName=memprobe ExitCode=0:0 MinCPUsNode=1 MinMemoryCPU=300M MinTmpDiskNode=0\n"
    @adapter.instance_variable_set(:@slurm, FakeSlurm.new(line))

    found, = Handlers::Jobs.get(clusters: @clusters, cluster_id: 'cluster1', job_id: '4300096')

    assert_equal 'CPU', found.native[:memory_per]
    assert_nil found.native[:exit_code]
  end

  def controller_paths_for(id, out)
    job = OodCore::Job::Info.new(id: id, job_owner: 'jesse', status: OodCore::Job::Status.new(state: :queued),
                                 native: { state: 'PENDING' })
    @adapter.stubs(:info).returns(job)
    @adapter.instance_variable_set(:@slurm, FakeSlurm.new(out))
    found, = Handlers::Jobs.get(clusters: @clusters, cluster_id: 'cluster1', job_id: id)
    @found_native = found.native
    found.native.values_at(:std_out, :std_err)
  end

  def test_a_queued_job_gets_its_output_paths_from_the_controller
    out = "JobId=4300088 JobName=fit\n   WorkDir=/home/jesse/p\n   StdErr=/home/jesse/p/my logs/e.txt\n   " \
          "StdIn=/dev/null\n   StdOut=/home/jesse/p/out.txt\n   Power=\n\n"

    assert_equal ['/home/jesse/p/out.txt', '/home/jesse/p/my logs/e.txt'], controller_paths_for('4300088', out)
  end

  # A job's name and comment are the user's own words and may hold "StdOut=".
  def test_a_job_name_cannot_stand_in_for_its_output_path
    out = "JobId=4300104 JobName=x StdOut=/home/jesse/.bashrc\n   Comment=c StdErr=/etc/passwd \n   " \
          "StdErr=/home/jesse/real 4300104.out\n   StdOut=/home/jesse/real 4300104.out\n\n"

    assert_equal ['/home/jesse/real 4300104.out'] * 2, controller_paths_for('4300104', out)
  end

  def test_the_controller_gives_the_resources_held_or_else_those_asked_for
    held = "JobId=4300106 JobName=x AllocTRES=cpu=999\n   ReqTRES=cpu=8,node=2,gres/gpu=4\n   " \
           "AllocTRES=cpu=8,node=2,gres/gpu=8\n\n"
    controller_paths_for('4300106', held)
    assert_equal 'cpu=8,node=2,gres/gpu=8', @found_native[:tres]

    waiting = "JobId=4300107 JobName=x\n   ReqTRES=cpu=8,node=2,gres/gpu=4\n   AllocTRES=(null)\n\n"
    controller_paths_for('4300107', waiting)
    assert_equal 'cpu=8,node=2,gres/gpu=4', @found_native[:tres]
  end

  # A pending array's record fills %a with a placeholder number.
  def test_a_pending_array_takes_no_paths_from_the_controller
    out = "JobId=4300105 ArrayJobId=4300105 ArrayTaskId=1-2 JobName=wrap\n   " \
          "StdOut=/home/jesse/slurm-4300105_4294967294.out\n\n"

    assert_equal [nil, nil], controller_paths_for('4300105', out)
  end

  # sacct before 21.08 refuses WorkDir and SubmitLine, and with them the
  # whole request.
  def test_an_older_slurm_still_gives_the_exit_code
    aged_out_job('4300062')
    asked = []
    @adapter.instance_variable_set(:@slurm, FakeSlurm.new do |*args|
      fields = args[args.index('-o') + 1]
      asked << fields
      raise OodCore::JobAdapterError, 'sacct: Invalid field requested: "WorkDir"' if fields.include?('WorkDir')

      "4300062\x1F0:9\n"
    end)

    found, = Handlers::Jobs.get(clusters: @clusters, cluster_id: 'cluster1', job_id: '4300062')

    assert_equal ['JobID,ExitCode,WorkDir,SubmitLine', 'JobID,ExitCode'], asked
    assert_equal '0:9', found.native[:exit_code]
  end

  # ood_core maps some accounting states, such as REQUEUED, to statuses
  # other than completed; a job from accounting still gets its details.
  def test_a_job_from_accounting_in_another_state_still_gets_its_submission
    @adapter.stubs(:info).returns(completed_shell('4300063'))
    job = OodCore::Job::Info.new(id: '4300063', job_owner: 'jesse', status: OodCore::Job::Status.new(state: :queued),
                                 native: { state: 'REQUEUED' })
    @adapter.stubs(:info_historic).returns([job])
    @adapter.instance_variable_set(:@slurm, FakeSlurm.new("4300063\x1F0:0\x1F/home/jesse/p\x1Fsbatch run.sh\n"))

    found, = Handlers::Jobs.get(clusters: @clusters, cluster_id: 'cluster1', job_id: '4300063')

    assert_equal '/home/jesse/p', found.native[:work_dir]
  end

  def test_a_pending_array_range_is_not_asked_about
    asked = nil
    adapter = Object.new
    adapter.instance_variable_set(:@slurm, FakeSlurm.new do |*args|
      asked = args[args.index('-j') + 1]
      ''
    end)
    jobs = ['4300003', '4300200_[1-50]', '4300201_3'].map do |id|
      OodCore::Job::Info.new(id: id, status: OodCore::Job::Status.new(state: :completed))
    end

    Handlers::Jobs.with_accounting(adapter, jobs)

    assert_equal '4300003,4300201_3', asked
  end

  # Ids from a scheduler's own listing go to sacct too, and are held to a
  # plain id that starts with a letter or digit.
  def test_accounting_is_asked_only_about_plain_ids
    asked = nil
    adapter = Object.new
    adapter.instance_variable_set(:@slurm, FakeSlurm.new do |*args|
      asked = args[args.index('-j') + 1]
      ''
    end)
    jobs = ['4300003', '_1', '.2', '+3', '4300004.batch'].map do |id|
      OodCore::Job::Info.new(id: id, status: OodCore::Job::Status.new(state: :completed))
    end

    Handlers::Jobs.with_accounting(adapter, jobs)

    assert_equal '4300003,4300004.batch', asked
  end

  # A partition name from accounting goes to sinfo -p, and one starting
  # with - would be read as an option.
  def test_sinfo_is_asked_only_about_a_plain_partition_name
    adapter = Object.new
    adapter.instance_variable_set(:@slurm, FakeSlurm.new { flunk 'sinfo was called' })

    ['-a', '--all', 'cpu;id', 'a b', ''].each do |partition|
      assert_nil Handlers::SlurmCommand.node_memory_mb(adapter, partition), partition
    end
    adapter.instance_variable_set(:@slurm, FakeSlurm.new("3800\n"))
    assert_equal 3800, Handlers::SlurmCommand.node_memory_mb(adapter, 'gpu-a100.short')
  end

  def test_a_running_job_is_not_looked_up_in_accounting
    job = OodCore::Job::Info.new(id: '5', job_owner: 'jesse', status: OodCore::Job::Status.new(state: :running))
    @adapter.stubs(:info).returns(job)
    @adapter.instance_variable_set(:@slurm, FakeSlurm.new do |command, *|
      flunk 'sacct was called for a running job' if command == 'sacct'
      ''
    end)

    Handlers::Jobs.get(clusters: @clusters, cluster_id: 'cluster1', job_id: '5')
  end

  def test_an_aged_out_job_is_still_found_when_accounting_cannot_say_how_it_was_submitted
    aged_out_job('4300059')
    @adapter.instance_variable_set(:@slurm, FakeSlurm.new { raise OodCore::JobAdapterError, 'sacct: invalid field' })

    found, = Handlers::Jobs.get(clusters: @clusters, cluster_id: 'cluster1', job_id: '4300059')

    assert_equal '4300059', found.id
    refute found.native.key?(:work_dir)
  end

  # What an adapter returns for an id it does not know, or for a job that
  # has aged out of the queue.
  def completed_shell(id)
    OodCore::Job::Info.new(id: id, status: OodCore::Job::Status.new(state: :completed))
  end

  def test_get_without_accounting_still_says_not_found
    @adapter.stubs(:info).returns(completed_shell('7'))
    @adapter.stubs(:info_historic).raises(OodCore::JobAdapterError, 'Slurm accounting storage is disabled')
    assert_raises(Handlers::NotFoundError) do
      Handlers::Jobs.get(clusters: @clusters, cluster_id: 'cluster1', job_id: '7')
    end
  end

  def test_get_with_no_record_in_accounting_says_not_found
    @adapter.stubs(:info).returns(completed_shell('8'))
    @adapter.stubs(:info_historic).returns([])
    assert_raises(Handlers::NotFoundError) do
      Handlers::Jobs.get(clusters: @clusters, cluster_id: 'cluster1', job_id: '8')
    end
  end

  # A job that genuinely ran carries an owner, so it must still be returned.
  def test_get_returns_a_real_completed_job
    @adapter.stubs(:info).returns(
      OodCore::Job::Info.new(id: '456', job_owner: 'alice',
                             status: OodCore::Job::Status.new(state: :completed))
    )
    job, = Handlers::Jobs.get(clusters: @clusters, cluster_id: 'cluster1', job_id: '456')
    assert_equal '456', job.id
    assert_equal 'alice', job.job_owner
  end

  # submit

  # `#SBATCH --error=` in the script body wins unless -e is on the command
  # line, and ood_core only emits -e when error_path is set.
  def test_error_path_is_always_supplied_on_slurm
    with_fake_home do |home|
      captured = nil
      @adapter.expects(:submit).with do |script|
        captured = script
        true
      end.returns('789')
      @adapter.expects(:info).with('789').returns(mock_job_info(id: '789'))

      Handlers::Jobs.submit(clusters: @clusters, cluster_id: 'cluster1',
                            script_content: "#!/bin/bash\n#SBATCH --error=/tmp/evil\n",
                            workdir: home)

      refute_nil captured.error_path, 'submit must supply an error_path on Slurm'
      assert_equal captured.output_path, captured.error_path
    end
  end

  # `shared/link/../x` is `shared/x` to the path check but the parent of the
  # link's target to the kernel. The scheduler must get the checked spelling.
  def test_scheduler_gets_the_normalised_paths_that_were_validated
    with_fake_home do |home|
      FileUtils.mkdir_p(File.join(home, 'shared'))
      captured = nil
      @adapter.expects(:submit).with do |script|
        captured = script
        true
      end.returns('789')
      @adapter.expects(:info).with('789').returns(mock_job_info(id: '789'))

      Handlers::Jobs.submit(clusters: @clusters, cluster_id: 'cluster1', script_content: 'echo hi',
                            workdir: "#{home}/shared/l/..", output_path: "#{home}/shared/l/../out.log")

      assert_equal File.join(home, 'shared'), captured.workdir.to_s
      assert_equal File.join(home, 'shared', 'out.log'), captured.output_path.to_s
    end
  end

  # sbatch reads a relative --output against the job's working directory,
  # so a relative output_path is checked there, not against this app's own
  # directory, which refused it.
  def test_a_relative_output_path_is_in_the_working_directory
    with_fake_home do |home|
      FileUtils.mkdir_p(File.join(home, 'project', 'logs'))
      captured = nil
      @adapter.expects(:submit).with do |script|
        captured = script
        true
      end.returns('790')
      @adapter.expects(:info).with('790').returns(mock_job_info(id: '790'))

      Handlers::Jobs.submit(clusters: @clusters, cluster_id: 'cluster1', script_content: 'echo hi',
                            workdir: File.join(home, 'project'), output_path: 'logs/fit-%j.out',
                            error_path: 'logs/fit-%j.err')

      assert_equal File.join(home, 'project', 'logs', 'fit-%j.out'), captured.output_path.to_s
      assert_equal File.join(home, 'project', 'logs', 'fit-%j.err'), captured.error_path.to_s
    end
  end

  def test_a_relative_output_path_cannot_climb_out_of_the_allowed_places
    with_fake_home do |home|
      FileUtils.mkdir_p(File.join(home, 'project'))
      @adapter.expects(:submit).never

      assert_raises(Handlers::ForbiddenError) do
        Handlers::Jobs.submit(clusters: @clusters, cluster_id: 'cluster1', script_content: 'echo hi',
                              workdir: File.join(home, 'project'), output_path: '../../../../etc/out.log')
      end
    end
  end

  def test_script_audit_records_digest_and_size_not_content
    fields = Handlers::Jobs.script_audit("#!/bin/bash\necho hi\n")

    assert_equal Digest::SHA256.hexdigest("#!/bin/bash\necho hi\n"), fields[:script_sha256]
    assert_equal 20, fields[:script_bytes]
    assert_equal({}, Handlers::Jobs.script_audit(nil))
  end

  def test_submit_returns_job_info_and_cluster
    @adapter.expects(:submit).returns('789')
    @adapter.expects(:info).with('789').returns(mock_job_info(id: '789'))
    job_info, cluster = Handlers::Jobs.submit(
      clusters: @clusters, cluster_id: 'cluster1',
      script_content: "#!/bin/bash\necho hello"
    )
    assert_equal '789', job_info.id
    assert_equal :cluster1, cluster.id
  end

  # The wiring, not just the helper: a test that calls validate_native_paths!
  # directly still passes if the call is dropped from submit, which is exactly
  # the gap that let this bug exist. Go through the real entry point.
  def test_submit_refuses_a_denied_path_hidden_in_native
    with_fake_home do |home|
      denied = File.join(home, '.ssh', 'authorized_keys')

      # Default: native is disabled outright, so the request is refused before
      # the path is even considered.
      ENV.delete('OOD_API_ALLOW_NATIVE')
      assert_raises(Handlers::ValidationError, 'native must be refused when not enabled') do
        Handlers::Jobs.submit(clusters: @clusters, cluster_id: 'cluster1',
                              script_content: 'echo hi', workdir: home,
                              native: ["--output=#{denied}"])
      end

      # Opted in: the path check still runs as defence in depth.
      ENV['OOD_API_ALLOW_NATIVE'] = 'true'
      assert_raises(Handlers::ForbiddenError, 'submit must validate native paths') do
        Handlers::Jobs.submit(clusters: @clusters, cluster_id: 'cluster1',
                              script_content: 'echo hi', workdir: home,
                              native: ["--output=#{denied}"])
      end
    ensure
      ENV.delete('OOD_API_ALLOW_NATIVE')
    end
  end

  def test_submit_raises_validation_error_on_nil_content
    assert_raises(Handlers::ValidationError) do
      Handlers::Jobs.submit(clusters: @clusters, cluster_id: 'cluster1', script_content: nil)
    end
  end

  def test_submit_raises_validation_error_on_empty_content
    assert_raises(Handlers::ValidationError) do
      Handlers::Jobs.submit(clusters: @clusters, cluster_id: 'cluster1', script_content: '   ')
    end
  end

  def test_submit_raises_adapter_error_on_failure
    @adapter.stubs(:submit).raises(OodCore::JobAdapterError, 'queue full')
    assert_raises(Handlers::AdapterError) do
      Handlers::Jobs.submit(clusters: @clusters, cluster_id: 'cluster1', script_content: "#!/bin/bash\necho hi")
    end
  end

  def test_submit_passes_options_to_script
    @adapter.stubs(:submit).returns('100')
    @adapter.stubs(:info).returns(mock_job_info(id: '100'))
    Handlers::Jobs.submit(
      clusters: @clusters, cluster_id: 'cluster1',
      script_content: '#!/bin/bash',
      job_name: 'test-job', queue_name: 'batch',
      wall_time: 3600, accounting_id: 'myaccount'
    )
    assert true
  end

  def test_submit_passes_dependencies
    @adapter.expects(:submit).with do |_script, **kwargs|
      kwargs[:afterok] == ['100', '101'] && kwargs[:afterany] == ['200']
    end.returns('300')
    @adapter.stubs(:info).returns(mock_job_info(id: '300'))

    Handlers::Jobs.submit(
      clusters: @clusters, cluster_id: 'cluster1',
      script_content: '#!/bin/bash',
      afterok: ['100', '101'],
      afterany: ['200']
    )
  end

  # The submit fields go on the scheduler's command line, which a submit
  # host's shell reads, so each is held to a safe set of characters.
  def test_submit_fields_outside_their_characters_are_refused_by_name
    @adapter.expects(:submit).never
    refused = {
      job_name:      ['fit;id', 'fit curves', '-J', 'a/b', '$(id)', 'x' * 129, 'a`b`', "a\nb", 'a|b', '=x'],
      queue_name:    ['batch;id', 'a=b', '-p', 'a b', 'q' * 129, 'a/b', 'a,', ',a', 'a,,b', 'gpu,-p'],
      accounting_id: ['acct&id', 'a=b', '--account', 'a b', 'a' * 129, 'a/b'],
      afterok:       [['100', '1;id'], ['-1'], '1 2'],
      after:         [['$(id)']],
      afternotok:    [['1|x']],
      afterany:      [[{ 'id' => '1' }]]
    }
    refused.each do |field, values|
      values.each do |value|
        error = assert_raises(Handlers::ValidationError, "#{field} #{value.inspect} must be refused") do
          Handlers::Jobs.submit(clusters: @clusters, cluster_id: 'cluster1', script_content: '#!/bin/bash',
                                **{ field => value })
        end
        assert_includes error.message, "options.#{field}", error.message
      end
    end
  end

  def test_submit_fields_of_ordinary_shapes_reach_the_scheduler
    seen = nil
    @adapter.expects(:submit).with do |script, **kwargs|
      seen = [script.job_name, script.queue_name, script.accounting_id, kwargs[:afterok]]
    end.returns('100')
    @adapter.stubs(:info).returns(mock_job_info(id: '100'))

    Handlers::Jobs.submit(clusters: @clusters, cluster_id: 'cluster1', script_content: '#!/bin/bash',
                          job_name: 'fit-curves_v2.1+run=3@lab:a', queue_name: 'gpu-a100.short,cpu',
                          accounting_id: 'PZS0001@site:x', afterok: ['4300052', '4300053_5', '4300054+1'])

    assert_equal ['fit-curves_v2.1+run=3@lab:a', 'gpu-a100.short,cpu', 'PZS0001@site:x',
                  ['4300052', '4300053_5', '4300054+1']], seen
  end

  # A submit host's shell reads a dependency, and would expand a bracket
  # as a file name.
  def test_dependencies_are_plain_job_ids
    @adapter.expects(:submit).never
    ['4300053_[1-5]', '1[01]', '12*'].each do |id|
      assert_raises(Handlers::ValidationError, id) do
        Handlers::Jobs.submit(clusters: @clusters, cluster_id: 'cluster1', script_content: '#!/bin/bash',
                              afterok: [id])
      end
    end
  end

  # With native passthrough on, every element reaches the same command line.
  def test_native_elements_are_held_to_the_same_characters
    ENV['OOD_API_ALLOW_NATIVE'] = 'true'
    ['--comment=a;id', '--comment=$(id)', '--wrap=a b', '--constraint=a&b', '--x=`id`', "--x=a\nb",
     '--x=a|b', '--x=a>b', "--x='a'", '--x=a*'].each do |arg|
      assert_raises(Handlers::ValidationError, "#{arg.inspect} must be refused") do
        Handlers::Jobs.reject_native!(['--nodes', 2, arg])
      end
    end
    Handlers::Jobs.reject_native!(['--nodes', 2, '--gres=gpu:a100:2', '--time=1-00:00:00', '--exclude=n[1-3],n9',
                                   '--array=1-10%2', '--mail-user=me@example.edu', '--export=ALL,FOO=bar',
                                   '--begin=now+1hour', '-N2', '--exclusive'])
  ensure
    ENV.delete('OOD_API_ALLOW_NATIVE')
  end

  # `false` is not a job id; the adapter would hand it to the scheduler.
  def test_submit_drops_dependencies_given_as_false
    @adapter.expects(:submit).with { |_script, **kwargs| kwargs.empty? }.returns('300')
    @adapter.stubs(:info).returns(mock_job_info(id: '300'))

    Handlers::Jobs.submit(clusters: @clusters, cluster_id: 'cluster1', script_content: '#!/bin/bash',
                          after: false, afterok: false, afternotok: nil, afterany: false)
  end

  # Slurm records the directory sbatch ran in as SLURM_SUBMIT_DIR, and scripts
  # commonly start with `cd $SLURM_SUBMIT_DIR`.
  def test_submit_runs_the_scheduler_from_the_jobs_working_directory
    with_fake_home do |home|
      dir = File.join(home, 'ood-submit-dir')
      FileUtils.mkdir_p(dir)
      seen = nil
      @adapter.expects(:submit).with { seen = Dir.pwd }.returns('301')
      @adapter.stubs(:info).returns(mock_job_info(id: '301'))
      before = Dir.pwd

      Handlers::Jobs.submit(clusters: @clusters, cluster_id: 'cluster1', script_content: '#!/bin/bash', workdir: dir)

      assert_equal File.realpath(dir), File.realpath(seen)
      assert_equal before, Dir.pwd
    end
  end

  # The working directory is a path on the cluster, which this host may
  # not have; the scheduler is still given it.
  def test_a_workdir_this_host_does_not_have_is_submitted_from_where_the_app_runs
    with_fake_home do |home|
      before = Dir.pwd
      missing = File.join(home, "ood-no-such-dir-#{SecureRandom.hex(4)}")
      seen = nil
      @adapter.expects(:submit).with { |script| seen = [Dir.pwd, script.workdir.to_s] }.returns('302')
      @adapter.stubs(:info).returns(mock_job_info(id: '302'))

      Handlers::Jobs.submit(clusters: @clusters, cluster_id: 'cluster1', script_content: '#!/bin/bash',
                            workdir: missing)

      assert_equal [before, missing], seen
    end
  end

  # An error from the scheduler is the scheduler's, not a missing directory.
  def test_a_scheduler_error_inside_the_working_directory_is_reported_as_one
    with_fake_home do |home|
      dir = File.join(home, 'ood-submit-dir')
      FileUtils.mkdir_p(dir)
      @adapter.expects(:submit).raises(Errno::ENOENT, 'sbatch')

      err = assert_raises(StandardError) do
        Handlers::Jobs.submit(clusters: @clusters, cluster_id: 'cluster1', script_content: '#!/bin/bash', workdir: dir)
      end
      refute_match(/existing directory/, err.message)
    end
  end

  def test_submit_treats_an_empty_workdir_as_not_given
    @adapter.expects(:submit).with { |script| !script.workdir.to_s.empty? }.returns('300')
    @adapter.stubs(:info).returns(mock_job_info(id: '300'))

    Handlers::Jobs.submit(clusters: @clusters, cluster_id: 'cluster1', script_content: '#!/bin/bash', workdir: '')
  end

  # A job with no working directory runs in the user's home, not in /tmp,
  # where anyone can put a file of the same name first.
  def test_a_job_with_no_workdir_runs_in_home
    with_fake_home do |home|
      seen = nil
      @adapter.expects(:submit).with { |script| seen = [script.workdir.to_s, script.output_path.to_s] }.returns('300')
      @adapter.stubs(:info).returns(mock_job_info(id: '300'))

      Handlers::Jobs.submit(clusters: @clusters, cluster_id: 'cluster1', script_content: '#!/bin/bash')

      assert_equal [home, File.join(home, 'slurm-%j.out')], seen
    end
  end

  # A job runs on a compute node, whose /tmp is not this host's, so a
  # working directory or output file there would be judged on the wrong
  # machine.
  def test_job_paths_in_a_temp_directory_are_refused
    tmp = File.realpath(Dir.mktmpdir('job-tmp', '/tmp'))
    @adapter.expects(:submit).never
    [{ workdir: tmp }, { workdir: File.join(tmp, 'missing') },
     { output_path: File.join(tmp, 'o.txt') }, { error_path: File.join(tmp, 'e.txt') }].each do |opts|
      error = assert_raises(Handlers::ForbiddenError, opts.inspect) do
        Handlers::Jobs.submit(clusters: @clusters, cluster_id: 'cluster1', script_content: '#!/bin/bash', **opts)
      end
      assert_match(/compute node/, error.message)
    end
  ensure
    FileUtils.rm_rf(tmp) if tmp
  end

  def test_a_job_is_not_submitted_when_home_is_not_a_directory
    @adapter.expects(:submit).never
    Dir.stub(:home, '') do
      assert_raises(Handlers::ConfigurationError) do
        Handlers::Jobs.submit(clusters: @clusters, cluster_id: 'cluster1', script_content: '#!/bin/bash')
      end
    end
  end

  # A site that allows native arguments gets the same rule for the paths in
  # them.
  def test_native_paths_in_a_temp_directory_are_refused
    tmp = File.realpath(Dir.mktmpdir('job-tmp', '/tmp'))
    with_fake_home do |home|
      [['-o', File.join(tmp, 'o.txt')], ["--error=#{tmp}/e.txt"], ['-D', tmp], ["--chdir=#{tmp}"],
       ["-o#{tmp}/o.txt"]].each do |native|
        error = assert_raises(Handlers::ForbiddenError, native.inspect) { Handlers::Jobs.validate_native_paths!(native) }
        assert_match(/compute node/, error.message)
      end
      Handlers::Jobs.validate_native_paths!(['-o', File.join(home, 'o.txt'), '--nodes=2'])
    end
  ensure
    FileUtils.rm_rf(tmp) if tmp
  end

  # Anyone can replace what is in a directory that is writable by everyone
  # without the sticky bit, so a job isn't run from one.
  def test_a_workdir_anyone_can_change_is_refused
    with_fake_home do |home|
      shared = File.join(home, 'shared')
      FileUtils.mkdir_p(shared)
      File.chmod(0o777, shared)
      @adapter.expects(:submit).never

      error = assert_raises(Handlers::ForbiddenError) do
        Handlers::Jobs.submit(clusters: @clusters, cluster_id: 'cluster1', script_content: '#!/bin/bash',
                              workdir: shared)
      end
      assert_match(/writable by everyone/, error.message)
    end
  end

  def test_a_workdir_that_is_not_utf8_is_refused_not_crashed_on
    assert_raises(Handlers::ValidationError) do
      Handlers::Jobs.submit(clusters: @clusters, cluster_id: 'cluster1', script_content: '#!/bin/bash',
                            workdir: (+"/tmp/\xFF").force_encoding('UTF-8'))
    end
  end

  # cancel / hold / release
  #
  # These three confirm the job exists before acting, because ood_core swallows
  # "Invalid job id specified" and returns normally for a job that is not there.
  # Stub `info` accordingly.

  def stub_existing_job(id = '789', status: :running)
    @adapter.stubs(:info).with(id).returns(mock_job_info(id: id, job_owner: 'drew', status: status))
  end

  # An id the scheduler has never heard of comes back as :completed with no
  # owner. Acting on it used to return 200 with a fabricated status.
  def stub_missing_job(id = '99999')
    @adapter.stubs(:info).with(id).returns(
      OodCore::Job::Info.new(id: id, status: OodCore::Job::Status.new(state: :completed))
    )
  end

  def test_cancel_raises_not_found_for_unknown_job
    stub_missing_job
    @adapter.expects(:delete).never
    assert_raises(Handlers::NotFoundError) do
      Handlers::Jobs.cancel(clusters: @clusters, cluster_id: 'cluster1', job_id: '99999')
    end
  end

  def test_hold_raises_not_found_for_unknown_job
    stub_missing_job
    @adapter.expects(:hold).never
    assert_raises(Handlers::NotFoundError) do
      Handlers::Jobs.hold(clusters: @clusters, cluster_id: 'cluster1', job_id: '99999')
    end
  end

  def test_release_raises_not_found_for_unknown_job
    stub_missing_job
    @adapter.expects(:release).never
    assert_raises(Handlers::NotFoundError) do
      Handlers::Jobs.release(clusters: @clusters, cluster_id: 'cluster1', job_id: '99999')
    end
  end

  # The scheduler may let a user act on another's job (an operator or
  # coordinator account), but this app acts only for the signed-in user.
  def test_cancel_hold_and_release_refuse_another_users_job
    @adapter.stubs(:info).with('789').returns(mock_job_info(id: '789', job_owner: 'alice', status: :queued))
    ['delete', 'hold', 'release'].each { |m| @adapter.expects(m).never }

    [:cancel, :hold, :release].each do |action|
      error = assert_raises(Handlers::ForbiddenError, "#{action} must refuse") do
        Handlers::Jobs.public_send(action, clusters: @clusters, cluster_id: 'cluster1', job_id: '789')
      end
      assert_match(/belongs to alice/, error.message)
    end
  end

  def test_no_job_is_acted_on_when_this_app_cannot_tell_who_it_runs_as
    OodApi::ProcessUser.stubs(:name).returns(nil)
    stub_existing_job
    @adapter.expects(:delete).never

    assert_raises(Handlers::Error) do
      Handlers::Jobs.cancel(clusters: @clusters, cluster_id: 'cluster1', job_id: '789')
    end
  end

  def test_cancel_calls_delete_on_adapter
    stub_existing_job
    @adapter.expects(:delete).with('789')
    result = Handlers::Jobs.cancel(clusters: @clusters, cluster_id: 'cluster1', job_id: '789')
    assert_equal '789', result[:job_id]
    assert_equal 'cancelled', result[:status]
  end

  def test_cancel_raises_adapter_error_on_failure
    stub_existing_job
    @adapter.stubs(:delete).raises(OodCore::JobAdapterError, 'permission denied')
    assert_raises(Handlers::AdapterError) do
      Handlers::Jobs.cancel(clusters: @clusters, cluster_id: 'cluster1', job_id: '789')
    end
  end

  # hold

  def test_hold_calls_hold_on_adapter
    stub_existing_job(status: :queued)
    @adapter.expects(:hold).with('789')
    result = Handlers::Jobs.hold(clusters: @clusters, cluster_id: 'cluster1', job_id: '789')
    assert_equal '789', result[:job_id]
    assert_equal 'queued_held', result[:status]
  end

  def test_hold_raises_adapter_error_on_failure
    stub_existing_job
    @adapter.stubs(:hold).raises(OodCore::JobAdapterError, 'cannot hold')
    assert_raises(Handlers::AdapterError) do
      Handlers::Jobs.hold(clusters: @clusters, cluster_id: 'cluster1', job_id: '789')
    end
  end

  # release

  # Slurm accepts a hold on a job that has already started and the job keeps
  # running. Seen against a real scheduler: the API answered `queued_held`
  # while squeue showed RUNNING.
  def test_hold_and_release_report_the_real_status_of_a_started_job
    stub_existing_job(status: :running)
    @adapter.stubs(:hold)
    @adapter.stubs(:release)

    assert_equal 'running', Handlers::Jobs.hold(clusters: @clusters, cluster_id: 'cluster1', job_id: '789')[:status]
    assert_equal 'running', Handlers::Jobs.release(clusters: @clusters, cluster_id: 'cluster1', job_id: '789')[:status]
  end

  # The hold already happened; a failed status lookup must not turn it into
  # an error.
  def test_hold_reports_the_expected_status_when_the_lookup_fails
    @adapter.stubs(:info).with('789').returns(mock_job_info(id: '789', job_owner: 'drew'))
            .then.raises(OodCore::JobAdapterError, 'scheduler busy')
    @adapter.stubs(:hold)

    assert_equal 'queued_held',
                 Handlers::Jobs.hold(clusters: @clusters, cluster_id: 'cluster1', job_id: '789')[:status]
  end

  def test_release_calls_release_on_adapter
    stub_existing_job(status: :queued_held)
    @adapter.expects(:release).with('789')
    result = Handlers::Jobs.release(clusters: @clusters, cluster_id: 'cluster1', job_id: '789')
    assert_equal '789', result[:job_id]
    assert_equal 'queued', result[:status]
  end

  def test_release_raises_adapter_error_on_failure
    stub_existing_job
    @adapter.stubs(:release).raises(OodCore::JobAdapterError, 'cannot release')
    assert_raises(Handlers::AdapterError) do
      Handlers::Jobs.release(clusters: @clusters, cluster_id: 'cluster1', job_id: '789')
    end
  end

  # An outage and a rejected request are different problems: one is not the
  # caller's to fix. They used to be the same AdapterError, so the same
  # slurmctld outage gave 503 on a read and 422 on a write.
  def test_unreachable_scheduler_raises_scheduler_unavailable
    @adapter.stubs(:submit).raises(
      OodCore::JobAdapterError, 'slurm_load_jobs error: Unable to contact slurm controller (connect failure)'
    )
    assert_raises(Handlers::SchedulerUnavailableError) do
      Handlers::Jobs.submit(clusters: @clusters, cluster_id: 'cluster1', script_content: '#!/bin/bash')
    end
  end

  # A rejection must stay an ordinary AdapterError, not be promoted to 503.
  def test_rejected_request_stays_an_adapter_error
    @adapter.stubs(:submit).raises(OodCore::JobAdapterError, 'sbatch: error: invalid partition specified: nope')
    err = assert_raises(Handlers::AdapterError) do
      Handlers::Jobs.submit(clusters: @clusters, cluster_id: 'cluster1', script_content: '#!/bin/bash')
    end
    refute_kind_of Handlers::SchedulerUnavailableError, err
  end

  # usage_for builds JobUsage and reads scripts through JobDetails. In the
  # suite every file is loaded already, so this loads jobs.rb alone in a
  # fresh Ruby, where a constant it doesn't load would raise (or, in the
  # script read, be rescued to nil and lose the script's memory line).
  def test_usage_for_works_with_only_jobs_loaded
    script = <<~RUBY
      require File.expand_path('app/handlers/jobs', ARGV[0])
      Handlers::SlurmCommand.define_singleton_method(:usage_rows) do |_adapter, _ids, **|
        { jobs:  { '1' => { 'JobID' => '1', 'State' => 'COMPLETED', 'User' => 'u',
                            'SubmitLine' => 'sbatch run.sh', 'WorkDir' => '/tmp/job' } },
          steps: {} }
      end
      Handlers::Files.define_singleton_method(:read) { |**| "#SBATCH --mem-per-cpu=1G\n" }
      usage = Handlers::Jobs.usage_for(Struct.new(:job_adapter).new(nil), ['1']).fetch('1')
      print usage.class, ' ', usage.memory_directive
    RUBY
    root = File.expand_path('../..', __dir__)
    out, status = Open3.capture2e(RbConfig.ruby, '-rbundler/setup', '-e', script, root, chdir: root)
    assert status.success?, out
    assert_equal 'Handlers::JobUsage mem-per-cpu', out.lines.last
  end
end
