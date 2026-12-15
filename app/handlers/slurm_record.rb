# frozen_string_literal: true

require 'digest'
require_relative 'job_details'
require_relative 'slurm_command'
require_relative '../../lib/process_user'

module Handlers
  module Resubmit
    # A job submitted some other way than through this app (sbatch in a
    # terminal, the Dashboard's Job Composer) as Slurm recorded it: the
    # script Slurm kept (AccountingStoreFlags=job_script), the directory it
    # ran in, and its submit line (Slurm 20.11 on). Only a submit line whose
    # options are all ones read here is used, so nothing is guessed.
    #
    # Jobs this app and the Dashboard submit start without the submitting
    # process's environment (--export=NONE), and so does a rerun. sbatch in
    # a terminal passes that terminal's environment, which Slurm does not
    # keep, so such a rerun starts without it: environment_kept says so.
    #
    # The options must end the submit line, but for the script's name: a
    # script given arguments, --wrap, or a value with a space in it (which
    # the submit line doesn't quote) leaves words this can't place, so the
    # job is refused rather than run without them.
    module SlurmRecord
      # Options carried to the rerun as they were given, each value held to
      # the characters Slurm uses in them.
      RESOURCE = ['--mem', '--mem-per-cpu', '--mem-per-gpu', '--cpus-per-task', '--ntasks', '--nodes',
                  '--ntasks-per-node', '--gres', '--gpus', '--gpus-per-node', '--gpus-per-task', '--cpus-per-gpu',
                  '--gpus-per-socket', '--ntasks-per-gpu', '--constraint', '--qos', '--exclusive', '--requeue',
                  '--no-requeue', '--mail-type', '--mail-user', '--export'].freeze
      # Values beyond VALUE that some options take.
      # --export=ALL would give the job this app's own environment, so only
      # NONE is taken.
      VALUES = { '--mail-user' => /\A[\w.+-]+@[\w.-]+\z/, '--export' => /\ANONE\z/ }.freeze
      SHORT = { '-c' => '--cpus-per-task', '-n' => '--ntasks', '-N' => '--nodes', '-G' => '--gpus',
                '-C' => '--constraint', '-q' => '--qos', '-t' => '--time', '-p' => '--partition',
                '-A' => '--account', '-J' => '--job-name', '-o' => '--output', '-e' => '--error',
                '-D' => '--chdir' }.freeze
      # Kept as submit fields, which go through a submission's checks.
      FIELDS = { '--account' => :accounting_id, '--job-name' => :job_name, '--output' => :output_path,
                 '--error' => :error_path }.freeze
      # Given again from what Slurm recorded, so the submit line's are dropped.
      # --parsable is how the Dashboard reads the job id.
      RECORDED = ['--time', '--partition', '--chdir', '--parsable'].freeze
      VALUE = /\A[\w.:,=+%-]+\z/

      module_function

      # @return [Hash, nil] a record as SubmittedJobs keeps one, with
      #   source 'slurm', or nil when Slurm kept too little
      def of(cluster, job)
        return nil unless cluster.job_config[:adapter].to_s == 'slurm'

        script = Resubmit.slurm_script(SlurmCommand.run(Handlers.job_adapter(cluster), 'sacct', '-j', job.id.to_s,
                                                        '--batch-script'))
        row = script && row_for(cluster, job)
        return nil unless row

        record(script, row)
      end

      def row_for(cluster, job)
        row = SlurmCommand.usage_rows(Handlers.job_adapter(cluster), [job.id.to_s], user: OodApi::ProcessUser.name)[:jobs][job.id.to_s]
        row if row && row['WorkDir'].to_s.start_with?('/') && !row['SubmitLine'].to_s.strip.empty?
      end

      def record(script, row)
        options, flags = read_options(complete_options(row['SubmitLine']))
        { source: 'slurm', script: script, script_sha256: Digest::SHA256.hexdigest(script),
          workdir: row['WorkDir'], options: script_paths(script).merge(options), flags: flags,
          environment_kept: flags.include?('--export=NONE') }
      end

      # The output and error files the script's own lines name. A rerun is
      # always given its files on the command line, which beats these, so
      # they are carried there.
      def script_paths(script)
        words = JobDetails.sbatch_lines(script.dup.force_encoding(Encoding::UTF_8).scrub).flatten
        { output_path: ['--output', '-o'], error_path: ['--error', '-e'] }.to_h do |key, (long, short)|
          found = words.each_with_index.filter_map do |word, index|
            JobDetails.flag_value(word, words[index + 1], long, short)
          end
          [key, found.last]
        end.compact
      end

      def complete_options(line)
        words = JobDetails.submit_words(line)
        unsupported!('it was submitted with --wrap') if words.any? { |word| word.start_with?('--wrap') }
        parsed = JobDetails.command_line(line)
        used = parsed[:options].sum { |_word, value| value ? 2 : 1 } + (parsed[:script] ? 1 : 0)
        unsupported!('its submit line has words after the options this reads') if used != words.size
        parsed[:options]
      end

      # The submit fields and the options to give again, or a refusal for
      # any option not read here.
      def read_options(pairs)
        options = {}
        flags = []
        pairs.each do |word, following|
          flag, value = named(word, following)
          next if RECORDED.include?(flag)

          if FIELDS.key?(flag)
            options[FIELDS[flag]] = value
          elsif allowed?(flag, value)
            flags << (value.nil? ? flag : "#{flag}=#{value}")
          else
            unsupported!("its submit line has #{flag}")
          end
        end
        [options, flags]
      end

      # The long name of an option and its value, whichever way it was given.
      def named(word, following)
        return word.split('=', 2) if word.start_with?('--') && word.include?('=')
        return [word, following] if word.start_with?('--')

        short = word[0, 2]
        [SHORT.fetch(short) { unsupported!("its submit line has #{short}") }, word.length > 2 ? word[2..] : following]
      end

      def unsupported!(why)
        raise Refused.new('unsupported', "The job can't be run again this way because #{why}; use submit_job")
      end

      # An option that takes no value has none; any other has one that fits.
      def allowed?(flag, value = nil)
        return false unless RESOURCE.include?(flag)
        return value.nil? if JobDetails::FLAG_LONG.include?(flag)

        value.to_s.match?(VALUES.fetch(flag, VALUE))
      end

      # Whether kept options are only ones this would itself give again.
      def allowed_flags?(flags)
        flags.is_a?(Array) && flags.all? { |flag| allowed?(*flag.to_s.split('=', 2)) }
      end
    end
  end
end
