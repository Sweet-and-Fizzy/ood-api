# frozen_string_literal: true

require 'set'
require_relative 'errors'

module Handlers
  # Whether the user can submit to each Slurm partition, and with which of
  # their accounts, from what the partition's settings say. The account and
  # QoS rules are the Dashboard's, from ood_core's QueueInfo, so a partition
  # the Dashboard's forms leave out for an account is left out here too.
  # RootOnly, which ood_core doesn't keep, comes from scontrol's own fields.
  # AllowGroups needs no check: scontrol leaves out the partitions the
  # user's groups can't use, as slurmctld resolves them.
  #
  # This is what the partition says, not a promise: association and QoS
  # limits and the site's job_submit plugins can still refuse a job.
  module PartitionAccess
    # open: true with the accounts that may submit and, where the partition
    # limits QoS, the QoS each may use; false with why not (:root_only or
    # :accounts); or nil when the user's accounts aren't known, with the
    # partition's own account lists.
    Access = Struct.new(:open, :accounts, :qos, :why, :allow_accounts, :deny_accounts, keyword_init: true)

    # scontrol's fields that limit which accounts and QoS may submit.
    LIMITING_FIELDS = ['AllowAccounts', 'DenyAccounts', 'AllowQos', 'DenyQos'].freeze

    module_function

    # Whether any partition limits who may submit, from scontrol's fields
    # alone, so the queue list and the user's accounts are asked for only
    # when it matters.
    def any_limited?(fields)
      fields.values.any? do |partition|
        partition['RootOnly'] == 'YES' || LIMITING_FIELDS.any? do |key|
          value = partition[key].to_s
          !value.empty? && value != 'ALL'
        end
      end
    end

    # The access as data: {you_can_submit: true, accounts: [...], qos:
    # {account => [...]}}, {you_can_submit: false, why: 'accounts'}, or,
    # when the user's accounts aren't known, the partition's own lists.
    def summary(access)
      return { you_can_submit: true, accounts: access.accounts, qos: access.qos }.compact if access.open
      return { you_can_submit: false, why: access.why.to_s } if access.open == false

      { allow_accounts: access.allow_accounts, deny_accounts: access.deny_accounts }.compact
    end

    # @param queues [Array<OodCore::Job::QueueInfo>]
    # @param fields [Hash{String => Hash}] scontrol's fields by partition name
    # @param accounts [Array<OodCore::Job::AccountInfo>, nil] nil when unknown
    # @return [Hash{String => Access}] only the partitions that restrict who
    #   may submit
    def for(queues, fields, accounts)
      queues.each_with_object({}) do |queue, out|
        access = access(queue, fields[queue.name] || {}, accounts)
        out[queue.name] = access if access
      end
    end

    def access(queue, fields, accounts)
      return Access.new(open: false, why: :root_only) if fields['RootOnly'] == 'YES'
      return nil unless restricts_accounts?(queue)
      return lists(queue) if accounts.nil?

      allowed = accounts.select { |account| account_allowed?(queue, account) }
      return Access.new(open: false, why: :accounts) if allowed.empty?

      Access.new(open: true, accounts: allowed.map(&:to_s), qos: usable_qos(queue, allowed))
    end

    # The QoS each allowed account may use here, when the partition limits
    # QoS. Slurm judges the job's QoS, the account's default unless the job
    # names one, so these are the ones the job should ask for.
    def usable_qos(queue, accounts)
      return nil if queue.allow_all_qos?

      found = accounts.to_h do |account|
        [account.to_s, queue.allow_qos.empty? ? account.qos - queue.deny_qos : account.qos & queue.allow_qos]
      end
      found.reject! { |_name, qos| qos.empty? }
      found.empty? ? nil : found
    end

    # The partition's own account lists, for a user whose accounts aren't
    # known; nil when only its QoS lists restrict it, which say nothing
    # without the user's QoS.
    def lists(queue)
      allow = queue.allow_accounts.nil? || queue.allow_accounts.empty? ? nil : queue.allow_accounts
      deny = queue.deny_accounts.empty? ? nil : queue.deny_accounts
      return nil unless allow || deny

      Access.new(allow_accounts: allow, deny_accounts: deny)
    end

    def restricts_accounts?(queue)
      !queue.allow_accounts.nil? || !queue.deny_accounts.empty? || !queue.allow_all_qos?
    end

    # The Dashboard's rule (AccountCache#account_allowed?): an account may
    # submit unless the partition lists the accounts allowed and it isn't
    # one, denies it, needs a QoS it doesn't have, or denies every QoS it has.
    def account_allowed?(queue, account)
      name = account.to_s
      listed = queue.allow_accounts.nil? || queue.allow_accounts.empty? || queue.allow_accounts.include?(name)
      listed && !queue.deny_accounts.include?(name) && qos_allowed?(queue, account.qos)
    end

    def qos_allowed?(queue, qos)
      return false if !queue.allow_qos.empty? && !qos.intersect?(queue.allow_qos)

      queue.deny_qos.empty? || qos.empty? || !(qos - queue.deny_qos).empty?
    end
  end
end
