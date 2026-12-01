# frozen_string_literal: true

require 'parallel'
require 'postgresql_cursor'

require_relative '../support/database'
require_relative '../sequent'
require_relative '../util/timer'
require_relative '../util/printer'
require_relative 'projectors'
require_relative 'grouper'

module Sequent
  module Migrations
    module EventReplayer
      include Sequent::Util::Timer
      include Sequent::Util::Printer

      attr_reader :logger

      def initialize
        @logger = Sequent.logger
      end

      def replay!(
        replay_persistor,
        projector_classes:,
        minimum_xact_id_inclusive: nil,
        maximum_xact_id_exclusive: nil,
        with_group: ->(_group, _index, &block) { block.call },
        replay_group_target_size: Sequent.configuration.replay_group_target_size,
        number_of_replay_processes: Sequent.configuration.number_of_replay_processes
      )
        event_types = projector_classes.flat_map { |p| p.message_mapping.keys }.uniq.map(&:name)
        event_type_ids = Internal::EventType.where(type: event_types).pluck(:id)

        estimated_event_count, groups = calculate_groups(
          replay_group_target_size:,
          number_of_replay_processes:,
          minimum_xact_id_inclusive:,
          maximum_xact_id_exclusive:,
          event_type_ids:,
        )

        projectors = replay_projectors(replay_persistor, projector_classes)

        logger.info "Start replaying an estimated #{estimated_event_count} events in #{groups.size} groups"

        time("#{estimated_event_count} events in #{groups.size} groups replayed") do
          disconnect!

          @connected = false
          # using `map_with_index` because https://github.com/grosser/parallel/issues/175
          result = Parallel.map_with_index(
            groups,
            in_processes: number_of_replay_processes,
          ) do |group, index|
            @connected ||= establish_connection
            with_group.call(group, index) do
              msg = <<~EOS.chomp
                Group #{group} (#{index + 1}/#{groups.size}) replayed
              EOS
              time(msg) do
                replay_events(
                  -> {
                    event_stream(group, event_type_ids, minimum_xact_id_inclusive, maximum_xact_id_exclusive)
                  },
                  projectors,
                  &on_progress
                )
              end
            end
            nil
          rescue StandardError => e
            logger.error "Replaying failed for group: #{group}"
            logger.error '+++++++++++++++ ERROR +++++++++++++++'
            recursively_print(e)
            raise Parallel::Kill # immediately kill all sub-processes
          end
          establish_connection
          fail if result.nil?
        end
      end

      # The projectors to replay the events with, writing to the given +replay_persistor+ unless they
      # declare their own replay persistor.
      def replay_projectors(replay_persistor, projector_classes)
        projector_classes.map do |projector_class|
          projector_class.new(projector_class.replay_persistor || replay_persistor)
        end
      end

      ##
      # Replays the events to the +projectors+, one projector at a time since projectors do not depend
      # on each other, and flushes them afterwards.
      def replay_events(get_events, projectors, &on_progress)
        Sequent.configuration.event_store.replay_events_from_cursor(
          get_events:,
          block_size: 1000,
          on_progress:,
        ) do |events|
          projectors.each { |projector| replay_events_to(projector, events) }
        end

        projectors.each(&:flush)
      end

      # Replays the +events+ to the +projector+, raising an error that tells which event failed.
      def replay_events_to(projector, events)
        events.each do |event|
          projector.handle_message(event)
        rescue Sequent::Core::ProjectorMigrationError
          raise
        rescue StandardError
          raise Sequent::Core::EventPublisher::PublishEventError.new(projector.class, event)
        end
      end

      def on_progress
        ->(progress, done, ids) do
          Sequent::Core::EventStore::PRINT_PROGRESS[progress, done, ids] if progress > 0
        end
      end

      def event_stream(group, event_type_ids, minimum_xact_id_inclusive, maximum_xact_id_exclusive)
        fail ArgumentError, 'group is mandatory' if group.nil?

        event_stream = Internal::PartitionedEvent
          .joins('JOIN event_types ON events.event_type_id = event_types.id')
          .where(
            event_type_id: event_type_ids,
          )
        # The separate bound on partition_key is what PostgreSQL can use as an index condition and to prune
        # partitions; the OR form after it keeps its row estimates right.
        if group.begin
          event_stream = event_stream.where(
            'events.partition_key >= :partition_key AND (events.partition_key > :partition_key OR ' \
            '(events.partition_key = :partition_key AND events.aggregate_id >= :aggregate_id))',
            partition_key: group.begin.partition_key,
            aggregate_id: group.begin.aggregate_id,
          )
        end
        if group.end
          op = group.exclude_end? ? '<' : '<='
          event_stream = event_stream.where(
            'events.partition_key <= :partition_key AND (events.partition_key < :partition_key OR ' \
            "(events.partition_key = :partition_key AND events.aggregate_id #{op} :aggregate_id))",
            partition_key: group.end.partition_key,
            aggregate_id: group.end.aggregate_id,
          )
        end
        event_stream = xact_id_filter(event_stream, minimum_xact_id_inclusive, maximum_xact_id_exclusive)
        event_stream
          .order('events.partition_key', 'events.aggregate_id', 'events.sequence_number')
          .select('event_types.type AS event_type, enrich_event_json(events) AS event_json')
      end

      def xact_id_filter(events_query, minimum_xact_id_inclusive, maximum_xact_id_exclusive)
        if minimum_xact_id_inclusive && maximum_xact_id_exclusive
          events_query.where(
            'xact_id >= ? AND xact_id < ?',
            minimum_xact_id_inclusive,
            maximum_xact_id_exclusive,
          )
        elsif minimum_xact_id_inclusive
          events_query.where('xact_id >= ?', minimum_xact_id_inclusive)
        elsif maximum_xact_id_exclusive
          events_query.where('xact_id IS NULL OR xact_id < ?', maximum_xact_id_exclusive)
        else
          events_query
        end
      end

      ## shortcut methods
      def disconnect! = Sequent::Support::Database.disconnect!
      def establish_connection(...) = Sequent::Support::Database.establish_connection(...)

      SAMPLED_EVENTS_PER_GROUP = 100

      # If the event store is larger than 10 MB, only scan a sample of it, to avoid spending too much time
      # counting events. An alternative is the system time limit tablesample extension:
      # https://www.postgresql.org/docs/current/tsm-system-time.html
      #
      # Event store size            Estimated sampled data size
      # 10 MB                       10 MB
      # 100 MB                      12.5 MB
      # 1 GB                        15.6 MB
      # 10 GB                       19.5 MB
      # 100 GB                      24.4 MB
      # 1 TB                        30.5 MB
      #
      # The sample is taken of all events and filtered on the replayed event types afterwards, so it is
      # also made large enough to hold about SAMPLED_EVENTS_PER_GROUP of those events per group: without
      # that, event types that are a small share of the event store leave a handful of sampled events or
      # none, and so only a few groups.
      #
      # @return [Numeric, nil] the percentage of the event store to sample, nil to scan all of it
      def sample_percentage(events_table_size:, estimated_event_count:, target_group_count:)
        return unless events_table_size > 10_000_000 && estimated_event_count > 100_000

        by_size = 100 / (8**Math.log10(events_table_size / 10_000_000))
        by_estimate = 100.0 * SAMPLED_EVENTS_PER_GROUP * target_group_count / estimated_event_count
        percentage = [by_size, by_estimate].max
        percentage if percentage < 100
      end

      private

      def calculate_groups(
        replay_group_target_size:,
        number_of_replay_processes:,
        minimum_xact_id_inclusive:,
        maximum_xact_id_exclusive:,
        event_type_ids:
      )
        partitions_query = Internal::PartitionedEvent
          .where(event_type_id: event_type_ids)
          .select('partition_key', 'aggregate_id')
        partitions_query = xact_id_filter(partitions_query, minimum_xact_id_inclusive, maximum_xact_id_exclusive)

        # Let PostgreSQL estimate the number of events matching the event types and xact id constraints.
        estimated_event_count = JSON.parse(
          ActiveRecord::Base.connection.select_value(
            "EXPLAIN (FORMAT JSON) #{partitions_query.to_sql}",
          ),
        ).dig(0, 'Plan', 'Plan Rows') || 0

        target_group_count = [8 * number_of_replay_processes, estimated_event_count / replay_group_target_size].max

        events_table_size = ActiveRecord::Base.connection.select_value(
          'SELECT sum(pg_relation_size(relid))::bigint FROM pg_partition_tree($1) AS t',
          'events table size',
          [Internal::PartitionedEvent.table_name],
        )

        percentage = sample_percentage(events_table_size:, estimated_event_count:, target_group_count:)
        partitions_query = partitions_query.joins("TABLESAMPLE SYSTEM (#{percentage})") if percentage

        # Use the PostgreSQL `ntile` function to partition the events in similar sized groups:
        # https://www.postgresql.org/docs/current/functions-window.html
        boundaries = ActiveRecord::Base.connection.exec_query(<<~SQL, 'event groups', [target_group_count - 1])
          WITH source AS (#{partitions_query.to_sql}),
               buckets AS (
            SELECT ntile($1) OVER (ORDER BY partition_key, aggregate_id) AS bucket,
                   partition_key,
                   aggregate_id
              FROM source
          )
          SELECT DISTINCT ON (bucket) bucket, partition_key, aggregate_id
            FROM buckets
           ORDER BY bucket, partition_key, aggregate_id
        SQL

        endpoints = boundaries.map { |group| Grouper::GroupEndpoint.new(group['partition_key'], group['aggregate_id']) }
        groups = if endpoints.empty?
                   [nil...nil]
                 else
                   [nil, *endpoints, nil].each_cons(2).filter_map { |lower, upper| lower...upper if lower != upper }
                 end

        [estimated_event_count, groups]
      end
    end
  end
end
