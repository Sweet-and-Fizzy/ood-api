# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../../app/mcp_server'

class FileInfoTest < Minitest::Test
  include TestHelpers

  def setup
    @dir = Dir.mktmpdir('ood-file-info')
    @dir = File.realpath(@dir)
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def info(name)
    Handlers::Files.info(path: File.join(@dir, name))
  end

  def write(name, bytes, mode: 0o644)
    path = File.join(@dir, name)
    File.binwrite(path, bytes)
    File.chmod(mode, path)
    path
  end

  def test_a_text_file
    write('train.py', "print('hi')\n")
    facts = info('train.py')

    assert_equal true, facts[:exists]
    assert_equal 'file', facts[:type]
    assert_equal 12, facts[:size]
    assert_equal '0644', facts[:mode]
    assert_equal false, facts[:executable]
    assert_equal false, facts[:binary]
    assert_equal Digest::SHA256.hexdigest("print('hi')\n"), facts[:sha256]
    assert_match(/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ\z/, facts[:modified])
  end

  # read_file gives such a file back with its bad bytes replaced, so its
  # digest has to come from here.
  def test_a_binary_file_keeps_its_real_digest
    bytes = "\x89PNG\r\n\x1A\n\x00\xFF\xFE".b
    write('plot.png', bytes)
    facts = info('plot.png')

    assert_equal true, facts[:binary]
    assert_equal Digest::SHA256.hexdigest(bytes), facts[:sha256]
    assert_equal bytes.bytesize, facts[:size]
  end

  def test_invalid_utf8_without_a_nul_is_binary
    write('latin1.txt', "caf\xE9\n".b)

    assert_equal true, info('latin1.txt')[:binary]
  end

  def test_an_executable_script
    write('run.sh', "#!/bin/bash\n", mode: 0o750)
    facts = info('run.sh')

    assert_equal '0750', facts[:mode]
    assert_equal true, facts[:executable]
  end

  def test_a_file_too_big_to_digest_is_judged_from_its_start
    stub_const(:MAX_FILE_READ, 10_000) do
      write('big.txt', "#{'é' * 6000}\n")
      facts = info('big.txt')

      assert_equal false, facts[:binary], 'a sample cut inside a character is still text'
      refute facts.key?(:sha256)
      write('big.bin', "#{'a' * 8000}\xFF#{'a' * 3000}".b)
      assert_equal true, info('big.bin')[:binary]
    end
  end

  def test_a_file_that_changes_while_it_is_read_is_looked_at_again
    write('out.txt', "one\n")
    Handlers::Files.stubs(:unchanged?).returns(false).then.returns(true)

    assert_equal Digest::SHA256.hexdigest("one\n"), info('out.txt')[:sha256]
  end

  def test_a_change_is_noticed_by_identity_size_time_or_what_was_read
    path = write('out.txt', "one\n")
    before = File.stat(path)

    assert Handlers::Files.unchanged?(before, File.stat(path), 4)
    refute Handlers::Files.unchanged?(before, File.stat(path), 3), 'fewer bytes read than the file held'
    File.write(path, "one more\n")
    refute Handlers::Files.unchanged?(before, File.stat(path), nil)
  end

  def test_a_file_that_keeps_changing_is_refused
    write('out.txt', "one\n")
    Handlers::Files.stubs(:unchanged?).returns(false)

    assert_raises(Handlers::FilesystemError) { info('out.txt') }
  end

  def test_a_directory_and_a_missing_path
    Dir.mkdir(File.join(@dir, 'results'))

    assert_equal 'directory', info('results')[:type]
    refute info('results').key?(:sha256)
    assert_equal({ exists: false }, info('nothing.txt'))
  end

  def test_a_link_is_described_by_what_it_points_at
    write('real.txt', "x\n")
    File.symlink(File.join(@dir, 'real.txt'), File.join(@dir, 'link.txt'))

    assert_equal 'file', info('link.txt')[:type]
    assert_equal Digest::SHA256.hexdigest("x\n"), info('link.txt')[:sha256]
  end

  def test_a_denied_path_is_refused
    home = File.join(@dir, 'home')
    FileUtils.mkdir_p(File.join(home, '.ssh'))
    File.write(File.join(home, '.ssh', 'id_rsa'), 'secret')
    Dir.stub(:home, home) do
      assert_raises(Handlers::ForbiddenError) { Handlers::Files.info(path: File.join(home, '.ssh', 'id_rsa')) }
      assert_raises(Handlers::ForbiddenError) { Handlers::Files.info(path: File.join(home, '.ssh', 'nope')) }
    end
  end

  def test_the_tool_gives_facts_as_data_and_a_line_of_text
    path = write('train.py', "print('hi')\n")
    result = OodApi::Tools::FileInfoTool.call(server_context: nil, path: path)

    refute result.error?
    assert_equal 'file', result.structured_content[:type]
    assert_equal "#{path}: text file, 12 bytes, mode 0644, changed #{result.structured_content[:modified]}.",
                 result.content.first[:text]
  end

  def test_the_route
    path = write('train.py', "print('hi')\n")
    get "/api/v1/files/info?path=#{CGI.escape(path)}"

    assert last_response.ok?, last_response.body
    assert_equal 12, JSON.parse(last_response.body).dig('data', 'size')
  end

  def test_it_goes_with_reading_where_downloads_are_off
    OodApi::SiteConfig.stubs(:files_app_installed?).returns(true)
    OodApi::SiteConfig.stubs(:dashboard_switch?).returns(true)
    OodApi::SiteConfig.stubs(:dashboard_switch?).with(:download_enabled).returns(false)

    [:rest, :mcp, :local].each do |surface|
      refute OodApi::Capabilities.enabled?('file_info', surface)
      refute OodApi::Capabilities.enabled?('read_file', surface)
    end
  end

  def stub_const(name, value)
    old = Handlers::Files.const_get(name)
    Handlers::Files.send(:remove_const, name)
    Handlers::Files.const_set(name, value)
    yield
  ensure
    Handlers::Files.send(:remove_const, name)
    Handlers::Files.const_set(name, old)
  end
end
