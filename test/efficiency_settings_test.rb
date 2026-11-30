# frozen_string_literal: true

require_relative 'test_helper'
require_relative '../app/mcp_server'
require_relative '../lib/efficiency_settings'

class EfficiencySettingsTest < Minitest::Test
  include TestHelpers

  def setup
    OodApi::SiteConfig.stubs(:settings).returns({})
    OodApi::App.stubs(:clusters).returns([mock_cluster(id: 'cluster1')])
    OodApi::Log.stubs(:line)
  end

  def teardown
    OodApi::SiteConfig.unstub(:settings)
  end

  def settings(hash)
    OodApi::SiteConfig.stubs(:settings).returns(hash)
  end

  def rules(cluster = 'hpc', partition = nil)
    OodApi::EfficiencySettings.for(cluster, partition)
  end

  def test_defaults_are_jobstats_numbers
    rules = OodApi::EfficiencySettings.for('hpc', 'cpu')
    assert_equal [65, 80, 15, 25, 10, 60, 70, 300],
                 [rules.cpu_strong, rules.cpu_plain, rules.gpu_strong, rules.gpu_plain,
                  rules.time_strong, rules.time_plain, rules.memory_plain, rules.min_run_seconds]
    assert_equal [1.2, 1.2, 15, 8], [rules.memory_headroom, rules.time_headroom, rules.idle_session_gpu,
                                     rules.idle_session_hours]
    assert_equal [10, 2, 100, 3, 1000], [rules.check_core_hours, rules.check_gpu_hours, rules.check_memory_gb_hours,
                                         rules.check_repeat_jobs, rules.check_max_jobs]
    assert_empty rules.from_site
    assert_empty rules.off
    assert_predicate rules, :frozen?
    assert_empty OodApi::EfficiencySettings.problems
  end

  def test_partition_beats_cluster_beats_top_level
    settings(efficiency: { cpu_strong: 60,
                           clusters:   { hpc: { cpu_strong: 55, partitions: { gpu: { cpu_strong: 50 } } } } })
    assert_equal 50, OodApi::EfficiencySettings.for('hpc', 'gpu').cpu_strong
    assert_equal 55, OodApi::EfficiencySettings.for('hpc', 'cpu').cpu_strong
    assert_equal 60, OodApi::EfficiencySettings.for('other', nil).cpu_strong
    assert_includes OodApi::EfficiencySettings.for('hpc', 'gpu').from_site, :cpu_strong
    assert_empty OodApi::EfficiencySettings.problems
  end

  def test_ids_may_be_symbols_or_strings
    settings(efficiency: { clusters: { hpc: { partitions: { gpu: { memory_plain: 50 } } } } })
    assert_equal 50, OodApi::EfficiencySettings.for(:hpc, :gpu).memory_plain
    assert_equal 50, OodApi::EfficiencySettings.for('hpc', 'gpu').memory_plain
    assert_equal 70, OodApi::EfficiencySettings.for('hpc', nil).memory_plain
  end

  def test_off_switches_name_rules
    settings(efficiency: { off: ['time_unused'] })
    assert_includes OodApi::EfficiencySettings.for('hpc', nil).off, 'time_unused'
  end

  def test_off_at_a_narrower_level_replaces_the_list
    settings(efficiency: { off: ['time_unused'], clusters: { hpc: { off: ['gpu_unused'] } } })
    assert_equal Set['gpu_unused'], rules.off
    assert_equal Set['time_unused'], rules('other').off
  end

  def test_check_max_jobs_outside_one_to_a_thousand_falls_to_the_next_level
    [0, 5000].each do |bad|
      settings(efficiency: { check_max_jobs: 200, clusters: { hpc: { check_max_jobs: bad } } })
      assert_equal 200, rules.check_max_jobs
      assert_match(/clusters\.hpc\.check_max_jobs .*1 to 1000/, OodApi::EfficiencySettings.problems.join)
    end
    settings(efficiency: { check_max_jobs: 5000 })
    assert_equal 1000, rules.check_max_jobs
    settings(efficiency: { check_max_jobs: 1000, clusters: { hpc: { check_max_jobs: 1 } } })
    assert_equal 1, rules.check_max_jobs
    assert_empty OodApi::EfficiencySettings.problems
  end

  def test_a_bad_off_list_falls_through_to_the_next_level
    from_yaml("off: [time_unused]\nclusters:\n  hpc:\n    partitions:\n      gpu:\n        off: cores_unused\n")
    assert_equal ['time_unused'], rules('hpc', 'gpu').off.to_a
    assert_match(/partitions\.gpu\.off must be a list/, OodApi::EfficiencySettings.problems.join)
  end

  def test_a_bad_off_list_everywhere_leaves_nothing_off
    settings(efficiency: { off: 'time_unused' })
    assert_empty rules.off
    assert_equal 1, OodApi::EfficiencySettings.problems.size
  end

  def test_an_empty_unquoted_off_falls_through
    from_yaml("off: [time_unused]\nclusters:\n  hpc:\n    off:\n")
    assert_equal ['time_unused'], rules.off.to_a
  end

  def test_bad_values_are_dropped_with_a_problem
    settings(efficiency: { cpu_strong: 150, gpu_plain: 'lots', off: ['nonsense'], colour: 'red' })
    rules = OodApi::EfficiencySettings.for('hpc', nil)
    assert_equal 65, rules.cpu_strong
    assert_equal 25, rules.gpu_plain
    problems = OodApi::EfficiencySettings.problems.join("\n")
    ['cpu_strong', 'gpu_plain', 'nonsense', 'colour'].each { |key| assert_includes problems, key }
  end

  def test_a_bad_partition_value_falls_back_to_the_cluster_value
    settings(efficiency: { clusters: { hpc: { memory_plain: 50, partitions: { gpu: { memory_plain: -5 } } } } })
    assert_equal 50, rules('hpc', 'gpu').memory_plain
    assert_includes OodApi::EfficiencySettings.problems.join, 'efficiency.clusters.hpc.partitions.gpu.memory_plain'
  end

  def test_other_ranges
    settings(efficiency: { memory_headroom: 0.9, min_run_seconds: -1, check_core_hours: -2, check_max_jobs: 1.5,
                           time_headroom: true })
    rules = OodApi::EfficiencySettings.for('hpc', nil)
    assert_equal [1.2, 300, 10, 1000, 1.2],
                 [rules.memory_headroom, rules.min_run_seconds, rules.check_core_hours, rules.check_max_jobs,
                  rules.time_headroom]
    assert_equal 5, OodApi::EfficiencySettings.problems.size
  end

  def test_floats_are_accepted_where_numbers_are
    settings(efficiency: { memory_headroom: 1.5, check_gpu_hours: 0.5 })
    assert_equal [1.5, 0.5], [rules.memory_headroom, rules.check_gpu_hours]
  end

  def test_strong_above_plain_is_refused
    settings(efficiency: { cpu_strong: 90 })
    assert_equal 65, OodApi::EfficiencySettings.for('hpc', nil).cpu_strong
    assert_includes OodApi::EfficiencySettings.problems.join, 'cpu_strong'
  end

  def test_strong_is_checked_against_the_plain_value_in_force
    settings(efficiency: { cpu_strong: 90, cpu_plain: 95 })
    assert_equal [90, 95], [rules.cpu_strong, rules.cpu_plain]
    assert_empty OodApi::EfficiencySettings.problems
  end

  def test_a_lower_plain_threshold_pulls_the_default_strong_one_down
    settings(efficiency: { cpu_plain: 60, gpu_plain: 10 })
    assert_equal [60, 60, 10, 10], [rules.cpu_strong, rules.cpu_plain, rules.gpu_strong, rules.gpu_plain]
    problems = OodApi::EfficiencySettings.problems
    assert_equal 2, problems.size
    assert_includes problems.join, 'cpu_plain 60 is below the built-in cpu_strong 65; cpu_strong is taken as 60'
    assert_includes problems.join, 'gpu_plain 10'
  end

  def test_a_refused_strong_value_does_not_leave_the_default_above_plain
    settings(efficiency: { cpu_strong: 60, clusters: { hpc: { cpu_plain: 50 } } })
    assert_equal [50, 50], [rules.cpu_strong, rules.cpu_plain]
    assert_equal [60, 80], [rules('other').cpu_strong, rules('other').cpu_plain]
    assert_equal 2, OodApi::EfficiencySettings.problems.size
  end

  def test_a_bare_efficiency_key_has_no_problems
    settings(efficiency: nil)
    assert_empty OodApi::EfficiencySettings.problems
  end

  def test_sections_of_the_wrong_shape_are_problems
    settings(efficiency: { clusters: ['hpc'], off: 'time_unused' })
    assert_empty rules.off
    assert_equal 2, OodApi::EfficiencySettings.problems.size
    settings(efficiency: 'on')
    assert_equal ['efficiency must be a list of settings'], OodApi::EfficiencySettings.problems
    assert_equal 65, rules.cpu_strong
  end

  def test_problems_are_logged_once_per_change
    settings(efficiency: { cpu_strong: 150 })
    OodApi::Log.expects(:line).with(regexp_matches(/op=efficiency_settings.*cpu_strong/)).once
    rules
    rules
    OodApi::EfficiencySettings.problems
    settings(efficiency: { cpu_strong: 151 })
    OodApi::Log.expects(:line).with(regexp_matches(/op=efficiency_settings.*cpu_strong/)).once
    rules
  end

  def test_bad_settings_leave_the_served_tools_alone
    before = OodApi::Capabilities.enabled_tools
    settings(efficiency: { cpu_strong: 90 })
    assert_equal before, OodApi::Capabilities.enabled_tools
    assert_empty OodApi::Capabilities.problems
    assert_equal before, OodApi::Capabilities.enabled_tools
  end

  def from_yaml(text)
    settings(efficiency: YAML.safe_load(text, aliases: true, symbolize_names: true))
  end

  def test_an_unquoted_off_from_real_yaml_switches_a_rule_off_at_every_level
    from_yaml(<<~YAML)
      off: [time_unused]
      clusters:
        hpc:
          off: [gpu_unused]
          partitions:
            gpu:
              off: [memory_unused]
    YAML
    assert_equal ['time_unused'], rules('other').off.to_a
    assert_equal ['gpu_unused'], rules('hpc').off.to_a
    assert_equal ['memory_unused'], rules('hpc', 'gpu').off.to_a
    assert_empty OodApi::EfficiencySettings.problems
  end

  def test_an_unquoted_and_a_quoted_off_together_are_a_problem_and_the_quoted_one_wins
    from_yaml("off: [time_unused]\n\"off\": [gpu_unused]\n")
    assert_equal ['gpu_unused'], rules.off.to_a
    assert_equal 1, OodApi::EfficiencySettings.problems.size
    assert_match(/both an unquoted off/, OodApi::EfficiencySettings.problems.first)
  end

  def test_an_empty_or_malformed_section_leaves_the_served_tools_alone
    before = OodApi::Capabilities.enabled_tools
    [nil, 'on', { clusters: 3, bogus: 1 }].each do |value|
      settings(efficiency: value)
      assert_equal before, OodApi::Capabilities.enabled_tools
      assert_empty OodApi::Capabilities.problems
    end
  end
end
