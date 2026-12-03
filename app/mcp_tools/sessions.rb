# frozen_string_literal: true

require_relative 'base'
require_relative 'files'
require_relative '../handlers/sessions'
require_relative '../../lib/site_clusters'

module OodApi
  module Tools
    # MCP tool: list the user's interactive app sessions.
    class ListInteractiveSessionsTool < Base
      tool_name 'list_interactive_sessions'
      annotations(read_only_hint: true, destructive_hint: false, idempotent_hint: true, open_world_hint: false)
      description 'List the user\'s interactive app sessions (such as Jupyter, RStudio or a desktop) as the ' \
                  'Dashboard records them, newest first, with each one\'s app, status and job. The user ' \
                  'connects to, or deletes, a session on the Dashboard page this returns; no tool starts or ' \
                  'connects to one. Where cancel_job is offered, it ends a session given the session\'s ' \
                  'job id and cluster.'
      input_schema({ type: 'object', properties: {} })

      def self.run(**_params)
        sessions = audited('list_interactive_sessions') do
          Handlers::Sessions.list(clusters: SiteClusters.all)
        end
        if sessions.empty?
          page = Handlers::Sessions::SESSIONS_PAGE
          return text_response("You have no interactive sessions. Sessions are started from #{page}.")
        end

        lines = sessions.map do |s|
          "- #{McpText.line(s.title)} (#{McpText.line(s.app)}): #{s.status}, " \
            "job #{McpText.line(s.job_id)} on #{McpText.line(s.cluster_id)}, created #{s.created_at || 'N/A'}"
        end
        text_response("#{sessions.size} interactive session(s), newest first:\n#{lines.join("\n")}\n" \
                      "Sessions are connected to and deleted at #{Handlers::Sessions::SESSIONS_PAGE}")
      end
    end

    # MCP tool: list the interactive apps the site offers.
    class ListInteractiveAppsTool < Base
      COMPUTED_FORM = 'its form is built by the Dashboard when it opens, so what it asks for is not known ' \
                      'here; the form page shows the options'
      tool_name 'list_interactive_apps'
      annotations(read_only_hint: true, destructive_hint: false, idempotent_hint: true, open_world_hint: false)
      description 'List the interactive apps this site offers (such as Jupyter, RStudio or a desktop), each ' \
                  'with what its form asks for and the Dashboard page where the user starts a session. Use it ' \
                  'when the user wants to start an interactive session. No tool starts a session: the user ' \
                  'starts one from that page.'
      input_schema({ type: 'object', properties: {} })

      def self.run(**_params)
        apps = audited('list_interactive_apps') { Handlers::Sessions.apps }
        return text_response('This site offers no interactive apps.') if apps.empty?

        lines = apps.map do |a|
          about = McpText.line(a.description.split(/\n\s*\n/).first)
          about = ": #{about}" unless about.empty?
          asks = a.fields.map { |f| McpText.line(f) }.join(', ')
          asks = "\n  its form asks for: #{asks}" unless asks.empty?
          asks = "\n  #{COMPUTED_FORM}" if a.form_computed
          "- #{McpText.line(a.title)} (#{McpText.line(a.token)})#{about}#{asks}\n  " \
            "its session form is at #{McpText.line(a.launch_page)}"
        end
        text_response("Interactive apps:\n#{lines.join("\n")}")
      end
    end
  end
end
