# frozen_string_literal: true

module Sequent
  module Core
    class ProjectorState < ActiveRecord::Base
      def activating? = activating_version.present?
      def replaying? = replaying_version.present?

      def to_s = {name:, active_version:, replaying_version:, activating_version:}.compact.to_s
    end

    class Projectors
      class << self
        PROJECTOR_STATES_KEY = :"#{self}.projector_states"

        # Anonymous classes are left out: a projector state is keyed by the name of its class.
        def projectors
          Sequent::Projector.descendants.select(&:name)
        end

        def all
          projectors
        end

        def find(projector_name)
          projectors.find { |c| c.name == projector_name }
        end

        def find_by_managed_table(record_class)
          projectors.select { |p| p.managed_tables&.include?(record_class) }
        end

        def deactivate_projectors!(projector_names)
          rows = projector_names.map do |name|
            {name:, active_version: nil}
          end
          update_projector_state(rows)
        end

        def deactivate_unknown_projectors!(known_projector_classes: Sequent::Core::Migratable.projectors)
          unknown_active_projector_names = ProjectorState
            .where.not(name: known_projector_classes.map(&:name))
            .where.not(active_version: nil)
            .pluck(:name)
          return if unknown_active_projector_names.empty?

          transaction_provider.transaction do
            ProjectorState
              .where.not(name: known_projector_classes.map(&:name))
              .update_all(active_version: nil)
          end
        end

        def register_inactive_projectors!(projector_classes)
          rows = projector_classes.map do |c|
            {name: c.name, active_version: nil, replaying_version: nil, activating_version: nil}
          end
          update_projector_state(rows)
        end

        def register_replaying_projectors!(projector_classes)
          rows = projector_classes.map do |c|
            {name: c.name, replaying_version: c.version, activating_version: nil}
          end
          update_projector_state(rows)
        end

        def register_activating_projectors!(
          projector_classes,
          total_lock_timeout: Sequent.configuration.projectors_replayer_total_lock_timeout
        )
          rows = projector_classes.map do |c|
            {name: c.name, activating_version: c.version, replaying_version: nil}
          end
          update_projector_state(rows, total_lock_timeout:)
        end

        def register_active_projectors!(projector_classes)
          rows = projector_classes.map do |c|
            {name: c.name, active_version: c.version, activating_version: nil, replaying_version: nil}
          end
          update_projector_state(rows)
        end

        def abort_replaying_projectors(projector_classes)
          rows = projector_classes.map do |c|
            {name: c.name, activating_version: nil, replaying_version: nil}
          end
          update_projector_state(rows)
        end

        def projector_states
          cached = Thread.current[PROJECTOR_STATES_KEY]
          return cached unless cached.nil?

          transaction_provider.transaction do
            cleanup = -> { Thread.current[PROJECTOR_STATES_KEY] = nil }
            transaction_provider.after_commit(&cleanup)
            transaction_provider.after_rollback(&cleanup)

            Thread.current[PROJECTOR_STATES_KEY] = ProjectorState.all.to_h { |s| [s.name, s] }
          end
        end

        def lock_projector_states_for_update
          # Lock table so no read can take place while updating the projector states
          connection.exec_update("LOCK TABLE #{ProjectorState.quoted_table_name} IN ACCESS EXCLUSIVE MODE")
        end

        private

        def connection
          ActiveRecord::Base.connection
        end

        def transaction_provider
          Sequent.configuration.transaction_provider
        end

        def update_projector_state(
          rows,
          total_lock_timeout: Sequent.configuration.projectors_replayer_total_lock_timeout
        )
          return if rows.empty?

          stop_trying_at = Sequent::Util::Deadline.in(total_lock_timeout)
          begin
            transaction_provider.transaction(requires_new: true) do
              # Only try to lock for a short time to avoid blocking running projectors if the lock is already
              # held by some (long running) transaction.
              Sequent::Support::Database.with_lock_timeout([0.1.seconds, total_lock_timeout].min.to_d * 1000) do
                lock_projector_states_for_update
                ProjectorState.upsert_all(rows)
              end
            end
          rescue ActiveRecord::LockWaitTimeout
            retry unless stop_trying_at.passed?
            raise
          end
        end
      end
    end
  end
end
