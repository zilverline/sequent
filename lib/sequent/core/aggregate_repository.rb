# frozen_string_literal: true

module Sequent
  module Core
    class AggregateInvariantViolationError < RuntimeError
      attr_reader :aggregate_type, :aggregate_id, :phase

      def initialize(aggregate, exception, phase)
        @aggregate_type = aggregate.class.name
        @aggregate_id = aggregate.id
        @phase = phase
        super("Invariant violated by aggregate #{aggregate_type} #{aggregate_id} on #{phase}: #{exception.message}")
      end
    end

    # Repository for aggregates.
    #
    # Implements the Unit-Of-Work and Identity-Map patterns
    # to ensure each aggregate is only loaded once per transaction
    # and that you always get the same aggregate instance back.
    #
    # On commit all aggregates associated with the Unit-Of-Work are
    # queried for uncommitted events. After persisting these events
    # the uncommitted events are cleared from the aggregate.
    #
    # The repository keeps track of the Unit-Of-Work per thread,
    # so can be shared between threads.
    class AggregateRepository
      # Key used in thread local
      AGGREGATES_KEY = 'Sequent::Core::AggregateRepository::aggregates'.to_sym

      class NonUniqueAggregateId < StandardError
        def initialize(existing, new)
          super("Duplicate aggregate #{new} with same key as existing #{existing}")
        end
      end

      class AggregateNotFound < StandardError
        def initialize(id)
          super("Aggregate with id #{id} not found")
        end
      end

      class HasUncommittedEvents < StandardError; end

      class InvariantsAppliedEvents < StandardError
        def initialize(aggregate)
          event_types = aggregate.uncommitted_events.map { |event| event.class.name }.uniq
          super("#{aggregate} applied #{event_types.join(', ')} in invariants!")
        end
      end

      # Adds the given aggregate to the repository (or unit of work).
      #
      # Only when +commit+ is called all aggregates in the unit of work are 'processed'
      # and all uncommited_events are stored in the +event_store+
      #
      def add_aggregate(aggregate)
        existing = aggregates[aggregate.id]
        if existing && !existing.equal?(aggregate)
          fail NonUniqueAggregateId.new(aggregate, aggregates[aggregate.id])
        else
          aggregates[aggregate.id] = aggregate
        end
      end

      # Throws exception if not exists.
      def ensure_exists(aggregate_id, clazz)
        !load_aggregate(aggregate_id, clazz).nil?
      end

      def find_aggregate(aggregate_id, clazz = nil)
        load_aggregate(aggregate_id, clazz)
      rescue AggregateNotFound
        nil
      end

      # Loads aggregate by given id and class
      # Returns the one in the current Unit Of Work otherwise loads it from history.
      def load_aggregate(aggregate_id, clazz = nil)
        load_aggregates([aggregate_id], clazz)[0]
      end

      # Optimised for loading lots of events and ignore snapshot events. To get the correct historical state of an
      # AggregateRoot it is necessary to be able to ignore snapshots. For a nested AggregateRoot, there will not be a
      # sequence number known, so a load_until timestamp can be used instead.
      #
      # +aggregate_id+ The id of the aggregate to be loaded
      #
      # +clazz+ Optional argument that checks if aggregate is of type +clazz+
      #
      # +load_until+ Optional argument that defines up until what point in time the AggregateRoot will be rebuilt.
      def load_aggregate_for_snapshotting(aggregate_id, clazz = nil, load_until: nil)
        fail ArgumentError, 'aggregate_id is required' if aggregate_id.blank?

        stream = Sequent
          .configuration
          .event_store
          .find_event_stream(aggregate_id)
        aggregate = Class.const_get(stream.aggregate_type).stream_from_history(stream)

        Sequent
          .configuration
          .event_store
          .stream_events_for_aggregate(aggregate_id, load_until: load_until) do |event_stream|
            aggregate.stream_from_history(event_stream)
          end
        aggregate.events_stored!

        if clazz
          fail TypeError, "#{aggregate.class} is not a #{clazz}" unless aggregate.class <= clazz
        end
        aggregate
      end

      ##
      # Loads multiple aggregates at once.
      # Returns the ones in the current Unit Of Work otherwise loads it from history.
      #
      # Note: This will load all the aggregates in memory, so querying 100s of aggregates
      # with 100s of events could cause memory issues.
      #
      # Aggregates loaded from the event store are checked with +check_invariants!+, which checks the entities,
      # children first, and then the aggregate root, see
      # +Sequent::Configuration#aggregate_invariant_violation_handler+.
      #
      # Returns all aggregates or raises +AggregateNotFound+
      # If +clazz+ is given and one of the aggregates is not of the correct type
      # a +TypeError+ is raised.
      #
      # +aggregate_ids+ The ids of the aggregates to be loaded
      # +clazz+ Optional argument that checks if all aggregates are of type +clazz+
      def load_aggregates(aggregate_ids, clazz = nil)
        fail ArgumentError, 'aggregate_ids is required' unless aggregate_ids
        return [] if aggregate_ids.empty?

        unique_ids = aggregate_ids.uniq
        result = aggregates.values_at(*unique_ids).compact
        query_ids = unique_ids - result.map(&:id)

        result += Sequent.configuration.event_store.load_events_for_aggregates(query_ids).map do |stream, events|
          load_from_history(stream, events).tap { |aggregate| check_invariants(aggregate, :load) }
        end

        if result.count != unique_ids.count
          missing_aggregate_ids = unique_ids - result.map(&:id)
          fail AggregateNotFound, missing_aggregate_ids
        end

        if clazz
          result.each do |aggregate|
            fail TypeError, "#{aggregate.class} is not a #{clazz}" unless aggregate.class <= clazz
          end
        end

        result.map do |aggregate|
          aggregates[aggregate.id] = aggregate
        end
      end

      ##
      # Loads the aggregate with +key+ as its unique key in +scope+, or returns +nil+.
      #
      # Aggregates in this repository are matched on their current unique keys, so one added but not yet committed is
      # found, and one whose key changed since it was loaded is only found by its new key.
      def find_aggregate_by_unique_key(scope, key, clazz = nil)
        normalized_key = Helpers::UniqueKeys.normalize(key)
        aggregate_id = in_memory_unique_keys(scope).find { |_, in_memory_key| in_memory_key == normalized_key }&.first
        aggregate_id ||= Sequent.configuration.event_store.find_aggregate_id_by_unique_key(scope, key).then do |id|
          id unless aggregates.key?(id)
        end
        load_aggregate(aggregate_id, clazz) if aggregate_id
      end

      ##
      # Loads all aggregates with a unique key in +scope+ that contains +partial_key+, as PostgreSQL's jsonb +@>+
      # operator decides: a key <tt>{employee_id: 'e1', period: '2024-01'}</tt> is found by
      # <tt>{employee_id: 'e1'}</tt>.
      #
      # When a block is given it receives each matching key, parsed from JSON with symbolized names, and only the
      # aggregates for which it returns true are loaded:
      #
      #   find_aggregates_by_unique_key_containing(:employee_period, {employee_id: 'e1'}) do |key|
      #     key[:period] <= '2024-06'
      #   end
      #
      # Aggregates in this repository are matched on their current unique keys, as in +find_aggregate_by_unique_key+.
      #
      # Returns the aggregates in no particular order, or an empty array when none match. If +clazz+ is given and one of
      # the aggregates is not of the correct type a +TypeError+ is raised.
      def find_aggregates_by_unique_key_containing(scope, partial_key, clazz = nil, &filter)
        partial = Helpers::UniqueKeys.normalize(partial_key)
        stored = Sequent.configuration.event_store.find_unique_keys_containing(scope, partial_key)
          .reject { |aggregate_id, _| aggregates.key?(aggregate_id) }
        in_memory = in_memory_unique_keys(scope).select { |_, key| Helpers::UniqueKeys.contains?(key, partial) }
        keys = stored.merge(in_memory)
        keys = keys.select { |_, key| filter.call(key) } if filter
        load_aggregates(keys.keys, clazz)
      end

      ##
      # Returns whether the aggregate exists (added to the aggregate repository or committed to the event store)
      def contains_aggregate?(aggregate_id)
        aggregates.key?(aggregate_id) || Sequent.configuration.event_store.stream_exists?(aggregate_id)
      end

      # Gets all uncommitted_events from the 'registered' aggregates
      # and stores them in the event store.
      #
      # The events given to the EventStore are ordered in loading order
      # of the different AggregateRoot's. So Events are stored
      # (and therefore published) in order in which they are `apply`-ed per AggregateRoot.
      #
      # Before the events are stored each updated aggregate is checked with +check_invariants!+, which checks the
      # entities, children first, and then the aggregate root, see
      # +Sequent::Configuration#aggregate_invariant_violation_handler+.
      #
      # The command is 'attached' for traceability purpose so we can see
      # which command resulted in which events.
      #
      # This is all abstracted away if you use the Sequent::Core::CommandService
      #
      def commit(command)
        updated_aggregates = aggregates.values.reject { |x| x.uncommitted_events.empty? }
        return if updated_aggregates.empty?

        streams_with_events = updated_aggregates.map do |aggregate|
          [aggregate.event_stream, aggregate.uncommitted_events]
        end
        updated_aggregates.each(&:events_stored!)
        updated_aggregates.each { |aggregate| check_invariants(aggregate, :commit) }
        store_events command, streams_with_events
      end

      # Stores the current unique keys of the +aggregates+, for instance after changing the unique keys an aggregate
      # declares. Fails with an +EventStore::OptimisticLockingError+ when an aggregate has events in the event store
      # after its +stored_sequence_number+, so the keys of an older version are not stored, and with a
      # +HasUncommittedEvents+ when an aggregate has events that are not stored yet.
      def update_unique_keys(aggregates)
        fail HasUncommittedEvents if aggregates.any? { |aggregate| aggregate.uncommitted_events.any? }

        Sequent.configuration.event_store.update_unique_keys(
          aggregates.map do |aggregate|
            aggregate.event_stream.with(aggregate_version: aggregate.stored_sequence_number)
          end,
        )
      end

      # Clears the Unit of Work.
      def clear
        Thread.current[AGGREGATES_KEY] = nil
      end

      # Clears the Unit of Work.
      #
      # A +HasUncommittedEvents+ is raised when there are uncommitted_events in the Unit of Work.
      def clear!
        fail HasUncommittedEvents if aggregates.values.any? { |x| !x.uncommitted_events.empty? }

        clear
      end

      private

      # When the snapshot cannot be loaded and the +snapshot_load_error_handler+ does not raise, the aggregate is loaded
      # from all its events instead.
      def load_from_history(stream, events)
        aggregate_class = Class.const_get(stream.aggregate_type)
        aggregate_class.load_from_history(stream, events)
      rescue SnapshotLoadError => e
        Sequent.configuration.snapshot_load_error_handler.call(e)

        _, all_events = Sequent.configuration.event_store
          .load_events_for_aggregates([stream.aggregate_id], use_snapshots: false)
          .first
        aggregate_class.load_from_history(stream, all_events)
      end

      def aggregates
        Thread.current[AGGREGATES_KEY] ||= {}
      end

      # @return [Hash<String, Object>] the normalized key in +scope+ of each aggregate in this repository that has one
      def in_memory_unique_keys(scope)
        aggregates.each_with_object({}) do |(aggregate_id, aggregate), keys|
          _, key = aggregate.unique_keys.find { |key_scope, _| key_scope.to_s == scope.to_s }
          keys[aggregate_id] = Helpers::UniqueKeys.normalize(key) unless key.nil?
        end
      end

      def check_invariants(aggregate, phase)
        begin
          aggregate.check_invariants!
        rescue StandardError => e
          Sequent.configuration.aggregate_invariant_violation_handler.call(aggregate, e, phase)
        end
        fail InvariantsAppliedEvents, aggregate unless aggregate.uncommitted_events.empty?
      end

      def store_events(command, streams_with_events)
        Sequent.configuration.event_store.commit_events(command, streams_with_events)
      end
    end
  end
end
