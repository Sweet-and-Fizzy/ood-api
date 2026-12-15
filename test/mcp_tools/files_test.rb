# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../../app/mcp_tools/files'
require 'tmpdir'

class ListFilesToolTest < Minitest::Test
  include OodApi::Tools

  def setup
    @tmpdir = Dir.mktmpdir('mcp_files_test')
    FileUtils.touch(File.join(@tmpdir, 'a.txt'))
    FileUtils.touch(File.join(@tmpdir, 'b.txt'))
    FileUtils.mkdir(File.join(@tmpdir, 'subdir'))
  end

  def teardown
    FileUtils.rm_rf(@tmpdir)
  end

  def test_lists_directory
    result = ListFilesTool.call(server_context: nil, path: @tmpdir)
    content = result.to_h
    refute content[:isError]
    text = content[:content].first[:text]
    assert_includes text, 'a.txt'
    assert_includes text, 'b.txt'
    assert_includes text, 'subdir'
  end

  def test_a_listing_gives_each_files_size_and_when_it_changed_with_its_zone
    File.write(File.join(@tmpdir, 'a.txt'), 'x' * 2048)
    File.utime(Time.utc(2026, 3, 4, 5, 6), Time.utc(2026, 3, 4, 5, 6), File.join(@tmpdir, 'a.txt'))

    text = ListFilesTool.call(server_context: nil, path: @tmpdir).to_h[:content].first[:text]

    stamp = Time.utc(2026, 3, 4, 5, 6).localtime.strftime('%Y-%m-%d %H:%M %z')
    assert_match(/ [+-]\d{4}\z/, stamp)
    assert_match(/^  file\s+2\.0 KB  #{Regexp.escape(stamp)}  a\.txt$/, text)
    assert_match(/^  file\s+0 B  .*  b\.txt$/, text)
    assert_match(/^  dir   subdir$/, text)
  end

  def test_one_file_gives_its_size_and_when_it_changed
    File.write(File.join(@tmpdir, 'a.txt'), 'x' * 10)

    text = ListFilesTool.call(server_context: nil, path: File.join(@tmpdir, 'a.txt')).to_h[:content].first[:text]

    assert_includes text, 'Size: 10 B'
    assert_match(/^Modified: \d{4}-\d{2}-\d{2} \d{2}:\d{2} [+-]\d{4}$/, text)
  end

  def test_sizes_are_in_binary_units
    assert_equal(['unknown', '0 B', '1023 B', '1.0 KB', '1.0 MB', '1.5 MB', '2.0 TB'],
                 [nil, 0, 1023, 1024, 1_048_575, 1.5 * (1024**2), 2 * (1024**4)].map { |n| McpText.size(n&.to_i) })
  end

  def test_error_on_missing_path
    result = ListFilesTool.call(server_context: nil, path: File.join(@tmpdir, 'nope'))
    content = result.to_h
    assert content[:isError]
    assert_includes content[:content].first[:text], 'not found'
  end
end

class ReadFileToolTest < Minitest::Test
  include OodApi::Tools

  def setup
    @tmpdir = Dir.mktmpdir('mcp_files_test')
    @file = File.join(@tmpdir, 'hello.txt')
    File.write(@file, 'Hello, world!')
  end

  def teardown
    FileUtils.rm_rf(@tmpdir)
  end

  def test_reads_file
    result = ReadFileTool.call(server_context: nil, path: @file)
    content = result.to_h
    refute content[:isError]
    assert_equal 'Hello, world!', content[:content].first[:text]
  end

  def test_error_on_missing_file
    result = ReadFileTool.call(server_context: nil, path: File.join(@tmpdir, 'nope.txt'))
    content = result.to_h
    assert content[:isError]
    assert_includes content[:content].first[:text], 'not found'
  end
end

class WriteFileToolTest < Minitest::Test
  include OodApi::Tools

  def setup
    @tmpdir = Dir.mktmpdir('mcp_files_test')
  end

  def teardown
    FileUtils.rm_rf(@tmpdir)
  end

  def test_writes_file
    path = File.join(@tmpdir, 'out.txt')
    result = WriteFileTool.call(server_context: nil, path: path, content: 'test content')
    content = result.to_h
    refute content[:isError]
    assert_includes content[:content].first[:text], 'File written'
    assert_equal 'test content', File.read(path)
  end

  def test_error_on_forbidden_path
    result = WriteFileTool.call(server_context: nil, path: '/etc/test-file.txt', content: 'bad')
    content = result.to_h
    assert content[:isError]
  end
end

class ReadFileToolMaxSizeTest < Minitest::Test
  include OodApi::Tools

  def setup
    @test_dir = Dir.mktmpdir('mcp_files_test')
  end

  def teardown
    FileUtils.rm_rf(@test_dir)
  end

  def test_read_file_with_max_size
    File.write(File.join(@test_dir, 'big.txt'), 'a' * 1000)
    result = ReadFileTool.call(path: File.join(@test_dir, 'big.txt'), max_size: 50, server_context: nil)
    refute result.to_h[:isError]
    assert_equal 50, result.to_h[:content].first[:text].bytesize
  end
end

class WriteFileToolAppendTest < Minitest::Test
  include OodApi::Tools

  def setup
    @test_dir = Dir.mktmpdir('mcp_files_test')
  end

  def teardown
    FileUtils.rm_rf(@test_dir)
  end

  def test_write_file_append
    path = File.join(@test_dir, 'appendable.txt')
    File.write(path, 'first')
    result = WriteFileTool.call(path: path, content: ' second', append: true, server_context: nil)
    refute result.to_h[:isError]
    assert_equal 'first second', File.read(path)
  end
end

class CreateDirectoryToolTest < Minitest::Test
  include OodApi::Tools

  def setup
    @tmpdir = Dir.mktmpdir('mcp_files_test')
  end

  def teardown
    FileUtils.rm_rf(@tmpdir)
  end

  def test_creates_directory
    path = File.join(@tmpdir, 'newdir')
    result = CreateDirectoryTool.call(server_context: nil, path: path)
    content = result.to_h
    refute content[:isError]
    assert_includes content[:content].first[:text], 'Directory created'
    assert File.directory?(path)
  end

  def test_error_on_existing_path
    result = CreateDirectoryTool.call(server_context: nil, path: @tmpdir)
    content = result.to_h
    assert content[:isError]
    assert_includes content[:content].first[:text], 'already exists'
  end
end

class DeleteFileToolTest < Minitest::Test
  include OodApi::Tools

  def setup
    @tmpdir = Dir.mktmpdir('mcp_files_test')
  end

  def teardown
    FileUtils.rm_rf(@tmpdir)
  end

  def test_deletes_file
    path = File.join(@tmpdir, 'delete_me.txt')
    File.write(path, 'bye')
    result = DeleteFileTool.call(server_context: nil, path: path)
    content = result.to_h
    refute content[:isError]
    assert_includes content[:content].first[:text], 'Deleted'
    refute File.exist?(path)
  end

  def test_error_on_missing_file
    result = DeleteFileTool.call(server_context: nil, path: File.join(@tmpdir, 'nope'))
    content = result.to_h
    assert content[:isError]
    assert_includes content[:content].first[:text], 'not found'
  end

  # The PUN starts with no LANG, so Encoding.default_external is US-ASCII and
  # File.read tags contents US-ASCII. A single accented byte then makes the
  # string invalid, to_json raises, and the transport turns that into a bare
  # HTTP 500 with no JSON-RPC envelope — on a file write_file had just created.
  def test_read_file_handles_non_ascii_content_tagged_us_ascii
    content = (+"caf\xC3\xA9 25\xC2\xB0C").force_encoding('US-ASCII')
    Handlers::Files.stubs(:read).returns(content)

    result = ReadFileTool.call(server_context: nil, path: '/tmp/x.txt').to_h
    refute result[:isError]
    text = result[:content].first[:text]
    assert_equal Encoding::UTF_8, text.encoding
    assert text.valid_encoding?, 'response text must be serialisable to JSON'
    assert_includes text, 'caf'
    JSON.generate(result) # must not raise
  end

  def test_read_file_scrubs_undecodable_bytes
    Handlers::Files.stubs(:read).returns((+"ok\xFFbytes").force_encoding('UTF-8'))

    result = ReadFileTool.call(server_context: nil, path: '/tmp/x.bin').to_h
    refute result[:isError]
    assert result[:content].first[:text].valid_encoding?
    JSON.generate(result) # must not raise
  end

  # A null byte reaches File.expand_path and raises ArgumentError, which
  # escaped the tool and crashed the protocol with -32603 instead of returning
  # a tool error. REST returns 400 for the same input.
  def test_file_tools_return_a_tool_error_for_a_null_byte_in_path
    path = "/tmp/x\0.txt"

    [[ReadFileTool, {}], [ListFilesTool, {}], [DeleteFileTool, {}],
     [CreateDirectoryTool, {}], [WriteFileTool, { content: 'x' }]].each do |tool, extra|
      result = tool.call(server_context: nil, path: path, **extra).to_h
      assert result[:isError], "#{tool} should return a tool error, not raise"
      assert_match(/null byte|Invalid path/, result[:content].first[:text])
    end
  end

  # Files.mkdir and .delete raise StorageError, but the tools did not rescue it.
  def test_create_directory_reports_a_full_disk_as_a_tool_error
    Handlers::Files.stubs(:mkdir).raises(Handlers::StorageError, 'No space left on device')

    result = CreateDirectoryTool.call(server_context: nil, path: '/tmp/d').to_h
    assert result[:isError]
    assert_includes result[:content].first[:text], 'No space left'
  end
end

class FindFilesToolNoteTest < Minitest::Test
  include OodApi::Tools

  def test_a_truncated_search_says_what_would_show_more
    Handlers::Files.stubs(:find).returns({ matches: [], found: 0, truncated: true, skipped: 0 })

    text = FindFilesTool.call(server_context: nil, path: '/tmp', name: '*.out').to_h[:content].first[:text]

    assert_includes text, 'The search stopped at its limit. A narrower directory would show more.'
    refute_match(/search a narrower/, text)
  end

  def test_a_name_over_the_limits_is_a_tool_error_and_reads_nothing
    Handlers::Files.expects(:list).never

    ['a' * 256, "#{'{a,b}' * 7}Q"].each do |name|
      result = FindFilesTool.call(server_context: nil, path: '/tmp', name: name).to_h

      assert result[:isError]
      assert_match(/255 bytes|more than 64 patterns/, result[:content].first[:text])
    end
  end

  def test_a_start_that_is_not_a_directory_is_a_tool_error
    file = File.join(Dir.tmpdir, "ood-find-file-#{SecureRandom.hex(4)}.out")
    File.write(file, 'x')

    result = FindFilesTool.call(server_context: nil, path: file, name: '*').to_h

    assert result[:isError]
    assert_equal 'path is not a directory', result[:content].first[:text]
  ensure
    FileUtils.rm_f(file)
  end

  def test_an_ordered_search_says_its_order_and_gives_sizes
    dir = Dir.mktmpdir('mcp_find_order')
    File.write(File.join(dir, 'small.out'), 'x')
    FileUtils.mkdir(File.join(dir, 'logs'))
    File.write(File.join(dir, 'logs', 'big.out'), 'x' * 4096)

    text = FindFilesTool.call(server_context: nil, path: dir, name: '*.out',
                              order: 'largest').to_h[:content].first[:text]

    lines = text.lines.map(&:chomp)
    assert_equal "Found 2 match(es) for *.out under #{dir}, biggest first", lines[0]
    assert_match(%r{^  file\s+4\.0 KB  .*  #{Regexp.escape(dir)}/logs/big\.out$}, lines[1])
    assert_match(%r{^  file\s+1 B  .*  #{Regexp.escape(dir)}/small\.out$}, lines[2])
  ensure
    FileUtils.rm_rf(dir)
  end

  def test_an_ordered_search_says_how_many_matched_and_that_a_cut_short_one_may_miss_files
    Handlers::Files.stubs(:find).returns({ matches: [], found: 300, truncated: true, skipped: 0 })

    text = FindFilesTool.call(server_context: nil, path: '/tmp', name: '*',
                              order: 'largest').to_h[:content].first[:text]

    first = text.lines.first
    assert_includes first, 'Found at least 300 match(es) for * under /tmp, biggest first; the first 0 are shown. '
    assert_includes first, 'Bigger or newer files may be in what it did not reach'
  end

  # A search cut short by depth says so, rather than blaming the directory
  # limit and pointing at hidden directories it did search.
  def test_a_cut_short_search_names_the_limit_it_hit
    Handlers::Files.stubs(:find).returns({ matches: [], found: 41, truncated: true, limits: [:depth], skipped: 0 })

    text = FindFilesTool.call(server_context: nil, path: '/tmp', name: '*',
                              order: 'largest').to_h[:content].first[:text]

    assert_includes text, 'Directories more than 8 levels below the start were not searched.'
    refute_includes text, 'start with a dot'

    Handlers::Files.stubs(:find).returns({ matches: [], found: 7, truncated: true, limits: [:directories], skipped: 0 })
    text = FindFilesTool.call(server_context: nil, path: '/tmp', name: '*').to_h[:content].first[:text]

    assert_includes text, 'The search stopped after 500 directories; directories whose names start with a dot ' \
                          'are searched last. A narrower directory would show more.'
  end

  def test_an_unknown_order_is_a_tool_error
    result = FindFilesTool.call(server_context: nil, path: Dir.tmpdir, name: '*', order: 'oldest').to_h

    assert result[:isError]
    assert_equal 'order must be largest or newest', result[:content].first[:text]
  end
end
