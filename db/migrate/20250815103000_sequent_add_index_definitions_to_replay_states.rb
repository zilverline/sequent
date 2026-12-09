# frozen_string_literal: true

class SequentAddIndexDefinitionsToReplayStates < ActiveRecord::Migration[7.2]
  def up
    Sequent::Support::Database.with_search_path(Sequent.configuration.event_store_schema_name) do
      add_column :replay_states, :index_definitions, :jsonb
      add_column :replay_states, :table_cluster_indexes, :jsonb
      remove_check_constraint :replay_states, name: 'valid_replay_state'
      add_check_constraint :replay_states, <<~SQL, name: 'valid_replay_state'
        state IN ('created', 'prepared', 'replaying', 'catching_up', 'replayed', 'optimized', 'live', 'failed', 'aborted')
      SQL
      remove_check_constraint :projector_states, name: 'replaying_newer_then_active'
      remove_check_constraint :projector_states, name: 'activating_newer_than_active'

      execute <<~SQL
        DROP INDEX replay_states_active_replay_idx
      SQL
      execute <<~SQL
        CREATE UNIQUE INDEX replay_states_active_replay_idx ON replay_states ((TRUE)) WHERE state NOT IN ('live', 'aborted')
      SQL
    end
  end

  def down
    Sequent::Support::Database.with_search_path(Sequent.configuration.event_store_schema_name) do
      execute <<~SQL
        DROP INDEX replay_states_active_replay_idx
      SQL
      execute <<~SQL
        CREATE UNIQUE INDEX replay_states_active_replay_idx ON replay_states ((TRUE)) WHERE state NOT IN ('done', 'aborted')
      SQL

      add_check_constraint :projector_states,
                           'activating_version > active_version',
                           name: 'activating_newer_than_active'
      add_check_constraint :projector_states,
                           'replaying_version > active_version',
                           name: 'replaying_newer_then_active'
      remove_check_constraint :replay_states, name: 'valid_replay_state'
      add_check_constraint :replay_states, <<~SQL, name: 'valid_replay_state'
        state IN ('created', 'prepared', 'initial_replay', 'incremental_replay', 'ready_for_activation', 'failed', 'done', 'aborted')
      SQL
      remove_column :replay_states, :table_cluster_indexes
      remove_column :replay_states, :index_definitions
    end
  end
end
