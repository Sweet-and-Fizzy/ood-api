# frozen_string_literal: true

require_relative 'base'
require_relative 'files'
require_relative '../handlers/software'
require_relative '../../lib/site_clusters'

module OodApi
  module Tools
    # MCP tool: the software installed as environment modules.
    class ListSoftwareTool < Base
      tool_name 'list_software'
      annotations(read_only_hint: true, destructive_hint: false, idempotent_hint: true, open_world_hint: false)
      description 'List the software installed on the clusters as environment modules, as the Dashboard\'s ' \
                  'Module Browser shows it: each module\'s versions per cluster, newest first, and any module ' \
                  'that must be loaded first. Use it for "is X installed" or "which versions of X are there".'
      input_schema({
        type:       'object',
        properties: {
          name:       { type: 'string', description: 'Part of a module name to look for, such as python or cuda; ' \
                                                     'case and punctuation are ignored' },
          cluster_id: { type: 'string', description: 'Only this cluster' }
        }
      })

      def self.run(name: nil, cluster_id: nil, **_params)
        result = audited('list_software', cluster: cluster_id) do
          Handlers::Software.find(clusters: SiteClusters.all, name: name, cluster_id: cluster_id)
        end
        unlisted = result[:unlisted].map { |id| McpText.line(id) }
        missing = unlisted.empty? ? [] : ["No module list could be read for #{unlisted.join(', ')}."]
        return text_response([none(name), *nearest_line(result), *missing].join("\n")) if result[:modules].empty?

        lines = result[:modules].flat_map { |found| describe(found) } + missing
        if result[:more].positive?
          lines << "#{result[:more]} more module names match; a more specific name narrows them."
        end
        lines << 'A module is loaded in a job script or a terminal with `module load <name>/<version>`, after ' \
                 'any module it needs.'
        text_response(lines.join("\n"))
      end

      def self.none(name)
        return 'No software modules are listed.' if name.to_s.strip.empty?

        "No software module matches #{McpText.line(name)}."
      end

      # The names a search that matched nothing comes closest to, which may
      # hold the same software under another name, or software that does the
      # same job.
      def self.nearest_line(result)
        names = result[:nearest]
        return [] if names.nil? || names.empty?

        if names.size == result[:installed]
          return ["The modules installed are: #{names.sort_by(&:downcase).map { |n| McpText.line(n) }.join(', ')}."]
        end

        listed = names.map { |n| McpText.line(n) }.join(', ')

        ["The #{names.size} closest of the #{result[:installed]} module names are: #{listed}. Another part of " \
         'the name finds others.']
      end

      def self.describe(found)
        versions = found.versions.map do |v|
          first = v.prerequisites.map { |set| set.join(' + ') }
          after = first.empty? ? '' : " (needs #{first.map { |s| McpText.line(s) }.join(' or ')} loaded first)"
          version = v.version.empty? ? '(no version)' : McpText.line(v.version)
          "  #{version} on #{McpText.line(v.cluster_id)}#{after}"
        end
        [McpText.line(found.name), *versions]
      end
    end
  end
end
