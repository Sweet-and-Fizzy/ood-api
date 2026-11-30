# frozen_string_literal: true

require_relative 'test_helper'
require_relative '../lib/site_config'

class SiteConfigTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir('ood-api-site-config')
    @saved = ENV.to_h.slice('OOD_ALLOWLIST_PATH', 'WHITELIST_PATH', 'OOD_CONFIG_D_DIRECTORY',
                            'OOD_DASHBOARD_ENV_FILE')
    ENV['OOD_DASHBOARD_ENV_FILE'] = File.join(@dir, 'dashboard.env')
    ENV.delete('OOD_ALLOWLIST_PATH')
    ENV.delete('WHITELIST_PATH')
    ENV['OOD_CONFIG_D_DIRECTORY'] = @dir
    OodApi::SiteConfig.reset!
  end

  def teardown
    ['OOD_ALLOWLIST_PATH', 'WHITELIST_PATH', 'OOD_CONFIG_D_DIRECTORY',
     'OOD_DASHBOARD_ENV_FILE'].each { |k| ENV.delete(k) }
    @saved.each { |k, v| ENV[k] = v }
    FileUtils.rm_rf(@dir)
    OodApi::SiteConfig.reset!
  end

  def test_shared_project_paths_as_the_dashboard_reads_them
    File.write(File.join(@dir, 'projects.yml'), "shared_project_path: [/fs/project, /fs/lab]\n")
    OodApi::SiteConfig.reset!
    assert_equal [Pathname.new('/fs/project'), Pathname.new('/fs/lab')], OodApi::SiteConfig.shared_project_paths

    File.write(File.join(@dir, 'dashboard.env'), "OOD_SHARED_PROJECT_PATH=/fs/a:/fs/b\n")
    OodApi::SiteConfig.reset!
    assert_equal [Pathname.new('/fs/a'), Pathname.new('/fs/b')], OodApi::SiteConfig.shared_project_paths

    File.write(File.join(@dir, 'dashboard.env'), "OOD_SHARED_PROJECT_PATH=\n")
    OodApi::SiteConfig.reset!
    assert_empty OodApi::SiteConfig.shared_project_paths
  end

  def test_the_dashboards_data_root_ignores_this_apps_own
    ENV['OOD_DATAROOT'] = '/var/lib/ood-api-own'
    File.write(File.join(@dir, 'dashboard.env'), "OOD_DATAROOT=/scratch/dash\n")
    OodApi::SiteConfig.reset!
    assert_equal Pathname.new('/scratch/dash'), OodApi::SiteConfig.dashboard_data_root
  ensure
    ENV.delete('OOD_DATAROOT')
  end

  # The Dashboard's dotenv fills in ${VAR} and $VAR from its environment,
  # so the data root a site writes with ${HOME} is where the Dashboard
  # keeps its data.
  def test_the_dashboards_data_root_expands_variables_as_dotenv_does
    ENV['OOD_TEST_PART'] = 'part'
    {
      "OOD_DATAROOT=\"${HOME}/od\"\n"              => "#{ENV.fetch('HOME')}/od",
      "OOD_DATAROOT=$HOME/od-$OOD_TEST_PART\n"     => "#{ENV.fetch('HOME')}/od-part",
      "BASE=/scratch\nOOD_DATAROOT=${BASE}/dash\n" => '/scratch/dash',
      "OOD_DATAROOT='${HOME}/literal'\n"           => nil
    }.each do |text, expected|
      File.write(File.join(@dir, 'dashboard.env'), text)
      OodApi::SiteConfig.reset!
      expected ||= File.expand_path("~/#{ENV.fetch('OOD_PORTAL', 'ondemand')}/data/sys/dashboard")
      assert_equal Pathname.new(expected), OodApi::SiteConfig.dashboard_data_root, text
    end
  ensure
    ENV.delete('OOD_TEST_PART')
  end

  # A root that still names a variable after that is not one the Dashboard
  # would agree on, so the default is used and the site is told once.
  def test_a_data_root_left_with_a_variable_falls_back_to_the_default
    File.write(File.join(@dir, 'dashboard.env'), "OOD_DATAROOT=${NO_SUCH_VAR_HERE}/dash\n")
    OodApi::SiteConfig.reset!
    OodApi::Log.expects(:line).with(regexp_matches(/op=site_config status=error.*OOD_DATAROOT/)).once

    2.times do
      assert_equal Pathname.new(File.expand_path("~/#{ENV.fetch('OOD_PORTAL', 'ondemand')}/data/sys/dashboard")),
                   OodApi::SiteConfig.dashboard_data_root
    end
    assert OodApi::SiteConfig.dashboard_data_root_unresolved?

    File.write(File.join(@dir, 'dashboard.env'), "OOD_DATAROOT=/scratch/dash\n")
    OodApi::SiteConfig.reset!
    refute OodApi::SiteConfig.dashboard_data_root_unresolved?
  end

  def test_no_allowlist_by_default
    assert_empty OodApi::SiteConfig.allowlist_paths
  end

  def test_allowlist_from_the_environment
    ENV['OOD_ALLOWLIST_PATH'] = '/home:/scratch'

    assert_equal ['/home', '/scratch'], OodApi::SiteConfig.allowlist_paths.map(&:to_s)
  end

  def test_allowlist_from_ondemand_d
    File.write(File.join(@dir, 'files.yml'), "allowlist_path:\n  - /home\n  - /project:/scratch\n")

    assert_equal ['/home', '/project', '/scratch'], OodApi::SiteConfig.allowlist_paths.map(&:to_s)
  end

  def test_environment_wins_over_ondemand_d
    File.write(File.join(@dir, 'files.yml'), "allowlist_path: /from-file\n")
    ENV['OOD_ALLOWLIST_PATH'] = '/from-env'

    assert_equal ['/from-env'], OodApi::SiteConfig.allowlist_paths.map(&:to_s)
  end

  def test_an_empty_variable_does_not_hide_the_allowlist
    File.write(File.join(@dir, 'files.yml'), "allowlist_path: /from-file\n")
    ENV['OOD_ALLOWLIST_PATH'] = ''
    ENV['WHITELIST_PATH'] = ' '

    assert_equal ['/from-file'], OodApi::SiteConfig.allowlist_paths.map(&:to_s)
  end

  # Where sites set it today: only the Dashboard process loads this file.
  def test_allowlist_from_the_dashboard_env_file
    File.write(File.join(@dir, 'dashboard.env'),
               "# files\nOOD_BRAND=x\nexport OOD_ALLOWLIST_PATH=\"/home:/scratch\"\n")

    assert_equal ['/home', '/scratch'], OodApi::SiteConfig.allowlist_paths.map(&:to_s)
  end

  def test_dashboard_env_file_wins_over_ondemand_d
    File.write(File.join(@dir, 'files.yml'), "allowlist_path: /from-file\n")
    File.write(File.join(@dir, 'dashboard.env'), "OOD_ALLOWLIST_PATH=/from-dashboard-env\n")

    assert_equal ['/from-dashboard-env'], OodApi::SiteConfig.allowlist_paths.map(&:to_s)
  end

  def test_erb_files_are_rendered
    File.write(File.join(@dir, 'files.yml.erb'), "allowlist_path: <%= '/render' + 'ed' %>\n")

    assert_equal ['/rendered'], OodApi::SiteConfig.allowlist_paths.map(&:to_s)
  end

  def test_an_unreadable_config_does_not_raise
    File.write(File.join(@dir, 'broken.yml'), "allowlist_path: [unclosed\n")

    assert_empty OodApi::SiteConfig.allowlist_paths
  end

  # The Dashboard skips a bad file on its own and keeps the rest. Dropping
  # every file when one failed would silently lose the site's allowlist.
  def test_one_bad_file_does_not_discard_the_others
    File.write(File.join(@dir, 'a_broken.yml'), "x: [unclosed\n")
    File.write(File.join(@dir, 'b_erb.yml'), "y: <%= NoSuchDashboardConstant.value %>\n")
    File.write(File.join(@dir, 'c_files.yml'), "allowlist_path: /scratch\n")

    assert_equal ['/scratch'], OodApi::SiteConfig.allowlist_paths.map(&:to_s)
  end

  def test_yaml_anchors_are_allowed_as_in_the_dashboard
    File.write(File.join(@dir, 'files.yml'), "paths: &p /scratch\nallowlist_path: *p\n")

    assert_equal ['/scratch'], OodApi::SiteConfig.allowlist_paths.map(&:to_s)
  end

  def test_erb_runs_in_plain_yml_files_too
    File.write(File.join(@dir, 'files.yml'), "allowlist_path: <%= '/render' + 'ed' %>\n")

    assert_equal ['/rendered'], OodApi::SiteConfig.allowlist_paths.map(&:to_s)
  end

  def test_nested_settings_merge_across_files
    File.write(File.join(@dir, 'a.yml'), "support_ticket:\n  email: a@example.edu\n")
    File.write(File.join(@dir, 'b.yml'), "support_ticket:\n  subject: help\n")

    assert_equal({ email: 'a@example.edu', subject: 'help' }, OodApi::SiteConfig.config[:support_ticket])
  end
end
