# frozen_string_literal: true

require 'base64'
require 'json'
require 'stringio'
require 'zlib'

module Handlers
  # Reads the job summary Jobstats keeps in a job's Slurm AdminComment: the
  # text "JS1:" followed by base64 of gzipped JSON. AdminComment is free text
  # that other tools and staff can write, so nothing here trusts its shape and
  # decode never raises.
  module Jobstats
    PREFIX = 'JS1:'
    # Cap on the unzipped size, so a small comment cannot inflate into a huge one.
    MAX_BYTES = 1_048_576

    NODE_NUMBERS = ['cpus', 'total_time', 'total_memory', 'used_memory'].freeze

    # Returns a Hash (run_seconds, gpus, nodes) or nil when the text is not a
    # well-formed summary.
    def self.decode(admin_comment)
      return nil unless admin_comment.is_a?(String) && admin_comment.start_with?(PREFIX)

      json = gunzip(Base64.strict_decode64(admin_comment.delete_prefix(PREFIX)))
      json && shape(JSON.parse(json))
    rescue StandardError
      nil
    end

    def self.gunzip(bytes)
      reader = Zlib::GzipReader.new(StringIO.new(bytes))
      text = reader.read(MAX_BYTES + 1)
      reader.close
      return nil unless text && text.bytesize <= MAX_BYTES

      text.force_encoding(Encoding::UTF_8).valid_encoding? ? text : nil
    end

    def self.shape(raw)
      return nil unless raw.is_a?(Hash) && numeric?(raw['total_time']) && raw['nodes'].is_a?(Hash)

      nodes = raw['nodes'].transform_values { |n| node(n) }
      return nil if nodes.value?(nil)

      { run_seconds: raw['total_time'].to_i, gpus: numeric?(raw['gpus']) ? raw['gpus'].to_i : nil, nodes: nodes }
    end

    def self.node(raw)
      return nil unless raw.is_a?(Hash) && NODE_NUMBERS.all? { |k| numeric?(raw[k]) }

      { cpus: raw['cpus'].to_i, cpu_seconds: raw['total_time'].to_f,
        memory_total: raw['total_memory'].to_i, memory_used: raw['used_memory'].to_i,
        gpu_utilization: by_index(raw['gpu_utilization'], :to_f),
        gpu_memory_used: by_index(raw['gpu_used_memory'], :to_i),
        gpu_memory_total: by_index(raw['gpu_total_memory'], :to_i) }
    end

    # GPU maps are optional; entries that are not index => number are dropped.
    def self.by_index(raw, conversion)
      return {} unless raw.is_a?(Hash)

      raw.each_with_object({}) do |(key, value), out|
        index = Integer(key, 10, exception: false)
        out[index] = value.public_send(conversion) if index && numeric?(value)
      end
    end

    def self.numeric?(value)
      value.is_a?(Numeric)
    end
  end
end
