# frozen_string_literal: true

module Sequent
  module Util
    module Timer
      def time(msg)
        start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        yield
      ensure
        seconds = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
        Sequent.logger.debug("#{msg} in #{seconds} seconds") if seconds > 1 && Sequent.logger.debug?
      end
    end
  end
end
