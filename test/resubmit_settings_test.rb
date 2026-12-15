# frozen_string_literal: true

require_relative 'test_helper'
require_relative '../lib/resubmit_settings'

class ResubmitSettingsTest < Minitest::Test
  def limits(raw)
    OodApi::SiteConfig.stubs(:settings).returns({ resubmit: raw })
    OodApi::ResubmitSettings.current
  end

  def test_the_defaults
    assert_equal 3, limits(nil).max_reruns
    assert_nil limits(nil).max_core_hours
  end

  def test_a_site_sets_its_own
    given = limits({ 'max_reruns' => 1, 'max_core_hours' => 500, 'max_gpu_hours' => 2.5 })

    assert_equal [1, 500, 2.5], [given.max_reruns, given.max_core_hours, given.max_gpu_hours]
  end

  def test_a_value_that_cant_be_used_is_logged_and_taken_as_the_strictest
    OodApi::Log.expects(:line).at_least(3)
    given = limits({ 'max_reruns' => 50, 'max_core_hours' => -1, 'max_gpu_hours' => 'lots', 'typo' => 1 })

    assert_equal [0, 0, 0], [given.max_reruns, given.max_core_hours, given.max_gpu_hours]
  end
end
