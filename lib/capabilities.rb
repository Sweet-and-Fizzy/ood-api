# frozen_string_literal: true

require 'set'
require 'time'
require_relative 'site_config'

module OodApi
  # Decides which parts of the app a site has turned on.
  #
  # A fresh install is read-only: it can list clusters, jobs and files and
  # read file contents, and nothing else. A site opts in to job submission and
  # file writes, and can remove any single tool by name. The tool name is the
  # key for both surfaces, so disabling `delete_file` removes the MCP tool and
  # refuses `DELETE /api/v1/files` together.
  #
  # Settings come from the environment (`OOD_API_CAPABILITIES`,
  # `OOD_API_DISABLE`, `OOD_API_REST`, `OOD_API_MCP`, `OOD_API_LOCAL`) or from the app's
  # config.yml in /etc/ood/config/apps/<app>:
  #
  #   capabilities: [read, jobs, files_write]
  #   disable: [cancel_job]
  #   mcp: read_only
  #
  # Each surface is served in full, read-only or not at all. `rest` and
  # `mcp`, which outside clients use, may be `read_only`: they then get only
  # the read tools, while programs on the portal host (`local`) get every
  # tool the site turned on.
  module Capabilities
    GROUPS = {
      'read'        => ['list_clusters', 'get_cluster', 'list_accounts', 'list_queues', 'get_cluster_info',
                        'list_jobs', 'get_job', 'list_historic_jobs', 'check_my_jobs', 'list_files', 'find_files',
                        'read_file', 'file_info',
                        'list_env', 'get_env', 'list_interactive_sessions', 'list_interactive_apps',
                        'list_software', 'get_quota_and_balance', 'list_projects', 'get_project', 'open_launcher'],
      'jobs'        => ['submit_job', 'check_submit_job', 'resubmit_job', 'check_resubmit_job', 'cancel_job',
                        'hold_job', 'release_job'],
      'files_write' => ['write_file', 'create_directory', 'delete_file']
    }.freeze

    ALL_TOOLS = GROUPS.values.flatten.freeze
    DEFAULT_GROUPS = ['read'].freeze
    # What a read-only surface serves. check_submit_job is left out though it
    # changes nothing where it works: on a site whose sbatch ignores
    # --test-only it makes a real job, which it then cancels.
    READ_ONLY_TOOLS = GROUPS.fetch('read')
    SURFACES = [:local, :mcp, :rest].freeze
    READ_ONLY = 'read_only'

    SETTINGS = SiteConfig::OWN_NAMES
    # Settings with their own checks, whose problems must not turn the tools off.
    CHECKED_ELSEWHERE = [:efficiency, :resubmit].freeze
    ON = ['true', '1', 'yes', 'on'].freeze
    OFF = ['false', '0', 'no', 'off'].freeze
    # What is served while the settings cannot be understood.
    NOTHING = { tools: Set.new.freeze, rest: false, mcp: false, local: false }.freeze

    module_function

    # @return [Set<String>] the tools the site turned on, before any surface
    #   is applied
    def site_tools
      resolved[:tools]
    end

    # @param surface [Symbol] :local, :mcp or :rest; there is no default, so
    #   no check can forget which surface it is answering for
    # @return [Set<String>] the names of the tools served on the surface:
    #   none when it is off
    def enabled_tools(surface)
      settings = resolved
      tools = settings[:tools]
      case settings[known_surface(surface)]
      when true then tools
      when :read_only then tools & READ_ONLY_TOOLS
      else Set.new
      end
    end

    def enabled?(tool_name, surface)
      enabled_tools(surface).include?(tool_name.to_s)
    end

    # @return [Symbol] :full, :read_only or :off
    def mode(surface)
      case resolved[known_surface(surface)]
      when true then :full
      when :read_only then :read_only
      else :off
      end
    end

    def known_surface(surface)
      return surface if SURFACES.include?(surface)

      raise ArgumentError, "unknown surface #{surface.inspect}"
    end

    # @return [Boolean] whether /api/v1 is served at all
    def rest?
      mode(:rest) != :off
    end

    # @return [Boolean] whether /mcp is served at all
    def mcp?
      mode(:mcp) != :off
    end

    # @return [Boolean] whether programs on the portal host, running as the
    #   user, are served through bin/mcp-stdio
    def local?
      mode(:local) != :off
    end

    # @return [Array<String>] what is wrong with the site's settings, if anything
    def problems
      resolved[:problems]
    end

    # One line for the PUN log, so an admin can see what their settings produced.
    def summary
      "rest=#{mode_word(:rest)} mcp=#{mode_word(:mcp)} local=#{mode_word(:local)} " \
        "app_tokens=#{AppAuth.enabled?} tools=#{site_tools.to_a.sort.join(',')} " \
        "settings=\"#{SiteConfig.settings_source}\""
    end

    # How a surface is served, in the words its setting uses.
    def mode_word(surface)
      { full: 'true', read_only: READ_ONLY, off: 'false' }.fetch(mode(surface))
    end

    # How a surface is served, for /health: true, false or "read_only".
    def health_mode(surface)
      { full: true, read_only: READ_ONLY, off: false }.fetch(mode(surface))
    end

    # Writes the settings in force to the PUN log: at startup, and again
    # whenever the site's files change.
    def announce
      found = problems
      found.each { |problem| OodApi::Log.line "op=capabilities status=error error=\"#{problem.tr('"', "'")}\"" }
      note = found.empty? ? '' : ' error="settings could not be understood; nothing is served until they are fixed"'
      OodApi::Log.line 'op=capabilities ' \
                       "status=#{found.empty? ? 'ok' : 'error'} #{summary}#{note}"
    end

    # Settings that cannot be understood turn everything off. A name that is
    # not recognised is never skipped: a typo in `disable`, a misspelt key or
    # `mcp: flase` would otherwise leave on the very thing the site meant to
    # remove, and there is no telling which.
    def resolved
      groups = list_setting('OOD_API_CAPABILITIES', :capabilities) || DEFAULT_GROUPS
      disabled = list_setting('OOD_API_DISABLE', :disable) || []
      rest = switch('OOD_API_REST', :rest, read_only: true)
      mcp = switch('OOD_API_MCP', :mcp, read_only: true)
      # Off until the site asks for it: nothing uses it until a program that
      # does is installed, and a site that has switched the others off has
      # everything off.
      local = switch('OOD_API_LOCAL', :local, default: false)
      problems = setting_problems + [rest, mcp, local].grep(String) +
                 unknown(groups, GROUPS.keys + ['all'], 'capability') + unknown(disabled, ALL_TOOLS, 'tool')
      return NOTHING.merge(problems: problems) unless problems.empty?

      groups = GROUPS.keys if groups.include?('all')
      tools = (['read'] | groups).flat_map { |group| GROUPS.fetch(group) } - disabled - off_in_dashboard
      { tools: Set.new(tools), rest: rest, mcp: mcp, local: local, problems: [] }
    end

    # The settings held by an environment variable. One of these cannot be
    # changed from config.yml, which matters when a site reaches for the off
    # switch there.
    def from_environment
      SiteConfig::KNOWN_VARIABLES.reject { |name| ENV.fetch(name, '').strip.empty? }.sort
    end

    # What is wrong outside the lists and the two surface switches.
    def setting_problems
      switches = [switch('OOD_API_APP_TOKENS', :app_tokens, default: false),
                  switch('OOD_API_TOKEN_ALLOW_NEVER', :token_allow_never, default: false)]
      SiteConfig.problems + unknown_settings + TokenPolicy.problems + switches.grep(String)
    end

    FILE_TOOLS = ['list_files', 'read_file', 'file_info', 'write_file', 'create_directory', 'delete_file'].freeze
    PROJECT_TOOLS = ['list_projects', 'get_project', 'open_launcher'].freeze

    # What the site has already switched off in the Dashboard's file browser
    # stays off here, whatever this app's settings ask for: no Files app means no file
    # tools, `download_enabled: false` means file contents cannot be read,
    # and `upload_enabled: false` means they cannot be written. A site that
    # does not install the Project Manager has no projects to show.
    def off_in_dashboard
      off = SiteConfig.projects_app_installed? ? [] : PROJECT_TOOLS.dup
      return off + FILE_TOOLS unless SiteConfig.files_app_installed?

      # file_info gives a file's digest, so it goes with reading.
      off.push('read_file', 'file_info') unless SiteConfig.dashboard_switch?(:download_enabled)
      off << 'write_file' unless SiteConfig.dashboard_switch?(:upload_enabled)
      off
    end

    def unknown(names, known, kind)
      (names - known).map { |name| "unknown #{kind} #{name.inspect}" }
    end

    # A key with nothing after it is a mistake too: `rest:` reads as if the
    # site had said something, and means the default.
    def unknown_settings
      settings = SiteConfig.settings
      (settings.keys - SETTINGS).map { |key| "unknown setting #{key}" } +
        empty_settings(settings).map { |key| "#{key} has no value" }
    end

    def empty_settings(settings)
      settings.select { |key, value| value.nil? && (SETTINGS - CHECKED_ELSEWHERE).include?(key) }.keys
    end

    # A comma-separated environment variable, or a list (or comma-separated
    # string) in the app's config.yml. nil when the site set neither.
    def list_setting(env_name, key)
      raw = SiteConfig.setting(env_name, key)
      return nil if raw.nil?

      names = list_from(raw)
      return names unless names.empty? && raw.is_a?(String)

      # A variable holding only commas names nothing, so it does not hide
      # the list in the settings file.
      from_file = site_settings[key]
      list_from(from_file) if from_file
    end

    # @return [Hash] what the site set in the app's config.yml
    def site_settings
      SiteConfig.settings
    end

    # Names are matched whatever their case: `ALL` and `Read_File` are
    # plain enough.
    def list_from(raw)
      Array(raw).flat_map { |item| item.to_s.scrub.split(',') }.map { |name| name.strip.downcase }.reject(&:empty?)
    end

    # @param read_only [Boolean] whether the setting may also be `read_only`
    # @return [Boolean, Symbol, String] on, off or :read_only, or what is
    #   wrong with the value
    def switch(env_name, key, default: true, read_only: false)
      raw = SiteConfig.setting(env_name, key)
      return default if raw.nil?

      value = raw.to_s.strip.downcase
      return true if ON.include?(value)
      return false if OFF.include?(value)
      return :read_only if read_only && value == READ_ONLY

      allowed = read_only ? 'true, false or read_only' : 'true or false'
      "#{key} must be #{allowed}, not #{raw.inspect}"
    end
  end
end

require_relative 'app_auth'
require_relative 'token_policy'

OodApi::SiteConfig.on_change { OodApi::Capabilities.announce }
