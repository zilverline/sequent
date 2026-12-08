# frozen_string_literal: true

class SequentSnapshotAndLockOrderFixes < ActiveRecord::Migration[7.2]
  def up
    Sequent::Support::Database.with_search_path(Sequent.configuration.event_store_schema_name) do
      execute_sql_file 'store_aggregates', version: 6
      execute_sql_file 'store_snapshots', version: 5
      execute_sql_file 'permanently_delete_event_streams', version: 2
      execute_sql_file 'delete_snapshots_of_aggregates', version: 1
    end
  end

  def down
    Sequent::Support::Database.with_search_path(Sequent.configuration.event_store_schema_name) do
      execute 'DROP PROCEDURE delete_snapshots_of_aggregates(jsonb, timestamp with time zone)'
      execute_sql_file 'permanently_delete_event_streams', version: 1
      execute_sql_file 'store_snapshots', version: 4
      execute_sql_file 'store_aggregates', version: 5
    end
  end

  private

  def execute_sql_file(filename, version:)
    say "Applying '#{filename}' version #{version}", true
    suppress_messages do
      execute File.read(
        File.join(
          File.dirname(__FILE__),
          format('sequent/%s_v%02d.sql', filename, version),
        ),
      )
    end
  end
end
