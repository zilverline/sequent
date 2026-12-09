# frozen_string_literal: true

require 'thread_safe'
require 'sequent/core/event_store'
require 'rspec'

module Sequent
  module Test
    ##
    # Use in tests
    #
    # This provides a nice DSL for event based testing of your CommandHandler like
    #
    # given_events InvoiceCreatedEvent.new(args)
    # when_command PayInvoiceCommand.new(args)
    # then_events InvoicePaidEvent.new(args)
    #
    # Given events are applied against the Aggregate so need to represent a correct
    # sequence of events.
    #
    # When a command is executed all generated events are captured and can be
    # retrieved using `stored_events` or tested using `then_events`.
    #
    # The `then_events` expects one class, expected event, or RSpec
    # matcher for each generated event, in the same order.  Example
    # for Rspec config. When a class is passed, only the type of the
    # generated event is tested. When an expected event is passed only
    # the *payload* is compared (`aggregate_id`, `sequence_number`, and
    # `created_at` are *not* compared): first as JSON, then each
    # attribute strictly, so the expected values must have the declared
    # types and the precision events are stored with. When an
    # RSpec matcher is passed the actual event is matched against this
    # matcher, so you can use `eq` or `have_attributes` to do more
    # specific matching.
    #
    # RSpec.configure do |config|
    #   config.include Sequent::Test::CommandHandlerHelpers
    # end
    #
    # Then in a spec
    #
    # describe InvoiceCommandHandler do
    #
    #   before :each do
    #     Sequent.configuration.event_store = Sequent::Test::CommandHandlerHelpers::FakeEventStore.new
    #     Sequent.configuration.command_handlers = [] # add your command handlers here
    #     Sequent.configuration.event_handlers = [] # add you event handlers (eg, workflows) here
    #   end
    #
    #   it "marks an invoice as paid" do
    #     given_events InvoiceCreatedEvent.new(args)
    #     when_command PayInvoiceCommand(args)
    #     then_events InvoicePaidEvent(args)
    #   end
    #
    # end
    module CommandHandlerHelpers
      class FakeEventStore
        include Sequent::Core::Helpers::EventSerialization

        def initialize
          @event_streams = {}
          @all_events = {}
          @stored_events = []
          @unique_keys = {}
        end

        def register_types!; end

        def load_events(aggregate_id)
          load_events_for_aggregates([aggregate_id])[0]
        end

        def load_events_for_aggregates(aggregate_ids)
          return [] if aggregate_ids.none?

          aggregate_ids.map do |aggregate_id|
            @event_streams[aggregate_id]
          end.compact.map do |event_stream|
            [event_stream, deserialize_events(@all_events[event_stream.aggregate_id])]
          end
        end

        def find_event_stream(aggregate_id)
          @event_streams[aggregate_id]
        end

        def find_aggregate_id_by_unique_key(scope, key)
          @unique_keys[[scope, key]]
        end

        def find_unique_keys_containing(scope, partial_key)
          partial = Sequent::Core::Helpers::UniqueKeys.normalize(partial_key)
          @unique_keys
            .select { |(key_scope, _), _| key_scope.to_s == scope.to_s }
            .to_h { |(_, key), aggregate_id| [aggregate_id, Sequent::Core::Helpers::UniqueKeys.normalize(key)] }
            .select { |_, key| Sequent::Core::Helpers::UniqueKeys.contains?(key, partial) }
        end

        def commit_events(_, streams_with_events)
          streams_with_events.each do |stream, events|
            events.each { |event| Sequent::Core::Helpers::EventSerialization.ensure_stream_aggregate_id!(stream, event) }
          end
          serialized_streams = streams_with_events.map { |_, events| serialize_events(events) }
          stored = streams_with_events.zip(serialized_streams).flat_map do |(_, events), serialized|
            events.zip(serialized).map { |event, (_, json)| stored_event(event, json:) }
          end

          keys = @unique_keys.dup.delete_if do |_key, aggregate_id|
            streams_with_events.any? { |stream, _| aggregate_id == stream.aggregate_id }
          end
          @unique_keys = keys.merge(
            *streams_with_events.map do |stream, _|
              stream.unique_keys.to_h { |scope, key| [[scope, key], stream.aggregate_id] }
            end,
          ) do |(scope, key), id_1, id_2|
            if id_1 != id_2
              stream, = streams_with_events.find { |s| s[0].aggregate_id == id_2 }
              fail Sequent::Core::AggregateKeyNotUniqueError.new(
                "duplicate unique key value for aggregate #{stream.aggregate_type} #{stream.aggregate_id}",
                aggregate_type: stream.aggregate_type,
                aggregate_id: stream.aggregate_id,
                scope: scope.to_sym,
                key: Sequent::Core::Helpers::UniqueKeys.normalize(key),
                existing_aggregate_id: id_1,
              )
            end
          end

          streams_with_events.zip(serialized_streams).each do |(event_stream, _), serialized|
            @event_streams[event_stream.aggregate_id] = event_stream
            @all_events[event_stream.aggregate_id] ||= []
            @all_events[event_stream.aggregate_id] += serialized
            @stored_events += serialized
          end
          publish_events(stored)
        end

        def publish_events(events)
          Sequent.configuration.event_publisher.publish_events(events)
        end

        def stream_exists?(aggregate_id)
          @event_streams.key?(aggregate_id)
        end

        def events_exists?(aggregate_id)
          @event_streams[aggregate_id].present?
        end

        def position_mark
          @stored_events.length
        end

        def load_events_since_marked_position(mark)
          new_mark = position_mark
          events = deserialize_events(@stored_events[mark..new_mark])
          [events, new_mark]
        end

        def event_streams_enumerator(aggregate_type: nil, group_size: 100)
          @event_streams
            .values
            .select { |es| aggregate_type.nil? || es.aggregate_type == aggregate_type }
            .sort_by { |es| [es.events_partition_key, es.aggregate_id] }
            .map(&:aggregate_id)
            .each_slice(group_size)
        end

        private

        def serialize_events(events)
          events.map { |event| [event.class.name, Sequent::Core::Json.dump(event)] }
        end

        def deserialize_events(events)
          events.map { |type, json| deserialize_event_json(type, Sequent::Core::Json.strict_load(json)) }
        end
      end

      RSpec::Matchers.define :have_same_payload_as do |expected|
        match do |actual|
          @actual_payload = CommandHandlerHelpers.load_dump(actual).merge('event_class' => actual.class)
          @expected_payload = CommandHandlerHelpers.load_dump(expected).merge('event_class' => expected.class)

          values_match? @expected_payload, @actual_payload
        end

        failure_message do |_actual|
          diff = RSpec::Support::Differ.new.diff(@expected_payload, @actual_payload)
          "\nexpected: #{@expected_payload.inspect}\n     got: #{@actual_payload.inspect}\n\n#{diff}"
        end
      end

      def given_events(*events)
        Sequent.configuration.event_store.commit_events(
          Sequent::Core::BaseCommand.new,
          to_event_streams(events.flatten(1)),
        )
      end

      def when_command(command)
        @helpers_events_position_mark = Sequent.configuration.event_store.position_mark
        Sequent.configuration.command_service.execute_commands command
      end

      def when_event_observed(event)
        @helpers_events_position_mark = Sequent.configuration.event_store.position_mark
        Sequent.configuration.aggregate_observers.each { |observer| observer.handle_message(event) }
        Sequent.aggregate_repository.commit(Sequent::Core::BaseCommand.new)
      end

      def then_events(*expected_events)
        expected_events = expected_events.flatten(1)

        actual_events = stored_events
        expected_events.each_with_index do |expected, i|
          break if i >= actual_events.length

          actual = actual_events[i]

          case expected
          when Sequent::Core::Event
            # Only compare type and payload, since aggregate_id is often unpredictable (random UUID) and sequence_number
            # is already implied by the ordering of the expected events.
            actual_payload = CommandHandlerHelpers.load_dump(actual).merge('event_class' => actual.class)
            expected_payload = CommandHandlerHelpers.load_dump(expected).merge('event_class' => expected.class)
            expect(expected_payload).to eq(actual_payload), "event #{i + 1} does not match"
            CommandHandlerHelpers.expect_strictly_equal_payload(expected, actual, i + 1)
          when Class
            expect(actual.class).to eq(expected), "event #{i + 1} has incorrect type"
          else
            expect(actual).to match(expected), "event #{i + 1} does not match"
          end
        end

        expect(actual_events.length).to eq(expected_events.length), <<~STRING
          Number of actual events (#{actual_events.length}) is not equal to expected events (#{expected_events.length})
          Actual #{actual_events.map(&:class)} expected #{expected_events.map { |e| e.is_a?(Class) ? e : e.class }}
        STRING
      end

      def then_no_events
        then_events
      end

      def stored_events
        Sequent.configuration.event_store.load_events_since_marked_position(@helpers_events_position_mark)[0]
      end

      def self.load_dump(event)
        Sequent::Core::Json.strict_load(Sequent::Core::Json.dump(event))
          .except(*event.payload_variables.map { |s| s[1..] })
      end

      def self.expect_strictly_equal_payload(expected, actual, event_number)
        differences = (expected.class.attribute_ivars - expected.payload_variables).flat_map do |ivar|
          value_differences(
            expected.instance_variable_get(ivar),
            actual.instance_variable_get(ivar),
            ivar.to_s[1..],
            declared_type(expected.class, ivar),
          )
        end
        return if differences.empty?

        RSpec::Expectations.fail_with(<<~STRING)
          event #{event_number} (#{expected.class}) does not match strictly:
          #{differences.map { |difference| "  #{difference}" }.join("\n")}
        STRING
      end

      # The declared type is carried down so that a Secret stays filtered when an expected value of another type,
      # such as a Hash for a value object, takes its place.
      def self.value_differences(expected, actual, path, type)
        return [] if Sequent::Core::Helpers::EqualSupport.strictly_equal?(expected, actual)
        return [filtered_difference(expected, actual, path)] if type == Sequent::Core::Helpers::Secret

        nested = expected.instance_of?(actual.class) ? nested_differences(expected, actual, path, type) : []
        return nested if nested.present?
        if secret_type?(type) || contains_secret?(expected) || contains_secret?(actual)
          return [filtered_difference(expected, actual, path)]
        end

        ["#{path}: expected #{expected.class} #{expected.inspect}, got #{actual.class} #{actual.inspect}"]
      end

      def self.filtered_difference(expected, actual, path)
        filtered = Sequent::Core::Helpers::StringSupport::FILTERED
        "#{path}: expected #{expected.class} #{filtered}, got #{actual.class} #{filtered}"
      end

      def self.declared_type(klass, ivar)
        klass.types[ivar.to_s[1..].to_sym] if klass.respond_to?(:types)
      end

      def self.secret_type?(type, seen = Set.new)
        return true if type == Sequent::Core::Helpers::Secret
        return secret_type?(type.item_type, seen) if type.is_a?(Sequent::Core::Helpers::ArrayWithType)
        return false unless type.is_a?(Class) && type.respond_to?(:types) && seen.add?(type)

        type.types.values.any? { |attribute_type| secret_type?(attribute_type, seen) }
      end

      def self.contains_secret?(value)
        case value
        when Sequent::Core::Helpers::Secret then true
        when Array then value.any? { |item| contains_secret?(item) }
        when Hash then value.values.any? { |item| contains_secret?(item) }
        when Sequent::Core::Helpers::EqualSupport
          value.class.attribute_ivars.any? { |ivar| contains_secret?(value.instance_variable_get(ivar)) }
        else false
        end
      end

      def self.nested_differences(expected, actual, path, type)
        case expected
        when Sequent::Core::Helpers::EqualSupport
          expected.class.attribute_ivars.flat_map do |ivar|
            value_differences(
              expected.instance_variable_get(ivar),
              actual.instance_variable_get(ivar),
              "#{path}.#{ivar.to_s[1..]}",
              declared_type(expected.class, ivar),
            )
          end
        when Hash
          return [] unless expected.size == actual.size && expected.keys.all? { |key| actual.key?(key) }

          expected.flat_map { |key, value| value_differences(value, actual[key], "#{path}[#{key.inspect}]", nil) }
        when Array
          return [] unless expected.size == actual.size

          item_type = type.item_type if type.is_a?(Sequent::Core::Helpers::ArrayWithType)
          expected.zip(actual).each_with_index.flat_map do |(value, other), index|
            value_differences(value, other, "#{path}[#{index}]", item_type)
          end
        else
          []
        end
      end

      private_class_method :value_differences,
                           :filtered_difference,
                           :declared_type,
                           :secret_type?,
                           :contains_secret?,
                           :nested_differences

      private

      def to_event_streams(uncommitted_events)
        # Specs use a simple list of given events.
        # We need a mapping from StreamRecord to the associated events for the event store.
        uncommitted_events.group_by(&:aggregate_id).map do |aggregate_id, new_events|
          _, existing_events = Sequent.configuration.event_store.load_events(aggregate_id) || [nil, []]
          all_events = existing_events + new_events
          aggregate_type = aggregate_type_for_event(all_events[0])
          unless aggregate_type
            fail <<~EOS
              Cannot find aggregate type associated with creation event #{all_events[0]}, did you include an event handler in your aggregate for this event?
            EOS
          end

          aggregate = aggregate_type.load_from_history(nil, all_events)
          [aggregate.event_stream, new_events]
        end
      end

      def aggregate_type_for_event(event)
        @helpers_event_to_aggregate_type ||= ThreadSafe::Cache.new
        @helpers_event_to_aggregate_type.fetch_or_store(event.class) do |klass|
          Sequent::Core::AggregateRoot.descendants.find { |x| x.name && x.message_mapping.key?(klass) }
        end
      end
    end
  end
end
