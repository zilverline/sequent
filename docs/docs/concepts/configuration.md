---
title: Configuration
---

When generating a new Sequent project the configuration can be found in `config/initializers/sequent.rb`.
You are free to determine your own location as long as you require the file at startup of your application.

There are many configuration options, but generally sticking to the defaults should be sufficient. With that thought in
mind this chapter is divided into 3 sections:

1. The [minimum configuration](#minimum-configuration) you need
2. [Configuration options](#frequently-used-configuration) you will likely want to change
3. The [complete overview](#complete-configuration) of options. Basically the rest.

## Minimum configuration

As a bare minimum you need:

```ruby
Sequent.configure do |config|
  # sequent >= 6.0.2
  config.enable_autoregistration = true

  # sequent < 6.0.2
  config.command_handlers = [
    YourCommandHandler.new,
    OtherCommandHandler.new,
  ]

  config.event_handlers = [
    MyProjector.new,
    MyWorkflow.new,
  ]
  # end sequent < 6.0.2

end
```

The `migrations_class` is `nil` by default: the view schema is changed using ActiveRecord migrations and projectors
are replayed in the background. See the [Migrations](migrations.html) chapter for an in-depth explanation.

### Autoregistration
Sequent 6.0.2 introduced autoregistration of `command_handlers` and `event_handlers` via
setting `enable_autoregistration` to `true`.
Autoregistered classes will be appended to any already manually registered `command_handlers` and `event_handlers`. If
Sequent detects duplicates it will currently fail.
When setting `enable_autoregistration` to `true` in your `initializer`
any [CommandHandlers](command-handler.html), [Projectors](projector.html) and [Workflows](workflow.html) are
automatically registered in your Sequent configuration.
When you have base classes that you don't want to have automatically registered you can
set `self.abstract_class = true` for these classes. Another option to skip autoregistration is to set
`self.skip_autoregister` to `true`.

## Frequently used configuration:

```ruby
Sequent.configure do |config|
  # minimum config omitted

  # common config options
  config.command_filters = [
    MyFilter.new,
  ]

  config.number_of_replay_processes = 4

  config.logger = Logger.new(STDOUT)
end
```

### CommandFilters

CommandFilters can be used to enforce certain criteria are met before executing commands. Typical
concerns are authorization in a user based application. A filter must implement the method `execute(command)`.
If any of the CommandFilters raises an Exception, execution is aborted for all passed [Commands](command.html).

Example

```ruby

class AdminFilter
  def execute(command)
    fail NotAnAdmin unless is_allowed?(command.user_id, command.class)
  end

  # only admin may execute admin commands
  def is_allowed?(user_id, command_class)
    return false if !UserRecord.is_admin?(user_id) && command_class <= AdminCommand
    return true
  end
end

Sequent.configure do |config|
  config.command_filters = [
    AdminFilter.new,
  ]
end
```

### number_of_replay_processes

The number of processes used to replay the events when doing a [Migration](migration.html). By default this is 4.
This should be adjusted to the capacity of your server running the Migration.

### logger

The ruby Logger used by Sequent.

## Database connection

Sequent uses the database connection of ActiveRecord and does not connect to the database
itself. Rails connects for you, and with Sinatra the `sinatra-activerecord` gem can. Otherwise
connect when your application starts, for instance:

```ruby
ActiveRecord::Base.configurations = YAML.load_file(
  'db/database.yml',
  aliases: true,
)
ActiveRecord::Base.establish_connection(Sequent.env&.to_sym)
```

`Sequent::Support::Database.establish_connection` and `connect!` pass the environment to
`ActiveRecord::Base.establish_connection` as well.

## Complete configuration

For the latest configuration possibilities please check the `Sequent::Configuration` implementation.

| Option                                  | Meaning                                                                                                                       | Default Value                                                      |
|-----------------------------------------|-------------------------------------------------------------------------------------------------------------------------------|--------------------------------------------------------------------|
| migrations_class                        | The class containing the [Sequent 8 view schema migrations](migrations-sequent-8.html), if any. Set it to the class, not its name (`migrations_class_name=` is deprecated) | `nil`                                                              |
| command_handlers                        | The list of [CommandHandlers](command-handler.html)                                                                           | `[]`                                                               |
| event_handlers                          | The list of [Projectors](projector.html) and [Workflows](workflow.html)                                                       | `[]`                                                               |
| aggregate_observers                     | The list of [AggregateObservers](aggregate-observer.html)                                                                    | `[]`                                                               |
| aggregate_snapshot_versions             | A proc that takes an aggregate class and returns the [snapshot version](snapshotting.html#versioned-snapshots) of it and of each of its descendants that take snapshots | `Sequent::Core::AggregateRoots.snapshot_version_by_type(clazz)` |
| aggregate_repository                    | The [AggregateRepository](aggregate-repository.html)                                                                          | `Sequent::Core::AggregateRepository.new`                           |
| aggregate_invariant_violation_handler   | A lambda receiving the aggregate, the exception raised by its [invariants!](aggregate-root.html#checking-invariants) and `:load` or `:commit` | Raises a `Sequent::Core::AggregateInvariantViolationError`          |
| snapshot_load_error_handler            | A lambda receiving a `SnapshotLoadError` when a [snapshot cannot be loaded](snapshotting.html#snapshots-that-cannot-be-loaded); when it returns, the aggregate is loaded from all its events | Raises the error |
| command_filters                         | The list of [CommandFilters](#commandfilters)                                                                                 | `[]`                                                               |
| command_service                         | The [CommandService](command-service.html)                                                                                    | `Sequent::Core::CommandService.new`                                |
| disable_event_handlers                  | If `true` no event_handlers will be called                                                                                    | `false`                                                            |
| error_locale_resolver                   | A lambda that returns the desired locale for command validation errors                                                        | `-> { I18n.locale &#124;&#124; :en }`                              |
| event_publisher                         | The EventPublisher used by the [EventStore](event_store.html).                                                                | `Sequent::Core::EventPublisher.new`                                |
| event_record_class                      | The [class](event_store.html) mapped to the `event_records`                                                                   | `Sequent::Core::EventRecord`                                       |
| event_record_hooks_class                | The class with EventRecord life cycle hooks                                                                                   | `Sequent::Core::EventRecordHooks`                                  |
| event_store                             | The [EventStore](event_store.html)                                                                                            | `Sequent::Core::EventStore.new`                                    |
| event_store_schema_name                 | The name of the db schema in which the [EventStore](event_store.html) is installed                                            | `'sequent_schema'`                                                 |
| migration_sql_files_directory           | The location of the sql files for [Migrations](migrations.html)                                                               | `'db/tables'`                                                      |
| replay_group_target_size                | The approximate number of events replayed per group in a [replay](migrations.html)                                            | `250_000`                                                          |
| replay_schema_name                      | The schema in which projectors are [replayed](migrations.html)                                                                | `'replay_schema'`                                                  |
| archive_schema_name                     | The schema to which a [replay](migrations.html) moves the tables it replaces                                                  | `'archive_schema'`                                                 |
| projectors_replayer_after_prepare_hook  | Called without arguments at the end of [preparing a replay](migrations.html#replay-hooks)                                     | `nil`                                                              |
| projectors_replayer_after_activate_hook | Called without arguments when [going live](migrations.html#replay-hooks), after the tables are replaced                       | `nil`                                                              |
| projectors_replayer_total_lock_timeout  | How long [going live](migrations.html#replay-hooks) keeps trying to take its locks                                            | `10.seconds`                                                       |
| number_of_replay_processes              | The [number of process](#number_of_replay_processes) used while offline migration                                             | `4`                                                                |
| offline_replay_persistor_class          | The class used to persist the `Projector`s during the offline migration part.                                                 | `Sequent::Core::Persistors::ActiveRecordPersistor`                 |
| online_replay_persistor_class           | The class used to persist the `Projector`s.                                                                                   | `Sequent::Core::Persistors::ActiveRecordPersistor`                 |
| snapshot_record_class                   | The [class](event_store.html) mapped to the `snapshot_records` table                                                          | `Sequent::Core::SnapshotRecord`                                     |
| stream_record_class                     | The [class](event_store.html) mapped to the `stream_records` table                                                            | `Sequent::Core::StreamRecord`                                      |
| strict_check_attributes_on_apply_events | Whether or not sequent should fail on calling `apply` with invalid attributes.                                                | `false`. Will be enabled by default in the next major release.     |
| verify_event_serialization              | Fail when an event changes when it is stored, other than by truncating its times (see [Event](event.html)). Useful in specs.  | `false`                                                            |
| event_serialization_error_handler       | Called with the `EventSerializationError` when `verify_event_serialization` is set and an event changes when it is stored. Raises it by default; set it to report the error instead of failing the command. | `->(error) { fail error }`                                         |
| time_precision                          | Sets the precision of encoded time values. When not set, the current value of `ActiveSupport::JSON::Encoding.time_precision` is used | `ActiveSupport::JSON::Encoding.time_precision`                     |
| transaction_provider                    | The transaction provider used by the [CommandService](command-service.html)                                                   | `Sequent::Core::Transactions::ActiveRecordTransactionProvider.new` |
| uuid_generator                          | The UUID Generator used. Mainly useful for testing                                                                            | `Sequent::Core::RandomUuidGenerator`                               |
| versions_table_name                     | The name of the table in which Sequent checks which [migration version](migrations.html) is currently active                  | `'sequent_versions'`                                               |
| view_schema_name                        | The name of the view_schema in which the projections are created.                                                             | `'view_schema'`                                                    |
| enable_autoregistration                 | Enable autoregistration. This will autoregister `Sequent::CommandHandler`s, `Sequent::Projector`s and `Sequent::Workflow`s    | `false`                                                            |
