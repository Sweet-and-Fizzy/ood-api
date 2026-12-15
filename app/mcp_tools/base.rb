# frozen_string_literal: true

require 'mcp'
require_relative '../handlers/audit'
require_relative '../handlers/errors'
require_relative '../../lib/capabilities'
require_relative '../../lib/process_user'

module OodApi
  module Tools
    # Shared behaviour for every MCP tool. A tool declares its schema and
    # implements `run`; this class records the call in the audit log and turns
    # a handler error into a tool error the model can read.
    class Base < MCP::Tool
      class << self
        SURFACE_KEY = :ood_api_surface

        # Entry point the mcp gem invokes. `server_context` names the surface
        # the call came in on (see OodApi.build_mcp_server).
        #
        # The site's settings are checked on every call, not only when the
        # tool list is built: they can change while the app is running, and a
        # tool switched off since then must stop working at once.
        def call(server_context: nil, **params)
          given = server_context && server_context[:surface]
          # A call that names no surface is answered as an outside client's.
          serving(given || :mcp) do
            return refuse_disabled unless enabled?(name_value)

            run(**params)
          end
        rescue Handlers::Error => e
          error_response(e.message)
        end

        # The surface for the length of one call, so that text naming another
        # tool names only the tools the same client can call.
        def serving(surface)
          before = Thread.current[SURFACE_KEY]
          Thread.current[SURFACE_KEY] = surface
          yield
        ensure
          Thread.current[SURFACE_KEY] = before
        end

        def surface
          Thread.current[SURFACE_KEY] || :mcp
        end

        # Whether `tool` is turned on for the surface this call came in on.
        def enabled?(tool)
          Capabilities.enabled?(tool, surface)
        end

        def refuse_disabled
          Handlers::Audit.emit_event(op: name_value, user: current_user, source: 'mcp', status: 'disabled')
          error_response("#{name_value} is not enabled at this site")
        end

        # The PUN runs as the authenticated user, so the OS user is the caller.
        # Audit lines and messages need a name even when nothing gives one.
        def current_user
          OodApi::ProcessUser.label
        end

        # The user a scheduler is asked about; nil when nothing names them,
        # which the job handlers refuse rather than ask about "unknown".
        def scheduler_user
          OodApi::ProcessUser.name
        end

        # Runs the block inside an audit record for `operation`.
        def audited(operation, **fields, &)
          Handlers::Audit.log(op: operation, user: current_user, source: 'mcp', **fields, &)
        end

        def text_response(text)
          MCP::Tool::Response.new([{ type: 'text', text: text }])
        end

        def error_response(message)
          MCP::Tool::Response.new([{ type: 'text', text: message }], error: true)
        end
      end
    end
  end
end
