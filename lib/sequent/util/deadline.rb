# frozen_string_literal: true

module Sequent
  module Util
    # A point in time measured on the monotonic clock, so that adjusting the system clock neither ends it early nor
    # postpones it.
    Deadline = Data.define(:at) do
      def self.in(duration) = new(at: now + Float(duration))

      def self.now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      def passed? = Deadline.now >= at
    end
  end
end
