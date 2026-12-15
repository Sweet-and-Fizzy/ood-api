# frozen_string_literal: true

require_relative 'test_helper'
require_relative 'support/sacct_fixtures'

# The REST routes for check_my_jobs, the interactive session and app lists,
# software, quotas and balances, and the Project Manager. Each runs the
# handler its MCP tool runs and answers with what the handler found, as data.
class ReadToolsApiTest < Minitest::Test
  include TestHelpers
  include SacctFixtures

  def setup
    ENV.delete('OOD_API_APP_TOKENS')
    @cluster = mock_cluster(id: 'hpc')
    @adapter = mock('adapter')
    @cluster.stubs(:job_adapter).returns(@adapter)
    OodApi::App.stubs(:clusters).returns([@cluster])
    OodApi::ProcessUser.stubs(:name).returns('jesse')
    OodApi::ProcessUser.stubs(:label).returns('jesse')
    @saved = ENV.to_h.slice('OOD_API_DISABLE', 'OOD_API_SYS_APPS', 'OOD_MODULE_FILE_DIR', 'OOD_QUOTA_PATH',
                            'OOD_BALANCE_PATH')
    @dirs = []
  end

  def teardown
    ['OOD_API_DISABLE', 'OOD_API_SYS_APPS', 'OOD_MODULE_FILE_DIR', 'OOD_QUOTA_PATH', 'OOD_BALANCE_PATH'].each do |k|
      @saved[k] ? ENV[k] = @saved[k] : ENV.delete(k)
    end
    FileUtils.rm_rf(@dirs)
  end

  def tmpdir(prefix)
    dir = File.realpath(Dir.mktmpdir(prefix))
    @dirs << dir
    dir
  end

  def data
    json_response['data']
  end

  # Each queue the user's access is limited on carries it, as data.
  def test_queues_say_who_may_submit
    @adapter.stubs(:queues).returns([OodCore::Job::QueueInfo.new(name: 'cpu'),
                                     OodCore::Job::QueueInfo.new(name: 'chem', allow_accounts: ['chem'])])
    @adapter.stubs(:accounts).returns([OodCore::Job::AccountInfo.new(name: 'chem')])
    Handlers::SlurmCommand.stubs(:run)
                          .returns("PartitionName=cpu State=UP\nPartitionName=chem State=UP AllowAccounts=chem\n")

    get '/api/v1/queues', cluster: 'hpc'

    assert_equal 200, last_response.status
    by_name = data.to_h { |queue| [queue['name'], queue] }
    refute by_name['cpu'].key?('access')
    assert_equal({ 'you_can_submit' => true, 'accounts' => ['chem'] }, by_name['chem']['access'])
  end

  # A cluster whose adapter can't be loaded is an adapter error naming the
  # cluster, not the internal error a LoadError used to become.
  def test_an_adapter_that_cannot_load_is_an_adapter_error
    @cluster.stubs(:job_adapter).raises(LoadError, "Could not load 'localhost'.")

    get '/api/v1/accounts', cluster: 'hpc'

    assert_equal 503, last_response.status
    assert_includes last_response.body, "Cluster 'hpc' has an unsupported or misconfigured job adapter"
  end

  # The tool switched off at the site: the route refuses before any handler runs.
  def assert_gated(tool, path)
    ENV['OOD_API_DISABLE'] = tool
    get path

    assert_equal 403, last_response.status, "#{path} answered with #{tool} off"
    assert_equal 'forbidden', json_response['error']
    assert_match(/#{tool} is not enabled/, json_response['message'])
  ensure
    ENV.delete('OOD_API_DISABLE')
  end

  # ============ check_my_jobs ============

  # The demo's jobs, most recently submitted first.
  DEMO_IDS = ['4300111', '4300109', '4300073', '4300074', '4300075', '4300076', '4300072', '4300060', '4300058',
              '4300021', '4300019'].freeze

  def demo_ids
    DEMO_IDS
  end

  def demo_history(days: 7)
    Handlers::Sessions.stubs(:records).returns([])
    Handlers::Jobs.stubs(:script_text).returns(nil)
    Handlers::Clusters.stubs(:partition_limits).returns({ 'cpu' => { 'MaxMemPerNode' => 'UNLIMITED' } })
    Handlers::SlurmCommand.stubs(:node_memory_mb).returns(3800)
    Handlers::SlurmCommand.stubs(:recent_job_ids).with(@adapter, 'jesse', days).returns(demo_ids)
    Handlers::SlurmCommand.stubs(:usage_rows).with(@adapter, demo_ids, user: 'jesse')
                          .returns(fixture_usage_rows(demo_ids))
  end

  def test_check_my_jobs_returns_the_items_and_their_findings
    demo_history

    @adapter.expects(:info_where_owner).never

    get '/api/v1/jobs/check', cluster: 'hpc'

    assert last_response.ok?, last_response.body
    assert_equal 7, data['days']
    assert_equal 11, data['looked_at']
    assert_equal ['hpc'], data['clusters']
    assert_equal [[], [], 0, 0], [data['capped'], data['skipped'], data['left_out'], data['sessions_left_out']]
    first = data['items'].first
    assert_equal ['hpc', 'fit-curves', 6], first.values_at('cluster', 'job_name', 'runs')
    assert_equal ['4300109', '4300058', '4300019'], first['failed_ids']
    finding = first['findings'].first
    assert_equal ['out_of_memory', 'strong', true], finding.values_at('rule', 'strength', 'failure')
    ['summary', 'evidence', 'next_step', 'suggestion', 'unused', 'rule_text', 'source'].each do |field|
      assert finding.key?(field), "a finding has no #{field}"
    end
  end

  def test_check_my_jobs_takes_days
    demo_history(days: 3)

    get '/api/v1/jobs/check', cluster: 'hpc', days: '3'

    assert last_response.ok?, last_response.body
    assert_equal 3, data['days']
  end

  def test_check_my_jobs_refuses_days_out_of_range_or_not_a_number
    get '/api/v1/jobs/check', days: '60'
    assert_equal 400, last_response.status
    assert_includes json_response['message'], 'days must be between 1 and 30'

    get '/api/v1/jobs/check', days: 'week'
    assert_equal 400, last_response.status
    assert_includes json_response['message'], 'days must be a whole number'
  end

  def test_check_my_jobs_refuses_days_that_are_not_utf8
    get '/api/v1/jobs/check?days=7%FF%20'

    assert_equal 400, last_response.status
    assert_equal 'days must be valid UTF-8 text', json_response['message']
  end

  def test_check_my_jobs_passes_every_cluster_and_sessions_through
    result = Handlers::CheckMyJobs::Result.new(days: 7, looked_at: 2, capped: { 'hpc' => 900 }, clusters: ['hpc'],
                                               skipped: ["gpu: job history isn't available"], items: [],
                                               left_out: 0, sessions_left_out: 0)
    Handlers::CheckMyJobs.expects(:run)
                         .with(has_entries(cluster_id: nil, days: nil, include_sessions: true, user: 'jesse'))
                         .returns(result)

    get '/api/v1/jobs/check', include_sessions: 'true'

    assert last_response.ok?, last_response.body
    capped = data['capped'].first
    assert_equal ['hpc', 900], capped.values_at('cluster', 'total')
    assert_kind_of Integer, capped['looked_at']
    assert_equal ["gpu: job history isn't available"], data['skipped']
    assert_empty data['items']
  end

  def test_check_my_jobs_on_an_unknown_cluster_is_404
    get '/api/v1/jobs/check', cluster: 'nope'

    assert_equal 404, last_response.status
  end

  def test_check_route_follows_its_tool
    assert_gated('check_my_jobs', '/api/v1/jobs/check')
  end

  # ============ Interactive sessions and apps ============

  def sessions_db
    data_root = tmpdir('ood-rest-sessions')
    OodApi::SiteConfig.stubs(:dashboard_env).returns({ 'OOD_DATAROOT' => data_root })
    db = File.join(data_root, 'batch_connect', 'db')
    FileUtils.mkdir_p(db)
    db
  end

  def test_sessions_are_listed_with_their_status_and_page
    db = sessions_db
    File.write(File.join(db, 'a'), JSON.generate('id' => 'a', 'cluster_id' => 'hpc', 'token' => 'sys/jupyter',
                                                 'title' => 'JupyterLab', 'job_id' => '11', 'created_at' => 1_000))
    @adapter.stubs(:info_where_owner).with('jesse').returns([mock_job_info(id: '11', status: :running)])

    get '/api/v1/sessions'

    assert last_response.ok?, last_response.body
    session = data.first
    assert_equal ['a', 'sys/jupyter', 'JupyterLab', 'hpc', '11', 'running'],
                 session.values_at('id', 'app', 'title', 'cluster', 'job_id', 'status')
    assert_equal Time.at(1_000).iso8601, session['created_at']
    assert_equal '/pun/sys/dashboard/batch_connect/sessions', session['page']
  end

  def test_no_sessions_is_an_empty_list
    sessions_db

    get '/api/v1/sessions'

    assert last_response.ok?
    assert_equal [], data
  end

  def test_interactive_apps_are_listed_with_their_form_and_page
    apps = tmpdir('ood-rest-apps')
    ENV['OOD_API_SYS_APPS'] = apps
    FileUtils.mkdir_p(File.join(apps, 'jupyter'))
    File.write(File.join(apps, 'jupyter', 'manifest.yml'), "name: Jupyter\ndescription: Notebooks\n")
    File.write(File.join(apps, 'jupyter', 'form.yml'), "form:\n  - bc_num_hours\n  - bc_queue\n")

    get '/api/v1/interactive_apps'

    assert last_response.ok?, last_response.body
    app = data.first
    assert_equal ['sys/jupyter', 'Jupyter', 'Notebooks'], app.values_at('token', 'title', 'description')
    assert_equal ['Number of hours', 'Partition'], app['fields']
    assert_equal false, app['form_computed']
    assert_equal '/pun/sys/dashboard/batch_connect/sys/jupyter/session_contexts/new', app['page']
  end

  def test_an_app_with_a_templated_form_is_marked
    apps = tmpdir('ood-rest-apps')
    ENV['OOD_API_SYS_APPS'] = apps
    FileUtils.mkdir_p(File.join(apps, 'desktop'))
    File.write(File.join(apps, 'desktop', 'manifest.yml'), "name: Desktop\n")
    File.write(File.join(apps, 'desktop', 'form.yml.erb'), "form:\n  - <%= 'x' %>\n")

    get '/api/v1/interactive_apps'

    assert last_response.ok?, last_response.body
    assert_equal [[], true], data.first.values_at('fields', 'form_computed')
  end

  def test_no_interactive_apps_is_an_empty_list
    ENV['OOD_API_SYS_APPS'] = tmpdir('ood-rest-no-apps')

    get '/api/v1/interactive_apps'

    assert last_response.ok?
    assert_equal [], data
  end

  def test_session_routes_follow_their_tools
    assert_gated('list_interactive_sessions', '/api/v1/sessions')
    assert_gated('list_interactive_apps', '/api/v1/interactive_apps')
  end

  # ============ Software ============

  SPIDER = {
    'python' => {
      '/m/python/3.12.4.lua' => { 'Version' => '3.12.4', 'parentAA' => [['gcc/12.3.0']] },
      '/m/python/3.9.1.lua'  => { 'Version' => '3.9.1' }
    },
    'gcc'    => { '/m/gcc/12.3.0.lua' => { 'Version' => '12.3.0' } }
  }.freeze

  def module_files
    dir = tmpdir('ood-rest-modules')
    File.write(File.join(dir, 'hpc.json'), JSON.generate(SPIDER))
    ENV['OOD_MODULE_FILE_DIR'] = dir
  end

  def test_software_lists_matching_modules_with_versions_newest_first
    module_files

    get '/api/v1/software', name: 'PYTHON', cluster: 'hpc'

    assert last_response.ok?, last_response.body
    assert_equal(['python'], data['modules'].map { |m| m['name'] })
    versions = data['modules'].first['versions']
    assert_equal(['3.12.4', '3.9.1'], versions.map { |v| v['version'] })
    assert_equal ['hpc', [['gcc/12.3.0']]], versions.first.values_at('cluster', 'prerequisites')
    assert_equal [0, []], data.values_at('more', 'unlisted')
    refute data.key?('nearest')
  end

  def test_software_without_a_name_lists_everything
    module_files

    get '/api/v1/software'

    assert last_response.ok?
    assert_equal ['gcc', 'python'], data['modules'].map { |m| m['name'] }.sort
  end

  def test_software_matching_nothing_is_an_empty_list
    module_files

    get '/api/v1/software', name: 'matlab'

    assert last_response.ok?
    assert_equal [], data['modules']
    assert_equal ['gcc', 'python'], data['nearest'].sort
  end

  def test_software_at_a_site_without_a_module_list_is_501
    ENV.delete('OOD_MODULE_FILE_DIR')
    OodApi::SiteConfig.stubs(:module_file_dir).returns(nil)

    get '/api/v1/software'

    assert_equal 501, last_response.status
    assert_equal 'not_implemented', json_response['error']
  end

  def test_software_refuses_a_name_that_is_not_utf8
    module_files

    get '/api/v1/software?name=%FF'

    assert_equal 400, last_response.status
    assert_equal 'name must be valid UTF-8 text', json_response['message']
  end

  def test_software_on_an_unknown_cluster_is_404
    module_files

    get '/api/v1/software', cluster: 'nope'

    assert_equal 404, last_response.status
  end

  def test_software_route_follows_its_tool
    assert_gated('list_software', '/api/v1/software')
  end

  # ============ Quotas and balances ============

  def test_usage_returns_the_users_quotas_and_balances_only
    dir = tmpdir('ood-rest-usage')
    quotas = [
      { 'type' => 'user', 'user' => 'jesse', 'path' => '/home', 'total_block_usage' => 1024, 'block_limit' => 4096,
        'total_file_usage' => 10, 'file_limit' => 100 },
      { 'type' => 'user', 'user' => 'someone-else', 'path' => '/home', 'total_block_usage' => 1, 'block_limit' => 2 }
    ]
    File.write(File.join(dir, 'quota.json'),
               JSON.generate('version' => 1, 'timestamp' => 1_700_000_000, 'quotas' => quotas))
    File.write(File.join(dir, 'balance.json'),
               JSON.generate('version' => 1, 'config' => { 'unit' => 'SUs' },
                             'balances' => [{ 'user' => 'jesse', 'project' => 'PZS0001', 'value' => 25 }]))
    ENV['OOD_QUOTA_PATH'] = File.join(dir, 'quota.json')
    ENV['OOD_BALANCE_PATH'] = File.join(dir, 'balance.json')

    get '/api/v1/usage'

    assert last_response.ok?, last_response.body
    assert data['configured']
    assert_equal 1, data['quotas'].size
    quota = data['quotas'].first
    assert_equal ['/home', 'user', 1024 * 1024, 4096 * 1024, 10, 100],
                 quota.values_at('path', 'type', 'used_bytes', 'limit_bytes', 'used_files', 'limit_files')
    assert_equal Time.at(1_700_000_000).iso8601, quota['updated_at']
    assert_equal([['PZS0001', 25, 'SUs']], data['balances'].map { |b| b.values_at('project', 'value', 'unit') })
    assert_equal({ 'quota' => 0, 'balance' => 0 }, data['unreadable'])
  end

  def test_usage_at_a_site_that_publishes_none_says_so
    ENV.delete('OOD_QUOTA_PATH')
    ENV.delete('OOD_BALANCE_PATH')
    OodApi::SiteConfig.stubs(:dashboard_env).returns({})

    get '/api/v1/usage'

    assert last_response.ok?
    assert_equal [false, [], []], data.values_at('configured', 'quotas', 'balances')
  end

  def test_usage_from_another_sites_page_is_refused
    Handlers::Usage.expects(:for).never

    get '/api/v1/usage', {}, 'HTTP_SEC_FETCH_SITE' => 'cross-site'

    assert_equal 403, last_response.status
  end

  def test_usage_without_a_readable_account_name_returns_no_rows
    dir = tmpdir('ood-rest-usage')
    File.write(File.join(dir, 'quota.json'),
               JSON.generate('version' => 1, 'timestamp' => 1_700_000_000,
                             'quotas' => [{ 'type' => 'user', 'user' => 'unknown', 'path' => '/home',
                                            'total_block_usage' => 1, 'block_limit' => 2 }]))
    ENV['OOD_QUOTA_PATH'] = File.join(dir, 'quota.json')
    OodApi::ProcessUser.stubs(:name).returns(nil)
    OodApi::ProcessUser.stubs(:label).returns('unknown')

    get '/api/v1/usage'

    assert last_response.ok?, last_response.body
    assert_empty data['quotas']
    assert_empty data['balances']
  end

  def test_usage_route_follows_its_tool
    assert_gated('get_quota_and_balance', '/api/v1/usage')
  end

  # ============ Projects ============

  def project_home
    @home = tmpdir('ood-rest-projects')
    @data_root = File.join(@home, 'ondemand/data/sys/dashboard')
    FileUtils.mkdir_p(File.join(@data_root, 'projects'))
    OodApi::SiteConfig.stubs(:dashboard_env).returns({ 'OOD_DATAROOT' => @data_root })
    OodApi::SiteConfig.stubs(:shared_project_paths).returns([])
    OodApi::SiteConfig.stubs(:allowlist_paths).returns([Pathname.new(@home)])
  end

  def lookup(table)
    File.write(File.join(@data_root, 'projects', '.project_lookup'), table.to_yaml)
  end

  def project(id, name, dir: File.join(@home, 'projects', id))
    FileUtils.mkdir_p(File.join(dir, '.ondemand', 'launchers'))
    File.write(File.join(dir, '.ondemand', 'manifest.yml'), { 'name' => name, 'description' => 'Fits' }.to_yaml)
    dir
  end

  def launcher(dir, id, title)
    path = File.join(dir, '.ondemand', 'launchers', id)
    FileUtils.mkdir_p(path)
    File.write(File.join(path, 'form.yml'), { 'title' => title, 'form' => ['auto_scripts'] }.to_yaml)
  end

  def test_projects_are_listed
    project_home
    dir = project('abc12345', 'Cell growth')
    lookup('abc12345' => dir)

    get '/api/v1/projects'

    assert last_response.ok?, last_response.body
    assert_equal 0, data['more']
    listed = data['projects'].first
    assert_equal ['abc12345', 'Cell growth', 'Fits', dir, '/pun/sys/dashboard/projects/abc12345', nil],
                 listed.values_at('id', 'name', 'description', 'directory', 'page', 'problem')
  end

  def test_no_projects_is_an_empty_list
    project_home

    get '/api/v1/projects'

    assert last_response.ok?
    assert_equal [], data['projects']
  end

  def test_a_project_outside_the_allowed_places_is_named_without_its_directory
    project_home
    elsewhere = project('far00001', 'Elsewhere', dir: File.join(tmpdir('ood-rest-elsewhere'), 'far'))
    lookup('far00001' => elsewhere)

    get '/api/v1/projects'

    listed = data['projects'].first
    assert_equal 'far00001', listed['id']
    assert_nil listed['directory']
    assert_match(/outside the places/, listed['problem'])
    refute_includes last_response.body, elsewhere
  end

  def test_projects_that_cannot_be_read_are_503_not_an_empty_list
    project_home
    File.write(File.join(@data_root, 'projects', '.project_lookup'), "- just\n- a list\n")

    get '/api/v1/projects'

    assert_equal 503, last_response.status
    assert_equal 'service_unavailable', json_response['error']
    assert_match(/projects could not be read/, json_response['message'])
  end

  def test_a_project_comes_with_its_launchers_and_logged_jobs
    project_home
    dir = project('growth.v2', 'Cell growth')
    launcher(dir, 'aaaa0001', 'Fit plates')
    File.write(File.join(dir, '.ondemand', 'job_log.yml'),
               [{ 'id' => '102', 'cluster' => 'hpc', 'job_name' => 'fit', 'status' => 'completed',
                  'submission_time' => 1_700_000_000 }].to_yaml)
    lookup('growth.v2' => dir)

    get '/api/v1/projects/growth.v2'

    assert last_response.ok?, last_response.body
    assert_equal ['growth.v2', 'Cell growth', dir], data.values_at('id', 'name', 'directory')
    assert_equal [{ 'id' => 'aaaa0001', 'title' => 'Fit plates', 'fields' => ['auto_scripts'],
                    'page' => '/pun/sys/dashboard/projects/growth.v2/launchers/aaaa0001' }], data['launchers']
    job = data['jobs'].first
    assert_equal ['102', 'hpc', 'fit', 'completed', 'completed', Time.at(1_700_000_000).iso8601],
                 job.values_at('job_id', 'cluster', 'job_name', 'last_known_status', 'status', 'submitted_at')
    assert_equal [nil, nil, 0], data.values_at('launchers_problem', 'jobs_problem', 'more_jobs')
  end

  def test_an_unknown_project_is_404
    project_home

    get '/api/v1/projects/nope'

    assert_equal 404, last_response.status
  end

  def test_open_launcher_gives_the_page_and_submits_nothing
    project_home
    dir = project('abc12345', 'Cell growth')
    launcher(dir, 'aaaa0001', 'Fit plates')
    lookup('abc12345' => dir)

    get '/api/v1/projects/abc12345/launchers/aaaa0001'

    assert last_response.ok?, last_response.body
    assert_equal false, data['submitted']
    assert_equal ['aaaa0001', 'Fit plates', 'abc12345', 'Cell growth'],
                 data.values_at('id', 'title', 'project_id', 'project_name')
    assert_equal '/pun/sys/dashboard/projects/abc12345/launchers/aaaa0001', data['page']
  end

  def test_open_launcher_for_a_missing_launcher_is_404
    project_home
    lookup('abc12345' => project('abc12345', 'Cell growth'))

    get '/api/v1/projects/abc12345/launchers/aaaa0009'
    assert_equal 404, last_response.status

    get '/api/v1/projects/abc12345/launchers/not-an-id'
    assert_equal 404, last_response.status
  end

  def test_open_launcher_in_a_project_the_site_does_not_allow_is_403
    project_home
    elsewhere = project('far00001', 'Elsewhere', dir: File.join(tmpdir('ood-rest-elsewhere'), 'far'))
    launcher(elsewhere, 'aaaa0001', 'Fit plates')
    lookup('far00001' => elsewhere)

    get '/api/v1/projects/far00001/launchers/aaaa0001'

    assert_equal 403, last_response.status
    assert_equal 'forbidden', json_response['error']
    assert_match(/\Aproject far00001 is unavailable: its directory is outside/, json_response['message'])
    refute_includes last_response.body, elsewhere
  end

  def test_open_launcher_in_a_project_that_cannot_be_read_is_503_naming_the_project
    project_home
    dir = File.join(@home, 'projects', 'abc12345')
    FileUtils.mkdir_p(File.join(dir, '.ondemand'))
    lookup('abc12345' => dir)

    get '/api/v1/projects/abc12345/launchers/aaaa0001'

    assert_equal 503, last_response.status
    assert_match(/\Aproject abc12345 is unavailable: /, json_response['message'])
  end

  def test_a_launcher_that_cannot_be_read_is_503
    project_home
    dir = project('abc12345', 'Cell growth')
    FileUtils.mkdir_p(File.join(dir, '.ondemand', 'launchers', 'aaaa0001'))
    File.write(File.join(dir, '.ondemand', 'launchers', 'aaaa0001', 'form.yml'), "title: [unclosed\n")
    lookup('abc12345' => dir)

    get '/api/v1/projects/abc12345/launchers/aaaa0001'

    assert_equal 503, last_response.status
    assert_match(/launcher aaaa0001 in project abc12345 could not be read/, json_response['message'])
  end

  def test_project_routes_follow_their_tools
    assert_gated('list_projects', '/api/v1/projects')
    assert_gated('get_project', '/api/v1/projects/abc12345')
    assert_gated('open_launcher', '/api/v1/projects/abc12345/launchers/aaaa0001')
  end
end
