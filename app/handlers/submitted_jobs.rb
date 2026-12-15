# frozen_string_literal: true

require 'base64'
require 'digest'
require 'etc'
require 'fileutils'
require 'json'
require 'time'
require_relative 'errors'
require_relative '../../lib/log'

module Handlers
  # A copy of each job this app submitted: the script and what it was
  # submitted with. ood_core hands sbatch the script on standard input, so
  # unless the site has Slurm keep job scripts, nothing else keeps it, and a
  # job's own #SBATCH lines and a later resubmission both need it.
  #
  # One file per job, mode 0600, under ~/.config/ondemand, which the file
  # tools refuse to read or write. Only the newest KEEP are kept. A record
  # is used only from directories and files the user alone owns and can
  # write. The user's own jobs can still change a record, so it says what
  # was submitted, not what may be run again unseen.
  module SubmittedJobs
    DIR = File.join('.config', 'ondemand', 'ood-api', 'submitted')
    KEEP = 200
    # Slurm's own limit on a script is 4 MB by default; a bigger one is not
    # kept.
    MAX_SCRIPT = 4 * 1024 * 1024
    # A record holds its script as base64, a third bigger, and the rest.
    MAX_RECORD = 8 * 1024 * 1024
    # Cluster ids and job ids become file names. A job id is Slurm's: a
    # number, an array task (123_4) or a heterogeneous component (123+1), so
    # never "-", which separates it from the time in the name.
    CLUSTER = /\A[A-Za-z0-9][\w.]*\z/
    JOB_ID = /\A\d+(?:[_+]\d+)?\z/
    RECORD_NAME = /\A\d+(?:[_+]\d+)?-\d+\.json\z/
    FIELDS = [:job_name, :queue_name, :accounting_id, :wall_time, :output_path, :error_path, :native,
              :after, :afterok, :afternotok, :afterany].freeze

    module_function

    # Keeps a record of a job just submitted. The job is already queued, so a
    # record that can't be written is logged, never raised.
    #
    # @param options [Hash] the submit fields as checked and passed to the
    #   scheduler
    # @param extra [Hash] more to keep, such as a resubmission's chain
    # @return [String, nil] the record's path
    def keep(cluster_id:, job_id:, script:, workdir:, options:, extra: {}, now: Time.now) # rubocop:disable Metrics/ParameterLists
      return nil unless names?(cluster_id, job_id)

      bytes = script.to_s.b
      return skipped(job_id, 'script_too_large') if bytes.bytesize > MAX_SCRIPT

      record = { cluster: cluster_id.to_s, job_id: job_id.to_s, submitted_at: now.utc.iso8601,
                 script_sha256: Digest::SHA256.hexdigest(bytes), script_base64: Base64.strict_encode64(bytes),
                 workdir: workdir.to_s, options: plain(options.slice(*FIELDS).compact) }.merge(extra)
      path = write(cluster_id.to_s, "#{job_id}-#{now.to_i}.json", JSON.generate(record))
      prune
      path
    rescue StandardError => e
      skipped(job_id, e.class)
    end

    def skipped(job_id, why)
      OodApi::Log.line "op=keep_submitted_job status=error job_id=#{job_id} error=#{why}"
      nil
    end

    def plain(options)
      options.transform_values { |v| v.is_a?(Pathname) ? v.to_s : v }
    end

    def names?(cluster_id, job_id)
      CLUSTER.match?(cluster_id.to_s) && JOB_ID.match?(job_id.to_s)
    end

    # The newest intact record of a job, if this app submitted it. Slurm can
    # give an id again once its counter wraps or its state is reset, so a
    # record whose working directory or job name differ from what the
    # scheduler says of the job is not its record.
    #
    # @param workdir [String, nil] the job's working directory, as Slurm has it
    # @param job_name [String, nil] the job's name, as Slurm has it
    # @return [Hash, nil] with symbol keys, the script's bytes under :script
    def find(cluster_id:, job_id:, workdir: nil, job_name: nil)
      return nil unless names?(cluster_id, job_id)

      record = newest_record(File.join(root, cluster_id.to_s), job_id)
      record if record && matches?(record, cluster_id, job_id, workdir, job_name)
    end

    # Every intact record kept for a cluster, oldest first.
    def records(cluster_id)
      return [] unless CLUSTER.match?(cluster_id.to_s)

      dir = File.join(root, cluster_id.to_s)
      return [] unless safe_dirs?(dir)

      names = Dir.children(dir).grep(RECORD_NAME).sort_by { |name| name[/-(\d+)\.json\z/, 1].to_i }
      names.filter_map { |name| read(File.join(dir, name)) }
    rescue SystemCallError
      []
    end

    def newest_record(dir, job_id)
      return nil unless safe_dirs?(dir)

      names = Dir.children(dir).select { |name| RECORD_NAME.match?(name) && name.start_with?("#{job_id}-") }
      newest = names.max_by { |name| name[/-(\d+)\.json\z/, 1].to_i }
      newest && read(File.join(dir, newest))
    rescue SystemCallError
      nil
    end

    def matches?(record, cluster_id, job_id, workdir, job_name)
      return false unless record[:cluster] == cluster_id.to_s && record[:job_id] == job_id.to_s
      return false if workdir && !same_directory?(record[:workdir], workdir.to_s)

      kept_name = record.dig(:options, :job_name)
      !(job_name && kept_name && kept_name != job_name.to_s)
    end

    # Slurm keeps the directory as -D gave it, or, without -D, the one sbatch
    # ran in as the system resolved it, which differs from the path given
    # when the home is reached through a link.
    def same_directory?(kept, given)
      kept == given || File.realpath(kept.to_s) == File.realpath(given)
    rescue SystemCallError
      false
    end

    # @root is set only by the tests, which keep the records out of the
    # developer's home.
    def root
      @root || File.join(Dir.home, DIR)
    end

    # A file of the user's own that no one else can read or change.
    def read(path)
      text = File.open(path, File::RDONLY | File::NOFOLLOW) do |file|
        stat = file.stat
        next nil unless stat.file? && stat.uid == Process.euid && stat.mode.nobits?(0o077)

        file.read(MAX_RECORD + 1)
      end
      return nil if text.nil? || text.bytesize > MAX_RECORD

      decoded(JSON.parse(text, symbolize_names: true))
    rescue SystemCallError, JSON::ParserError, ArgumentError
      nil
    end

    def decoded(record)
      return nil unless record.is_a?(Hash) && record[:script_base64].is_a?(String) && record[:options].is_a?(Hash)

      script = Base64.strict_decode64(record[:script_base64])
      return nil unless Digest::SHA256.hexdigest(script) == record[:script_sha256]

      record.merge(script: script)
    end

    # The directories from below the user's home (or the tests' root) down
    # to `dir`, each a real directory of the user's own that no one else can
    # write. Another user who could make ~/.config/ondemand first could
    # otherwise put records there. Group write is allowed for the user's own
    # private group, which Red Hat systems give each user and whose umask
    # leaves a shell's new directories group-writable.
    def safe_dirs?(dir)
      base = @root ? File.dirname(@root) : Dir.home
      parts = dir.delete_prefix("#{base}/").split('/')
      (1..parts.size).all? { |depth| own_directory?(File.lstat(File.join(base, *parts.first(depth)))) }
    rescue SystemCallError
      false
    end

    def own_directory?(stat)
      return false unless stat.directory? && stat.uid == Process.euid && stat.mode.nobits?(0o002)

      stat.mode.nobits?(0o020) || private_group?(stat.gid)
    end

    # A group named after the user, that is the user's own, with no one else
    # listed in it.
    def private_group?(gid)
      user = Etc.getpwuid(Process.euid)
      group = Etc.getgrgid(gid)
      user && group && gid == user.gid && group.name == user.name && (group.mem - [user.name]).empty?
    rescue ArgumentError
      false
    end

    # Written to a new file that no one else can open, never through a link.
    def write(cluster_id, name, text)
      dir = File.join(root, cluster_id)
      FileUtils.mkdir_p(dir, mode: 0o700)
      raise Errno::EACCES, 'the records directory is not the user\'s alone' unless safe_dirs?(dir)

      path = File.join(dir, name)
      flags = File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW
      File.open(path, flags, 0o600) { |file| file.write(text) }
      path
    end

    # Drops the oldest records past KEEP, across clusters. Only real
    # directories and files named as records are looked at.
    def prune
      records = Dir.children(root).flat_map do |cluster|
        dir = File.join(root, cluster)
        next [] unless File.lstat(dir).directory?

        Dir.children(dir).grep(RECORD_NAME).map { |name| File.join(dir, name) }
      end
      return if records.size <= KEEP

      by_age = records.sort_by { |path| path[/-(\d+)\.json\z/, 1].to_i }
      by_age.first(records.size - KEEP).each { |path| File.unlink(path) }
    rescue SystemCallError
      nil
    end
  end
end
