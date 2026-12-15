# frozen_string_literal: true

require 'ipaddr'
require 'sinatra/base'
# Rack autoloads these; require them explicitly so QueryParser::QueryLimitError
# and the multipart error classes are defined by the time the error handlers
# below reference them.
require 'rack/query_parser'
require 'rack/multipart'
require 'json'
require 'etc'
require 'fileutils'
require 'set'
require 'ood_core'
require_relative '../lib/api_token'
require_relative '../lib/app_auth'
require_relative '../lib/process_user'
require_relative '../lib/origin_check'
require_relative '../lib/capabilities'
require_relative '../lib/site_clusters'
require_relative 'handlers/audit'
require_relative 'handlers/clusters'
require_relative 'handlers/jobs'
require_relative 'handlers/resubmit'
require_relative 'handlers/job_check'
require_relative 'handlers/reservations'
require_relative 'handlers/job_details'
require_relative 'handlers/files'
require_relative 'handlers/env'
require_relative 'handlers/context'
require_relative 'handlers/check_my_jobs'
require_relative 'handlers/sessions'
require_relative 'handlers/software'
require_relative 'handlers/usage'
require_relative 'handlers/projects'

module OodApi
  # Refuses multipart bodies before Sinatra sees them. Rack parses a multipart
  # body, spooling each part to a temp file, as soon as anything reads
  # `params`, and Sinatra does that before any filter runs. That let a caller
  # who had not authenticated write tens of megabytes to the web node's disk.
  # Nothing in this API takes multipart, so it is turned away unread.
  class RejectMultipart
    BODY = { error:   'unsupported_media_type',
             message: 'multipart bodies are not accepted; send application/json' }.to_json.freeze

    def initialize(app)
      @app = app
    end

    def call(env)
      return @app.call(env) unless env['CONTENT_TYPE'].to_s.strip.downcase.start_with?('multipart/')

      [415, { 'content-type' => 'application/json' }, [BODY]]
    end
  end

  # The REST API: authentication, request checks and one route per operation.
  # The work itself is in the Handlers modules, which the MCP tools share.
  class App < Sinatra::Base
    use RejectMultipart

    # Errors are always answered by the handlers below. In development
    # Sinatra would otherwise show its HTML debug page and skip them, which
    # is what a dev app under /pun/dev runs as.
    set :show_exceptions, false

    # Rack::Protection replaces the JSON 403 for a cross-site request with a
    # plain "Forbidden". The filter below refuses those requests first, so the
    # protection steps aside for them and the JSON error is kept.
    set :protection, allow_if: lambda { |env|
      env['PATH_INFO'].to_s.start_with?('/api/v1/') && OodApi::OriginCheck.cross_site?(env)
    }

    # Sinatra would print every error and its backtrace to the log before
    # the handlers below run, including the ones they turn into an ordinary
    # 4xx. It also formats the message itself, and one that is not valid
    # UTF-8, as a scheduler's can be, raised from there and took the request
    # down with it. Errors are recorded by the audit line and, when nothing
    # expected them, by the handler for StandardError.
    set :dump_errors, false

    # Sinatra 4 checks the Host header, and outside production and test it
    # allows only localhost. In a PUN that check is switched off: Host there
    # is the portal's name, which this app has no reliable way to know, and
    # nothing reaches the app except through Apache, which has authenticated
    # the request first.
    #
    # Anywhere else only a loopback Host is served, whatever environment
    # Sinatra is running as. The development server has no Apache and no
    # authentication, and this is what stops a page on another site from
    # pointing its own hostname at 127.0.0.1 and calling the API from the
    # developer's browser.
    LOOPBACK_HOSTS = ['localhost', IPAddr.new('127.0.0.1'), IPAddr.new('::1')].freeze
    set :host_authorization, { permitted_hosts: SiteConfig.behind_portal? ? [] : LOOPBACK_HOSTS }

    def self.clusters
      SiteClusters.all
    end

    # JSON content type for all responses
    before do
      content_type :json
    end

    # No CORS headers are set here on purpose. This app is served under the
    # OOD proxy at /pun/sys/ood-api, so its browser clients are same-origin
    # (see docs/api.md) and its programmatic clients (curl, MCP) send a
    # bearer token server-to-server without a CORS preflight. The only
    # genuinely cross-origin surface — the /.well-known/oauth-* discovery
    # documents — is served by Apache, which sets its own
    # Access-Control-Allow-Origin (see docs/mcp-auth.md). A wildcard here
    # would grant any website scripted access to a logged-in user's session
    # without protecting anything. If a site ever fronts this API with a
    # cross-origin SPA, add an explicit, origin-scoped allow-list then.

    # Authentication is the first filter, so an unauthenticated caller does not
    # learn the configured size limits. `authenticate!` reads only request.env,
    # never `params`, so it does not trigger the body parse the size filter
    # exists to prevent. One exception: Sinatra parses the body before any
    # filter runs, so a body Rack cannot parse is rejected before auth. See the
    # Rack::BadRequest handlers below.
    before '/api/v1/*' do
      refuse_unless_served!(Capabilities.rest?, 'The REST API')
      authenticate!
    end

    # Every route under /api/v1 names the tool it stands for, so one setting
    # covers both surfaces (see OodApi::Capabilities). The check is attached to
    # the route itself rather than made by matching the path a second time,
    # because any second matcher can disagree with Sinatra's about which route
    # a path is: Sinatra accepts `/api/v1/%66iles` for `/api/v1/files`.
    #
    #   get '/api/v1/jobs', tool: 'list_jobs' do ... end
    set(:tool) do |name|
      rest_tools << name
      condition { require_tool!(name) }
    end

    # A route that serves more than one tool names them all, and picks the
    # one a request is for in its own body, with require_tool!.
    #
    #   post '/api/v1/files', tools: ['create_directory', 'write_file'] do ... end
    set(:tools) do |*names|
      rest_tools.merge(names)
    end

    # The names of the tools the routes below serve.
    def self.rest_tools
      @rest_tools ||= Set.new
    end

    # See OodApi::OriginCheck. Applied to every request, reads included: a
    # cross-site page cannot read the response, but it could still make the
    # app do work as the user (query the scheduler, fetch quota URLs, write
    # audit lines). Requests that carry neither header are unaffected.
    before '/api/v1/*' do
      next unless OodApi::OriginCheck.cross_site?(request.env)

      Handlers::Audit.emit_event(op: 'origin_check', user: current_user, source: 'rest', status: 'denied',
                                 path: request.path_info, origin: request.env['HTTP_ORIGIN'])
      halt_error(403, 'forbidden', 'Cross-site requests are not allowed')
    end

    # CSRF defense for state-changing requests.
    #
    # With OOD's default `AuthType openid-connect`, Apache authenticates via
    # the `mod_auth_openidc_session` cookie — which a browser attaches to a
    # cross-origin form post automatically. An attacker page could therefore
    # POST or PUT here as a logged-in user. The absence of CORS headers stops
    # them reading the response, but not the write landing.
    #
    # An HTML form can only send `application/x-www-form-urlencoded`,
    # `multipart/form-data`, or `text/plain`; anything else triggers a
    # preflight, which our missing CORS headers then fail. Requiring JSON is
    # therefore a complete defense against form-based CSRF and costs a
    # legitimate client nothing — every documented example already sends it.
    #
    # Deliberately not exempted: the presence of an `X-OOD-API-Token` header.
    # A form cannot set it, so it looks like proof the request is not a form
    # post — but presence is not validity. `AppAuth.extract_token` only reads
    # the header; in the default configuration (`OOD_API_APP_TOKENS` unset)
    # nothing downstream validates it either, so any non-empty value would
    # disable this check on exactly the configuration it exists to protect.
    before '/api/v1/*' do
      next unless ['POST', 'PUT', 'PATCH', 'DELETE'].include?(request.request_method)
      next if request.media_type.to_s.downcase == 'application/json'
      # DELETE only. Clients send no body and no Content-Type on a delete, and
      # both curl and Rack fill in a default one regardless, so it cannot be
      # judged on media type — but no HTML form can issue a DELETE either.
      #
      # Keying this on body length instead would reopen the hole: a form with
      # no fields posts an EMPTY body with a form content type, which let
      # cross-origin touch, mkdir, hold and release through.
      next if request.request_method == 'DELETE'

      halt_error(415, 'unsupported_media_type',
                 'State-changing requests require Content-Type: application/json')
    end

    # Reject oversized bodies before anything touches `params`.
    #
    # Sinatra resolves `params` lazily, and Rack parses the body when it does.
    # A client that omits Content-Type gets the form-encoded default, so Rack
    # tries to parse a multi-megabyte upload as a form and raises
    # Rack::QueryParser::QueryLimitError from inside `params` — before any
    # route code runs, and well below our own write limit. Checking
    # content_length uses only headers, so it never triggers a parse.
    before '/api/v1/*' do
      max_write = Handlers::Files::MAX_FILE_WRITE
      next if request.content_length.to_i <= max_write

      # Generic wording: this filter guards every endpoint, and most of them
      # (job submission, for one) involve no file at all.
      halt_error(413, 'payload_too_large', "Request body too large (max #{max_write} bytes)")
    end

    # Belt and braces: if a body still reaches Rack's parser and blows its
    # query limit, report it as 413 rather than an unexplained 500.
    error Rack::QueryParser::QueryLimitError do
      halt_error(413, 'payload_too_large', 'Request body too large to parse')
    end

    # Malformed bodies Rack rejects while parsing.
    #
    # Sinatra's dispatch! merges @request.params before it runs `before`
    # filters, so the body parse happens upstream of authenticate!. A
    # multipart body with too many parts escaped as a bare 500 to a caller
    # who had not authenticated.
    #
    # Rack::BadRequest is the marker these share, but it is a module mixed
    # into classes with unrelated superclasses (EmptyContentError < EOFError)
    # and Sinatra's `error` matches on classes, so name them. Built by
    # filtering so a Rack version missing one of these still loads.
    MULTIPART_ERRORS = [
      :EmptyContentError, :MultipartPartLimitError, :MultipartTotalPartLimitError, :Error
    ].filter_map { |n| Rack::Multipart.const_get(n) if Rack::Multipart.const_defined?(n) }.freeze

    MULTIPART_ERRORS.each do |klass|
      error klass do
        halt_error(400, 'bad_request', 'Malformed request body')
      end
    end

    # Last line of defence for the body Sinatra rejects before any handler of
    # ours can see it. A malformed multipart body is caught inside Sinatra's
    # own dispatch, which emits an HTML 400 quoting the Rack exception —
    # "Invalid multipart/form-data: Rack::Multipart::EmptyContentError" — to a
    # caller who has not authenticated. No `error` block can intercept that,
    # because it never becomes an exception this app handles.
    #
    # Rewriting it here keeps two promises the rest of the app makes: every
    # response is JSON, and an unauthenticated caller learns nothing about the
    # internals. Only non-JSON error bodies are touched, so a route's own
    # response is never rewritten.
    after do
      next if response.status < 400
      next if response.content_type.to_s.include?('json')

      content_type :json
      payload = if response.status >= 500
                  { error: 'internal_error', message: 'An unexpected error occurred' }
                elsif response.status == 404
                  { error: 'not_found', message: 'There is nothing at this address' }
                else
                  { error: 'bad_request', message: 'Malformed request' }
                end
      body(payload.to_json)
    end

    # An operation the site's scheduler adapter does not implement — e.g.
    # `accounts` on an adapter with no accounting support. Distinct from
    # AdapterError (503), which means the adapter is present but failed.
    error Handlers::NotSupportedError do
      halt_error(501, 'not_implemented', env['sinatra.error'].message)
    end

    # Default status for every handler error, so a route that omits a rescue
    # degrades to the right code instead of an unexplained 500. Routes keep
    # their own rescues only where they need a different status than the
    # default (PayloadTooLargeError is 400 on a read, since there the client
    # asked for too much rather than sent too much; a scheduler refusing a job
    # is 422), and a route-level rescue always wins over these.
    #
    # The rescue lists had drifted apart per route: PUT /files 500'd on
    # NotFoundError, POST /files on StorageError, GET /files on
    # ValidationError. Enumerating them centrally is what keeps that from
    # silently recurring as routes are added.
    HANDLER_ERRORS = {
      Handlers::NotFoundError                 => [404, 'not_found'],
      Handlers::ValidationError               => [400, 'bad_request'],
      Handlers::ForbiddenError                => [403, 'forbidden'],
      Handlers::PayloadTooLargeError          => [413, 'payload_too_large'],
      Handlers::StorageError                  => [507, 'insufficient_storage'],
      Handlers::FilesystemError               => [503, 'service_unavailable'],
      Handlers::ConfigurationError            => [503, 'service_unavailable'],
      Handlers::AdapterError                  => [503, 'service_unavailable'],
      # Same status as its parent, listed so the mapping survives any future
      # change to AdapterError's default.
      Handlers::SchedulerUnavailableError     => [503, 'service_unavailable'],
      Handlers::Projects::LauncherUnavailable => [503, 'service_unavailable'],
      Handlers::Projects::ProjectUnavailable  => [503, 'service_unavailable']
    }.freeze
    HANDLER_ERRORS.each do |klass, (code, type)|
      error klass do
        halt_error(code, type, env['sinatra.error'].message)
      end
    end

    # The Project Manager's list of projects, or a project's own files, could
    # not be read. That says nothing about whether the user has projects.
    error Handlers::Projects::Unavailable do
      halt_error(503, 'service_unavailable',
                 "The Project Manager's projects could not be read: #{env['sinatra.error'].message}")
    end

    error Sinatra::NotFound do
      halt_error(404, 'not_found', 'There is nothing at this address')
    end

    # A query string or form body Sinatra could not parse.
    error Sinatra::BadRequest do
      halt_error(400, 'bad_request', 'Malformed request')
    end

    # Anything no handler expected. The log gets the class, the message and
    # where it came from; the caller gets none of that.
    error Exception do
      err = env['sinatra.error']
      Handlers::Audit.emit_event(op: 'unhandled_error', user: current_user, source: 'rest', status: 'error',
                                 error: "#{err.class}: #{err.message}", at: Array(err.backtrace).first(5).join(' | '),
                                 path: request.path_info)
      halt_error(500, 'internal_error', 'An unexpected error occurred')
    end

    # Safety net. LoadError and NotImplementedError descend from ScriptError,
    # not StandardError, so neither a bare `rescue` nor Sinatra's default
    # handling catches them; without this they surface as an empty 500.
    error ScriptError do
      halt_error(500, 'internal_error', "Adapter error: #{env['sinatra.error'].message}")
    end

    # Health check (no app token required). Also where an admin sees what
    # their settings produced: `disabled` when the site turned every surface
    # off, `misconfigured` (503) when the settings could not be understood.
    get '/health' do
      problems = Capabilities.problems
      state = if problems.any? then 'misconfigured'
              elsif Capabilities.rest? || Capabilities.mcp? || Capabilities.local? then 'ok'
              else
                'disabled'
              end
      status 503 if problems.any?
      { status: state, rest: Capabilities.health_mode(:rest), mcp: Capabilities.health_mode(:mcp),
        local: Capabilities.health_mode(:local), tools: Capabilities.site_tools.to_a.sort,
        tools_by_surface: Capabilities::SURFACES.to_h { |s| [s, Capabilities.enabled_tools(s).to_a.sort] },
        app_tokens: AppAuth.enabled?,
        file_access: Handlers::Files.access_mode, from_environment: Capabilities.from_environment,
        settings: SiteConfig.settings_source, env: SiteConfig.env_source,
        problems: problems }.to_json
    end

    # ============ Clusters ============

    get '/api/v1/clusters', tool: 'list_clusters' do
      clusters = Handlers::Audit.log(op: 'list_clusters', user: current_user, source: 'rest') do
        Handlers::Clusters.list(clusters: self.class.clusters)
      end
      { data: clusters.map { |c| cluster_json(c) } }.to_json
    end

    get '/api/v1/clusters/:id', tool: 'get_cluster' do
      cluster = Handlers::Audit.log(op: 'get_cluster', user: current_user, source: 'rest', cluster: params[:id]) do
        Handlers::Clusters.get(clusters: self.class.clusters, id: params[:id])
      end
      { data: cluster_json(cluster) }.to_json
    end

    # ============ Accounts ============

    get '/api/v1/accounts', tool: 'list_accounts' do
      halt_bad_request('Missing cluster parameter') unless params[:cluster] && !params[:cluster].empty?

      accounts = Handlers::Audit.log(op: 'list_accounts', user: current_user, source: 'rest',
                                     cluster: params[:cluster]) do
        Handlers::Clusters.accounts(clusters: self.class.clusters, id: params[:cluster])
      end
      { data: accounts.map(&:to_h) }.to_json
    end

    # ============ Queues ============

    get '/api/v1/queues', tool: 'list_queues' do
      halt_bad_request('Missing cluster parameter') unless params[:cluster] && !params[:cluster].empty?

      queues, access = Handlers::Audit.log(op: 'list_queues', user: current_user, source: 'rest',
                                           cluster: params[:cluster]) do
        Handlers::Clusters.queues_with_access(clusters: self.class.clusters, id: params[:cluster])
      end
      data = queues.map do |queue|
        found = access[queue.name]
        found ? queue.to_h.merge(access: Handlers::PartitionAccess.summary(found)) : queue.to_h
      end
      { data: data }.to_json
    end

    # ============ Cluster Info ============

    get '/api/v1/cluster_info', tool: 'get_cluster_info' do
      halt_bad_request('Missing cluster parameter') unless params[:cluster] && !params[:cluster].empty?

      info = Handlers::Audit.log(op: 'cluster_info', user: current_user, source: 'rest', cluster: params[:cluster]) do
        Handlers::Clusters.info(clusters: self.class.clusters, id: params[:cluster])
      end
      { data: info.to_h }.to_json
    end

    # ============ Jobs ============

    get '/api/v1/jobs', tool: 'list_jobs' do
      halt_bad_request('Missing cluster parameter') unless params[:cluster] && !params[:cluster].empty?

      jobs, cluster = Handlers::Audit.log(op: 'list_jobs', user: current_user, source: 'rest',
                                          cluster: params[:cluster]) do
        Handlers::Jobs.list(
          clusters:   self.class.clusters,
          cluster_id: params[:cluster],
          user:       OodApi::ProcessUser.name
        )
      end
      { data: jobs.map { |j| job_json(j, cluster) } }.to_json
    end

    get '/api/v1/jobs/historic', tool: 'list_historic_jobs' do
      halt_bad_request('Missing cluster parameter') unless params[:cluster] && !params[:cluster].empty?

      jobs, cluster, left_out, days_read = Handlers::Audit.log(op: 'list_historic_jobs', user: current_user,
                                                               source: 'rest', cluster: params[:cluster]) do
        Handlers::Jobs.historic(
          clusters:   self.class.clusters,
          cluster_id: params[:cluster],
          user:       OodApi::ProcessUser.name,
          days:       Handlers::Jobs.history_days(params[:days])
        )
      end
      body = { data: jobs.map { |j| job_json(j, cluster) } }
      body[:left_out] = left_out if left_out.positive?
      body[:days_read] = days_read if days_read
      body.to_json
    end

    # Declared before /jobs/:id, which would otherwise take "check" as a job id.
    get '/api/v1/jobs/check', tool: 'check_my_jobs' do
      cluster = scalar_param!(:cluster)
      cluster = nil if cluster.to_s.empty?
      days = text_param!(:days)

      result = Handlers::Audit.log(op: 'check_my_jobs', user: current_user, source: 'rest', cluster: cluster) do
        Handlers::CheckMyJobs.run(clusters: self.class.clusters, cluster_id: cluster, user: OodApi::ProcessUser.name,
                                  days: days, include_sessions: truthy_param?(:include_sessions))
      end
      { data: check_json(result) }.to_json
    end

    get '/api/v1/jobs/:id', tool: 'get_job' do
      halt_bad_request('Missing cluster parameter') unless params[:cluster] && !params[:cluster].empty?

      job, cluster = Handlers::Audit.log(op: 'get_job', user: current_user, source: 'rest', cluster: params[:cluster],
                                         job_id: params[:id]) do
        Handlers::Jobs.get(
          clusters:   self.class.clusters,
          cluster_id: params[:cluster],
          job_id:     params[:id]
        )
      end
      details = Handlers::JobDetails.of(job, cluster.job_config[:adapter],
                                        read_files: Handlers::JobDetails.own?(job))
      reservations = Handlers::Reservations.in_the_way(cluster, job).map { |found| Handlers::Reservations.summary(found) }
      details[:reservations] = reservations unless reservations.empty?
      { data: job_json(job, cluster).merge(details: details) }.to_json
    end

    post '/api/v1/jobs', tool: 'submit_job' do
      body = submission_body
      job_info, cluster = Handlers::Audit.log(op: 'submit_job', user: current_user, source: 'rest',
                                              **submission_audit(body)) do
        Handlers::Jobs.submit(**submission(body))
      end
      status 201
      { data: job_json(job_info, cluster) }.to_json
    rescue JSON::ParserError
      halt_bad_request('Invalid JSON in request body')
    rescue Handlers::SchedulerUnavailableError => e
      halt_service_unavailable(e.message)
    rescue Handlers::AdapterError => e
      halt_unprocessable(e.message)
    end

    # What a resubmission would run, without running it.
    post '/api/v1/jobs/:id/resubmit/check', tool: 'check_resubmit_job' do
      body = parse_json_object(read_body!)
      plan = Handlers::Audit.log(op: 'check_resubmit_job', user: current_user, source: 'rest',
                                 cluster: body['cluster'], job_id: params[:id], changes: body['changes'].to_json) do
        Handlers::Resubmit.plan(clusters: self.class.clusters, cluster_id: body['cluster'], job_id: params[:id],
                                changes: body['changes'])
      end
      { data: plan.to_h }.to_json
    rescue JSON::ParserError
      halt_bad_request('Invalid JSON in request body')
    rescue Handlers::Error => e
      halt_resubmit_error(e)
    end

    post '/api/v1/jobs/:id/resubmit', tool: 'resubmit_job' do
      body = parse_json_object(read_body!)
      info, cluster, plan = Handlers::Audit.log(op: 'resubmit_job', user: current_user, source: 'rest',
                                                cluster: body['cluster'], job_id: params[:id],
                                                changes: body['changes'].to_json) do
        Handlers::Resubmit.submit(clusters: self.class.clusters, cluster_id: body['cluster'], job_id: params[:id],
                                  changes: body['changes'], plan_id: body['plan_id'])
      end
      Handlers::Audit.emit_event(op: 'resubmit_job_submitted', user: current_user, source: 'rest', cluster: cluster.id,
                                 **Handlers::Resubmit.audit_fields(plan, info))
      status 201
      { data: job_json(info, cluster).merge(resubmitted: plan.to_h.except(:script)) }.to_json
    rescue JSON::ParserError
      halt_bad_request('Invalid JSON in request body')
    rescue Handlers::Error => e
      halt_resubmit_error(e)
    end

    # The same body as POST /api/v1/jobs. Slurm's answer, accept or refuse,
    # is a 200; a job that could not be checked is an error, as for a
    # submission.
    post '/api/v1/jobs/test', tool: 'check_submit_job' do
      body = submission_body
      result = Handlers::Audit.log(op: 'check_submit_job', user: current_user, source: 'rest',
                                   **submission_audit(body)) do
        Handlers::JobCheck.check(**submission(body))
      end
      { data: Handlers::JobCheck.summary(result) }.to_json
    rescue JSON::ParserError
      halt_bad_request('Invalid JSON in request body')
    rescue Handlers::Error => e
      halt_check_error(e)
    end

    delete '/api/v1/jobs/:id', tool: 'cancel_job' do
      halt_bad_request('Missing cluster parameter') unless params[:cluster] && !params[:cluster].empty?

      result = Handlers::Audit.log(op: 'cancel_job', user: current_user, source: 'rest', cluster: params[:cluster],
                                   job_id: params[:id]) do
        Handlers::Jobs.cancel(
          clusters:   self.class.clusters,
          cluster_id: params[:cluster],
          job_id:     params[:id]
        )
      end
      { data: result }.to_json
    rescue Handlers::SchedulerUnavailableError => e
      halt_service_unavailable(e.message)
    rescue Handlers::AdapterError => e
      halt_unprocessable(e.message)
    end

    post '/api/v1/jobs/:id/hold', tool: 'hold_job' do
      halt_bad_request('Missing cluster parameter') unless params[:cluster] && !params[:cluster].empty?

      result = Handlers::Audit.log(op: 'hold_job', user: current_user, source: 'rest', cluster: params[:cluster],
                                   job_id: params[:id]) do
        Handlers::Jobs.hold(clusters: self.class.clusters, cluster_id: params[:cluster], job_id: params[:id])
      end
      { data: result }.to_json
    rescue Handlers::SchedulerUnavailableError => e
      halt_service_unavailable(e.message)
    rescue Handlers::AdapterError => e
      halt_unprocessable(e.message)
    end

    post '/api/v1/jobs/:id/release', tool: 'release_job' do
      halt_bad_request('Missing cluster parameter') unless params[:cluster] && !params[:cluster].empty?

      result = Handlers::Audit.log(op: 'release_job', user: current_user, source: 'rest', cluster: params[:cluster],
                                   job_id: params[:id]) do
        Handlers::Jobs.release(clusters: self.class.clusters, cluster_id: params[:cluster], job_id: params[:id])
      end
      { data: result }.to_json
    rescue Handlers::SchedulerUnavailableError => e
      halt_service_unavailable(e.message)
    rescue Handlers::AdapterError => e
      halt_unprocessable(e.message)
    end

    # ============ Files ============

    # List directory contents or get file metadata
    get '/api/v1/files', tool: 'list_files' do
      path = path_param!

      result = Handlers::Audit.log(op: 'list_files', user: current_user, source: 'rest', path: path) do
        Handlers::Files.list(path: path)
      end

      if result.is_a?(Array)
        { data: result.map { |p| file_json(p) } }.to_json
      else
        { data: file_json(result) }.to_json
      end
    end

    # Read file contents
    get '/api/v1/files/content', tool: 'read_file' do
      path = path_param!

      # Validate before to_i: "abc".to_i is 0 (silently returning an empty
      # body) and a negative reaches File.read, which raises ArgumentError.
      max_size = parse_max_size(params[:max_size])

      body = Handlers::Audit.log(op: 'read_file', user: current_user, source: 'rest', path: path) do
        Handlers::Files.read(path: path, max_size: max_size)
      end
      # Set only on success. Setting it before the read left every error on
      # this route carrying an octet-stream content type, which the `after`
      # filter then treats as a non-JSON error body and overwrites with a
      # generic one — so a 404 reported {"error":"bad_request"}. This is the
      # only route that overrides the content type, and the sibling
      # GET /api/v1/files returns the correct body for the same conditions.
      content_type 'application/octet-stream'
      body
    rescue Handlers::PayloadTooLargeError => e
      halt_bad_request(e.message)
    end

    # Find files by name under a directory
    get '/api/v1/files/find', tool: 'find_files' do
      path = path_param!
      name = text_param!(:name)
      halt_bad_request('Missing name parameter') if name.nil? || name.empty?
      order = text_param!(:order)

      result = Handlers::Audit.log(op: 'find_files', user: current_user, source: 'rest', path: path) do
        Handlers::Files.find(path: path, name: name, order: order)
      end
      { data: { matches:   result[:matches].map { |entry| file_json(entry) }, found: result[:found],
                truncated: result[:truncated], limits: result[:limits], skipped: result[:skipped] } }.to_json
    end

    # Facts about a file without its content; see Handlers::Files.info.
    get '/api/v1/files/info', tool: 'file_info' do
      path = path_param!
      result = Handlers::Audit.log(op: 'file_info', user: current_user, source: 'rest', path: path) do
        Handlers::Files.info(path: path)
      end
      { data: result }.to_json
    end

    # Create file or directory
    # Makes a directory or an empty file, which are different tools over MCP.
    post '/api/v1/files', tools: ['create_directory', 'write_file'] do
      require_tool!(params[:type] == 'directory' ? 'create_directory' : 'write_file')
      path = path_param!

      if params[:type] == 'directory'
        result = Handlers::Audit.log(op: 'create_directory', user: current_user, source: 'rest', path: path) do
          Handlers::Files.mkdir(path: path)
        end
      else
        halt_bad_request('Use PUT to write file contents') unless truthy_param?(:touch)
        result = Handlers::Audit.log(op: 'touch_file', user: current_user, source: 'rest', path: path) do
          Handlers::Files.touch(path: path)
        end
      end

      status 201
      { data: file_json(result) }.to_json
    end

    # Write file contents
    put '/api/v1/files', tool: 'write_file' do
      path = path_param!

      # Limit request body size to prevent memory exhaustion
      max_write = Handlers::Files::MAX_FILE_WRITE
      content_length = request.content_length.to_i
      halt_error(413, 'payload_too_large', "File too large (max #{max_write} bytes)") if content_length > max_write

      content = request.body.read(max_write + 1) || ''
      halt_error(413, 'payload_too_large', "File too large (max #{max_write} bytes)") if content.bytesize > max_write

      append = params[:append] == 'true'
      result = Handlers::Audit.log(op: 'write_file', user: current_user, source: 'rest', path: path) do
        Handlers::Files.write(path: path, content: content, append: append)
      end
      { data: file_json(result) }.to_json
    end

    # Delete file or directory
    delete '/api/v1/files', tool: 'delete_file' do
      path = path_param!

      result = Handlers::Audit.log(op: 'delete_file', user: current_user, source: 'rest', path: path) do
        Handlers::Files.delete(path: path, recursive: params[:recursive] == 'true')
      end
      { data: result }.to_json
    end

    # ============ Environment Variables ============

    get '/api/v1/env', tool: 'list_env' do
      prefix = scalar_param!(:prefix)
      vars = Handlers::Audit.log(op: 'list_env', user: current_user, source: 'rest') do
        Handlers::Env.list(prefix: prefix)
      end
      { data: vars }.to_json
    end

    get '/api/v1/env/:name', tool: 'get_env' do
      result = Handlers::Audit.log(op: 'get_env', user: current_user, source: 'rest') do
        Handlers::Env.get(name: params[:name])
      end
      { data: result }.to_json
    end

    # ============ Interactive Sessions ============

    get '/api/v1/sessions', tool: 'list_interactive_sessions' do
      sessions = Handlers::Audit.log(op: 'list_interactive_sessions', user: current_user, source: 'rest') do
        Handlers::Sessions.list(clusters: self.class.clusters)
      end
      { data: sessions.map { |s| session_json(s) } }.to_json
    end

    get '/api/v1/interactive_apps', tool: 'list_interactive_apps' do
      apps = Handlers::Audit.log(op: 'list_interactive_apps', user: current_user, source: 'rest') do
        Handlers::Sessions.apps
      end
      { data: apps.map { |a| interactive_app_json(a) } }.to_json
    end

    # ============ Software ============

    get '/api/v1/software', tool: 'list_software' do
      name = text_param!(:name)
      cluster = scalar_param!(:cluster)

      result = Handlers::Audit.log(op: 'list_software', user: current_user, source: 'rest', cluster: cluster) do
        Handlers::Software.find(clusters: self.class.clusters, name: name, cluster_id: cluster)
      end
      { data: software_json(result) }.to_json
    end

    # ============ Quotas and Balances ============

    get '/api/v1/usage', tool: 'get_quota_and_balance' do
      usage = Handlers::Audit.log(op: 'get_quota_and_balance', user: current_user, source: 'rest') do
        Handlers::Usage.for(OodApi::ProcessUser.name)
      end
      { data: usage_json(usage) }.to_json
    end

    # ============ Projects ============

    get '/api/v1/projects', tool: 'list_projects' do
      result = Handlers::Audit.log(op: 'list_projects', user: current_user, source: 'rest') do
        Handlers::Projects.list
      end
      { data: { projects: result[:projects].map { |p| project_json(p) }, more: result[:more] } }.to_json
    end

    get '/api/v1/projects/:id', tool: 'get_project' do
      details = Handlers::Audit.log(op: 'get_project', user: current_user, source: 'rest', project_id: params[:id]) do
        Handlers::Projects.get(params[:id], clusters: self.class.clusters)
      end
      { data: project_details_json(details) }.to_json
    end

    # The Dashboard page where the user checks the launcher's form and
    # submits it. Nothing is submitted here.
    get '/api/v1/projects/:id/launchers/:launcher_id', tool: 'open_launcher' do
      project, launcher = Handlers::Audit.log(op: 'open_launcher', user: current_user, source: 'rest',
                                              project_id: params[:id], launcher_id: params[:launcher_id]) do
        Handlers::Projects.launcher(params[:id], params[:launcher_id])
      end
      { data: launcher_json(launcher).merge(project_id: project.id, project_name: json_safe(project.name),
                                            submitted: false) }.to_json
    end

    # ============ Context ============

    # Site policy for assistants. Not a tool: always served.
    get '/api/v1/context' do
      content = Handlers::Audit.log(op: 'read_context', user: current_user, source: 'rest') do
        Handlers::Context.read
      end
      { data: { content: content } }.to_json
    end

    # ============ Helpers ============

    # Accepted spellings for a boolean query param. See truthy_param?.
    TRUTHY_PARAM_VALUES = ['true', '1', 'yes', 'on'].freeze

    private

    # 404 for a surface the site turned off, 503 when the settings could not
    # be understood and nothing is served until they are fixed.
    def refuse_unless_served!(served, surface)
      return if served

      if Capabilities.problems.any?
        halt_error(503, 'misconfigured', "#{surface} is off because this site's settings could not be understood")
      end

      halt_error(404, 'not_found', "#{surface} is not enabled at this site")
    end

    # Refuses the request unless the site has turned `tool` on.
    def require_tool!(tool)
      return true if Capabilities.enabled?(tool, :rest)

      Handlers::Audit.emit_event(op: tool, user: current_user, source: 'rest', status: 'disabled',
                                 path: request.path_info)
      halt_error(403, 'forbidden', "#{tool} is not enabled at this site")
    end

    # See OodApi::AppAuth. The same rule guards the MCP transport, so both
    # surfaces enforce app tokens identically.
    def authenticate!
      Handlers::Audit.context = nil
      result = OodApi::AppAuth.authenticate(request.env)
      if result == false
        # Every other refusal in this app leaves a record; a rejected token did
        # not, because Audit.log wraps an operation and a failed auth has none.
        # That made repeated guesses against a 256-bit app token invisible in
        # the PUN log, which is the only place this app records anything. The
        # token itself is never logged — only that one was presented and
        # refused.
        Handlers::Audit.emit_event(op: 'authenticate', user: current_user, source: 'rest',
                                   status: 'denied', path: request.path_info)
        halt_unauthorized
      end

      Handlers::Audit.context = { token_id: result.id } if result
    end

    def current_user
      # In OOD's PUN architecture, the app runs as the authenticated user.
      # Audit lines and messages need a name even when nothing gives one.
      OodApi::ProcessUser.label
    end

    def cluster_json(cluster)
      {
        id:         cluster.id.to_s,
        title:      json_safe(cluster.metadata.title || cluster.id.to_s),
        adapter:    json_safe(cluster.job_config[:adapter]),
        login_host: json_safe(cluster.login&.host)
      }
    end

    # A submission's request body, checked for its shape. `script` and
    # `options` are indexed with dig, which raises TypeError on a String and
    # NoMethodError on a scalar. Valid JSON of the wrong shape is a client
    # error, not a 500.
    def submission_body
      body = parse_json_object(read_body!)
      halt_bad_request('Missing cluster in request body') if body['cluster'].to_s.strip.empty?
      halt_bad_request('script must be an object') unless body['script'].nil? || body['script'].is_a?(Hash)
      halt_bad_request('options must be an object') unless body['options'].nil? || body['options'].is_a?(Hash)
      body
    end

    # The handler's arguments from a submission's body.
    def submission(body)
      { clusters: self.class.clusters, cluster_id: body['cluster'], script_content: body.dig('script', 'content'),
        workdir: body.dig('script', 'workdir'),
        **['job_name', 'queue_name', 'accounting_id', 'wall_time', 'output_path', 'error_path', 'native', 'after',
           'afterok', 'afternotok', 'afterany'].to_h { |key| [key.to_sym, body.dig('options', key)] } }
    end

    # The paths the scheduler would write as the user, recorded with the
    # cluster: a job's writes happen out of process, so a record without them
    # names nothing that was written.
    def submission_audit(body)
      { cluster: body['cluster'], output_path: body.dig('options', 'output_path'),
        error_path: body.dig('options', 'error_path'), workdir: body.dig('script', 'workdir'),
        native: audit_native(body.dig('options', 'native')),
        **Handlers::Jobs.script_audit(body.dig('script', 'content')) }
    end

    def job_json(info, cluster)
      # `status` is the portable ood_core vocabulary, so a client can branch on
      # it across schedulers and the documented values match. Slurm's own
      # spelling differs — a queued job is `pending` natively, `queued` here.
      #
      # The native string is still exposed, as `native_state`, because it
      # distinguishes outcomes ood_core flattens: `cancelled`, `timeout`, and
      # `failed` all map to `completed`.
      native = info.native
      native_state = native&.dig(:state)
      native_state = native_state.to_s.downcase if native_state

      {
        job_id:          json_safe(info.id),
        cluster:         cluster.id.to_s,
        job_name:        json_safe(info.job_name),
        job_owner:       json_safe(info.job_owner),
        status:          info.status.to_s,
        native_state:    native_state,
        queue_name:      json_safe(info.queue_name),
        accounting_id:   json_safe(info.accounting_id),
        submitted_at:    info.submission_time&.iso8601,
        started_at:      info.dispatch_time&.iso8601,
        wallclock_time:  info.wallclock_time,
        wallclock_limit: info.wallclock_limit
      }
    end

    # @param result [Handlers::CheckMyJobs::Result]
    def check_json(result)
      capped = result.capped.map do |cluster, total|
        { cluster: cluster, total: total, looked_at: OodApi::EfficiencySettings.for(cluster).check_max_jobs }
      end
      { days: result.days, looked_at: result.looked_at, clusters: result.clusters, capped: capped,
        skipped: result.skipped, sessions_left_out: result.sessions_left_out, left_out: result.left_out,
        items: result.items.map { |item| check_item_json(item) } }
    end

    def check_item_json(item)
      { cluster: item[:cluster_id], job_name: json_safe(item[:job_name]), job_ids: item[:job_ids], runs: item[:runs],
        failed_ids: item[:failed_ids], findings: item[:findings].map { |finding| finding_json(finding) } }
    end

    # @param finding [Handlers::Findings::Finding]
    def finding_json(finding)
      finding.to_h.merge(strength: finding.strength.to_s).transform_values { |value| json_safe(value) }
    end

    # @param session [Handlers::Sessions::Session]
    def session_json(session)
      { id: json_safe(session.id), app: json_safe(session.app), title: json_safe(session.title),
        cluster: json_safe(session.cluster_id), job_id: json_safe(session.job_id), status: session.status,
        created_at: session.created_at, page: Handlers::Sessions::SESSIONS_PAGE }
    end

    # @param app [Handlers::Sessions::App]
    def interactive_app_json(app)
      { token: json_safe(app.token), title: json_safe(app.title), description: json_safe(app.description),
        fields: app.fields.map { |field| json_safe(field) }, form_computed: app.form_computed,
        page: json_safe(app.launch_page) }
    end

    def software_json(result)
      modules = result[:modules].map do |found|
        versions = found.versions.map do |v|
          { cluster: v.cluster_id, version: json_safe(v.version), prerequisites: v.prerequisites }
        end
        { name: json_safe(found.name), versions: versions }
      end
      json = { modules: modules, more: result[:more], unlisted: result[:unlisted] }
      json[:nearest] = result[:nearest].map { |n| json_safe(n) } if result[:nearest]
      json
    end

    def usage_json(usage)
      { configured: usage[:configured],
        quotas:     usage[:quotas].map { |q| q.to_h.transform_values { |value| json_safe(value) } },
        balances:   usage[:balances].map { |b| b.to_h.transform_values { |value| json_safe(value) } },
        unreadable: usage[:unreadable] }
    end

    # A project the site does not let this app read is named, with why, but
    # its directory is left out: it may be anywhere on the host.
    #
    # @param project [Handlers::Projects::Project]
    def project_json(project)
      { id: json_safe(project.id), name: json_safe(project.name), description: json_safe(project.description),
        directory: project.problem ? nil : json_safe(project.directory), page: json_safe(project.page),
        problem: json_safe(project.problem) }
    end

    # @param details [Handlers::Projects::Details]
    def project_details_json(details)
      jobs = details.jobs.map do |job|
        { job_id: json_safe(job.id), cluster: json_safe(job.cluster_id), job_name: json_safe(job.name),
          last_known_status: json_safe(job.last_known_status), status: json_safe(job.status),
          submitted_at: job.submitted_at }
      end
      project_json(details.project).merge(
        launchers: details.launchers.map { |l| launcher_json(l) },
        launchers_problem: json_safe(details.launchers_problem),
        jobs: jobs, jobs_problem: json_safe(details.jobs_problem), more_jobs: details.more_jobs
      )
    end

    # @param launcher [Handlers::Projects::Launcher]
    def launcher_json(launcher)
      { id: json_safe(launcher.id), title: json_safe(launcher.title),
        fields: launcher.fields.map { |field| json_safe(field) }, page: json_safe(launcher.page) }
    end

    # Strings from a scheduler are not guaranteed to be valid UTF-8. A job name
    # comes from the user's own `-J` flag or a filename, and a locale-mangled
    # byte in one makes `to_json` raise JSON::GeneratorError — after the
    # operation has already succeeded, so the audit log records status=ok and
    # the caller gets a 500. One bad job then breaks `list_jobs` for every job
    # on the cluster, not just its own.
    #
    # Handlers::Audit.safe_to_s already scrubs for the same reason, which is why
    # the log survives a response that cannot be built. Scrub here so the two
    # agree. Non-strings pass through untouched — Integers and nil are what the
    # numeric and absent fields legitimately carry.
    def json_safe(value)
      return value unless value.is_a?(String)

      value.valid_encoding? ? value : value.scrub('?')
    end

    # `native` reaches the route as whatever JSON the caller sent. Calling
    # join on a String or Hash raised, so a client error surfaced as a 500 —
    # and Handlers::Jobs.validate_native_paths! tolerates a non-Array, so the
    # handler was written to accept what the route crashed on. The MCP twin
    # already did this correctly.
    def audit_native(value)
      value.is_a?(Array) ? value.join(' ') : value
    end

    # Returns nil when absent (meaning "no caller-supplied limit"), otherwise a
    # positive Integer. Halts 400 on anything else.
    def parse_max_size(raw)
      return nil if raw.nil? || raw.to_s.empty?

      # Rack tags query values UTF-8 without checking them, so `?max_size=%FF`
      # arrives as a String that is not well-formed text and Regexp#match?
      # raises ArgumentError. A malformed value is not a number either way, so
      # refuse it here rather than let it escape the route's rescue list.
      text = raw.to_s
      halt_bad_request('max_size must be a positive integer') unless text.valid_encoding?
      halt_bad_request('max_size must be a positive integer') unless /\A\d+\z/.match?(text)

      value = raw.to_i
      halt_bad_request('max_size must be greater than zero') if value.zero?

      value
    end

    def halt_error(status_code, error_type, message)
      # A scheduler's own words can hold bytes that are not valid UTF-8.
      halt status_code, { error: error_type, message: json_safe(message) }.to_json
    end

    # Bounded read. The Content-Length filter cannot see a chunked body, which
    # carries no length, so the read itself has to stop at the limit.
    def read_body!(limit = Handlers::Files::MAX_FILE_WRITE)
      raw = request.body.read(limit + 1) || ''
      halt_error(413, 'payload_too_large', "Request body too large (max #{limit} bytes)") if raw.bytesize > limit
      raw
    end

    # JSON.parse happily returns an Array, String, Integer or nil for a
    # well-formed document. Every caller here then indexes the result like a
    # Hash, so `[1,2,3]` or `null` became a TypeError/NoMethodError 500 rather
    # than a 400.
    def parse_json_object(raw)
      parsed = JSON.parse(raw)
      halt_bad_request('Request body must be a JSON object') unless parsed.is_a?(Hash)
      parsed
    end

    # Rack turns `?p[]=x` into an Array and `?p[k]=x` into a Hash, so a param
    # the handlers treat as a String arrives as neither and raises a TypeError
    # deep inside them. Returns nil when absent.
    def scalar_param!(name)
      value = params[name]
      return nil if value.nil?

      halt_bad_request("#{name} must be a single value") unless value.is_a?(String)

      value
    end

    # A param the handlers read as text. Rack tags query values UTF-8 without
    # checking them, and a string that is not well-formed raises from the
    # String methods the handlers call on it, so it is refused here.
    def text_param!(name)
      value = scalar_param!(name)
      halt_bad_request("#{name} must be valid UTF-8 text") unless value.nil? || value.valid_encoding?

      value
    end

    # A flag param that is present is not the same as one that is set. Testing
    # bare presence made `touch=false` and `touch=0` create the file, since any
    # non-empty string is truthy in Ruby. Both spellings are what a client
    # writes when it means the opposite.
    #
    # Not `== 'true'` like `append` and `recursive`: `touch=1` is a documented
    # form (docs/api.md), so the accepted set is the usual truthy spellings and
    # everything else — including an empty value — is false.
    def truthy_param?(name)
      value = params[name]
      return false unless value.is_a?(String)

      TRUTHY_PARAM_VALUES.include?(value.strip.downcase)
    end

    # Required path param: present, a plain string, and free of null bytes —
    # a NUL reaches File.expand_path and raises ArgumentError, which is a
    # malformed request rather than a server fault.
    def path_param!
      value = scalar_param!(:path)
      halt_bad_request('Missing path parameter') if value.nil? || value.empty?
      halt_bad_request('path contains a null byte') if value.include?("\0")

      value
    end

    def halt_bad_request(message)
      halt_error(400, 'bad_request', message)
    end

    def halt_unauthorized
      halt_error(401, 'unauthorized', 'Invalid or missing API token')
    end

    # A failed check carries its kind, as check_submit_job's structured
    # content does, alongside the usual error and message.
    def halt_check_error(error)
      code, type = case error
                   when Handlers::SchedulerUnavailableError then [503, 'service_unavailable']
                   when Handlers::AdapterError then [422, 'unprocessable_entity']
                   when Handlers::NotSupportedError then [501, 'not_implemented']
                   else HANDLER_ERRORS.find { |klass, _| error.is_a?(klass) }&.last || [500, 'internal_error']
                   end
      details = Handlers::JobCheck.error_summary(error).except(:slurm, :message)
      halt code, { error: type, message: json_safe(error.message), **details }.to_json
    end

    # A refused resubmission is a conflict with the job's state, carrying
    # its kind; anything else is handled as for any job request.
    def halt_resubmit_error(error)
      return halt_check_error(error) unless error.is_a?(Handlers::Resubmit::Refused)

      code, type = error.kind == 'forbidden' ? [403, 'forbidden'] : [409, 'conflict']
      if error.kind == 'invalid'
        code = 400
        type = 'bad_request'
      end
      halt code, { error: type, message: json_safe(error.message), kind: error.kind }.to_json
    end

    def halt_unprocessable(message)
      halt_error(422, 'unprocessable_entity', message)
    end

    def halt_service_unavailable(message)
      halt_error(503, 'service_unavailable', message)
    end

    # @param entry [Handlers::Files::Entry]
    def file_json(entry)
      # Writes hand back the path they worked on; describe it as it now is,
      # without following a link.
      if entry.is_a?(Pathname)
        stat = entry.lstat
        entry = Handlers::Files::Entry.new(entry, stat, (entry.readlink.to_s if stat.symlink?))
      end
      build_file_hash(entry)
    rescue ArgumentError
      # No name for the owner or group on this host.
      build_file_hash(entry, use_ids: true)
    end

    def build_file_hash(entry, use_ids: false)
      stat = entry.stat
      {
        path:      json_safe(entry.to_s),
        name:      json_safe(entry.basename.to_s),
        directory: entry.directory?,
        symlink:   entry.symlink?,
        target:    json_safe(entry.link_target),
        size:      entry.directory? ? nil : stat.size,
        mode:      stat.mode,
        owner:     json_safe(use_ids ? stat.uid.to_s : Etc.getpwuid(stat.uid).name),
        group:     json_safe(use_ids ? stat.gid.to_s : Etc.getgrgid(stat.gid).name),
        mtime:     stat.mtime.iso8601
      }
    end
  end
end
