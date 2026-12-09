# frozen_string_literal: true

require 'digest'
require 'open3'
require_relative 'event_replayer'
require 'active_support/core_ext/integer/inflections'

module Sequent
  module Migrations
    class ReplayState < ActiveRecord::Base
      scope :replaying, -> { where(state: %w[replaying catching_up]) }
      scope :in_progress, -> { where.not(state: %w[live aborted]) }

      REPLAY_STATES = %w[
        created
        prepared
        replaying
        catching_up
        replayed
        optimized
        failed
        live
        aborted
      ].freeze

      validates :state, presence: true, inclusion: REPLAY_STATES
    end

    # Replay a set of projectors while the system is running and atomically replace the existing
    # tables with the replayed tables when completed.
    class ProjectorsReplayer
      extend Forwardable
      include EventReplayer

      attr_reader :projector_classes, :managed_tables, :state

      STATISTICS_KINDS = {'d' => 'ndistinct', 'f' => 'dependencies', 'm' => 'mcv'}.freeze

      def_delegators :connection, :exec_update, :exec_query, :quote_column_name, :quote_string, :quote_table_name

      def initialize(state:)
        super()

        @projector_classes = state.projectors.map { |p| Class.const_get(p) }
        if (unsupported = @projector_classes.reject { |p| p < Sequent::Core::Projector }).present?
          fail ArgumentError, "unsupported projector(s) #{unsupported.join(', ')}"
        end

        @state = state
        @managed_tables = projector_classes.flat_map(&:managed_tables).sort_by(&:name)
      end

      def self.create!(projector_classes:)
        fail 'at least one projector must be specified' if projector_classes.empty?

        state = ReplayState.create!(state: 'created', projectors: projector_classes.map(&:name))
        new(state:)
      end

      def self.resume_from_database
        state = ReplayState.in_progress.last!
        new(state:)
      end

      def prepare_for_replay
        psql_path = locate_command('psql')

        with_locked_state do
          verify_state 'preparing for replay can only be performed when', 'created'
          verify_statistics_objects_in_view_schema

          log_and_exec_update("DROP SCHEMA IF EXISTS #{quoted_replay_schema_name} CASCADE")
          log_and_exec_update("CREATE SCHEMA #{quoted_replay_schema_name}")
        end

        # Start new transaction to ensure replay schema is visible when running pg_dump and psql.
        ddl = with_locked_state do
          verify_state 'preparing for replay can only be performed when', 'created'

          ddl = dump_view_schema_ddl

          psql_args = %w[--single-transaction --quiet --no-psqlrc --set=ON_ERROR_STOP=1 --file=-]
          Open3.popen2e(psql_env, psql_path.strip, *psql_args) do |stdin, stdout_and_stderr, wait_thread|
            replay_ddl = ddl.gsub(/#{quoted_view_schema_name}\./, "#{quoted_replay_schema_name}.")

            stdin.write(replay_ddl)
            stdin.close

            output = stdout_and_stderr.read
            stdout_and_stderr.close

            status = wait_thread.value
            fail "failed to create replay schema tables: #{output}" unless status.success?
          end

          ddl
        end

        # Start new transaction to ensure replay schema is visible after running pg_dump and psql.
        with_locked_state do
          verify_state 'preparing for replay can only be performed when', 'created'

          Sequent::Core::Projectors.register_replaying_projectors!(projector_classes)

          copy_statistics_objects_to_replay_schema

          @state.index_definitions = query_index_definitions
          @state.table_cluster_indexes = query_table_cluster_indexes
          @state.view_schema_ddl_digests = ddl_digests(ddl)

          drop_indexes_not_needed_for_replay

          Sequent.configuration.projectors_replayer_after_prepare_hook&.call

          @state.state = 'prepared'
          @state.save!
        rescue StandardError
          mark_replay_failed!
          raise
        end
      end

      def perform_initial_replay(
        replay_group_target_size: Sequent.configuration.replay_group_target_size,
        number_of_replay_processes: Sequent.configuration.number_of_replay_processes
      )
        maximum_xact_id_exclusive = with_locked_state do
          verify_state 'initial replay can only be performed when', 'prepared'
          verify_replaying_projector_versions

          non_empty_tables = @managed_tables.select do |table|
            exec_query("SELECT 1 FROM #{quote_table_name(replay_schema_name)}.#{table.quoted_table_name} LIMIT 1")
              .to_a
              .present?
          end
          fail "managed tables #{non_empty_tables.join(', ')} are not empty" unless non_empty_tables.empty?

          lock_out_partition_key_changes
          @state.state = 'replaying'
          @state.save!

          Sequent::Support::Database.current_snapshot_xmin_xact_id
        end

        begin
          replay!(
            Sequent.configuration.online_replay_persistor_class.new,
            projector_classes: @projector_classes,
            minimum_xact_id_inclusive: nil,
            maximum_xact_id_exclusive: maximum_xact_id_exclusive,
            with_group:,
            replay_group_target_size:,
            number_of_replay_processes:,
          )

          with_locked_state do
            verify_replaying_projector_versions
            fail 'internal error' unless @state.state == 'replaying'

            @state.state = 'replayed'
            @state.continue_replay_at_xact_id = maximum_xact_id_exclusive
            @state.save!
          end
        rescue StandardError
          mark_replay_failed!
          raise
        end
      end

      def perform_incremental_replay(
        replay_group_target_size: Sequent.configuration.replay_group_target_size,
        number_of_replay_processes: Sequent.configuration.number_of_replay_processes
      )
        maximum_xact_id_exclusive, saved_state = with_locked_state do
          verify_state 'catching up can only be performed when', 'replayed', 'optimized'
          verify_replaying_projector_versions

          saved_state = @state.state

          lock_out_partition_key_changes
          @state.state = 'catching_up'
          @state.save!

          [Sequent::Support::Database.current_snapshot_xmin_xact_id, saved_state]
        end

        begin
          replay!(
            Sequent.configuration.offline_replay_persistor_class.new,
            projector_classes: @projector_classes,
            minimum_xact_id_inclusive: @state.continue_replay_at_xact_id,
            maximum_xact_id_exclusive: maximum_xact_id_exclusive,
            with_group:,
            replay_group_target_size:,
            number_of_replay_processes:,
          )

          with_locked_state do
            verify_replaying_projector_versions
            fail 'internal error' unless @state.state == 'catching_up'

            @state.state = saved_state
            @state.continue_replay_at_xact_id = maximum_xact_id_exclusive
            @state.save!
          end
        rescue StandardError
          mark_replay_failed!
          raise
        end
      end

      def prepare_for_activation!
        with_locked_state do
          verify_state 'activation can only be performed when', 'replayed'
          verify_replaying_projector_versions
          verify_view_schema_unchanged_since_prepare
        end

        vacuum_tables

        with_locked_state do
          verify_state 'activation can only be performed when', 'replayed'
          verify_replaying_projector_versions

          recreate_dropped_indexes
          analyze_tables

          @state.state = 'optimized'
          @state.save!
        end
      end

      def activate!
        with_locked_state do
          verify_state 'going live can only be performed when', 'optimized'
          verify_replaying_projector_versions

          # pg_dump cannot dump the tables once they are locked exclusively, so they are first locked against
          # schema changes only.
          lock_view_schema_tables('SHARE UPDATE EXCLUSIVE')
          verify_view_schema_unchanged_since_prepare(lock_wait_timeout: total_lock_timeout_milliseconds)
          lock_out_projectors

          # Checked after locking: adding a table to a publication or creating statistics on it waits for
          # these locks, so nothing can change in between.
          verify_no_managed_tables_published_by_name
          verify_statistics_objects_in_view_schema

          event_types = projector_classes.flat_map { |p| p.message_mapping.keys }.uniq.map(&:name)
          event_type_ids = Internal::EventType.where(type: event_types).pluck(:id)

          Sequent::Support::Database.with_search_path(replay_schema_name, event_store_schema_name) do
            replay_events(
              -> {
                event_stream(nil..nil, event_type_ids, @state.continue_replay_at_xact_id, nil)
              },
              replay_projectors(Sequent.configuration.offline_replay_persistor_class.new, projector_classes),
            ) { |progress| }
          end

          log_and_exec_update("DROP SCHEMA IF EXISTS #{quoted_archive_schema_name} CASCADE")
          log_and_exec_update("CREATE SCHEMA #{quoted_archive_schema_name}")

          replace_replayed_tables_in_view_schema

          Sequent.configuration.projectors_replayer_after_activate_hook&.call

          ensure_archive_schema_tables_have_no_external_dependents

          log_and_exec_update("DROP SCHEMA IF EXISTS #{quoted_replay_schema_name} CASCADE")

          Sequent::Core::Projectors.register_active_projectors!(projector_classes)

          @state.state = 'live'
          @state.save!
        end
      end

      def abort!
        with_locked_state do
          Sequent::Core::Projectors.abort_replaying_projectors(projector_classes)

          @state.state = 'aborted'
          @state.save!

          log_and_exec_update("DROP SCHEMA IF EXISTS #{quoted_replay_schema_name} CASCADE")
        end
      end

      private

      def verify_state(message, *expected_states)
        fail "#{message} current state is #{expected_states.join(' or ')}" unless expected_states.include?(@state.state)
      end

      def verify_replaying_projector_versions
        replaying = Sequent::Core::Projectors.projector_states.select { |_, p| p.replaying_version.present? }
        mismatched = projector_classes.reject { |c| replaying[c.name]&.replaying_version == c.version }
        if mismatched.present?
          fail "running projectors #{mismatched.map(&:name).join(', ')} versions do not match replay set"
        end

        superfluous = replaying.keys - projector_classes.map(&:name)
        if superfluous.present?
          fail "replay set projectors #{superfluous.map(&:name).join(', ')} are not in running projector set"
        end
      end

      def with_group
        ->(group, index, &block) do
          logger.info("replaying #{(index + 1).ordinalize} group [#{group}]")

          Sequent::Support::Database.with_search_path(
            replay_schema_name,
            event_store_schema_name,
            &block
          )
        end
      end

      def lock_view_schema_tables(
        mode,
        total_lock_timeout: Sequent.configuration.projectors_replayer_total_lock_timeout
      )
        relations = managed_relations(view_schema_name).map(&method(:quote_table_name))
        return if relations.empty?

        retry_lock_wait_timeout(total_lock_timeout) do
          Sequent::Support::Database.with_lock_timeout([0.1.seconds, total_lock_timeout].min.to_d * 1000) do
            Sequent::Support::Database.with_search_path(view_schema_name) do
              log_and_exec_update("LOCK TABLE #{relations.join(', ')} IN #{mode} MODE")
            end
          end
        end
      end

      # Marks the projectors as activating and locks their tables exclusively. A transaction that publishes events
      # reads the view schema tables, then the projector states, and then writes the view schema tables. So it can
      # hold a lock on either one while it waits for the other, and waiting for it with the other locked is a
      # deadlock. A lock that is not granted in time therefore releases both before trying again.
      def lock_out_projectors(total_lock_timeout: Sequent.configuration.projectors_replayer_total_lock_timeout)
        timeout = [0.1.seconds, total_lock_timeout].min
        retry_lock_wait_timeout(total_lock_timeout) do
          Sequent::Core::Projectors.register_activating_projectors!(projector_classes, total_lock_timeout: timeout)
          lock_view_schema_tables('ACCESS EXCLUSIVE', total_lock_timeout: timeout)
        end
      end

      def retry_lock_wait_timeout(total_lock_timeout, &)
        stop_trying_at = Sequent::Util::Deadline.in(total_lock_timeout)
        begin
          Sequent.configuration.transaction_provider.transaction(requires_new: true, &)
        rescue ActiveRecord::LockWaitTimeout
          retry unless stop_trying_at.passed?
          raise
        end
      end

      def total_lock_timeout_milliseconds
        Sequent.configuration.projectors_replayer_total_lock_timeout.in_milliseconds.round
      end

      def dump_view_schema_ddl(lock_wait_timeout: nil)
        pg_dump_args = %w[--schema-only --quote-all-identifiers --strict-names] +
                       managed_relations(view_schema_name).map do |relation_name|
                         "--table-and-children=#{view_schema_name}.#{relation_name}"
                       end
        pg_dump_args << "--lock-wait-timeout=#{lock_wait_timeout}" if lock_wait_timeout

        ddl, stderr, status = Open3.capture3(psql_env, locate_command('pg_dump'), *pg_dump_args)
        fail "failed to dump view schema projector tables #{stderr}" unless status.success?

        ddl
      end

      # A digest per object in the dump, keyed by its `-- Name: ...; Type: ...` header, so a mismatch names the
      # objects that changed. After the first header every line counts, since it may be part of a multiline string
      # literal; only the `\restrict` and `\unrestrict` meta-commands with their random key are left out. Before it
      # only the default tablespace and table access method count, not the session settings. pg_dump writes a `SET`
      # just before the object it applies to, so it is added to the next object.
      def ddl_digests(ddl)
        objects = Hash.new { |hash, key| hash[key] = [] }
        current = nil
        settings = []
        ddl.each_line(chomp: true) do |line|
          if (header = line.match(/\A-- Name: (?<name>.*); Type: (?<type>[^;]*); Schema: [^;]*; Owner: .*\z/))
            current = objects["#{header[:type]} #{header[:name]}"]
            current.concat(settings)
            settings = []
          elsif line.match?(/\A\\(un)?restrict\b/)
            next
          elsif line.match?(/\ASET default_(tablespace|table_access_method) /) || (current && line.start_with?('SET '))
            settings << line
          elsif current
            current << line
          end
        end
        objects.transform_values { |lines| Digest::SHA256.hexdigest(lines.join("\n")) }
      end

      def verify_view_schema_unchanged_since_prepare(lock_wait_timeout: nil)
        prepared = @state.view_schema_ddl_digests
        if prepared.nil?
          logger.warn(
            "replay was prepared without recording the structure of the #{view_schema_name} tables, " \
            'not checking whether they changed since',
          )
          return
        end

        current = ddl_digests(dump_view_schema_ddl(lock_wait_timeout:))
        changed = (prepared.keys | current.keys).reject { |key| prepared[key] == current[key] }.sort
        return if changed.empty?

        fail "the #{view_schema_name} tables changed since the replay was prepared (#{changed.join(', ')}) " \
             'and activating would lose these changes: abort the replay and prepare it again'
      end

      def replace_replayed_tables_in_view_schema
        move_managed_relations(view_schema_name, archive_schema_name)
        move_managed_relations(replay_schema_name, view_schema_name)
      end

      def move_managed_relations(from_schema_name, to_schema_name)
        # Moving a table leaves its extended statistics objects behind in the old schema.
        statistics_names = query_statistics_objects(from_schema_name)
          .select { |statistics| statistics['schema_name'] == from_schema_name }
          .pluck('name')

        managed_tables_and_partitions(from_schema_name).each do |name|
          log_and_exec_update(<<~SQL, 'move_table')
            ALTER TABLE IF EXISTS #{quote_table_name(from_schema_name)}.#{quote_table_name(name)} SET SCHEMA #{quote_table_name(to_schema_name)}
          SQL
        end
        statistics_names.each do |statistics_name|
          log_and_exec_update(<<~SQL, 'move_statistics')
            ALTER STATISTICS #{quote_table_name(from_schema_name)}.#{quote_table_name(statistics_name)} SET SCHEMA #{quote_table_name(to_schema_name)}
          SQL
        end
      end

      def managed_tables_and_partitions(schema_name)
        managed_relations(schema_name).flat_map do |relation_name|
          [relation_name, *query_partition_names(schema_name, relation_name)]
        end
      end

      # The extended statistics objects on the managed tables and their partitions in the schema, wherever the
      # statistics objects themselves live.
      def query_statistics_objects(schema_name)
        tables = managed_tables_and_partitions(schema_name)
        exec_query(<<~SQL, 'statistics objects', [schema_name]).to_a.select { |row| tables.include?(row['table_name']) }
          SELECT sns.nspname AS schema_name,
                 s.stxname AS name,
                 c.relname AS table_name,
                 array_to_string(s.stxkind, '') AS kinds,
                 pg_catalog.pg_get_statisticsobjdef_columns(s.oid) AS columns,
                 s.stxstattarget AS statistics_target
            FROM pg_catalog.pg_statistic_ext s
            JOIN pg_catalog.pg_namespace sns ON sns.oid = s.stxnamespace
            JOIN pg_catalog.pg_class c ON c.oid = s.stxrelid
            JOIN pg_catalog.pg_namespace ns ON ns.oid = c.relnamespace
           WHERE ns.nspname = $1
           ORDER BY sns.nspname, s.stxname
        SQL
      end

      # If a table managed by a projector is actually a view then we also need to include the view
      # schema tables in the FROM clause of the view. This is mainly useful when a view is
      # (temporarily) used to perform a column rename database refactoring while staying compatible
      # with the old and new projector versions.
      def managed_relations(schema_name)
        (@managed_tables.map(&:table_name) + @managed_tables.flat_map do |table|
          exec_query(<<~SQL, 'view_table_usage', [schema_name, table.table_name]).map { |row| row['table_name'] }
            SELECT table_name FROM information_schema.view_table_usage
             WHERE view_schema = $1 AND table_schema = $1 AND view_name = $2
          SQL
        end).uniq
      end

      # Check if dropping all views and tables in the archive schema works to ensure there are no
      # database objects that are still referencing these tables. If no error is generated we rollback
      # this sub-transaction so that the tables are not really dropped.
      #
      # This prevents that (for example) views that reference the original table are updated to use the
      # replayed table using a replay activation hook.
      def ensure_archive_schema_tables_have_no_external_dependents
        Sequent::Support::Database.with_search_path(archive_schema_name) do
          ActiveRecord::Base.transaction(requires_new: true) do
            relations = exec_query(<<~SQL, 'archived tables', [archive_schema_name]).to_a
              SELECT table_name, table_type FROM information_schema.tables WHERE table_schema = $1
            SQL
            views, tables = relations.partition { |row| row['table_type'] == 'VIEW' }
            if views.present?
              exec_update("DROP VIEW #{views.map { |row| quote_table_name(row['table_name']) }.join(', ')}")
            end
            if tables.present?
              exec_update("DROP TABLE #{tables.map { |row| quote_table_name(row['table_name']) }.join(', ')}")
            end
            fail ActiveRecord::Rollback
          rescue ActiveRecord::StatementInvalid => e
            case e.cause
            when PG::DependentObjectsStillExist
              # Remove the PostgreSQL hint (use CASCADE), since it is not helpful in this case
              message = e.cause.message.lines.grep_v(/^HINT:/).join
              raise StandardError,
                    'dependent objects still exists for archived view tables, use a after activate hook to remove or ' \
                    "re-create these objects using the activated tables: #{message}"
            else
              raise
            end
          end
        end
      end

      def event_store_schema_name = Sequent.configuration.event_store_schema_name
      def view_schema_name = Sequent.configuration.view_schema_name
      def replay_schema_name = Sequent.configuration.replay_schema_name
      def archive_schema_name = Sequent.configuration.archive_schema_name

      def quoted_archive_schema_name = quote_table_name(archive_schema_name)
      def quoted_replay_schema_name = quote_table_name(replay_schema_name)
      def quoted_view_schema_name = quote_table_name(view_schema_name)

      def connection = ActiveRecord::Base.connection

      def with_locked_state(...) = @state.with_lock('FOR NO KEY UPDATE', ...)

      # A partition key change holds ROW EXCLUSIVE on the replay states until it commits and only proceeds when no
      # replay is running. This mode conflicts with it, so the state change waits for a running change and a new one
      # waits for the state change, and then sees the replay.
      def lock_out_partition_key_changes
        exec_update("LOCK TABLE #{ReplayState.quoted_table_name} IN SHARE ROW EXCLUSIVE MODE")
      end

      # Adapted from https://github.com/rails/rails/blob/main/activerecord/lib/active_record/tasks/postgresql_database_tasks.rb#L80
      def psql_env
        {}.tap do |env|
          db_config = ActiveRecord::Base.connection_db_config.configuration_hash
          env['PGHOST'] = db_config[:host] if db_config[:host]
          env['PGDATABASE'] = db_config[:database] if db_config[:database]
          env['PGPORT'] = db_config[:port].to_s if db_config[:port]
          env['PGPASSWORD'] = db_config[:password].to_s if db_config[:password]
          env['PGUSER'] = db_config[:username].to_s if db_config[:username]
          env['PGSSLMODE'] = db_config[:sslmode].to_s if db_config[:sslmode]
          env['PGSSLCERT'] = db_config[:sslcert].to_s if db_config[:sslcert]
          env['PGSSLKEY'] = db_config[:sslkey].to_s if db_config[:sslkey]
          env['PGSSLROOTCERT'] = db_config[:sslrootcert].to_s if db_config[:sslrootcert]
        end
      end

      def query_table_cluster_indexes
        rows = exec_query(<<~SQL, 'clustered tables', [replay_schema_name])
          SELECT c.relname AS table_name,
                 ic.relname AS index_name
            FROM pg_namespace ns
            JOIN pg_class c ON c.relnamespace = ns.oid
            JOIN pg_index i ON c.oid = i.indrelid
            JOIN pg_class ic ON i.indexrelid = ic.oid
           WHERE ns.nspname = $1
             AND c.relkind = 'r'  -- only regular tables, not partitioned tables
             AND i.indisclustered
        SQL
        rows.pluck('table_name', 'index_name').to_h
      end

      def query_index_definitions
        index_definitions = exec_query(<<~SQL, 'index definitions', [replay_schema_name])
          SELECT * FROM pg_indexes WHERE schemaname = $1
        SQL
        index_definitions.pluck('indexname', 'indexdef').to_h
      end

      def drop_indexes_not_needed_for_replay
        disposable_indexes = exec_query(<<~SQL, 'disposable indexes', [replay_schema_name]).pluck('index_name')
          SELECT ic.relname AS index_name
            FROM pg_namespace ns
            JOIN pg_class c ON c.relnamespace = ns.oid
            JOIN pg_index i ON c.oid = i.indrelid
            JOIN pg_class ic ON i.indexrelid = ic.oid
           WHERE ns.nspname = $1
             AND c.relkind = 'r'  -- only drop indexes on real tables, not on partitioned tables
             AND NOT i.indisunique
             AND NOT i.indisprimary
             AND NOT i.indisexclusion
        SQL
        additional_replay_indexes = /^#{Regexp.union(@projector_classes.map(&:additional_replay_indexes).flatten)}$/
        droppable_indexes = disposable_indexes.grep_v(additional_replay_indexes)
        droppable_indexes.each do |index_name|
          exec_update("DROP INDEX #{quoted_replay_schema_name}.#{quote_table_name(index_name)}")
        end
      end

      def recreate_dropped_indexes
        @state.index_definitions.each_key do |name|
          create_index_if_missing(name)
        end
      end

      def create_index_if_missing(index_name)
        exists = connection.select_value(<<~SQL, 'index exists?', [replay_schema_name, index_name])
          SELECT EXISTS(SELECT 1 FROM pg_indexes WHERE schemaname = $1 AND indexname = $2)
        SQL
        unless exists
          definition = @state.index_definitions[index_name]
          log_and_exec_update(definition)
        end
      end

      def vacuum_tables
        clustered_tables, non_clustered_tables = managed_relations(replay_schema_name).partition do |relation_name|
          @state.table_cluster_indexes.key?(relation_name)
        end

        clustered_tables.each do |table_name|
          cluster_index_name = @state.table_cluster_indexes[table_name]
          create_index_if_missing(cluster_index_name)

          log_and_exec_update(<<~SQL, 'cluster table')
            CLUSTER #{quoted_replay_schema_name}.#{quote_table_name(table_name)} USING #{quote_table_name(cluster_index_name)}
          SQL
        end
        non_clustered_tables.each do |table_name|
          log_and_exec_update(
            "VACUUM FULL #{quoted_replay_schema_name}.#{quote_table_name(table_name)}",
            'vacuum table',
          )
        end
        # CLUSTER and VACUUM FULL write the table anew with an empty visibility map; only VACUUM sets its bits.
        (clustered_tables + non_clustered_tables).each do |table_name|
          log_and_exec_update(
            "VACUUM #{quoted_replay_schema_name}.#{quote_table_name(table_name)}",
            'fill visibility map',
          )
        end
      end

      def analyze_tables
        managed_relations(replay_schema_name).each do |relation_name|
          log_and_exec_update(
            "ANALYZE #{quoted_replay_schema_name}.#{quote_table_name(relation_name)}",
            'analyze table',
          )
        end
      end

      # A publication that lists a table by name keeps the archived table after activation, so the replayed
      # table would silently not be published. Copying the membership would not help: subscribers keep the
      # old rows and need to resynchronize the table anyway. Publications for all tables or for the view
      # schema include the replayed tables by themselves.
      def verify_no_managed_tables_published_by_name
        tables = managed_tables_and_partitions(view_schema_name)
        published = exec_query(<<~SQL, 'published tables', [view_schema_name]).to_a
          SELECT p.pubname AS publication_name, c.relname AS table_name
            FROM pg_catalog.pg_publication_rel pr
            JOIN pg_catalog.pg_publication p ON p.oid = pr.prpubid
            JOIN pg_catalog.pg_class c ON c.oid = pr.prrelid
            JOIN pg_catalog.pg_namespace ns ON ns.oid = c.relnamespace
           WHERE ns.nspname = $1
           ORDER BY 1, 2
        SQL
        published = published.select { |row| tables.include?(row['table_name']) }
        return if published.empty?

        listed = published.map { |row| "#{row['table_name']} in #{row['publication_name']}" }.join(', ')
        fail "cannot replay tables that a publication lists by name (#{listed}): remove them from the " \
             'publication first, and resynchronize the subscribers after the replay'
      end

      # Only statistics objects in the view schema are copied and moved along with their tables. One in another
      # schema would stay behind on the archived table, so the replayed table would silently lose it.
      def verify_statistics_objects_in_view_schema
        misplaced = query_statistics_objects(view_schema_name)
          .reject { |statistics| statistics['schema_name'] == view_schema_name }
        return if misplaced.empty?

        listed = misplaced.map { |row| "#{row['schema_name']}.#{row['name']} on #{row['table_name']}" }.join(', ')
        fail "cannot replay tables with extended statistics objects outside the #{view_schema_name} schema " \
             "(#{listed}): drop them and recreate them in #{view_schema_name} before preparing the replay, " \
             'or after activating it'
      end

      # `pg_dump --table` does not dump the extended statistics objects of a table, so they are copied separately.
      def copy_statistics_objects_to_replay_schema
        query_statistics_objects(view_schema_name).each do |statistics|
          next unless statistics['schema_name'] == view_schema_name

          name = "#{quoted_replay_schema_name}.#{quote_table_name(statistics['name'])}"
          kinds = statistics['kinds'].chars.filter_map { |kind| STATISTICS_KINDS[kind] }
          log_and_exec_update(<<~SQL, 'create_statistics')
            CREATE STATISTICS #{name} #{"(#{kinds.join(', ')})" if kinds.any?}
                ON #{statistics['columns']}
              FROM #{quoted_replay_schema_name}.#{quote_table_name(statistics['table_name'])}
          SQL

          target = statistics['statistics_target']
          if target && target >= 0
            log_and_exec_update("ALTER STATISTICS #{name} SET STATISTICS #{target}", 'set_statistics_target')
          end
        end
      end

      def query_partition_names(schema_name, parent_table_name)
        exec_query(<<~SQL, 'query_partitions', [schema_name, parent_table_name]).map { |row| row['partition_name'] }
          WITH RECURSIVE inh AS (
            SELECT i.inhrelid, NULL::text AS parent
              FROM pg_catalog.pg_inherits i
              JOIN pg_catalog.pg_class cl ON i.inhparent = cl.oid
              JOIN pg_catalog.pg_namespace nsp ON cl.relnamespace = nsp.oid
             WHERE nsp.nspname = $1
               AND cl.relname = $2
            UNION ALL
            SELECT i.inhrelid, (i.inhparent::regclass)::text
              FROM inh
              JOIN pg_catalog.pg_inherits i ON inh.inhrelid = i.inhparent
          )
          SELECT c.relname AS partition_name
            FROM inh
            JOIN pg_catalog.pg_class c ON inh.inhrelid = c.oid
           ORDER BY 1
        SQL
      end

      def locate_command(cmd)
        path, status = Open3.capture2("which #{cmd}")
        fail "cannot determine full path of the `#{cmd}` executable" unless status.success?

        path.strip
      end

      def mark_replay_failed!
        @state.reload.with_lock('FOR NO KEY UPDATE') do
          @state.state = 'failed'
          @state.save!
        end
      end

      def log_and_exec_update(sql, ...)
        Sequent.logger.info(sql.strip)
        exec_update(sql, ...)
      end
    end
  end
end
