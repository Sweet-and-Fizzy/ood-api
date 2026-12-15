# frozen_string_literal: true

require_relative 'log'
require_relative 'site_config'

module OodApi
  # The limits on resubmit_job a site can set in the `resubmit` section of
  # the app's config.yml:
  #
  #   resubmit:
  #     max_reruns: 2        # in a week, for jobs alike; 0 turns reruns off
  #     max_core_hours: 500  # what one rerun may reserve
  #     max_gpu_hours: 48
  #
  # A value that is the wrong kind or out of range is logged and taken as the
  # strictest, 0, so a mistake never loosens a limit. An unknown name, which
  # may be a limit misspelt, makes every limit 0 until it is fixed.
  module ResubmitSettings
    DEFAULT_MAX_RERUNS = 3
    MOST_RERUNS = 10

    Limits = Struct.new(:max_reruns, :max_core_hours, :max_gpu_hours, keyword_init: true)
    STRICTEST = Limits.new(max_reruns: 0, max_core_hours: 0, max_gpu_hours: 0).freeze

    module_function

    # @return [Limits]
    def current
      raw = SiteConfig.settings[:resubmit]
      @current = nil unless @raw == raw
      @current ||= build(raw).tap { @raw = Marshal.load(Marshal.dump(raw)) }
    end

    def build(raw)
      return STRICTEST.tap { problem('resubmit must be a list of settings; no reruns until it is') } unless
        raw.nil? || raw.is_a?(Hash)

      given = (raw || {}).transform_keys { |key| key.to_s.to_sym }
      unknown = given.keys - Limits.members
      unless unknown.empty?
        problem("unknown setting resubmit.#{unknown.join(', resubmit.')}; no reruns until it is fixed")
        return STRICTEST
      end
      Limits.new(max_reruns: reruns(given), max_core_hours: hours(given, :max_core_hours),
                 max_gpu_hours: hours(given, :max_gpu_hours))
    end

    def reruns(given)
      value = given[:max_reruns]
      return DEFAULT_MAX_RERUNS if value.nil?
      return value if value.is_a?(Integer) && value.between?(0, MOST_RERUNS)

      problem("resubmit.max_reruns must be a whole number from 0 to #{MOST_RERUNS}; no reruns until it is")
      0
    end

    def hours(given, name)
      value = given[name]
      return nil if value.nil?
      return value if value.is_a?(Numeric) && value.to_f.finite? && value.positive?

      problem("resubmit.#{name} must be a number of hours more than 0; taken as 0 until it is")
      0
    end

    def problem(text)
      OodApi::Log.line "op=resubmit_settings status=error error=\"#{text}\""
    end
  end
end
