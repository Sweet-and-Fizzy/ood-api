# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../../app/mcp_tools/sessions'

class SessionToolsTest < Minitest::Test
  include OodApi::Tools

  S = Handlers::Sessions

  def text(result)
    result.to_h[:content].first[:text]
  end

  def an_app(**fields)
    S::App.new(token: 'sys/desktop', title: 'Desktop', description: 'A desktop on a compute node', fields: [],
               form_computed: false, launch_page: '/pun/sys/dashboard/batch_connect/sys/desktop/session_contexts/new',
               **fields)
  end

  def test_an_app_with_a_computed_form_points_to_its_form_page
    S.stubs(:apps).returns([an_app(form_computed: true)])

    out = text(ListInteractiveAppsTool.call(server_context: nil))
    assert_includes out, '- Desktop (sys/desktop): A desktop on a compute node'
    assert_includes out, ListInteractiveAppsTool::COMPUTED_FORM
    assert_includes out, 'its session form is at /pun/sys/dashboard/batch_connect/sys/desktop/session_contexts/new'
  end

  def test_no_sessions_says_where_they_are_started
    OodApi::SiteClusters.stubs(:all).returns([])
    S.stubs(:list).returns([])

    out = text(ListInteractiveSessionsTool.call(server_context: nil))
    assert_equal "You have no interactive sessions. Sessions are started from #{S::SESSIONS_PAGE}.", out
  end

  def test_an_app_whose_form_asks_for_fields_lists_them
    S.stubs(:apps).returns([an_app(fields: ['Number of hours', 'Partition'])])

    out = text(ListInteractiveAppsTool.call(server_context: nil))
    assert_includes out, 'its form asks for: Number of hours, Partition'
    refute_includes out, ListInteractiveAppsTool::COMPUTED_FORM
  end
end
