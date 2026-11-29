# frozen_string_literal: true

# Reads the sacct output captured under test/fixtures/sacct. The captures use
# `|` as the delimiter; ood-api's own calls use the unit separator, so tests
# that feed them to the app swap one for the other.
module SacctFixtures
  DIR = File.expand_path('../fixtures/sacct', __dir__)
  JOB_COLUMNS = ['JobID', 'State', 'ReqMem', 'ReqCPUS', 'AllocCPUS', 'NNodes', 'Elapsed', 'Timelimit', 'ReqTRES',
                 'AllocTRES', 'Partition', 'User', 'JobName', 'AdminComment', 'SubmitLine'].freeze

  # Rows of demo_hpc_jobs.txt keyed by JobID, each a Hash of column name to value.
  def sacct_job_rows
    File.readlines(File.join(DIR, 'demo_hpc_jobs.txt'), chomp: true).to_h do |line|
      row = JOB_COLUMNS.zip(line.split('|', -1)).to_h
      [row['JobID'], row]
    end
  end

  def fixture_admin_comment(id)
    sacct_job_rows.fetch(id)['AdminComment']
  end
end
