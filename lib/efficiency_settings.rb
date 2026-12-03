# frozen_string_literal: true

require 'set'
require_relative 'log'
require_relative 'site_config'

module OodApi
  # The thresholds behind job-efficiency findings. They default to the
  # numbers Jobstats uses, and a site can change any of them in the
  # `efficiency` section of the app's config.yml, for the whole site, one
  # cluster or one partition:
  #
  #   efficiency:
  #     cpu_strong: 60
  #     off: [time_unused]
  #     clusters:
  #       hpc:
  #         memory_plain: 50
  #         partitions:
  #           gpu:
  #             gpu_strong: 10
  #
  # The partition's value wins, then the cluster's, then the site's, then the
  # built-in one. `off` is taken the same way, as a whole list.
  #
  # A value that is the wrong kind or out of range is left out, with a line in
  # the PUN log and in `problems`, and the next level's value is used. These
  # problems stay here and are not part of SiteConfig.problems: a bad
  # threshold must not turn off the tools the way an unreadable setting does.
  module EfficiencySettings
    RULE_NAMES = ['out_of_memory', 'memory_unused', 'cores_unused', 'gpu_unused',
                  'out_of_time', 'failed', 'time_unused', 'did_not_run', 'idle_session'].freeze

    # The numbers are Jobstats' (config.py); the checks are the usage
    # thresholds for check_my_jobs, Job Defense Shield's scaled down for one
    # person over a week.
    DEFAULTS = {
      cpu_strong: 65, cpu_plain: 80, gpu_strong: 15, gpu_plain: 25, time_strong: 10, time_plain: 60,
      memory_plain: 70, min_run_seconds: 300, memory_headroom: 1.2, time_headroom: 1.2,
      idle_session_gpu: 15, idle_session_hours: 8, check_core_hours: 10, check_gpu_hours: 2,
      check_memory_gb_hours: 100, check_repeat_jobs: 3, check_max_jobs: 1000
    }.freeze

    PERCENTS = [:cpu_strong, :cpu_plain, :gpu_strong, :gpu_plain, :time_strong, :time_plain,
                :memory_plain, :idle_session_gpu].freeze
    HEADROOMS = [:memory_headroom, :time_headroom].freeze
    COUNTS = [:min_run_seconds, :check_repeat_jobs, :check_max_jobs].freeze
    # The strong threshold may not be above the plain one.
    PAIRS = { cpu_strong: :cpu_plain, gpu_strong: :gpu_plain, time_strong: :time_plain }.freeze

    Rules = Struct.new(*DEFAULTS.keys, :off, :from_site)
    Layer = Struct.new(:path, :given)

    module_function

    # @param cluster_id [String, Symbol] a cluster named in the site's settings or not
    # @param partition [String, Symbol, nil]
    # @return [Rules] the thresholds in force there, frozen
    def for(cluster_id, partition = nil)
      current = snapshot
      cluster = cluster_id.to_s
      partition = partition&.to_s
      current.rules[[cluster, partition]] ||= resolve(current.layers, cluster, partition).first
    end

    # @return [Array<String>] what is wrong in the efficiency settings. Empty
    #   when they are fine or absent.
    def problems
      snapshot.problems
    end

    Snapshot = Struct.new(:raw, :layers, :problems, :rules)

    MUTEX = Mutex.new

    # The settings as read, worked out again only when they change, which is
    # also when the problems are written to the log.
    def snapshot
      raw = SiteConfig.settings[:efficiency]
      MUTEX.synchronize do
        return @snapshot if @snapshot && @snapshot.raw == raw

        @snapshot = build(raw)
      end
    end

    def build(raw)
      layers, problems = Reader.new(raw).read
      layers.each_key do |cluster, partition|
        problems.concat(resolve(layers, cluster, partition).last)
      end
      problems.uniq!
      problems.each { |problem| OodApi::Log.line "op=efficiency_settings status=error error=\"#{problem.tr('"', "'")}\"" }
      Snapshot.new(Marshal.load(Marshal.dump(raw)), layers, problems.freeze, {})
    end

    # Splits the settings into the levels they can be given at, keyed by
    # [cluster, partition] with nil for a level not named.
    class Reader
      def initialize(raw)
        @raw = raw
        @problems = []
        @layers = {}
      end

      # @return [Array(Hash, Array<String>)] the levels, and what was wrong
      def read
        @layers[[nil, nil]] = Layer.new('efficiency', {})
        case @raw
        when nil then nil
        when Hash then collect(@raw, [nil, nil], 'efficiency', :clusters)
        else @problems << 'efficiency must be a list of settings'
        end
        [@layers, @problems]
      end

      private

      def collect(hash, key, path, nested)
        layer = (@layers[key] ||= Layer.new(path, {}))
        named(hash, path).each do |name, value|
          if name == nested
            children(value, key, path, name)
          elsif DEFAULTS.key?(name) || name == :off
            layer.given[name] = value
          else
            @problems << "unknown setting #{path}.#{name}"
          end
        end
      end

      # YAML 1.1 reads an unquoted `off:` as the key false, so a false key
      # is the `off` setting. When both are written the quoted one is used.
      def named(hash, path)
        return hash unless hash.key?(false)

        if hash.key?(:off)
          @problems << "#{path} has both an unquoted off and a quoted \"off\"; the quoted one is used"
          return hash.reject { |name, _| name == false }
        end
        hash.to_h { |name, value| [name == false ? :off : name, value] }
      end

      def children(value, key, path, nested)
        unless value.is_a?(Hash)
          @problems << "#{path}.#{nested} must be a list of #{nested}"
          return
        end
        value.each do |name, child|
          child_path = "#{path}.#{nested}.#{name}"
          next @problems << "#{child_path} must be a list of settings" unless child.is_a?(Hash)

          clusters = nested == :clusters
          collect(child, clusters ? [name.to_s, nil] : [key[0], name.to_s], child_path, clusters ? :partitions : nil)
        end
      end
    end

    # The levels that apply to this cluster and partition, most specific first.
    def applicable(layers, cluster, partition)
      [[cluster, partition], [cluster, nil], [nil, nil]].uniq.filter_map { |key| layers[key] }
    end

    # @return [Array(Rules, Array<String>)] the thresholds, and what was wrong
    #   with the values passed over to get them
    def resolve(layers, cluster, partition)
      chain = applicable(layers, cluster, partition)
      problems = []
      from_site = Set.new
      values = {}
      # The plain thresholds first, since the strong ones are checked against them.
      DEFAULTS.keys.partition { |name| !PAIRS.key?(name) }.flatten.each do |name|
        values[name] = pick(name, chain, values, problems, from_site)
      end
      off = off_rules(chain, problems, from_site)
      [Rules.new(*DEFAULTS.keys.map { |name| values.fetch(name) }, off, from_site.freeze).freeze, problems]
    end

    # The first usable value from the most specific level that has one, else the default.
    def pick(name, chain, chosen, problems, from_site)
      chain.each do |layer|
        next unless layer.given.key?(name)

        found = layer.given[name]
        complaint = refusal(name, found, chosen)
        next problems << "#{layer.path}.#{name} #{complaint}" if complaint

        from_site << name
        return found
      end
      default_for(name, chosen, problems)
    end

    # The built-in strong threshold is held to the plain one in force too,
    # so a site that only lowers the plain one does not invert the pair.
    def default_for(name, chosen, problems)
      default = DEFAULTS.fetch(name)
      plain = PAIRS[name]
      return default unless plain && default > chosen.fetch(plain)

      problems << "#{plain} #{chosen[plain]} is below the built-in #{name} #{default}; " \
                  "#{name} is taken as #{chosen[plain]}, so set #{name} too"
      chosen[plain]
    end

    # The first level whose `off` is a list, as `pick` does for the other
    # settings; a level whose `off` is not a list is logged and passed over.
    def off_rules(chain, problems, from_site)
      chain.each do |layer|
        next unless layer.given.key?(:off)

        listed = layer.given[:off]
        next problems << "#{layer.path}.off must be a list of rule names" unless listed.is_a?(Array)

        from_site << :off
        known, unknown = listed.map(&:to_s).partition { |name| RULE_NAMES.include?(name) }
        unknown.each { |name| problems << "#{layer.path}.off names #{name.inspect}, which is not a rule" }
        return Set.new(known).freeze
      end
      Set.new.freeze
    end

    # @return [String, nil] why the value cannot be used, or nil
    def refusal(name, value, chosen)
      return 'must be a number' unless value.is_a?(Numeric) && value.to_f.finite?

      range_problem(name, value) || pair_problem(name, value, chosen)
    end

    def range_problem(name, value)
      if PERCENTS.include?(name)
        'must be a percentage from 0 to 100' unless value.between?(0, 100)
      elsif HEADROOMS.include?(name)
        'must be at least 1' if value < 1
      else
        count_problem(name, value)
      end
    end

    def count_problem(name, value)
      whole = whole_number_problem(name, value)
      return whole if whole
      return 'must be from 1 to 1000' if name == :check_max_jobs && !value.between?(1, 1000)

      'must not be negative' if value.negative?
    end

    def whole_number_problem(name, value)
      'must be a whole number' if COUNTS.include?(name) && !value.is_a?(Integer)
    end

    def pair_problem(name, value, chosen)
      plain = PAIRS[name]
      "must not be above #{plain} (#{chosen[plain]})" if plain && value > chosen.fetch(plain)
    end
  end
end
