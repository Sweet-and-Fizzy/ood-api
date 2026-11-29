# frozen_string_literal: true

# Reads the sacct output captured under test/fixtures/sacct. The captures use
# `|` as the delimiter; ood-api's own calls use the unit separator, so tests
# that feed them to the app swap one for the other.
module SacctFixtures
  DIR = File.expand_path('../fixtures/sacct', __dir__)
  JOB_COLUMNS = ['JobID', 'State', 'ReqMem', 'ReqCPUS', 'AllocCPUS', 'NNodes', 'Elapsed', 'Timelimit', 'ReqTRES',
                 'AllocTRES', 'Partition', 'User', 'JobName', 'AdminComment', 'WorkDir',
                 'SubmitLine'].freeze
  STEP_COLUMNS = ['JobID', 'State', 'NTasks', 'MaxRSS', 'TotalCPU'].freeze
  RECENT_COLUMNS = ['JobID', 'Submit'].freeze
  UNIT_SEPARATOR = "\x1F"

  # Rows of demo_hpc_jobs.txt keyed by JobID, each a Hash of column name to value.
  def sacct_job_rows
    fixture_rows('demo_hpc_jobs.txt', JOB_COLUMNS).to_h { |row| [row['JobID'], row] }
  end

  # Rows of demo_hpc_steps.txt in file order, job rows and step rows alike.
  def sacct_step_rows
    fixture_rows('demo_hpc_steps.txt', STEP_COLUMNS)
  end

  # Rows of demo_hpc_recent_ids.txt in file order.
  def sacct_recent_rows
    fixture_rows('demo_hpc_recent_ids.txt', RECENT_COLUMNS)
  end

  # usage_rows' answer for these demo jobs: each job's row, with TotalCPU
  # from its own row in the steps capture, and its steps.
  def fixture_usage_rows(ids)
    jobs = sacct_job_rows.slice(*ids)
    steps = {}
    sacct_step_rows.each do |row|
      job, part = row['JobID'].split('.', 2)
      next unless jobs[job]

      part ? (steps[job] ||= []) << row : jobs[job] = jobs[job].merge('TotalCPU' => row['TotalCPU'])
    end
    { jobs: jobs, steps: steps }
  end

  def fixture_admin_comment(id)
    sacct_job_rows.fetch(id)['AdminComment']
  end

  # A capture as ood-api's own sacct call prints it: unit separators, not `|`.
  # Only the first columns - 1 bars on a line are delimiters; a SubmitLine
  # may hold bars of its own.
  def sacct_output(name, columns, ids: nil)
    lines = File.readlines(File.join(DIR, name), chomp: true)
    lines = lines.select { |line| ids.include?(line.split(/[|.]/, 2).first) } if ids
    lines.map { |line| "#{line.split('|', columns.size).join(UNIT_SEPARATOR)}\n" }.join
  end

  def fixture_rows(name, columns)
    File.readlines(File.join(DIR, name), chomp: true).map do |line|
      columns.zip(line.split('|', columns.size)).to_h
    end
  end
end
