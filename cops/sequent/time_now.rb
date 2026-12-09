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
      #
      #   # bad
      #   timeout.from_now
      #   1.hour.ago
      #
      #   # good
      #   Sequent::Util::Deadline.in(timeout)
      class TimeNow < Base
        MSG = 'Use `Sequent.now` instead of `%s` for times stored in events, commands or the event store, ' \
              'or `Process.clock_gettime(Process::CLOCK_MONOTONIC)` for durations.'
        MSG_RELATIVE = '`%s` reads the wall clock. Use `Sequent::Util::Deadline` for a deadline, or compute the ' \
                       'time from `Sequent.now`.'
        RESTRICT_ON_SEND = %i[now current today from_now ago].freeze

        # @!method wall_clock?(node)
        def_node_matcher :wall_clock?, <<~PATTERN
          {
            (send (const {nil? cbase} {:Time :DateTime}) {:now :current})
            (send (const {nil? cbase} :Date) {:today :current})
            (send (send (const {nil? cbase} :Time) :zone) {:now :today})
          }
        PATTERN

        # @!method relative_to_wall_clock?(node)
        def_node_matcher :relative_to_wall_clock?, <<~PATTERN
          (send !nil? {:from_now :ago})
        PATTERN

        def on_send(node)
          if wall_clock?(node)
            add_offense(node, message: format(MSG, node.source))
          elsif relative_to_wall_clock?(node)
            add_offense(node, message: format(MSG_RELATIVE, node.source))
          end
        end
      end
    end
  end
end
