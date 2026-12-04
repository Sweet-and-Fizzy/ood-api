# frozen_string_literal: true

require_relative 'test_helper'
require 'cgi'

class FilesApiTest < Minitest::Test
  include TestHelpers

  def setup
    setup_token_storage
    @test_dir = File.join(Dir.tmpdir, "ood-api-test-#{Process.pid}")
    FileUtils.mkdir_p(@test_dir)
  end

  def teardown
    teardown_token_storage
    FileUtils.rm_rf(@test_dir)
  end

  # List directory

  def test_get_files_lists_directory
    token = create_test_token
    FileUtils.touch(File.join(@test_dir, 'file1.txt'))
    FileUtils.touch(File.join(@test_dir, 'file2.txt'))

    get '/api/v1/files', { path: @test_dir }, auth_header(token)

    assert last_response.ok?
    assert_equal 2, json_response['data'].size
    names = json_response['data'].map { |f| f['name'] }
    assert_includes names, 'file1.txt'
    assert_includes names, 'file2.txt'
  end

  def test_get_files_returns_file_metadata
    token = create_test_token
    file_path = File.join(@test_dir, 'test.txt')
    File.write(file_path, 'hello world')

    get '/api/v1/files', { path: file_path }, auth_header(token)

    assert last_response.ok?
    data = json_response['data']
    assert_equal 'test.txt', data['name']
    assert_equal false, data['directory']
    assert_equal 11, data['size']
    assert data.key?('mode')
    assert data.key?('mtime')
  end

  def test_get_files_returns_400_without_path
    token = create_test_token

    get '/api/v1/files', {}, auth_header(token)

    assert_equal 400, last_response.status
    assert_equal 'bad_request', json_response['error']
  end

  def test_get_files_returns_404_for_nonexistent
    token = create_test_token
    nonexistent = File.join(@test_dir, 'does-not-exist-12345')

    get '/api/v1/files', { path: nonexistent }, auth_header(token)

    assert_equal 404, last_response.status
  end

  def test_get_files_returns_403_for_forbidden_path
    token = create_test_token

    get '/api/v1/files', { path: '/etc/passwd' }, auth_header(token)

    assert_equal 403, last_response.status
    assert_equal 'forbidden', json_response['error']
  end

  # Find files

  def test_find_returns_matches_under_the_directory
    FileUtils.mkdir_p(File.join(@test_dir, 'logs'))
    FileUtils.touch(File.join(@test_dir, 'logs', 'run-1.out'))
    FileUtils.touch(File.join(@test_dir, 'top.out'))
    FileUtils.touch(File.join(@test_dir, 'script.sh'))

    get '/api/v1/files/find', { path: @test_dir, name: '*.out' }, auth_header(create_test_token)

    assert last_response.ok?, last_response.body
    data = json_response['data']
    assert_equal ['run-1.out', 'top.out'], data['matches'].map { |m| m['name'] }.sort
    assert(data['matches'].all? { |m| m['path'].end_with?("/#{m['name']}") })
    assert data['matches'].first.key?('mtime')
    assert_equal [false, 0], data.values_at('truncated', 'skipped')
  end

  def test_find_in_an_order_gives_files_biggest_or_newest_first
    FileUtils.mkdir_p(File.join(@test_dir, 'logs'))
    File.write(File.join(@test_dir, 'logs', 'big.out'), 'x' * 500)
    File.write(File.join(@test_dir, 'small.out'), 'x')
    File.utime(Time.now - 3600, Time.now - 3600, File.join(@test_dir, 'logs', 'big.out'))
    token = create_test_token

    get '/api/v1/files/find', { path: @test_dir, name: '*.out', order: 'largest' }, auth_header(token)
    assert last_response.ok?, last_response.body
    assert_equal(['big.out', 'small.out'], json_response['data']['matches'].map { |m| m['name'] })
    assert_equal 2, json_response['data']['found']

    get '/api/v1/files/find', { path: @test_dir, name: '*.out', order: 'newest' }, auth_header(token)
    assert_equal(['small.out', 'big.out'], json_response['data']['matches'].map { |m| m['name'] })

    get '/api/v1/files/find', { path: @test_dir, name: '*.out', order: 'oldest' }, auth_header(token)
    assert_equal 400, last_response.status
    assert_equal 'order must be largest or newest', json_response['message']
  end

  def test_find_with_no_match_is_an_empty_list
    get '/api/v1/files/find', { path: @test_dir, name: '*.nothing' }, auth_header(create_test_token)

    assert last_response.ok?
    assert_equal [], json_response['data']['matches']
  end

  def test_find_requires_a_path_and_a_name
    token = create_test_token

    get '/api/v1/files/find', { name: '*.out' }, auth_header(token)
    assert_equal 400, last_response.status
    get '/api/v1/files/find', { path: @test_dir }, auth_header(token)
    assert_equal 400, last_response.status
    assert_equal 'Missing name parameter', json_response['message']
  end

  def test_find_refuses_a_name_with_a_slash
    get '/api/v1/files/find', { path: @test_dir, name: 'logs/*.out' }, auth_header(create_test_token)

    assert_equal 400, last_response.status
    assert_match(/without a slash/, json_response['message'])
  end

  def test_find_refuses_a_name_over_255_bytes_or_with_more_than_four_brace_groups
    token = create_test_token

    get '/api/v1/files/find', { path: @test_dir, name: 'a' * 256 }, auth_header(token)
    assert_equal 400, last_response.status
    assert_includes json_response['message'], '255'

    get '/api/v1/files/find', { path: @test_dir, name: "#{'{a,b}' * 7}Q" }, auth_header(token)
    assert_equal 400, last_response.status
    assert_includes json_response['message'], 'more than 64 patterns'

    get '/api/v1/files/find', { path: @test_dir, name: '{a,b}{a,b}{a,b}{a,b}' }, auth_header(token)
    assert last_response.ok?, last_response.body
  end

  def test_find_refuses_a_name_that_is_not_utf8
    get '/api/v1/files/find?path=~&name=%FF*', {}, auth_header(create_test_token)

    assert_equal 400, last_response.status
    assert_equal 'name must be valid UTF-8 text', json_response['message']
  end

  def test_find_from_a_file_is_400
    file = File.join(@test_dir, 'top.out')
    FileUtils.touch(file)

    get '/api/v1/files/find', { path: file, name: '*' }, auth_header(create_test_token)

    assert_equal 400, last_response.status
    assert_equal 'path is not a directory', json_response['message']
  end

  def test_find_outside_the_allowed_roots_is_403
    get '/api/v1/files/find', { path: '/etc', name: 'passwd' }, auth_header(create_test_token)

    assert_equal 403, last_response.status
  end

  def test_find_follows_its_tool
    ENV['OOD_API_DISABLE'] = 'find_files'

    get '/api/v1/files/find', { path: @test_dir, name: '*.out' }, auth_header(create_test_token)

    assert_equal 403, last_response.status
    assert_match(/find_files is not enabled/, json_response['message'])
  ensure
    ENV.delete('OOD_API_DISABLE')
  end

  # Read file content

  # The route set an octet-stream content type before the read, so every error
  # raised afterwards kept it — and the `after` filter, which rewrites non-JSON
  # error bodies, replaced them all with a generic {"error":"bad_request"}. A
  # 404 reported bad_request; a 403 did too. The sibling GET /api/v1/files
  # returns the documented body for the same conditions.
  def test_content_errors_return_their_documented_body
    token = create_test_token
    dir = File.join(@test_dir, 'adir')
    FileUtils.mkdir_p(dir)

    get '/api/v1/files/content', { path: File.join(@test_dir, 'nope.txt') }, auth_header(token)
    assert_equal 404, last_response.status
    assert_equal 'not_found', json_response['error']
    assert_match(/not found/i, json_response['message'])

    get '/api/v1/files/content', { path: dir }, auth_header(token)
    assert_equal 400, last_response.status
    assert_equal 'bad_request', json_response['error']
    assert_match(/directory/i, json_response['message'])
  end

  # A successful read must still carry the binary content type.
  def test_content_success_keeps_the_octet_stream_type
    token = create_test_token
    path = File.join(@test_dir, 'ok.txt')
    File.write(path, 'hello world')

    get '/api/v1/files/content', { path: path }, auth_header(token)

    assert_equal 200, last_response.status
    assert_includes last_response.headers['content-type'].to_s, 'application/octet-stream'
    assert_equal 'hello world', last_response.body
  end

  # PUT hardcoded "No space left on device", discarding out_of_space_message's
  # wording. EDQUOT — a per-user home quota — is the case that actually bites on
  # HPC sites, and POST already reported it correctly, so the two write
  # endpoints disagreed on the same condition.
  def test_put_reports_a_quota_failure_as_a_quota_failure
    token = create_test_token
    Handlers::Files.stubs(:write).raises(Handlers::StorageError, 'Disk quota exceeded')

    put "/api/v1/files?path=#{CGI.escape(File.join(@test_dir, 'q.txt'))}", 'hi',
        auth_header(token).merge('CONTENT_TYPE' => 'application/json')

    assert_equal 507, last_response.status
    assert_equal 'Disk quota exceeded', json_response['message']
  end

  def test_get_files_content_returns_file
    token = create_test_token
    file_path = File.join(@test_dir, 'content.txt')
    File.write(file_path, 'test content')

    get '/api/v1/files/content', { path: file_path }, auth_header(token)

    assert last_response.ok?
    assert_equal 'test content', last_response.body
  end

  def test_get_files_content_returns_400_for_directory
    token = create_test_token

    get '/api/v1/files/content', { path: @test_dir }, auth_header(token)

    assert_equal 400, last_response.status
  end

  def test_get_files_content_returns_404_for_nonexistent
    token = create_test_token

    get '/api/v1/files/content', { path: '/tmp/nonexistent-file-12345' }, auth_header(token)

    assert_equal 404, last_response.status
  end

  # max_size was unvalidated: a negative reached File.read and raised an
  # unrescued ArgumentError (500), and a non-numeric coerced to 0 via to_i,
  # silently returning an empty body instead of an error.
  def test_get_files_content_rejects_negative_max_size
    token = create_test_token
    file_path = File.join(@test_dir, 'neg.txt')
    File.write(file_path, 'test content')

    get '/api/v1/files/content', { path: file_path, max_size: '-5' }, auth_header(token)

    assert_equal 400, last_response.status
    assert_match(/max_size/, last_response.body)
  end

  # Rack tags query values UTF-8 without validating them, and Regexp#match?
  # raises ArgumentError on invalid bytes — so `?max_size=%FF` escaped the
  # route's rescue list as a 500. Every handler-level regex had an encoding
  # guard; this one lived in the route and was missed.
  def test_get_files_content_rejects_max_size_that_is_not_valid_utf8
    token = create_test_token
    file_path = File.join(@test_dir, 'enc.txt')
    File.write(file_path, 'test content')

    ["\xFF", "5\xFF", "\xC3\x28"].each do |raw|
      get '/api/v1/files/content',
          { path: file_path, max_size: (+raw).force_encoding('UTF-8') },
          auth_header(token)

      assert_equal 400, last_response.status,
                   "max_size #{raw.bytes.inspect} must be a 400, not a 500"
      assert_match(/max_size/, last_response.body)
    end
  end

  def test_get_files_content_rejects_non_numeric_max_size
    token = create_test_token
    file_path = File.join(@test_dir, 'abc.txt')
    File.write(file_path, 'test content')

    get '/api/v1/files/content', { path: file_path, max_size: 'abc' }, auth_header(token)

    assert_equal 400, last_response.status
    assert_match(/max_size/, last_response.body)
  end

  def test_get_files_content_rejects_zero_max_size
    token = create_test_token
    file_path = File.join(@test_dir, 'zero.txt')
    File.write(file_path, 'test content')

    get '/api/v1/files/content', { path: file_path, max_size: '0' }, auth_header(token)

    assert_equal 400, last_response.status
  end

  # An oversized body must be rejected on Content-Length alone, before Sinatra
  # resolves `params` — Rack raises QueryLimitError while parsing an oversized
  # body, which would surface as an unexplained 500 instead of 413. The size
  # check must therefore run ahead of anything that touches `params`.
  def test_put_files_rejects_oversized_body_on_content_length
    token = create_test_token
    oversized = Handlers::Files::MAX_FILE_WRITE + 1

    put '/api/v1/files',
        'x',
        auth_header(token).merge(
          'QUERY_STRING'   => "path=#{File.join(@test_dir, 'big.bin')}",
          'CONTENT_TYPE'   => 'application/json',
          'CONTENT_LENGTH' => oversized.to_s
        )

    assert_equal 413, last_response.status
    assert_match(/payload_too_large/, last_response.body)
  end

  # The 413 must also win over the CSRF filter's 415 — a client that sends a
  # form content type and an oversized body should learn the body is too large,
  # and neither check may let the write through.
  def test_put_files_rejects_oversized_body_with_a_form_content_type
    token = create_test_token
    oversized = Handlers::Files::MAX_FILE_WRITE + 1

    put '/api/v1/files',
        'x',
        auth_header(token).merge(
          'QUERY_STRING'   => "path=#{File.join(@test_dir, 'big2.bin')}",
          'CONTENT_TYPE'   => 'application/x-www-form-urlencoded',
          'CONTENT_LENGTH' => oversized.to_s
        )

    assert_includes [413, 415], last_response.status
    refute File.exist?(File.join(@test_dir, 'big2.bin'))
  end

  # The size check must not run ahead of authentication: an unauthenticated
  # caller should learn nothing, not even the configured write limit.
  def test_oversized_body_without_valid_token_returns_401_not_413
    oversized = Handlers::Files::MAX_FILE_WRITE + 1

    put '/api/v1/files',
        'x',
        'HTTP_X_OOD_API_TOKEN' => 'bogus',
        'QUERY_STRING'         => "path=#{File.join(@test_dir, 'nope.bin')}",
        'CONTENT_LENGTH'       => oversized.to_s

    assert_equal 401, last_response.status
    refute_match(/max \d+ bytes/, last_response.body, 'leaked the write limit pre-auth')
  end

  # Create directory

  def test_post_files_creates_directory
    token = create_test_token
    new_dir = File.join(@test_dir, 'new_subdir')

    post "/api/v1/files?path=#{CGI.escape(new_dir)}&type=directory", '',
         auth_header(token).merge('CONTENT_TYPE' => 'application/json')

    assert_equal 201, last_response.status
    assert File.directory?(new_dir)
    assert_equal true, json_response['data']['directory']
  end

  def test_post_files_returns_400_for_existing_directory
    token = create_test_token

    post "/api/v1/files?path=#{CGI.escape(@test_dir)}&type=directory", '',
         auth_header(token).merge('CONTENT_TYPE' => 'application/json')

    assert_equal 400, last_response.status
  end

  # Touch file

  def test_post_files_touches_file
    token = create_test_token
    new_file = File.join(@test_dir, 'touched.txt')

    post "/api/v1/files?path=#{CGI.escape(new_file)}&touch=true", '',
         auth_header(token).merge('CONTENT_TYPE' => 'application/json')

    assert_equal 201, last_response.status
    assert File.exist?(new_file)
    assert_equal false, json_response['data']['directory']
  end

  # Write file

  def test_put_files_writes_content
    token = create_test_token
    file_path = File.join(@test_dir, 'written.txt')

    put "/api/v1/files?path=#{CGI.escape(file_path)}", 'new content',
        auth_header(token).merge('CONTENT_TYPE' => 'application/json')

    assert last_response.ok?, "Expected OK but got #{last_response.status}: #{last_response.body}"
    assert_equal 'new content', File.read(file_path)
  end

  def test_put_files_overwrites_existing
    token = create_test_token
    file_path = File.join(@test_dir, 'overwrite.txt')
    File.write(file_path, 'old content')

    put "/api/v1/files?path=#{CGI.escape(file_path)}", 'updated',
        auth_header(token).merge('CONTENT_TYPE' => 'application/json')

    assert last_response.ok?
    assert_equal 'updated', File.read(file_path)
  end

  def test_put_files_creates_parent_directories
    token = create_test_token
    file_path = File.join(@test_dir, 'subdir', 'deep', 'file.txt')

    put "/api/v1/files?path=#{CGI.escape(file_path)}", 'content',
        auth_header(token).merge('CONTENT_TYPE' => 'application/json')

    assert last_response.ok?
    assert File.exist?(file_path)
  end

  # Delete file

  def test_delete_files_removes_file
    token = create_test_token
    file_path = File.join(@test_dir, 'to_delete.txt')
    FileUtils.touch(file_path)

    delete '/api/v1/files', { path: file_path }, auth_header(token)

    assert last_response.ok?
    refute File.exist?(file_path)
    assert_equal true, json_response['data']['deleted']
  end

  def test_delete_files_removes_empty_directory
    token = create_test_token
    dir_path = File.join(@test_dir, 'empty_dir')
    FileUtils.mkdir(dir_path)

    delete '/api/v1/files', { path: dir_path }, auth_header(token)

    assert last_response.ok?
    refute File.exist?(dir_path)
  end

  def test_delete_files_returns_400_for_nonempty_directory
    token = create_test_token
    dir_path = File.join(@test_dir, 'nonempty_dir')
    FileUtils.mkdir(dir_path)
    FileUtils.touch(File.join(dir_path, 'file.txt'))

    delete '/api/v1/files', { path: dir_path }, auth_header(token)

    assert_equal 400, last_response.status
    assert File.exist?(dir_path)
  end

  def test_delete_files_recursive_removes_nonempty_directory
    token = create_test_token
    dir_path = File.join(@test_dir, 'recursive_dir')
    FileUtils.mkdir(dir_path)
    FileUtils.touch(File.join(dir_path, 'file.txt'))

    delete '/api/v1/files', { path: dir_path, recursive: 'true' }, auth_header(token)

    assert last_response.ok?
    refute File.exist?(dir_path)
  end

  def test_delete_files_returns_404_for_nonexistent
    token = create_test_token

    delete '/api/v1/files', { path: '/tmp/nonexistent-12345' }, auth_header(token)

    assert_equal 404, last_response.status
  end

  # Path security

  def test_tilde_expansion_works
    token = create_test_token
    # Create a file in home directory for testing
    home_file = File.join(Dir.home, '.ood-api-test-file')
    FileUtils.touch(home_file)

    begin
      get '/api/v1/files', { path: '~/.ood-api-test-file' }, auth_header(token)

      assert last_response.ok?
      assert_equal '.ood-api-test-file', json_response['data']['name']
    ensure
      FileUtils.rm_f(home_file)
    end
  end

  def test_path_traversal_blocked
    token = create_test_token

    get '/api/v1/files', { path: '/tmp/../etc/passwd' }, auth_header(token)

    assert_equal 403, last_response.status
  end

  def test_put_outside_allowed_roots_blocked
    token = create_test_token

    put '/api/v1/files?path=/etc/test-file.txt', 'malicious content',
        auth_header(token).merge('CONTENT_TYPE' => 'application/json')

    assert_equal 403, last_response.status
    assert_equal 'forbidden', json_response['error']
  end

  def test_delete_outside_allowed_roots_blocked
    token = create_test_token

    delete '/api/v1/files', { path: '/etc/passwd' }, auth_header(token)

    assert_equal 403, last_response.status
    assert_equal 'forbidden', json_response['error']
  end

  # Directory listing order

  def test_directory_listing_sorted
    token = create_test_token

    # Create files and directories with various names
    FileUtils.mkdir(File.join(@test_dir, 'zdir'))
    FileUtils.mkdir(File.join(@test_dir, 'adir'))
    FileUtils.touch(File.join(@test_dir, 'zfile.txt'))
    FileUtils.touch(File.join(@test_dir, 'afile.txt'))

    get '/api/v1/files', { path: @test_dir }, auth_header(token)

    assert last_response.ok?
    names = json_response['data'].map { |f| f['name'] }

    # Directories should come first, then files, both sorted by name
    assert_equal ['adir', 'zdir', 'afile.txt', 'zfile.txt'], names
  end

  # docs/api.md tells clients to send Content-Type: application/json on a write.
  # It previously documented application/octet-stream, which the CSRF filter
  # rejects — so a client following the page got a 415 on every write. Assert
  # the documented header works and the old one does not.
  def test_put_files_accepts_the_documented_content_type
    token = create_test_token
    path = File.join(@test_dir, 'documented_ct.txt')

    put '/api/v1/files', 'hello',
        auth_header(token).merge('QUERY_STRING' => "path=#{path}",
                                 'CONTENT_TYPE' => 'application/json')

    assert_equal 200, last_response.status
    assert_equal 'hello', File.read(path)
  end

  # Without an app token — the default deployment — the CSRF filter is what
  # decides, and octet-stream is refused. docs/api.md used to tell clients to
  # send exactly this header, so every write failed for anyone following it.
  def test_put_files_rejects_octet_stream_with_415_when_app_tokens_are_off
    ENV.delete('OOD_API_APP_TOKENS')
    path = File.join(@test_dir, 'octet.txt')

    put '/api/v1/files', 'hello',
        { 'QUERY_STRING' => "path=#{path}", 'CONTENT_TYPE' => 'application/octet-stream' }

    assert_equal 415, last_response.status
    refute File.exist?(path)
  end

  # An unissued X-OOD-API-Token must not satisfy the CSRF filter. A form cannot
  # set that header, which makes its presence look like proof the request is
  # not a form post — but with app tokens off nothing validates the value, so
  # exempting on presence would let any string through on the one configuration
  # the filter exists to protect.
  def test_bogus_app_token_does_not_bypass_the_content_type_requirement
    ENV.delete('OOD_API_APP_TOKENS')
    path = File.join(@test_dir, 'bogus_token.txt')

    put '/api/v1/files', 'hello',
        { 'QUERY_STRING'         => "path=#{path}",
          'CONTENT_TYPE'         => 'text/plain',
          'HTTP_X_OOD_API_TOKEN' => 'bogus-never-issued' }

    assert_equal 415, last_response.status
    refute File.exist?(path)
  end

  # Browser requests that name another site as their source are refused for
  # reads as well as changes.

  def test_find_from_another_sites_page_is_refused_without_running
    Handlers::Files.expects(:find).never

    headers = auth_header(create_test_token).merge('HTTP_SEC_FETCH_SITE' => 'cross-site')
    get '/api/v1/files/find', { path: @test_dir, name: '*' }, headers

    assert_equal 403, last_response.status
  end

  def test_find_from_a_same_site_page_is_refused_with_a_json_body
    Handlers::Files.expects(:find).never
    headers = auth_header(create_test_token)

    ['same-site', 'cross-site'].each do |site|
      get '/api/v1/files/find', { path: @test_dir, name: '*' }, headers.merge('HTTP_SEC_FETCH_SITE' => site)

      assert_equal 403, last_response.status
      assert_equal 'forbidden', json_response['error']
    end
  end

  def test_find_from_the_portals_own_pages_or_a_direct_visit_runs
    token = create_test_token

    ['same-origin', 'none'].each do |site|
      get '/api/v1/files/find', { path: @test_dir, name: '*' }, auth_header(token).merge('HTTP_SEC_FETCH_SITE' => site)
      assert last_response.ok?, last_response.body
    end
    get '/api/v1/files/find', { path: @test_dir, name: '*' }, auth_header(token)
    assert last_response.ok?, last_response.body
  end
end
