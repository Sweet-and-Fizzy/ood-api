# frozen_string_literal: true

require_relative 'errors'
require_relative 'slurm_command'
require_relative 'job_details'

module Handlers
  # The Slurm reservations keeping the user's waiting job from starting:
  # each one's name and when it starts and ends, and for the soonest, the
  # longest time limit that would let the job finish before it starts. Only
  # reservations that affect everyone, Slurm's MAINT ones, or that take in
  # the job's account or user, are reported: another group's private
  # reservation is theirs. Where PrivateData hides reservations, scontrol
  # lists none and nothing is said.
  module Reservations
    Reservation = Struct.new(:name, :start_time, :end_time, :maintenance, :fits_within, keyword_init: true)

    # Slurm's reasons that say a reservation is in the way, such as
    # "ReqNodeNotAvail, Reserved for maintenance". A job waiting for its own
    # reservation ("Reservation", or "ResvDeleted" when it was removed)
    # isn't held back by another.
    REASON = /reserv/i
    OWN_RESERVATION = /\A(?:Reservation|ResvDeleted|ReservationDeleted)\z/
    NONE = ['', '(null)', 'N/A'].freeze
    # Time left for the scheduler to start the job once its limit is
    # changed, taken off the longest time limit.
    MARGIN = 5 * 60

    module_function

    # The reservations in the user's own job's way on a Slurm cluster; empty
    # for another user's job, on other schedulers, and when Slurm can't be
    # asked, since this only adds to what the job's reason already says.
    def in_the_way(cluster, info, now = Time.now)
      return [] unless cluster.job_config[:adapter].to_s == 'slurm' && JobDetails.own?(info)

      for_job(Handlers.job_adapter(cluster), info, now)
    rescue StandardError
      []
    end

    # A reservation as data, with times in ISO 8601.
    def summary(found)
      { name: found.name, start_time: found.start_time.iso8601, end_time: found.end_time&.iso8601,
        maintenance: found.maintenance, longest_time_limit: found.fits_within }.compact
    end

    # @return [Array<Reservation>] the reservations in the job's way, the
    #   soonest first; empty for a job that isn't waiting on one
    def for_job(adapter, info, now = Time.now)
      native = info.native.is_a?(Hash) ? info.native : {}
      return [] unless held_back?(info, native)

      found = list(adapter).select { |fields| others?(fields, native, info.job_owner) }
      wanted = nil
      found = found.select { |fields| overlaps?(adapter, fields, native) { wanted ||= job_nodes(adapter, native) } }
      with_limit(found.filter_map { |fields| reservation(fields, now) }.sort_by(&:start_time), now)
    end

    # Whether the job waits and its reason points at another reservation.
    def held_back?(info, native)
      reason = native[:reason].to_s.strip
      (info.status.queued? || info.status.queued_held?) && REASON.match?(reason) && !OWN_RESERVATION.match?(reason)
    end

    # Each reservation scontrol lists, as its fields by name.
    def list(adapter)
      out = SlurmCommand.run(adapter, 'scontrol', 'show', 'reservation', '-o')
      out.to_s.lines.filter_map do |line|
        fields = line.split.filter_map { |token| token.split('=', 2) if token.include?('=') }.to_h
        fields if fields['ReservationName']
      end
    end

    # A reservation other than the job's own that affects it.
    def others?(fields, native, owner)
      fields['ReservationName'] != native[:reservation].to_s && affects?(fields, native, owner)
    end

    def affects?(fields, native, owner)
      return true if flags(fields).include?('MAINT')

      takes_in?(fields['Accounts'], native[:account].to_s) || takes_in?(fields['Users'], owner.to_s)
    end

    def flags(fields)
      fields['Flags'].to_s.split(',')
    end

    # Whether a reservation's list takes in a name: one it names, or, for a
    # list of names written -name, any it doesn't leave out.
    def takes_in?(list, name)
      return false if NONE.include?(list.to_s) || name.empty?

      names = list.to_s.split(',')
      left_out = names.select { |n| n.start_with?('-') }.map { |n| n.delete_prefix('-') }
      left_out.empty? ? names.include?(name) : !left_out.include?(name)
    end

    # Whether the reservation holds nodes the job could run on: the job's
    # partition, all nodes, or nodes it shares with the job's, which the
    # block gives, so they are looked up at most once.
    def overlaps?(adapter, fields, native)
      partitions = native[:partition].to_s.split(',')
      return true if partitions.include?(fields['PartitionName'].to_s) || fields['Nodes'] == 'ALL'

      held = hostnames(adapter, fields['Nodes'])
      !held.empty? && held.intersect?(yield)
    end

    # The nodes the job could run on: those it asked for, or its partitions'.
    def job_nodes(adapter, native)
      asked = native[:req_node].to_s
      return hostnames(adapter, asked) unless NONE.include?(asked)

      list = native[:partition].to_s.split(',').grep(SlurmCommand::PARTITION).filter_map do |name|
        data_lines(SlurmCommand.run(adapter, 'sinfo', '-h', '-p', name, '-o', '%N')).first
      end
      hostnames(adapter, list.join(','))
    end

    # A Slurm host list such as hpc-c[1-2],hpc-g1 as its host names.
    def hostnames(adapter, list)
      return [] if NONE.include?(list.to_s) || !list.to_s.match?(/\A\w[\w.,\[\]-]*\z/)

      data_lines(SlurmCommand.run(adapter, 'scontrol', 'show', 'hostnames', list.to_s))
    end

    # A command's output lines, without the "CLUSTER: name" line Slurm adds
    # when the adapter names a cluster.
    def data_lines(out)
      out.to_s.lines.map(&:strip).reject { |line| line.empty? || line.start_with?('CLUSTER:') }
    end

    # The reservation; nil for one that has already ended.
    def reservation(fields, now)
      start = JobDetails.local_time(fields['StartTime'])
      ending = JobDetails.local_time(fields['EndTime'])
      return nil unless start && (ending.nil? || ending > now)

      Reservation.new(name: fields['ReservationName'], start_time: start, end_time: ending,
                      maintenance: flags(fields).include?('MAINT'))
    end

    # The soonest reservation, when it hasn't begun, gets the longest time
    # limit that would end a job started now before it begins, less a
    # margin for the scheduler to start the job: whole minutes, since Slurm
    # counts time limits in minutes. Only the soonest binds.
    def with_limit(found, now)
      first = found.first
      return found unless first && first.start_time > now

      minutes = ((first.start_time - now - MARGIN) / 60).floor
      first.fits_within = minutes * 60 if minutes.positive?
      found
    end
  end
end
