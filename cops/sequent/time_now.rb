# frozen_string_literal: true

module RuboCop
  module Cop
    module Sequent
      # Flags reading the wall clock directly. A time stored in an event, a command or the event store comes from
      # +Sequent.now+, which is cut to the +time_precision+ times are stored with, so the aggregate and its stored
      # copy see the same time. A duration is measured with the monotonic clock, which does not jump when the
      # system clock is adjusted.
      #
      # @example
      #   # bad
      #   Time.now
      #   ::Time.now
      #   Time.current
      #   Time.zone.now
      #   Time.zone.today
      #   DateTime.now
      #   Date.today
      #
      #   # good
      #   Sequent.now
      #   Process.clock_gettime(Process::CLOCK_MONOTONIC)
      class TimeNow < Base
        MSG = 'Use `Sequent.now` instead of `%s` for times stored in events, commands or the event store, ' \
              'or `Process.clock_gettime(Process::CLOCK_MONOTONIC)` for durations.'
        RESTRICT_ON_SEND = %i[now current today].freeze

        # @!method wall_clock?(node)
        def_node_matcher :wall_clock?, <<~PATTERN
          {
            (send (const {nil? cbase} {:Time :DateTime}) {:now :current})
            (send (const {nil? cbase} :Date) {:today :current})
            (send (send (const {nil? cbase} :Time) :zone) {:now :today})
          }
        PATTERN

        def on_send(node)
          return unless wall_clock?(node)

          add_offense(node, message: format(MSG, node.source))
        end
      end
    end
  end
end
