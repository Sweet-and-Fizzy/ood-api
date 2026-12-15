# frozen_string_literal: true

require_relative 'base'
require_relative '../handlers/files'

module OodApi
  module Tools
    # Tool responses are serialised with to_json, which raises on a string that is
    # not valid in its own encoding — and the transport turns that into a bare HTTP
    # 500 with no JSON-RPC envelope, after the handler has already run.
    #
    # File contents are the common case. The PUN starts with no LANG, so
    # Encoding.default_external is US-ASCII and File.read tags the result US-ASCII;
    # a single accented character then makes the string invalid and read_file 500s
    # on a file it had just written. Real files are arbitrary bytes in any case, so
    # reinterpret as UTF-8 and replace whatever still does not decode.
    module McpText
      def self.safe_text(value)
        text = value.to_s
        text = text.dup.force_encoding(Encoding::UTF_8) unless text.encoding == Encoding::UTF_8
        text.valid_encoding? ? text : text.scrub('?')
      end

      # One line of text from a file or record, for a tool's own output
      # lines: runs of whitespace and control characters become one space,
      # so a value cannot start a line of its own.
      def self.line(value)
        safe_text(value).gsub(/[[:space:][:cntrl:]]+/, ' ').strip
      end

      # A byte count in binary units, as the Dashboard shows them.
      def self.size(bytes)
        return 'unknown' unless bytes

        units = ['B', 'KB', 'MB', 'GB', 'TB', 'PB']
        value = bytes.to_f
        unit = 0
        # Rounded first, so 1048575 bytes is 1.0 MB rather than 1024.0 KB.
        while value.round(1) >= 1024 && unit < units.size - 1
          value /= 1024
          unit += 1
        end
        unit.zero? ? "#{bytes} B" : format('%<v>.1f %<u>s', v: value, u: units[unit])
      end

      # A file's size and when it last changed, from its stat.
      def self.size_and_time(stat)
        "#{size(stat.size).rjust(9)}  #{time(stat.mtime)}"
      end

      # A file time with its zone, so a reader in another zone converts it
      # rather than guessing.
      def self.time(value)
        value.strftime('%Y-%m-%d %H:%M %z')
      end
    end

    # MCP tool: list a directory or describe a file.
    class ListFilesTool < Base
      tool_name 'list_files'
      annotations(read_only_hint: true, destructive_hint: false, idempotent_hint: true, open_world_hint: false)
      description "List a directory's contents, with each file's size and when it last changed, " \
                  'or give one file\'s size and when it last changed'
      input_schema({
        type:       'object',
        properties: {
          path: { type: 'string', description: 'Absolute path to list' }
        },
        required:   ['path']
      })

      def self.run(path:, **_params)
        result = audited('list_files', path: path) do
          Handlers::Files.list(path: path)
        end
        text = if result.is_a?(Array)
                 "Directory: #{path}\n#{result.map { |entry| line_for(entry) }.join("\n")}"
               else
                 "File: #{McpText.safe_text(result.basename.to_s)}\nPath: #{McpText.safe_text(result.to_s)}\n" \
                   "Size: #{McpText.size(result.stat.size)}\n" \
                   "Modified: #{McpText.time(result.stat.mtime)}"
               end
        text_response(text)
      rescue ArgumentError => e
        error_response("Invalid path: #{e.message}")
      end

      # One line of a listing. A file shows its size and when it last
      # changed; a symlink shows the path written in it.
      def self.line_for(entry)
        name = McpText.safe_text(entry.basename.to_s)
        return "  dir   #{name}" if entry.directory?
        return "  link  #{name} -> #{McpText.safe_text(entry.link_target)}" if entry.symlink?

        "  file  #{McpText.size_and_time(entry.stat)}  #{name}"
      end
    end

    # MCP tool: find files by name under a directory.
    class FindFilesTool < Base
      tool_name 'find_files'
      annotations(read_only_hint: true, destructive_hint: false, idempotent_hint: true, open_world_hint: false)
      description 'Find files and directories by name under a directory, searching its subdirectories, ' \
                  'for example every *.out file under a project. Each file is shown with its size and when ' \
                  'it was last modified. Directories the site does not allow are skipped, links to ' \
                  'directories are not followed, directories whose names start with a dot are searched ' \
                  'after the others, and the search stops at ' \
                  "#{Handlers::Files::FIND_MAX_DIRECTORIES} directories or " \
                  "#{Handlers::Files::FIND_MAX_DEPTH} levels, and without order at " \
                  "#{Handlers::Files::FIND_MAX_RESULTS} matches. With order, it lists the " \
                  "#{Handlers::Files::FIND_MAX_RESULTS} biggest or most recently modified files among those " \
                  'it reached.'
      input_schema({
        type:       'object',
        properties: {
          path:  { type: 'string', description: 'Absolute path of the directory to search' },
          name:  { type: 'string', description: 'Shell pattern for the name, such as *.out or results_*.csv; ' \
                                                'letters match in either case' },
          order: { type: 'string', enum: ['largest', 'newest'],
                   description: 'List only files, biggest or most recently modified first. The search ' \
                                'goes on past the first matches, up to its directory and depth limits.' }
        },
        required:   ['path', 'name']
      })

      ORDER_WORDS = { 'largest' => 'biggest first', 'newest' => 'most recently modified first' }.freeze

      def self.run(path:, name:, order: nil, **_params)
        result = audited('find_files', path: path) do
          Handlers::Files.find(path: path, name: name, order: order)
        end
        lines = result[:matches].map { |entry| match_line(entry) }
        notes = []
        notes << truncated_note(result, order) if result[:truncated] && !ORDER_WORDS[order]
        notes << "#{result[:skipped]} directories could not be searched." if result[:skipped].positive?
        text_response([header(result, name, path, order), *lines, *notes].join("\n"))
      rescue ArgumentError => e
        error_response("Invalid path: #{e.message}")
      end

      # A count from a search that stopped early is only what it reached, and
      # an ordered one says so before its list, where a reader looks first.
      def self.header(result, name, path, order)
        ordered = ORDER_WORDS[order]
        count = result[:truncated] && ordered ? "at least #{result[:found]}" : result[:found].to_s
        text = "Found #{count} match(es) for #{McpText.safe_text(name)} under #{McpText.safe_text(path)}"
        text += ", #{ordered}" if ordered
        text += "; the first #{result[:matches].size} are shown" if result[:found] > result[:matches].size
        text += ". #{truncated_note(result, order)}" if result[:truncated] && ordered
        text
      end

      LIMIT_WORDS = {
        matches:     "The search stopped at #{Handlers::Files::FIND_MAX_RESULTS} matches.",
        directories: "The search stopped after #{Handlers::Files::FIND_MAX_DIRECTORIES} directories; " \
                     'directories whose names start with a dot are searched last.',
        depth:       "Directories more than #{Handlers::Files::FIND_MAX_DEPTH} levels below the start were " \
                     'not searched.'
      }.freeze

      # Which limit cut the search short, so a reader knows what was left
      # out, and what that means for the answer.
      def self.truncated_note(result, order)
        said = (result[:limits] || []).filter_map { |limit| LIMIT_WORDS[limit] }
        said = ['The search stopped at its limit.'] if said.empty?
        after = if ORDER_WORDS[order]
                  'Bigger or newer files may be in what it did not reach; a narrower directory is searched further.'
                else
                  'A narrower directory would show more.'
                end
        [*said, after].join(' ')
      end

      # One match: a file with its size and when it last changed.
      def self.match_line(entry)
        shown = McpText.safe_text(entry.path.to_s)
        return "  dir   #{shown}" if entry.directory?
        return "  link  #{shown}" if entry.symlink?

        "  file  #{McpText.size_and_time(entry.stat)}  #{shown}"
      end
    end

    # MCP tool: read a file's contents.
    class ReadFileTool < Base
      tool_name 'read_file'
      annotations(read_only_hint: true, destructive_hint: false, idempotent_hint: true, open_world_hint: false)
      description 'Read the contents of a file'
      input_schema({
        type:       'object',
        properties: {
          path:     { type: 'string', description: 'Absolute path to the file' },
          max_size: { type: 'integer', description: 'Maximum bytes to read (default: server limit)' }
        },
        required:   ['path']
      })

      def self.run(path:, max_size: nil, **_params)
        content = audited('read_file', path: path) do
          Handlers::Files.read(path: path, max_size: max_size)
        end
        text_response(McpText.safe_text(content))
      rescue ArgumentError => e
        error_response("Invalid path: #{e.message}")
      end
    end

    # MCP tool: facts about a file, without its content.
    class FileInfoTool < Base
      tool_name 'file_info'
      annotations(read_only_hint: true, destructive_hint: false, idempotent_hint: true, open_world_hint: false)
      description 'Describe a file without reading it out: whether it exists, whether it is a file or a ' \
                  'directory, its size, mode and last change, and for a file whether it holds text and its ' \
                  'SHA-256. Links are followed, as the other file tools follow them.'
      input_schema({
        type:       'object',
        properties: { path: { type: 'string', description: 'Absolute path' } },
        required:   ['path']
      })

      def self.run(path:, **_params)
        facts = audited('file_info', path: path) { Handlers::Files.info(path: path) }
        MCP::Tool::Response.new([{ type: 'text', text: text(path, facts) }], structured_content: facts)
      rescue ArgumentError => e
        error_response("Invalid path: #{e.message}")
      end

      def self.text(path, facts)
        return "Nothing exists at #{path}." unless facts[:exists]

        kind = if facts[:type] == 'file'
                 "#{facts[:binary] ? 'binary' : 'text'} file"
               else
                 facts[:type]
               end
        "#{path}: #{kind}, #{facts[:size]} bytes, mode #{facts[:mode]}" \
          "#{', executable' if facts[:executable] && facts[:type] == 'file'}, changed #{facts[:modified]}."
      end
    end

    # MCP tool: write or append to a file.
    class WriteFileTool < Base
      tool_name 'write_file'
      annotations(read_only_hint: false, destructive_hint: true, idempotent_hint: false, open_world_hint: false)
      description 'Write content to a file (creates or overwrites)'
      input_schema({
        type:       'object',
        properties: {
          path:    { type: 'string', description: 'Absolute path to write to' },
          content: { type: 'string', description: 'Content to write' },
          append:  { type: 'boolean', description: 'Append to file instead of overwriting (default: false)' }
        },
        required:   ['path', 'content']
      })

      def self.run(path:, content:, append: false, **_params)
        result = audited('write_file', path: path) do
          Handlers::Files.write(path: path, content: content, append: append)
        end
        text = "File written: #{result}"
        text_response(text)
      rescue ArgumentError => e
        error_response("Invalid path: #{e.message}")
      end
    end

    # MCP tool: create a directory.
    class CreateDirectoryTool < Base
      tool_name 'create_directory'
      annotations(read_only_hint: false, destructive_hint: false, idempotent_hint: true, open_world_hint: false)
      description 'Create a new directory'
      input_schema({
        type:       'object',
        properties: {
          path: { type: 'string', description: 'Absolute path for the new directory' }
        },
        required:   ['path']
      })

      def self.run(path:, **_params)
        result = audited('create_directory', path: path) do
          Handlers::Files.mkdir(path: path)
        end
        text = "Directory created: #{result}"
        text_response(text)
      rescue ArgumentError => e
        error_response("Invalid path: #{e.message}")
      end
    end

    # MCP tool: delete a file or directory.
    class DeleteFileTool < Base
      tool_name 'delete_file'
      annotations(read_only_hint: false, destructive_hint: true, idempotent_hint: true, open_world_hint: false)
      description 'Delete a file or directory'
      input_schema({
        type:       'object',
        properties: {
          path:      { type: 'string', description: 'Absolute path to delete' },
          recursive: { type: 'boolean', description: 'Recursively delete directory contents (default: false)' }
        },
        required:   ['path']
      })

      def self.run(path:, recursive: false, **_params)
        result = audited('delete_file', path: path) do
          Handlers::Files.delete(path: path, recursive: recursive)
        end
        text = "Deleted: #{result[:path]}"
        text_response(text)
      rescue ArgumentError => e
        error_response("Invalid path: #{e.message}")
      end
    end
  end
end
