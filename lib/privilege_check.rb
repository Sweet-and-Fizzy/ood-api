# frozen_string_literal: true

require_relative 'log'

module OodApi
  # Whether this process may serve tools at all. The tools act as whoever
  # runs them, and bin/mcp-stdio has nothing to say who its caller is, so it
  # never serves as root or with a real and an effective user or group that
  # differ. Needs nothing but Ruby, so the script can check before it loads
  # anything else.
  module PrivilegeCheck
    module_function

    # @return [String, nil] why this process may not serve, or nil
    def problem
      if Process.uid.zero? || Process.euid.zero?
        'it is running as root'
      elsif Process.uid != Process.euid
        'its real and effective user ids differ'
      elsif Process.gid != Process.egid
        'its real and effective group ids differ'
      end
    end

    # Ends the process, with a line in the PUN log, when it may not serve.
    def refuse!
      found = problem
      return unless found

      OodApi::Log.line "op=capabilities status=error error=\"bin/mcp-stdio will not serve because #{found}\""
      exit 1
    end
  end
end
