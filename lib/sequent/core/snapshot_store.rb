# frozen_string_literal: true

require_relative 'json'
require_relative 'helpers/pgsql_helpers'

module Sequent
  module Core
    AggregateSnapshotNeeded = Data.define(:aggregate_id, :aggregate_type, :snapshot_version)

    module SnapshotStore
      include Helpers::PgsqlHelpers

      def store_snapshots(snapshots)
        json = Sequent::Core::Json.dump(
          snapshots.map do |snapshot|
            {
              aggregate_id: snapshot.aggregate_id,
              snapshot_version: snapshot.snapshot_version,
              sequence_number: snapshot.sequence_number,
              created_at: snapshot.created_at.xmlschema(Sequent.configuration.time_precision),
              snapshot_type: snapshot.class.name,
              snapshot_json: snapshot,
            }
          end,
        )

        call_procedure(connection, 'store_snapshots', [json])
      end

      def load_latest_snapshot(aggregate_id)
        snapshot_hash = query_function(
          connection,
          'load_latest_snapshot',
          [aggregate_id, snapshot_version_by_type.to_json],
        ).first
        deserialize_event(snapshot_hash) unless snapshot_hash['aggregate_id'].nil?
      end

      # Deletes all snapshots for all aggregates and marks them as outdated, in batches of +batch_size+
      # aggregates. Called outside a transaction each batch commits on its own, so storing events is only
      # blocked for the aggregates of one batch at a time.
      def delete_all_snapshots(batch_size: 2_000)
        now = Time.now
        last_aggregate_id = nil
        loop do
          aggregate_ids = snapshotted_aggregate_ids(after: last_aggregate_id, limit: batch_size)
          break if aggregate_ids.empty?

          call_procedure(connection, 'delete_snapshots_of_aggregates', [aggregate_ids.to_json, now])
          last_aggregate_id = aggregate_ids.last
        end
      end

      def register_snapshot_versions!
        connection.exec_update(<<~SQL, 'register_snapshot_versions', [snapshot_version_by_type.to_json])
          WITH existing_versions AS (
            SELECT s.aggregate_id,
                   s.aggregate_type_id,
                   MAX(snapshot_sequence_number_high_water_mark) AS snapshot_sequence_number_high_water_mark,
                   MAX(snapshot_outdated_at) AS snapshot_outdated_at,
                   array_agg(snapshot_version) AS existing_snapshot_versions
              FROM aggregates_that_need_snapshots s
             GROUP BY 1, 2
          )
          INSERT INTO aggregates_that_need_snapshots (
                        aggregate_id,
                        aggregate_type_id,
                        snapshot_sequence_number_high_water_mark,
                        snapshot_outdated_at,
                        snapshot_version
                      )
          SELECT s.aggregate_id,
                 s.aggregate_type_id,
                 s.snapshot_sequence_number_high_water_mark,
                 COALESCE(s.snapshot_outdated_at, NOW()),
                 ($1::jsonb->(t.type))::integer
            FROM existing_versions s
            JOIN aggregate_types t ON s.aggregate_type_id = t.id
           WHERE ($1::jsonb->(t.type))::integer <> ALL (s.existing_snapshot_versions)
              ON CONFLICT (aggregate_id, snapshot_version) DO NOTHING;
        SQL
      end

      # Higher versions are kept, since a deployment running newer code may still use them.
      def delete_outdated_snapshot_versions
        connection.exec_update(<<~EOS, 'delete_outdated_snapshot_versions', [snapshot_version_by_type.to_json])
          DELETE FROM aggregates_that_need_snapshots s
           USING aggregate_types type
           WHERE s.aggregate_type_id = type.id
             AND s.snapshot_version < COALESCE(
                   ($1::jsonb->>(type.type))::integer,
                   1
                 );
        EOS
      end

      # @deprecated Use +delete_outdated_snapshot_versions+.
      def delete_unknown_snapshot_versions
        warn '[DEPRECATED] use `delete_outdated_snapshot_versions` instead'
        delete_outdated_snapshot_versions
      end

      # Deletes all snapshots for aggregate_id with a sequence_number lower than the specified sequence number.
      def delete_snapshots_before(aggregate_id, sequence_number)
        call_procedure(
          connection,
          'delete_snapshots_before',
          [aggregate_id, sequence_number, Time.now, snapshot_version_by_type.to_json],
        )
      end

      # Marks an aggregate for snapshotting. Marked aggregates will be
      # picked up by the background snapshotting task. Another way to
      # mark aggregates for snapshotting is to pass the
      # +EventStream#snapshot_outdated_at+ property to the
      # +#store_events+ method as is done automatically by the
      # +AggregateRepository+ based on the aggregate's
      # +snapshot_threshold+.
      def mark_aggregate_for_snapshotting(aggregate_id, snapshot_version:, snapshot_outdated_at: Time.now)
        sql = <<~EOS
          INSERT INTO aggregates_that_need_snapshots AS row (
                        aggregate_id,
                        aggregate_type_id,
                        snapshot_version,
                        snapshot_outdated_at
                      )
          VALUES ($1, (SELECT aggregate_type_id FROM aggregates WHERE aggregate_id = $1), $2, $3)
              ON CONFLICT (aggregate_id, snapshot_version) DO UPDATE
             SET snapshot_outdated_at = LEAST(row.snapshot_outdated_at, EXCLUDED.snapshot_outdated_at),
                 snapshot_scheduled_at = NULL
        EOS

        connection.exec_update(
          sql,
          'mark_aggregate_for_snapshotting',
          [aggregate_id, snapshot_version, snapshot_outdated_at],
        )
      end

      # Stops snapshotting the specified aggregate. Any existing
      # snapshots for this aggregate are also deleted.
      def clear_aggregate_for_snapshotting(aggregate_id)
        connection.exec_update(
          'DELETE FROM aggregates_that_need_snapshots WHERE aggregate_id = $1',
          'clear_aggregate_for_snapshotting',
          [aggregate_id],
        )
      end

      # Stops snapshotting all aggregates where the last event
      # occurred before the indicated timestamp. Any existing
      # snapshots for this aggregate are also deleted.
      def clear_aggregates_for_snapshotting_with_last_event_before(timestamp)
        connection.exec_update(<<~EOS, 'clear_aggregates_for_snapshotting_with_last_event_before', [timestamp])
          DELETE FROM aggregates_that_need_snapshots s
           WHERE NOT EXISTS (SELECT *
                               FROM aggregates a
                               JOIN events e ON (a.aggregate_id, a.events_partition_key) = (e.aggregate_id, e.partition_key)
                              WHERE a.aggregate_id = s.aggregate_id AND e.created_at >= $1)
        EOS
      end

      ##
      # Returns the ids of aggregates that need a new snapshot.
      #
      def aggregates_that_need_snapshots(last_aggregate_id, limit = 10)
        query_function(
          connection,
          'aggregates_that_need_snapshots',
          [last_aggregate_id, limit, snapshot_version_by_type.to_json],
          columns: ['aggregate_id'],
        )
          .pluck('aggregate_id')
      end

      def select_aggregates_for_snapshotting(limit:, reschedule_snapshots_scheduled_before: nil)
        query_function(
          connection,
          'select_aggregates_for_snapshotting',
          [limit, reschedule_snapshots_scheduled_before, Time.now, snapshot_version_by_type.to_json],
        )
          .pluck(*AggregateSnapshotNeeded.members.map(&:name))
          .map { |row| AggregateSnapshotNeeded.new(*row) }
      end

      private

      def snapshotted_aggregate_ids(after:, limit:)
        after_condition = 'WHERE aggregate_id > $2' if after
        connection.select_values(
          <<~SQL,
            SELECT DISTINCT aggregate_id
              FROM aggregates_that_need_snapshots
              #{after_condition}
             ORDER BY aggregate_id
             LIMIT $1
          SQL
          'snapshotted_aggregate_ids',
          [limit, after].compact,
        )
      end

      def snapshot_version_by_type(clazz = AggregateRoot)
        fail 'subclass responsibility'
      end
    end
  end
end
