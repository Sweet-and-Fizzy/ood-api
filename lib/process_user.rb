# frozen_string_literal: true

require 'etc'

module OodApi
  # The account this process runs as, which in an Open OnDemand per-user
  # server is the signed-in user. It is read from the process's uid, which
  # the operating system enforces; USER and LOGNAME are used only when the
  # uid has no account entry, since a process can be started without them
  # (a service manager, `docker exec`, `su` without a login shell) or with
  # values left from another account.
  module ProcessUser
    UNKNOWN = 'unknown'

    module_function

    # @return [String, nil] the account name, or nil when nothing names it.
    #   A name from the uid is kept for the life of the process; a fallback
    #   is looked up again each time, so a directory service that was briefly
    #   unreachable is asked again.
    def name
      @name ||= account_name
      @name || ENV['USER'].to_s[/\S+/] || ENV['LOGNAME'].to_s[/\S+/]
    end

    # The name for audit lines and messages, where something must be said.
    def label
      name || UNKNOWN
    end

    def account_name
      Etc.getpwuid(Process.uid)&.name
    rescue ArgumentError
      nil
    end

    # Forgets the name, for tests that change how it is found.
    def reset!
      @name = nil
    end
  end
end
