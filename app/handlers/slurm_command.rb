# frozen_string_literal: true

module Handlers
  # Runs a Slurm command through a cluster's ood_core Slurm adapter, for
  # fields ood_core's own calls leave out: a finished job's exit code,
  # working directory and submit line, and a partition's limits. ood_core
  # keeps its command runner private; going through it means the site's
  # bin, conf, cluster and submit host apply as they do to every other
  # call.
  module SlurmCommand
    SEPARATOR = "\x1F"

    module_function

    # @return [String, nil] the command's output as UTF-8, or nil for an
    #   adapter that isn't Slurm's or a command that failed
    def run(adapter, command, *args)
      slurm = adapter.instance_variable_get(:@slurm)
      return nil unless slurm.respond_to?(:call, true)

      # The PUN has no LANG, so command output arrives tagged US-ASCII;
      # Slurm writes UTF-8.
      slurm.send(:call, command, *args).to_s.dup.force_encoding(Encoding::UTF_8).scrub('?')
    rescue StandardError
      nil
    end

    # Accounting fields for jobs, one row per job, as { id => { field => value } }.
    def accounting(adapter, job_ids, fields)
      return {} if job_ids.empty?

      out = run(adapter, 'sacct', '-j', job_ids.join(','), '-X', '-n', '-P', '--delimiter', SEPARATOR,
                '-o', ['JobID', *fields].join(','))
      out.to_s.lines.to_h do |line|
        id, *values = line.chomp.split(SEPARATOR, fields.size + 1)
        [id, fields.zip(values).to_h]
      end
    end
  end
end
