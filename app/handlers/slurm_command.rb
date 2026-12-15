# frozen_string_literal: true

require_relative 'errors'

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
      call!(adapter, command, *args)
    rescue AdapterError
      nil
    end

    # As `run`, but a command that failed raises AdapterError with what the
    # command said.
    #
    # @return [String, nil] nil for an adapter that isn't Slurm's
    # @raise [AdapterError]
    def call!(adapter, command, *args)
      slurm = adapter.instance_variable_get(:@slurm)
      return nil unless slurm.respond_to?(:call, true)

      # The PUN has no LANG, so command output arrives tagged US-ASCII;
      # Slurm writes UTF-8.
      slurm.send(:call, command, *args).to_s.dup.force_encoding(Encoding::UTF_8).scrub('?')
    rescue StandardError => e
      raise AdapterError, e.message.to_s.dup.force_encoding(Encoding::UTF_8).scrub('?')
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

    # The ids sacct is asked about: plain job ids only, since a pending
    # array's range such as 123_[1-50] would make it refuse the list, and
    # starting with a letter or digit, as Jobs::JOB_ID_FORMAT asks.
    JOB_ID = /\A[A-Za-z0-9][\w.+]*\z/
    # sacct is given a bounded list at a time, so a long history doesn't
    # build a command line past the system's limit.
    BATCH = 200
    USAGE_FIELDS = ['JobID', 'State', 'ReqMem', 'ReqCPUS', 'AllocCPUS', 'NNodes', 'Elapsed', 'Timelimit', 'ReqTRES',
                    'AllocTRES', 'Partition', 'User', 'JobName', 'AdminComment', 'WorkDir', 'SubmitLine'].freeze
    STEP_FIELDS = ['JobID', 'State', 'NTasks', 'MaxRSS', 'TotalCPU', 'ExitCode'].freeze

    # What finished jobs asked for and used, from two sacct calls with
    # memory unscaled (--noconvert). The first gives one row per job; with
    # -X, sacct 22.05 reports TotalCPU as 00:00:00, so the second, which
    # lists each job's own row and its steps, supplies it: the job's row
    # carries TotalCPU summed over its steps, and is merged into the job's
    # row here. Slurm keeps SubmitLine from 21.08 on and an older sacct
    # refuses the whole request when asked for it, so a call that gives
    # nothing is asked again without it. A failed call gives no rows.
    #
    # Only `user`'s jobs are kept; with no user, nothing is asked for.
    #
    # @return [Hash] { jobs: { id => row }, steps: { job id => [step rows] } }
    def usage_rows(adapter, job_ids, user:)
      jobs = {}
      steps = {}
      return { jobs: jobs, steps: steps } if user.to_s.empty?

      job_ids.map(&:to_s).grep(JOB_ID).uniq.each_slice(BATCH) do |ids|
        found = usage_jobs(adapter, ids, user)
        sacct_rows(adapter, ids, STEP_FIELDS).each { |row| merge_step(row, found, steps) }
        jobs.merge!(found)
      end
      { jobs: jobs, steps: steps }
    end

    # A step row goes with its job's steps; the job's own row gives the job
    # its TotalCPU and ExitCode.
    def merge_step(row, found, steps)
      job, part = row['JobID'].split('.', 2)
      if part
        (steps[job] ||= []) << row
      elsif found[job]
        found[job]['TotalCPU'] = row['TotalCPU']
        found[job]['ExitCode'] = row['ExitCode']
      end
    end

    # Requeued jobs can list one id more than once; the last row stands.
    # Only the user's rows are kept, before the last is chosen, so another
    # user's row for the same id can't push theirs out.
    def usage_jobs(adapter, ids, user)
      rows = sacct_rows(adapter, ids, USAGE_FIELDS, jobs_only: true)
      rows = sacct_rows(adapter, ids, USAGE_FIELDS - ['SubmitLine'], jobs_only: true) if rows.empty?
      rows.select { |row| row['User'] == user.to_s }.to_h { |row| [row['JobID'], row] }
    end

    # Rows as Hashes of field name to value. The last field takes any
    # separators left on the line.
    def sacct_rows(adapter, ids, fields, jobs_only: false)
      out = run(adapter, 'sacct', '-j', ids.join(','), *(jobs_only ? ['-X'] : []), '-n', '-P', '--noconvert',
                '--delimiter', SEPARATOR, '-o', fields.join(','))
      out.to_s.lines.filter_map do |line|
        values = line.chomp.split(SEPARATOR, fields.size)
        fields.zip(values).to_h unless values.first.to_s.empty?
      end
    end

    # The ids of the user's jobs active in the last `days` days, most
    # recently submitted first; jobs submitted in the same second keep
    # sacct's order. One call with no steps, so a long history costs
    # nothing beyond the jobs that are then looked at, unless the site
    # refuses a range that wide, when it is read in pieces as job history
    # is. A call that fails raises, since an empty list would read as no
    # jobs at all.
    #
    # @return [Array<String>]
    # @raise [AdapterError] when sacct gave no answer
    def recent_job_ids(adapter, user, days)
      # jobs.rb loads this file, so it is loaded here, when first used.
      require_relative 'jobs'
      Jobs.require_user!(user)
      rows = begin
        job_id_rows(adapter, user, "now-#{days.to_i}days", 'now')
      rescue AdapterError => e
        raise unless Jobs.too_wide?(e) && days.to_i > Jobs::WINDOW_DAYS

        Jobs.windows(days.to_i).flat_map { |from, till| job_id_rows(adapter, user, from, till) }
      end
      rows.each_with_index.sort_by { |(_, submit), index| [submit, -index] }.reverse.map { |(id, _), _| id }.uniq
    end

    def job_id_rows(adapter, user, from, till = nil)
      out = call!(adapter, 'sacct', '-X', '-n', '-P', '--delimiter', SEPARATOR, '-u', user.to_s,
                  '-S', from, *(till ? ['-E', till] : []), '-o', 'JobID,Submit')
      raise AdapterError, 'sacct gave no answer' unless out

      out.lines.filter_map do |line|
        id, submit = line.chomp.split(SEPARATOR, 2)
        [id, submit.to_s] if JOB_ID.match?(id.to_s)
      end
    end

    # The user's jobs submitted in the last `days` days, one row each, as
    # Hashes of field name to value; the last field takes any separators
    # left on the line. A call that fails raises, since no rows would read
    # as no jobs.
    #
    # @return [Array<Hash>]
    # @raise [AdapterError] with what sacct said, when it refused or gave no
    #   answer
    #
    # A name narrows the rows to jobs of that name, which sacct does
    # itself; one with a comma, which sacct reads as a list, is not used.
    def recent_rows(adapter, user, days, fields, name: nil)
      require_relative 'jobs'
      Jobs.require_user!(user)
      named = name.to_s.empty? || name.to_s.include?(',') ? [] : ['--name', name.to_s]
      # The end is `now` on sacct's host, as for job history, so a week is
      # no wider than a site's cap of a week.
      out = call!(adapter, 'sacct', '-X', '-n', '-P', '--delimiter', SEPARATOR, '-u', user.to_s,
                  '-S', "now-#{days.to_i}days", '-E', 'now', *named, '-o', fields.join(','))
      raise AdapterError, 'sacct gave no answer' unless out

      out.lines.filter_map do |line|
        values = line.chomp.split(SEPARATOR, fields.size)
        fields.zip(values).to_h if JOB_ID.match?(values.first.to_s)
      end
    end

    # The memory, in MB, of the partition's largest node.
    def largest_node_memory_mb(adapter, partition)
      return nil unless PARTITION.match?(partition.to_s)

      out = run(adapter, 'sinfo', '-h', '-N', '-p', partition.to_s, '-o', '%m')
      out.to_s.lines.filter_map { |line| line[/\A\s*(\d+)/, 1]&.to_i }.max
    end

    # A partition name, starting with a letter, digit or _ so it can't be
    # read as an option.
    PARTITION = /\A\w[\w.-]*\z/

    # The memory, in MB, of the partition's smallest node: the most a job
    # there can be sure of getting on a node. sinfo marks a partition whose
    # nodes differ with a trailing "+".
    def node_memory_mb(adapter, partition)
      return nil unless PARTITION.match?(partition.to_s)

      out = run(adapter, 'sinfo', '-h', '-p', partition.to_s, '-o', '%m')
      out.to_s.lines.filter_map { |line| line[/\A\s*(\d+)/, 1]&.to_i }.min
    end
  end
end
