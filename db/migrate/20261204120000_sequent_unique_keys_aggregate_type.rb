# frozen_string_literal: true

class SequentUniqueKeysAggregateType < ActiveRecord::Migration[7.2]
  def up
    Sequent::Support::Database.with_search_path(Sequent.configuration.event_store_schema_name) do
      say 'Altering aggregate_unique_keys'
      suppress_messages do
        execute <<~SQL
          ALTER TABLE aggregate_unique_keys ADD COLUMN aggregate_type_id smallint;
          UPDATE aggregate_unique_keys k
             SET aggregate_type_id = a.aggregate_type_id
            FROM aggregates a
           WHERE a.aggregate_id = k.aggregate_id;
          ALTER TABLE aggregate_unique_keys
            ALTER COLUMN aggregate_type_id SET NOT NULL,
            ADD FOREIGN KEY (aggregate_type_id) REFERENCES aggregate_types (id) ON UPDATE CASCADE;
        SQL
      end

      execute_sql_file 'update_unique_keys', version: 4
    end
  end

  def down
    Sequent::Support::Database.with_search_path(Sequent.configuration.event_store_schema_name) do
      execute_sql_file 'update_unique_keys', version: 3

      say 'Reverting aggregate_unique_keys'
      suppress_messages do
        execute 'ALTER TABLE aggregate_unique_keys DROP COLUMN aggregate_type_id'
      end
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
