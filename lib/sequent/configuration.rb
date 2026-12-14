# frozen_string_literal: true

require_relative 'core/random_uuid_generator'
require_relative 'core/base_command_handler'
require_relative 'core/command'
require_relative 'core/event_store'
require_relative 'core/helpers/event_handlers'
require_relative 'core/helpers/event_handler_dispatch'
require_relative 'core/inline_event_publisher'
require_relative 'core/bulk_event_publisher'
require_relative 'core/staged_event_publisher'
require_relative 'core/event_publisher'
require_relative 'core/aggregate_snapshotter'
require_relative 'core/command_service'
require_relative 'core/transactions/no_transactions'
require_relative 'core/aggregate_repository'
require_relative 'core/middleware/chain'
require_relative 'core/persistors/active_record_persistor'
require_relative 'core/transactions/active_record_transaction_provider'
require 'logger'

module Sequent
  class Configuration
    DEFAULT_VERSIONS_TABLE_NAME = 'sequent_versions'

    DEFAULT_MIGRATION_SQL_FILES_DIRECTORY = 'db/tables'

    DEFAULT_VIEW_SCHEMA_NAME = 'view_schema'
    DEFAULT_REPLAY_SCHEMA_NAME = 'replay_schema'
    DEFAULT_ARCHIVE_SCHEMA_NAME = 'archive_schema'
    DEFAULT_EVENT_STORE_SCHEMA_NAME = 'sequent_schema'

    DEFAULT_MIGRATIONS_CLASS = nil

    MAX_TIME_PRECISION = 6

    DEFAULT_NUMBER_OF_REPLAY_PROCESSES = 4
    DEFAULT_REPLAY_GROUP_TARGET_SIZE = 250_000

    DEFAULT_OFFLINE_REPLAY_PERSISTOR_CLASS = Sequent::Core::Persistors::ActiveRecordPersistor
    DEFAULT_ONLINE_REPLAY_PERSISTOR_CLASS = Sequent::Core::Persistors::ActiveRecordPersistor

    DEFAULT_EVENT_RECORD_HOOKS_CLASS = Sequent::Core::EventRecordHooks

    DEFAULT_ERROR_LOCALE_RESOLVER = -> { I18n.locale || :en }

    DEFAULT_AGGREGATE_INVARIANT_VIOLATION_HANDLER = ->(aggregate, exception, phase) do
      fail Sequent::Core::AggregateInvariantViolationError.new(aggregate, exception, phase), cause: exception
    end

    DEFAULT_SERIALIZATION_ERROR_HANDLER = ->(error) { fail error }

    DEFAULT_SNAPSHOT_LOAD_ERROR_HANDLER = ->(error) { fail error }

    DEFAULT_AGGREGATE_SNAPSHOT_VERSIONS = proc do |clazz|
      Sequent::Core::AggregateRoots.snapshot_version_by_type(clazz)
    end

    attr_accessor :aggregate_repository,
                  :event_store,
                  :command_service,
                  :event_record_class,
                  :stream_record_class,
                  :transaction_provider,
                  :event_publisher,
                  :event_record_hooks_class,
                  :command_handlers,
                  :command_filters,
                  :command_middleware,
                  :event_handlers,
                  :aggregate_observers,
                  :uuid_generator,
                  :disable_event_handlers,
                  :logger,
                  :error_locale_resolver,
                  :migration_sql_files_directory,
                  :view_schema_name,
                  :replay_schema_name,
                  :archive_schema_name,
                  :offline_replay_persistor_class,
                  :online_replay_persistor_class,
                  :number_of_replay_processes,
                  :replay_group_target_size,
                  :event_store_schema_name,
                  :serialization_error_handler,
                  :enable_autoregistration,
                  :aggregate_snapshot_versions,
                  :aggregate_invariant_violation_handler,
                  :snapshot_load_error_handler,
                  :projectors_replayer_after_prepare_hook,
                  :projectors_replayer_after_activate_hook,
                  :projectors_replayer_total_lock_timeout

    attr_reader :migrations_class,
                :versions_table_name

    def self.instance
      @instance ||= new
    end

    # Create a new instance of Configuration
    def self.reset
      @instance = new
    end

    # Restore the given Configuration
    # @param configuration [Sequent::Configuration]
    def self.restore(configuration)
      @instance = configuration
      Sequent::Migrations::Versions.table_name = configuration.versions_table_name
    end

    def initialize
      self.command_handlers = []
      self.command_filters = []
      self.event_handlers = []
      self.aggregate_observers = []
      self.command_middleware = Sequent::Core::Middleware::Chain.new

      self.aggregate_repository = Sequent::Core::AggregateRepository.new
      self.event_store = Sequent::Core::EventStore.new
      self.command_service = Sequent::Core::CommandService.new
      self.event_record_class = Sequent::Core::EventRecord
      self.stream_record_class = Sequent::Core::StreamRecord
      self.transaction_provider = Sequent::Core::Transactions::ActiveRecordTransactionProvider.new
      self.uuid_generator = Sequent::Core::RandomUuidGenerator
      self.event_publisher = Sequent::Core::StagedEventPublisher.with_phases
      self.disable_event_handlers = false
      self.versions_table_name = DEFAULT_VERSIONS_TABLE_NAME
      self.migration_sql_files_directory = DEFAULT_MIGRATION_SQL_FILES_DIRECTORY
      self.view_schema_name = DEFAULT_VIEW_SCHEMA_NAME
      self.replay_schema_name = DEFAULT_REPLAY_SCHEMA_NAME
      self.archive_schema_name = DEFAULT_ARCHIVE_SCHEMA_NAME
      self.event_store_schema_name = DEFAULT_EVENT_STORE_SCHEMA_NAME
      self.migrations_class = DEFAULT_MIGRATIONS_CLASS
      self.number_of_replay_processes = DEFAULT_NUMBER_OF_REPLAY_PROCESSES
      self.replay_group_target_size = DEFAULT_REPLAY_GROUP_TARGET_SIZE

      self.event_record_hooks_class = DEFAULT_EVENT_RECORD_HOOKS_CLASS

      self.offline_replay_persistor_class = DEFAULT_OFFLINE_REPLAY_PERSISTOR_CLASS
      self.online_replay_persistor_class = DEFAULT_ONLINE_REPLAY_PERSISTOR_CLASS
      self.serialization_error_handler = DEFAULT_SERIALIZATION_ERROR_HANDLER

      self.logger = Logger.new(STDOUT).tap { |l| l.level = Logger::INFO }
      self.error_locale_resolver = DEFAULT_ERROR_LOCALE_RESOLVER

      self.enable_autoregistration = false
      self.aggregate_snapshot_versions = DEFAULT_AGGREGATE_SNAPSHOT_VERSIONS
      self.aggregate_invariant_violation_handler = DEFAULT_AGGREGATE_INVARIANT_VIOLATION_HANDLER
      self.snapshot_load_error_handler = DEFAULT_SNAPSHOT_LOAD_ERROR_HANDLER

      self.projectors_replayer_total_lock_timeout = 10.seconds
    end

    def initialize_copy(source)
      super
      self.command_handlers = source.command_handlers.dup
      self.command_filters = source.command_filters.dup
      self.event_handlers = source.event_handlers.dup
      self.aggregate_observers = source.aggregate_observers.dup
      self.command_middleware = source.command_middleware.dup
    end

    def time_precision
      @time_precision || ActiveSupport::JSON::Encoding.time_precision
    end

    def time_precision=(precision)
      self.class.ensure_supported_time_precision!(precision) if precision
      @time_precision = precision
    end

    def self.ensure_supported_time_precision!(precision)
      return if precision <= MAX_TIME_PRECISION

      fail ArgumentError,
           "A time precision of #{precision} is not supported, since PostgreSQL keeps times to the microsecond " \
           "(#{MAX_TIME_PRECISION})"
    end

    def versions_table_name=(table_name)
      fail ArgumentError, 'table_name can not be nil' unless table_name

      @versions_table_name = table_name
      Sequent::Migrations::Versions.table_name = table_name
    end

    def migrations_class=(migrations_class)
      if migrations_class.present? && !(migrations_class < Sequent::Migrations::Projectors)
        fail ArgumentError, "#{migrations_class} must extend Sequent::Migrations::Projectors"
      end

      self.class.warn_view_schema_migrations_deprecated if migrations_class.present?
      @migrations_class = migrations_class
    end

    def self.warn_view_schema_migrations_deprecated
      return if @warned_view_schema_migrations_deprecated

      @warned_view_schema_migrations_deprecated = true
      warn '[DEPRECATED] the view schema migrations of Sequent 8 (migrations_class, sequent:migrate:online and ' \
           'sequent:migrate:offline) will be removed in Sequent 10, see ' \
           'https://www.sequent.io/docs/concepts/migrations.html'
    end

    # @!visibility private
    def autoregister!
      return unless enable_autoregistration

      # Only autoregister the AggregateSnapshotter if the autoregistration is enabled
      Sequent::Core::AggregateSnapshotter.skip_autoregister = false

      autoload_if_in_rails

      self.class.instance.command_handlers ||= []
      for_each_autoregisterable_descenant_of(Sequent::CommandHandler) do |command_handler_class|
        if Sequent.logger.debug?
          Sequent.logger.debug("[Configuration] Autoregistering CommandHandler #{command_handler_class}")
        end
        self.class.instance.command_handlers << command_handler_class.new
      end

      self.class.instance.event_handlers ||= []
      for_each_autoregisterable_descenant_of(Sequent::Projector) do |projector_class|
        Sequent.logger.debug("[Configuration] Autoregistering Projector #{projector_class}") if Sequent.logger.debug?
        projector_class.ensure_valid!
        self.class.instance.event_handlers << Sequent::Core::Helpers::EventHandlers.registration(projector_class)
      end

      for_each_autoregisterable_descenant_of(Sequent::Workflow) do |workflow_class|
        Sequent.logger.debug("[Configuration] Autoregistering Workflow #{workflow_class}") if Sequent.logger.debug?
        self.class.instance.event_handlers << Sequent::Core::Helpers::EventHandlers.registration(workflow_class)
      end

      self.class.instance.aggregate_observers ||= []
      for_each_autoregisterable_descenant_of(Sequent::AggregateObserver) do |observer_class|
        if Sequent.logger.debug?
          Sequent.logger.debug("[Configuration] Autoregistering AggregateObserver #{observer_class}")
        end
        self.class.instance.aggregate_observers << observer_class.new
      end

      self.class.instance.command_handlers.map(&:class).tally.each do |(clazz, count)|
        if count > 1
          fail "CommandHandler #{clazz} is registered #{count} times. A CommandHandler can only be registered once"
        end
      end

      # Fails fast on an event handler with a phase that the event publisher has no stage for.
      publisher = self.class.instance.event_publisher
      publisher.ensure_valid_phases!(self.class.instance.event_handlers) if publisher.respond_to?(:ensure_valid_phases!)
      Sequent::Core::Helpers::EventHandlers.ensure_valid!(self.class.instance.event_handlers)

      self.class.instance.event_handler_classes.tally.each do |(clazz, count)|
        if count > 1
          fail "EventHandler #{clazz} is registered #{count} times. An EventHandler can only be registered once"
        end
      end

      self.class.instance.aggregate_observers.map(&:class).tally.each do |(clazz, count)|
        if count > 1
          fail "Observer #{clazz} is registered #{count} times. An AggregateObserver can only be registered once"
        end
      end
    end

    ##
    # The classes of the registered event handlers, which are either event handler classes or instances.
    def event_handler_classes
      event_handlers.map { |event_handler| Sequent::Core::Helpers::EventHandlers.handler_class(event_handler) }
    end

    private

    def autoload_if_in_rails
      Rails.autoloaders.main.eager_load(force: true) if defined?(Rails) && Rails.respond_to?(:autoloaders)
    end

    def for_each_autoregisterable_descenant_of(clazz, &block)
      clazz
        .descendants
        .select(&:name) # an anonymous class has no name to register its projector state or types with
        .reject(&:abstract_class)
        .reject(&:skip_autoregister)
        .each(&block)
    end
  end
end
