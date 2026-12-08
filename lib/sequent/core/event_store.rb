# frozen_string_literal: true

require 'forwardable'
require_relative 'event_record'
require_relative 'helpers/event_serialization'
require_relative 'helpers/pgsql_helpers'
require_relative 'json'
require_relative 'snapshot_record'
require_relative 'snapshot_store'

module Sequent
  module Core
    class AggregateKeyNotUniqueError < RuntimeError
      # The aggregate that could not claim the key +key+ in +scope+, and the aggregate that holds it.
      attr_reader :aggregate_type, :aggregate_id, :scope, :key, :existing_aggregate_id

      # update_unique_keys claims keys with ON CONFLICT (scope, key), so PostgreSQL never raises this one itself.
      CONSTRAINT_NAME = 'aggregate_unique_keys_scope_key_key'
      # rubocop:disable-next Layout/LineLength
      V05_MESSAGE = /duplicate unique key value for aggregate (\p{Upper}\p{Alnum}*(?:::\p{Upper}\p{Alnum}*)*) (\p{XDigit}{8}-\p{XDigit}{4}-\p{XDigit}{4}-\p{XDigit}{4}-\p{XDigit}{12})/
      private_constant :CONSTRAINT_NAME, :V05_MESSAGE

      # Returns nil when +error+ is not the conflict raised by update_unique_keys.
      def self.from_record_not_unique(error)
        result = error.cause.result if error.cause.respond_to?(:result)
        if result&.error_field(PG::Result::PG_DIAG_CONSTRAINT_NAME) == CONSTRAINT_NAME
          detail = parse_detail(result.error_field(PG::Result::PG_DIAG_MESSAGE_DETAIL))
          if detail
            return new(
              result.error_field(PG::Result::PG_DIAG_MESSAGE_PRIMARY),
              aggregate_type: detail[:aggregate_type],
              aggregate_id: detail[:aggregate_id],
              scope: detail[:scope]&.to_sym,
              key: detail[:key],
              existing_aggregate_id: detail[:existing_aggregate_id],
            )
          end
        end

        # Serves databases still on update_unique_keys v05, which report the aggregate in the message only.
        match = V05_MESSAGE.match(error.message)
        new(error.message, aggregate_type: match[1], aggregate_id: match[2]) if match
      end

      def self.parse_detail(detail)
        parsed = ::JSON.parse(detail, symbolize_names: true)
        parsed if parsed.is_a?(Hash) && parsed[:aggregate_id]
      rescue JSON::ParserError, TypeError
        nil
      end
      private_class_method :parse_detail

      def initialize(message, aggregate_type: nil, aggregate_id: nil, scope: nil, key: nil, existing_aggregate_id: nil)
        super(message)
        @aggregate_type = aggregate_type
        @aggregate_id = aggregate_id
        @scope = scope
        @key = key
        @existing_aggregate_id = existing_aggregate_id
      end
    end

    class EventStore
      include Helpers::PgsqlHelpers
      include Helpers::EventSerialization
      include SnapshotStore
      include ActiveRecord::ConnectionAdapters::Quoting
      extend Forwardable

      # Must match the SQLSTATE raised by db/migrate/sequent/update_unique_keys_v06.sql.
      AGGREGATE_VERSION_CHANGED_SQLSTATE = 'SQ001'
      # Serves databases still on update_unique_keys v05, which raise the version check without a SQLSTATE of its own.
      AGGREGATE_VERSION_CHANGED_MESSAGE = 'aggregate version is not equal to latest event sequence number'
      private_constant :AGGREGATE_VERSION_CHANGED_MESSAGE

      class OptimisticLockingError < RuntimeError
      end

      class DeserializeEventError < RuntimeError
        attr_reader :event_hash

        def initialize(event_hash)
          super()
          @event_hash = event_hash
        end

        def message
          "Event hash: #{event_hash.inspect}\nCause: #{cause.inspect}"
        end
      end

      def register_types!(
        aggregate_classes: Sequent::Core::AggregateRoot.descendants,
        command_classes: Sequent::Core::Command.descendants,
        event_classes: Sequent::Core::Event.descendants
      )
        call_procedure(
          connection,
          'register_types',
          [
            {
              aggregate_types: aggregate_classes.map(&:name).compact,
              command_types: command_classes.map(&:name).compact,
              event_types: event_classes.map(&:name).compact,
            }.to_json,
          ],
        )
      end

      ##
      # Stores the events in the EventStore and publishes the events
      # to the registered event_handlers.
      #
      # The events are published according to the order in
      # the tail of the given `streams_with_events` array pair.
      #
      # @param command The command that caused the Events
      # @param streams_with_events is an enumerable of pairs from
      #   `StreamRecord` to arrays ordered uncommitted `Event`s.
      #
      def commit_events(command, streams_with_events)
        fail ArgumentError, 'command is required' if command.nil?

        Sequent.logger.debug("[EventStore] Committing events for command #{command.class}")

        streams_with_event_jsons = streams_with_events.map do |stream, events|
          [stream, events.map { |event| [event, Sequent::Core::Json.dump(event)] }]
        end
        stored_events = streams_with_event_jsons.flat_map do |_, events_with_json|
          events_with_json.map { |event, json| stored_event(event, json:) }
        end
        store_event_jsons(command, streams_with_event_jsons)
        publish_events(stored_events)
      end

      ##
      # Returns all events for the AggregateRoot ordered by sequence_number, disregarding snapshots.
      #
      # This streaming is done in batches to prevent loading many events in memory all at once. A usecase for ignoring
      # the snapshots is when events of a nested AggregateRoot need to be loaded up until a certain moment in time.
      #
      # @param aggregate_id Aggregate id of the AggregateRoot
      # @param load_until The timestamp up until which you want to built the aggregate. Optional.
      # @param &block Block that should be passed to handle the batches returned from this method
      def stream_events_for_aggregate(aggregate_id, load_until: nil, &block)
        stream = find_event_stream(aggregate_id)
        fail ArgumentError, 'no stream found for this aggregate' if stream.blank?

        has_events = false

        # PostgreSQLCursor::Cursor does not support bind parameters, so bind parameters manually instead.
        sql = ActiveRecord::Base.sanitize_sql_array(
          [
            'SELECT * FROM load_events(:aggregate_ids, FALSE, :load_until, :snapshot_version_by_type)',
            {
              aggregate_ids: [aggregate_id].to_json,
              load_until: load_until,
              snapshot_version_by_type: snapshot_version_by_type.to_json,
            },
          ],
        )

        PostgreSQLCursor::Cursor.new(sql, {connection: connection}).each_row do |event_hash|
          has_events = true
          event = deserialize_event(event_hash)
          block.call([stream, event])
        end
        fail ArgumentError, 'no events for this aggregate' unless has_events
      end

      def load_event(aggregate_id, sequence_number)
        event_hash = query_function(connection, 'load_event', [aggregate_id, sequence_number]).first
        deserialize_event(event_hash) if event_hash
      end

      ##
      # Returns all events for the aggregate ordered by sequence_number, loading them from the latest snapshot
      # event onwards, if a snapshot is present
      #
      def load_events(aggregate_id)
        load_events_for_aggregates([aggregate_id])[0]
      end

      def load_events_for_aggregates(aggregate_ids, use_snapshots: true)
        return [] if aggregate_ids.none?

        query_events(aggregate_ids, use_snapshots)
          .group_by { |row| row['aggregate_id'] }
          .values
          .map do |rows|
            [
              EventStream.new(
                aggregate_type: rows.first['aggregate_type'],
                aggregate_id: rows.first['aggregate_id'],
                events_partition_key: rows.first['events_partition_key'],
              ),
              rows.map { |row| deserialize_event(row) },
            ]
          end
      end

      def stream_exists?(aggregate_id)
        Sequent.configuration.event_record_class.with_connection do |c|
          c.select_value(<<~SQL, 'stream_exists?', [aggregate_id]) || false
            SELECT true
              FROM #{Internal::PartitionedAggregate.quoted_table_name} a
              JOIN #{Internal::PartitionedEvent.quoted_table_name} e
                ON (a.events_partition_key, a.aggregate_id) = (e.partition_key, e.aggregate_id)
             WHERE a.aggregate_id = $1
             LIMIT 1
          SQL
        end
      end

      def events_exists?(aggregate_id) = stream_exists?(aggregate_id)

      ##
      # Replays all events on an `EventRecord` cursor from the given block.
      #
      # Prefer this replay method if your db adapter supports cursors.
      #
      # @param get_events lambda that returns the events cursor
      # @param event_publisher the event publisher to publish the events to, by default the configured event
      #   publisher. Cannot be combined with a block.
      # @param on_progress lambda that gets called on substantial progress
      # @yield the events of each block, instead of publishing them using an event publisher
      def replay_events_from_cursor(
        get_events:,
        event_publisher: nil,
        block_size: 2000,
        on_progress: PRINT_PROGRESS,
        &block
      )
        fail ArgumentError, 'pass either an event_publisher or a block, not both' if event_publisher && block

        event_publisher ||= Sequent.configuration.event_publisher unless block
        progress = 0
        cursor = get_events.call
        ids_replayed = []
        cursor.each_row_batch(block_size:, with_hold: true).each do |records|
          events = records.map(&method(:deserialize_event))
          if block
            block.call(events)
          else
            event_publisher.publish_events(events)
          end
          events.each do |event|
            progress += 1
            ids_replayed << event.aggregate_id
            if progress % block_size == 0
              on_progress[progress, false, ids_replayed]
              ids_replayed.clear
            end
          end
        end
        on_progress[progress, true, ids_replayed]
      end

      PRINT_PROGRESS = ->(progress, done, _) do
        next unless Sequent.logger.debug?

        if done
          Sequent.logger.debug("Done replaying #{progress} events")
        else
          Sequent.logger.debug("Replayed #{progress} events")
        end
      end

      def find_event_stream(aggregate_id)
        record = Sequent.configuration.stream_record_class.where(aggregate_id: aggregate_id).first
        record&.event_stream
      end

      def find_aggregate_id_by_unique_key(scope, key)
        connection.select_value(
          'SELECT aggregate_id FROM aggregate_unique_keys WHERE scope = $1 AND key = $2',
          'find_aggregate_id_by_unique_key',
          [scope, key.to_json],
        )
      end

      # @return [Hash<String, Object>] the matching keys by aggregate id, parsed from JSON with symbolized names
      def find_unique_keys_containing(scope, partial_key)
        connection.select_rows(
          <<~SQL,
            SELECT aggregate_id, key FROM aggregate_unique_keys WHERE scope = $1 AND key @> $2::jsonb
          SQL
          'find_unique_keys_containing',
          [scope, partial_key.to_json],
        ).to_h { |aggregate_id, key| [aggregate_id, JSON.parse(key, symbolize_names: true)] }
      end

      def position_mark
        connection.exec_query('SELECT pg_current_snapshot()::text AS mark')[0]['mark']
      end

      def load_events_since_marked_position(mark)
        new_mark = position_mark
        events = Sequent.configuration.event_record_class
          .where(<<~SQL, {mark:, new_mark:})
            xact_id >= pg_snapshot_xmin(CAST(:mark AS pg_snapshot))::text::bigint
              AND NOT pg_visible_in_snapshot(xact_id::text::xid8, CAST(:mark AS pg_snapshot))
              AND pg_visible_in_snapshot(xact_id::text::xid8, CAST(:new_mark AS pg_snapshot))
          SQL
          .order(:created_at, :aggregate_id, :sequence_number)
          .to_a

        [events.map(&:event), new_mark]
      end

      # Returns an enumerator that yields aggregate ids in blocks of `group_size` arrays. Optionally the
      # aggregate root type can be specified (as a string) to only yield aggregate ids of the indicated type.
      def event_streams_enumerator(aggregate_type: nil, group_size: 100)
        Enumerator.new do |yielder|
          last_aggregate_id = nil
          loop do
            aggregate_rows = ActiveRecord::Base.connection.exec_query(
              'SELECT aggregate_id
                 FROM aggregates
                WHERE ($1::text IS NULL OR aggregate_type_id = (SELECT id FROM aggregate_types WHERE type = $1))
                  AND ($3::uuid IS NULL OR aggregate_id > $3)
                ORDER BY 1
                LIMIT $2',
              'aggregates_to_update',
              [
                aggregate_type,
                group_size,
                last_aggregate_id,
              ],
            ).to_a
            break if aggregate_rows.empty?

            last_aggregate_id = aggregate_rows.last['aggregate_id']

            yielder << aggregate_rows.map { |x| x['aggregate_id'] }
          end
        end
      end

      # Fails with an OptimisticLockingError when an event stream has an +aggregate_version+, the sequence number of
      # the last event its unique keys were derived from, and the aggregate has later events.
      def update_unique_keys(event_streams)
        fail ArgumentError, 'array of stream records expected' unless event_streams.all?(EventStream)

        call_procedure(connection, 'update_unique_keys', [event_streams.to_json])
      rescue ActiveRecord::RecordNotUnique => e
        raise AggregateKeyNotUniqueError.from_record_not_unique(e) || OptimisticLockingError
      rescue ActiveRecord::StatementInvalid => e
        raise unless aggregate_version_changed?(e)

        raise OptimisticLockingError
      end

      def permanently_delete_event_stream(aggregate_id)
        permanently_delete_event_streams([aggregate_id])
      end

      def permanently_delete_event_streams(aggregate_ids)
        call_procedure(connection, 'permanently_delete_event_streams', [aggregate_ids.to_json])
      end

      def permanently_delete_commands_without_events(aggregate_id:)
        fail ArgumentError, 'aggregate_id must be specified' unless aggregate_id

        call_procedure(connection, 'permanently_delete_commands_without_events', [aggregate_id])
      end

      private

      def connection
        Sequent.configuration.event_record_class.connection
      end

      def snapshot_version_by_type(clazz = AggregateRoot)
        Sequent.configuration.aggregate_snapshot_versions.call(clazz)
      end

      def query_events(aggregate_ids, use_snapshots = true, load_until = nil)
        query_function(
          connection,
          'load_events',
          [aggregate_ids.to_json, use_snapshots, load_until, snapshot_version_by_type.to_json],
        )
      end

      def deserialize_event(event_hash)
        payload = Sequent::Core::Json.strict_load(event_hash.fetch('event_json'))
        deserialize_event_json(event_hash.fetch('event_type'), payload)
      rescue StandardError
        raise DeserializeEventError, event_hash
      end

      def publish_events(events)
        Sequent.configuration.event_publisher.publish_events(events)
      end

      def store_events(command, streams_with_events)
        store_event_jsons(
          command,
          streams_with_events.map do |stream, events|
            [stream, events.map { |event| [event, Sequent::Core::Json.dump(event)] }]
          end,
        )
      end

      def store_event_jsons(command, streams_with_event_jsons)
        Sequent::Configuration.ensure_supported_time_precision!(Sequent.configuration.time_precision)
        command_record = {
          created_at: serialize_timestamp(command.created_at&.to_time || Time.now),
          command_type: command.class.name,
          command_json: command,
        }

        events = streams_with_event_jsons.map do |stream, uncommitted_events|
          [
            Sequent::Core::Json.strict_load(Sequent::Core::Json.dump(stream)),
            uncommitted_events.map do |event, event_json|
              ensure_stored_types!(event)
              Helpers::EventSerialization.ensure_stream_aggregate_id!(stream, event)
              {
                created_at: serialize_timestamp(event.created_at),
                event_type: event.class.name,
                event_json: Sequent::Core::Json::Fragment.new(event_json),
              }
            end,
          ]
        end
        call_procedure(
          connection,
          'store_events',
          [
            Sequent::Core::Json.dump(command_record),
            Sequent::Core::Json.dump(events),
          ],
        )
      rescue ActiveRecord::RecordNotUnique => e
        raise AggregateKeyNotUniqueError.from_record_not_unique(e) || OptimisticLockingError
      rescue ActiveRecord::StatementInvalid => e
        raise unless aggregate_version_changed?(e)

        raise OptimisticLockingError
      end

      def aggregate_version_changed?(error)
        result = error.cause.result if error.cause.respond_to?(:result)
        result&.error_field(PG::Result::PG_DIAG_SQLSTATE) == AGGREGATE_VERSION_CHANGED_SQLSTATE ||
          error.message.include?(AGGREGATE_VERSION_CHANGED_MESSAGE)
      end

      LOWERCASE_UUID = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/
      private_constant :LOWERCASE_UUID

      # The events table keeps the aggregate_id in a uuid column, which accepts other spellings of a UUID and loads
      # them in this one.
      def ensure_stored_types!(event)
        super
        return if event.aggregate_id.is_a?(String) && event.aggregate_id.match?(LOWERCASE_UUID)

        fail_stored_type(event, :aggregate_id, 'a lowercase UUID')
      end

      def serialize_timestamp(timestamp)
        convert_timestamp(timestamp).xmlschema(Sequent.configuration.time_precision)
      end

      # The events table keeps the created_at in a column, from which it is loaded as written by the JSON encoder, in
      # the time zone of the database session.
      def loaded_event_json(event_json)
        event_json.merge('created_at' => convert_timestamp(Time.iso8601(event_json['created_at'])).iso8601(9))
      end

      def convert_timestamp(timestamp)
        # Since ActiveRecord uses `TIMESTAMP WITHOUT TIME ZONE`
        # we need to manually convert database timestamps to the
        # ActiveRecord default time zone on serialization.
        ActiveRecord.default_timezone == :utc ? timestamp.getutc : timestamp.getlocal
      end
    end
  end
end
