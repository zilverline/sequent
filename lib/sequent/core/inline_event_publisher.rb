# frozen_string_literal: true

require_relative 'helpers/event_handler_dispatch'

module Sequent
  module Core
    #
    # Publishes the events one at a time. For each event the projectors are invoked before the other
    # event handlers (like workflows), so these can use the projections updated by the event they are
    # handling. The batch handlers (see +MessageHandler#on_batch+) receive a batch of a single event.
    #
    # The projectors that this publisher instantiates (those with the +:command+ or +:transaction+ lifetime)
    # write through a +BufferedPersistor+ by default. Their pending changes are written right before an event
    # is passed to the first event handler that is not a projector, so a workflow handling an event sees the
    # changes of this and all earlier events, and after handling all events. The changes of consecutive events
    # that only projectors handle are written together. When handling the events fails, the pending changes
    # are not written.
    #
    class InlineEventPublisher
      include Helpers::EventHandlerDispatch

      # The state of handling a batch of events: the dispatch plan, the event handler instances by event
      # handler class, the instances shared by the stages of the transaction, the instantiated projectors
      # that may have pending changes, and the index of the first entry of an event handler that is not a
      # projector by event class.
      Batch = Struct.new(:plan, :instances, :transaction_instances, :unflushed, :first_non_projector_index)

      private

      def process_events(event_handlers, events, transaction_instances: nil)
        Helpers::EventHandlers.ensure_no_buffered_instances!(event_handlers)

        projectors, other_handlers = event_handlers.partition { |event_handler| projector?(event_handler) }
        plan = Helpers::DispatchPlan.new(projectors + other_handlers)
        batch = Batch.new(plan, {}, transaction_instances, {}.compare_by_identity, {})
        events.each { |event| process_event(batch, event) }

        flush(batch, events.last)
      end

      # Dispatches the +event+ to the event handlers of the batch's plan that handle it, instantiating the event
      # handler classes when these handle their first event. Writes the pending changes of the projectors before
      # the first event handler that is not a projector.
      def process_event(batch, event)
        fail ArgumentError, 'event is required' if event.nil?

        Sequent.logger.debug("[InlineEventPublisher] Publishing event #{event.class}") if Sequent.logger.debug?

        flush_index = first_non_projector_index(batch, event)
        batch.plan.entries(event).each_with_index do |entry, index|
          flush(batch, event) if index == flush_index
          with_publish_event_error(entry.event_handler, event) do
            match = entry.for_event(event)
            next unless match

            handler = event_handler_instance(match.event_handler, batch)
            if match.handler_blocks
              handler.handle_matched_message(event, match.handler_blocks)
            else
              handler.handle_message(event)
            end
          end
        end
      end

      def first_non_projector_index(batch, event)
        batch.first_non_projector_index.fetch(event.class) do
          batch.first_non_projector_index[event.class] =
            batch.plan.entries(event).index { |entry| !projector?(entry.event_handler) }
        end
      end

      def event_handler_instance(event_handler, batch)
        return event_handler unless event_handler.is_a?(Class)

        handler = batch.instances[event_handler] ||=
          instantiate_event_handler(event_handler, batch.transaction_instances)
        batch.unflushed[handler] = true if handler.is_a?(Projector)
        handler
      end

      # Writes the pending changes of the instantiated projectors that handled events since the last flush.
      def flush(batch, event)
        batch.unflushed.each_key do |projector|
          with_publish_event_error(projector, event) { projector.flush }
        end
        batch.unflushed.clear
      end

      def projector?(event_handler)
        Helpers::EventHandlers.handler_class(event_handler) < Projector
      end
    end
  end
end
