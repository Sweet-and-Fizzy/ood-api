# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../../app/handlers/files'

class HandlersFilesFindTest < Minitest::Test
  def setup
    @dir = File.join(Dir.tmpdir, "ood-find-#{Process.pid}-#{SecureRandom.hex(4)}")
    FileUtils.mkdir_p(File.join(@dir, 'project/logs'))
    FileUtils.touch(File.join(@dir, 'project/logs/growth-13.out'))
    FileUtils.touch(File.join(@dir, 'project/logs/fit-14.out'))
    FileUtils.touch(File.join(@dir, 'project/analyse.py'))
    FileUtils.touch(File.join(@dir, 'top.out'))
  end

  def teardown
    FileUtils.chmod_R(0o700, @dir) if Dir.exist?(@dir)
    FileUtils.rm_rf(@dir)
  end

  def names(result)
    result[:matches].map { |entry| entry.path.to_s.delete_prefix("#{@dir}/") }.sort
  end

  def test_it_finds_matching_names_in_every_subdirectory
    result = Handlers::Files.find(path: @dir, name: '*.out')

    assert_equal ['project/logs/fit-14.out', 'project/logs/growth-13.out', 'top.out'], names(result)
    refute result[:truncated]
    assert_equal 0, result[:skipped]
  end

  def test_case_is_ignored_in_the_name
    FileUtils.touch(File.join(@dir, 'project/Cell-Growth.CSV'))

    assert_equal ['project/Cell-Growth.CSV'], names(Handlers::Files.find(path: @dir, name: '*cell*growth*.csv'))
    assert_equal ['project/logs/growth-13.out'], names(Handlers::Files.find(path: @dir, name: 'GROWTH-{13,14}.OUT'))
  end

  def test_a_link_to_a_directory_is_reported_but_not_followed
    outside = File.join(@dir, '..', "ood-find-outside-#{SecureRandom.hex(4)}")
    FileUtils.mkdir_p(outside)
    FileUtils.touch(File.join(outside, 'hidden.out'))
    File.symlink(outside, File.join(@dir, 'linked.out'))

    result = Handlers::Files.find(path: @dir, name: '*.out')

    assert_includes names(result), 'linked.out'
    refute(names(result).any? { |name| name.include?('hidden.out') })
  ensure
    FileUtils.rm_rf(outside)
  end

  def test_a_directory_that_cannot_be_listed_is_skipped_and_counted
    skip 'root can list any directory' if Process.uid.zero?
    FileUtils.chmod(0o000, File.join(@dir, 'project/logs'))

    result = Handlers::Files.find(path: @dir, name: '*.out')

    assert_equal ['top.out'], names(result)
    assert_equal 1, result[:skipped]
  end

  def test_a_starting_directory_that_is_refused_is_an_error
    assert_raises(Handlers::Error) { Handlers::Files.find(path: '/etc/ood-find-does-not-exist', name: '*') }
  end

  def test_a_start_that_is_not_a_directory_is_refused
    error = assert_raises(Handlers::ValidationError) do
      Handlers::Files.find(path: File.join(@dir, 'top.out'), name: '*')
    end
    assert_equal 'path is not a directory', error.message
  end

  def test_a_pattern_with_a_slash_is_refused
    assert_raises(Handlers::ValidationError) { Handlers::Files.find(path: @dir, name: 'logs/*.out') }
    assert_raises(Handlers::ValidationError) { Handlers::Files.find(path: @dir, name: ' ') }
  end

  def test_it_stops_at_the_result_limit_and_says_so
    (Handlers::Files::FIND_MAX_RESULTS + 5).times { |i| FileUtils.touch(File.join(@dir, "many-#{i}.txt")) }

    result = Handlers::Files.find(path: @dir, name: 'many-*')

    assert_equal Handlers::Files::FIND_MAX_RESULTS, result[:matches].size
    assert result[:truncated]
    assert_equal [:matches], result[:limits]
  end

  def test_a_search_cut_short_by_depth_says_so
    deep = File.join(@dir, *Array.new(Handlers::Files::FIND_MAX_DEPTH + 1) { |i| "d#{i}" })
    FileUtils.mkdir_p(deep)
    FileUtils.touch(File.join(deep, 'deep.out'))

    result = Handlers::Files.find(path: @dir, name: '*.out')

    assert result[:truncated]
    assert_equal [:depth], result[:limits]
    refute_includes names(result), 'deep.out'
  end

  def write(rel, bytes, mtime: nil)
    path = File.join(@dir, rel)
    File.write(path, 'x' * bytes)
    File.utime(mtime, mtime, path) if mtime
    path
  end

  def test_stopping_at_the_result_limit_inside_the_last_directory_is_truncated
    only = File.join(@dir, 'only')
    FileUtils.mkdir_p(only)
    Handlers::Files::FIND_MAX_RESULTS.times { |i| FileUtils.touch(File.join(only, "m-#{i}")) }
    refute Handlers::Files.find(path: only, name: 'm-*')[:truncated], 'every match was listed'

    FileUtils.touch(File.join(only, 'm-last'))
    assert Handlers::Files.find(path: only, name: 'm-*')[:truncated], 'one match was left unlooked at'
  end

  # Exactly the limit of matches, then only files that don't match: nothing
  # was missed, so nothing is said to be.
  def test_files_left_that_cannot_match_do_not_count_as_stopping_short
    only = File.join(@dir, 'only')
    FileUtils.mkdir_p(only)
    Handlers::Files::FIND_MAX_RESULTS.times { |i| FileUtils.touch(File.join(only, "m-#{i}")) }
    ['x-1', 'x-2', 'x-3'].each { |name| FileUtils.touch(File.join(only, name)) }

    result = Handlers::Files.find(path: only, name: 'm-*')

    refute result[:truncated]
    assert_empty result[:limits]

    FileUtils.mkdir_p(File.join(only, 'zz-sub'))
    assert Handlers::Files.find(path: only, name: 'm-*')[:truncated], 'a directory left could hold matches'
  end

  def test_largest_lists_only_files_biggest_first_from_every_subdirectory
    write('project/logs/growth-13.out', 300)
    write('project/analyse.py', 50)
    write('top.out', 120)
    FileUtils.mkdir_p(File.join(@dir, 'empty.out'))

    result = Handlers::Files.find(path: @dir, name: '*', order: 'largest')
    paths = result[:matches].map { |entry| entry.path.to_s.delete_prefix("#{@dir}/") }

    assert_equal ['project/logs/growth-13.out', 'top.out', 'project/analyse.py'], paths.first(3)
    refute_includes paths, 'empty.out'
    refute_includes paths, 'project'
  end

  def test_newest_lists_files_most_recently_changed_first
    now = Time.now
    write('project/logs/fit-14.out', 1, mtime: now - 60)
    write('project/logs/growth-13.out', 1, mtime: now - 3600)
    write('top.out', 1, mtime: now - 7200)
    write('project/analyse.py', 1, mtime: now - 86_400)

    result = Handlers::Files.find(path: @dir, name: '*', order: :newest)

    assert_equal(['project/logs/fit-14.out', 'project/logs/growth-13.out', 'top.out', 'project/analyse.py'],
                 result[:matches].map { |entry| entry.path.to_s.delete_prefix("#{@dir}/") })
  end

  # An ordered search can't stop at the first matches: the biggest file may be
  # the last one it reaches.
  def test_an_ordered_search_looks_past_the_result_limit_and_keeps_the_limit
    (Handlers::Files::FIND_MAX_RESULTS * 3).times { |i| write("many-#{i}.txt", 1) }
    FileUtils.mkdir_p(File.join(@dir, 'project/deep/er'))
    write('project/deep/er/huge.dat', 5000)

    result = Handlers::Files.find(path: @dir, name: '*', order: 'largest')

    assert_equal Handlers::Files::FIND_MAX_RESULTS, result[:matches].size
    assert_equal 'huge.dat', result[:matches].first.path.basename.to_s
    # The many files, huge.dat and the four from setup.
    assert_equal (Handlers::Files::FIND_MAX_RESULTS * 3) + 5, result[:found]
    refute result[:truncated]
  end

  # Files of one size, as after an untar, come back in the same order every
  # time, however often the held matches were trimmed.
  # The search reaches the top directory's files before those in `a/`, but
  # `a/` comes first by path, so only a tie-break by path, kept through every
  # trim, lists `a/` first.
  def test_ties_are_broken_by_path
    stamp = Time.now - 60
    FileUtils.mkdir_p(File.join(@dir, 'a'))
    count = Handlers::Files::FIND_MAX_RESULTS * 3 / 2
    count.times { |i| write(format('z-%03d', i), 7, mtime: stamp) }
    count.times { |i| write(format('a/z-%03d', i), 7, mtime: stamp) }

    ['largest', 'newest'].each do |order|
      result = Handlers::Files.find(path: @dir, name: 'z-*', order: order)
      assert_equal(Array.new(Handlers::Files::FIND_MAX_RESULTS) { |i| format('a/z-%03d', i) },
                   result[:matches].map { |entry| entry.path.to_s.delete_prefix("#{@dir}/") })
    end
  end

  # A trim that kept whatever came first would drop the big file, which
  # arrives before the first trim but after a hundred others.
  def test_a_trim_keeps_the_biggest_reached_so_far
    count = Handlers::Files::FIND_MAX_RESULTS * 3
    count.times { |i| write(format('f-%03d', i), i == 150 ? 9000 : 1) }

    result = Handlers::Files.find(path: @dir, name: 'f-*', order: 'largest')

    assert_equal 'f-150', result[:matches].first.path.basename.to_s
  end

  def test_an_ordered_search_leaves_out_links_to_files
    write('top.out', 9000)
    File.symlink(File.join(@dir, 'top.out'), File.join(@dir, 'link.out'))

    result = Handlers::Files.find(path: @dir, name: '*.out', order: 'largest')

    refute_includes names(result), 'link.out'
    assert_includes names(result), 'top.out'
  end

  # `.cache` sorts before `project`, and its file is nearer the top, but the
  # user's own directories are searched first.
  def test_directories_starting_with_a_dot_are_searched_last
    FileUtils.mkdir_p(File.join(@dir, '.cache/pip'))
    FileUtils.touch(File.join(@dir, '.cache/a.out'))
    FileUtils.touch(File.join(@dir, '.cache/pip/b.out'))

    result = Handlers::Files.find(path: @dir, name: '*.out')

    assert_equal(['top.out', 'project/logs/fit-14.out', 'project/logs/growth-13.out', '.cache/a.out',
                  '.cache/pip/b.out'],
                 result[:matches].map { |entry| entry.path.to_s.delete_prefix("#{@dir}/") })
  end

  def test_a_search_works_out_where_the_denied_names_are_once
    calls = 0
    original = Handlers::Files.method(:find_alias_targets)
    Handlers::Files.stubs(:find_alias_targets).with { calls += 1 }.returns(original.call)

    Handlers::Files.list(path: @dir)
    per_listing = calls
    assert_operator per_listing, :>=, 1

    calls = 0
    Handlers::Files.find(path: @dir, name: '*.out')
    assert_operator calls, :<=, 2, 'once for reading and at most once for the rest, over four directories'

    calls = 0
    2.times { Handlers::Files.list(path: @dir) }
    assert_equal 2 * per_listing, calls, 'outside a search nothing is held'
  end

  def test_an_unknown_order_is_refused_and_an_empty_one_is_no_order
    error = assert_raises(Handlers::ValidationError) { Handlers::Files.find(path: @dir, name: '*', order: 'oldest') }
    assert_equal 'order must be largest or newest', error.message

    assert_equal ['project/logs/fit-14.out', 'project/logs/growth-13.out', 'top.out'],
                 names(Handlers::Files.find(path: @dir, name: '*.out', order: ''))
  end

  def test_it_stops_at_the_depth_limit_and_says_so
    deep = File.join(@dir, *Array.new(Handlers::Files::FIND_MAX_DEPTH + 2) { |i| "d#{i}" })
    FileUtils.mkdir_p(deep)
    FileUtils.touch(File.join(deep, 'bottom.out'))

    result = Handlers::Files.find(path: @dir, name: 'bottom.out')

    assert_empty result[:matches]
    assert result[:truncated]
  end

  def test_a_name_longer_than_255_bytes_is_refused
    error = assert_raises(Handlers::ValidationError) { Handlers::Files.find(path: @dir, name: "#{'a' * 255}b") }

    assert_includes error.message, '255'
    Handlers::Files.find(path: @dir, name: 'a' * 255)
  end

  def test_the_length_limit_counts_bytes
    assert_raises(Handlers::ValidationError) { Handlers::Files.find(path: @dir, name: "\u00e9" * 128) }
  end

  def refused_quickly(name)
    Handlers::Files.expects(:list).never
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    error = assert_raises(Handlers::ValidationError) { Handlers::Files.find(path: @dir, name: name) }

    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 0.5
    error
  end

  def test_a_name_that_expands_to_more_than_64_patterns_is_refused_before_any_directory_is_read
    error = refused_quickly("#{'{a,b}' * 7}Q")

    assert_includes error.message, 'more than 64 patterns'
  end

  def test_many_brace_groups_are_refused_quickly
    refused_quickly("#{'{a,b}' * 22}Q")
  end

  def test_four_groups_of_empty_alternatives_are_refused_quickly
    name = "#{"{#{',' * 61}}" * 4}Q"
    assert_operator name.bytesize, :<=, 255

    refused_quickly(name)
  end

  def test_four_groups_followed_by_many_stars_are_refused_quickly
    name = "#{"{#{',' * 39}}" * 4}#{'*' * 90}Q"
    assert_operator name.bytesize, :<=, 255

    refused_quickly(name)
  end

  def finishes_quickly(name)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    begin
      Handlers::Files.expand_braces(name)
    rescue Handlers::ValidationError
      nil
    end

    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 0.1, name[0, 40]
  end

  def test_unmatched_braces_mixed_with_groups_are_expanded_quickly
    finishes_quickly("#{'{' * 100}#{'{a,b}' * 6}#{'{}' * 60}")
    finishes_quickly("#{'{a,b}' * 6}#{'{}' * 60}#{'{' * 100}")
    finishes_quickly("#{'{' * 200}#{'{a,b}' * 6}")
    [[150, 35], [120, 50], [80, 70], [60, 80]].each do |open, empty|
      finishes_quickly("#{'{' * open}#{'{a,b}' * 6}#{'{}' * empty}"[0, 255])
    end
    finishes_quickly("#{'\\' * 120}#{'{a,b}' * 6}#{'{}' * 20}")
  end

  def test_a_name_with_unmatched_braces_before_groups_still_expands
    patterns = Handlers::Files.expand_braces('{{a,b}')

    assert_equal ['{a', '{b'], patterns.sort
    assert_equal ['a}b'], Handlers::Files.expand_braces('a}b')
    assert_equal ['{a,b'], Handlers::Files.expand_braces('{a,b')
  end

  def test_a_run_of_stars_stays_cheap
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    Handlers::Files.find(path: @dir, name: "#{'*' * 254}Q")

    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 0.5
  end

  def test_alternatives_nest_and_repeat_as_documented
    ['ax', 'bx', 'cx', 'dx', 'c-1', 'd-1'].each { |n| FileUtils.touch(File.join(@dir, n)) }

    assert_equal ['ax', 'bx', 'cx'], names(Handlers::Files.find(path: @dir, name: '{a,{b,c}}x'))
    assert_equal ['c-1', 'd-1'], names(Handlers::Files.find(path: @dir, name: '{c,d}-{1,1}'))
    assert_equal ['ax'], names(Handlers::Files.find(path: @dir, name: '{a}x'))
  end

  def test_escaped_braces_are_literal
    FileUtils.touch(File.join(@dir, '{a,b}'))
    FileUtils.touch(File.join(@dir, 'a'))

    assert_equal ['{a,b}'], names(Handlers::Files.find(path: @dir, name: '\\{a,b\\}'))
    assert_equal ['a'], names(Handlers::Files.find(path: @dir, name: '{a,\\,}'))
  end

  def test_an_unmatched_brace_is_literal
    FileUtils.touch(File.join(@dir, 'x{y'))

    assert_equal ['x{y'], names(Handlers::Files.find(path: @dir, name: 'x{y'))
  end

  def test_a_name_with_four_brace_groups_still_matches
    FileUtils.touch(File.join(@dir, 'abab'))

    result = Handlers::Files.find(path: @dir, name: '{a,b}{a,b}{a,b}{a,b}')

    assert_equal ['abab'], names(result)
  end
end
