# Changelog 9.x

Every entry starts with a label, so an upgrade can start with what needs
to change: `Requirement:` (a new minimum version or step), `Breaking:`
(removed or renamed API, or something that now fails), `Behaviour:` (the
same API behaves differently), `Deprecated:`, `Feature:` and `Bug:`.

- Requirement: Sequent requires PostgreSQL 16.13 or later.

- Requirement: Ruby 3.4 or later (was 3.2) and ActiveRecord and
  ActiveModel 8.1.4 or later (was 7.1.3), since the older versions are
  no longer supported, the new runtime dependency `prism` and json 2.10
  or later. Ruby 4 is supported. Before 8.1.3, `insert_all!` fails on a
  view whose record class sets a primary key, and before 8.1.4
  ActiveSupport cannot decode JSON with json 3, so reading a `jsonb`
  column fails with an `ArgumentError`.

- Requirement: install and run the new event store migrations using
  `rake sequent:install:migrations` and `rake sequent:db:migrate`. They
  add the projector states, replay state, partition key changes,
  versioned snapshots, registered types and aggregate locking, and new
  versions of the SQL functions. The database user that runs them must
  be allowed to create the `btree_gin` extension. See [Event store
  migrations](https://www.sequent.io/docs/upgrade-guide.html#event-store-migrations).
  On an event store created by Sequent 8.0 or 8.1 from
  `db/sequent_schema.rb`, record the initial schema migration as run
  first, see [An event store created by Sequent 8.0 or
  8.1](https://www.sequent.io/docs/upgrade-guide.html#an-event-store-created-by-sequent-80-or-81).

- Requirement: `aggregates_that_need_snapshots` stores the
  `aggregate_type_id` of its aggregate, so `register_snapshot_versions!`
  and `delete_outdated_snapshot_versions` no longer read the `aggregates`
  table. Requires running the Sequent migrations. The migration locks
  `aggregates_that_need_snapshots` while it fills the column: on a big
  event store run it during downtime or split it, see [Event store
  migrations](https://www.sequent.io/docs/upgrade-guide.html#event-store-migrations).

- Requirement: `aggregate_unique_keys` stores the `aggregate_type_id` of
  its aggregate, so a query over unique keys per aggregate type no
  longer needs a lookup in the `aggregates` table for every row.
  Requires running the Sequent migrations. The migration locks
  `aggregate_unique_keys`, and so blocks storing events, while it fills
  the column: on a big event store run it during downtime or split it,
  see [Event store
  migrations](https://www.sequent.io/docs/upgrade-guide.html#event-store-migrations).

- Requirement: delete all snapshots when deploying 9.0
  (`rake sequent:snapshots:delete_all`), or set a
  `snapshot_load_error_handler` that does not raise. Snapshots taken by
  Sequent 8 contain the aggregate's `EventStream`, which 9.0 cannot
  load. See
  [Snapshots](https://www.sequent.io/docs/upgrade-guide.html#snapshots).

- Breaking: `Persistor#commit` and `Projector#commit` are renamed to `flush`.
  Custom persistors must implement `flush`.

- Breaking: the message matchers (`any`, `is_a`, `has_attrs`,
  `instance_of`), the attribute matchers (`eq`, `neq`, `gt`, `gte`, `lt`,
  `lte`), `Planner::Plan` and the dry run results are `Data` classes
  instead of `Struct`s. They are frozen and have no setters, `to_a` or
  `each`; creating and reading them works as before.

- Breaking: creating an event, command or value object with attributes
  it does not declare always fails with an `UnknownAttributeError`, and
  the `strict_check_attributes_on_apply_events` setting is removed.
  Deserializing still ignores unknown attributes, so stored events keep
  loading.

- Breaking: replaying passes the replayed events directly to the
  projectors instead of using an event publisher. Subclasses of the
  replayers must create the projectors using `replay_projectors`, since
  `with_sequent_config` is removed and `replay_events` takes the
  projectors. See [Replayers and event
  publishers](https://www.sequent.io/docs/upgrade-guide.html#replayers-and-event-publishers).

- Breaking: database connection management has been removed from Sequent and
  must be provided by the hosting application, which Rails and the
  `sinatra-activerecord` gem do. The configuration options
  `database_config_directory`, `database_schema_directory`,
  `primary_database_key` and `primary_database_role` are removed. See
  [Database connection](https://www.sequent.io/docs/concepts/configuration.html#database-connection).

- Breaking: the settings `enable_multiple_database_support`,
  `can_use_multiple_databases?` and `snapshot_record_class` (which had no
  effect), and the database constants and
  `MIGRATIONS_CLASS_NAME` are removed. The default `migrations_class` is
  `nil` instead of `Sequent::Migrations::Projectors`. See [Database
  connection](https://www.sequent.io/docs/upgrade-guide.html#database-connection)
  in the upgrade guide.

- Breaking: `Support::Database.with_search_path(*schemas)` quotes every
  argument as a schema name, so pass the schemas as separate arguments
  instead of one comma-separated string.

- Breaking: removed APIs that were deprecated: `UuidHelper` (`new_uuid`
  in commands and command handlers; use `Sequent.new_uuid`),
  `Helpers::Mergable` (`merge!` on commands), the `parent`, `children` and
  `origin` aliases of `EventRecord` and `CommandRecord`,
  `EventStore#replay_events` and `CommandService#remove_event_handler`.

- Breaking: a projector fails fast on mistakes it used to ignore:
  `Projector.on` raises an `ArgumentError` for a matcher that is not a
  class (like `has_attrs`), `manages_tables` without arguments raises
  (use `manages_no_tables`), and the persistor methods raise
  `Projector::NotManagedByThisProjector` for a record class that is not in
  `managed_tables`.

- Breaking: `SnapshotStore#mark_aggregate_for_snapshotting` requires a
  `snapshot_version:`, and `select_aggregates_for_snapshotting` returns
  `AggregateSnapshotNeeded` structs instead of aggregate ids.

- Breaking: custom event publishers must follow the new signatures of
  the private methods of `EventPublisher`; one that overrides
  `process_events` must override `process_events_if_not_already_processing`
  instead. A `ProjectorMigrationError` is no longer wrapped in a
  `PublishEventError`. `ViewSchema#replay!` moved to
  `Migrations::EventReplayer`. See [Replayers and event
  publishers](https://www.sequent.io/docs/upgrade-guide.html#replayers-and-event-publishers).

- Breaking: the support for event, command and snapshot JSON in text
  columns is removed, since the event store keeps these in jsonb
  columns since Sequent 8. `serialize_json?` and
  `EventRecord.serialize_to_json` are removed, and `SerializesEvent` and
  `SerializesCommand` store the JSON as a hash. The event store
  deserializes loaded events directly from their JSON instead of using
  the `event_record_class`, which makes loading events about 40% faster.

- Breaking: creating a record whose table has a `created_at` column
  without a `created_at` fails with a
  `Persistors::MissingCreatedAtError`, with all persistors. Pass the
  `created_at` of the event. `create_or_update_record` no longer
  defaults its `created_at` to the current time. See [Creating a
  Record](https://www.sequent.io/docs/concepts/projector.html#creating-a-record).

- Breaking: `Sequent.configuration.time_precision` uses the current value of
  `ActiveSupport::JSON::Encoding.time_precision` when it is not set,
  instead of the value ActiveSupport had when Sequent was loaded.
  `Sequent::Configuration::DEFAULT_TIME_PRECISION` is removed.

- Breaking: the `transactional` method of the transaction providers is
  removed; the `CommandService` calls `transaction`, which custom
  transaction providers must implement. `ActiveRecordTransactionProvider.new`
  no longer takes `requires_new:`; use `transaction(requires_new: true)`
  or `ActiveRecord::Base.transaction(requires_new: true)` where you need a
  nested transaction, which `transaction` no longer starts by default;
  see the behaviour change below.

- Breaking: `migrations_class_name` and `migrations_class_name=` are
  removed; use `migrations_class=`, which takes the class instead of its
  name: `config.migrations_class_name = 'Migrations'` becomes
  `config.migrations_class = Migrations`. `Sequent.migration_class` is
  removed; use `Sequent.migrations_class`, which is `nil` when no
  migrations class is configured.

- Breaking: the `insert_with_csv_size` argument and attribute of the
  `ReplayOptimizedPostgresPersistor` are removed, so the indices are the
  first argument of `ReplayOptimizedPostgresPersistor.new`.

- Breaking: `sequent/test/time_comparison` is removed. It patched the
  comparison of `Time`, `DateTime` and `ActiveSupport::TimeWithZone` to
  ignore the digits beyond the `time_precision`. Specs that compare an
  event with its stored copy should create its times at the precision
  the event store keeps.

- Breaking: `==`, `eql?` and `hash` of value objects, events and
  commands are strict: the objects must be of the same class and their
  attributes of the same class and strictly equal, so 1 is not 1.0 and a
  symbol key is not a string key. This affects `Set`, hash keys, `uniq`
  and comparisons in specs. See
  [Equality](https://www.sequent.io/docs/concepts/value-object.html#equality).

- Breaking: `then_events` of `CommandHandlerHelpers` and
  `WorkflowHelpers` compares an expected event strictly with the stored
  one, so a spec fails when an expected attribute has another type or
  precision than the event stores, such as a `String` for a `Date`, a
  `Symbol` for a `String`, or a time with more digits than the
  `time_precision`. The message names each differing attribute. Build
  expected events with the declared types, see [Expected events in
  specs](https://www.sequent.io/docs/upgrade-guide.html#expected-events-in-specs).

- Breaking: a time precision beyond microseconds is not supported, since
  PostgreSQL keeps times to the microsecond. Setting
  `Sequent.configuration.time_precision` above 6 fails, and so does
  storing events while it is above 6, also when it is taken from
  `ActiveSupport::JSON::Encoding`.

- Breaking: the event store publishes the events as they are loaded from
  it, so event handlers can receive other values than before, the same
  as when the events are replayed. Storing an event whose `created_at`,
  `sequence_number` or `aggregate_id` has the wrong type or format, or
  whose `aggregate_id` differs from its stream, fails instead of
  converting it. See [Storing
  events](https://www.sequent.io/docs/concepts/event.html#storing-events).

- Breaking: loading an event, command or value object from JSON accepts
  only the JSON form of the type of each attribute, such as an integer
  for an `Integer`, instead of converting any value (`"7x"` became `7`),
  and storing an event always compares it with the event as it is
  loaded. A wrong value or a difference is passed to the new
  `serialization_error_handler`, which raises by default. See
  [Serialization
  errors](https://www.sequent.io/docs/upgrade-guide.html#serialization-errors).

- Breaking: Sequent uses Ruby's `json` gem instead of Oj to serialize
  and load events, commands and snapshots, and `Sequent::Core::Json`
  replaces `Sequent::Core::Oj`. Sequent no longer depends on Oj or sets
  `Oj.default_options`, and the JSON differs in a few cases. See [From
  Oj to json](https://www.sequent.io/docs/upgrade-guide.html#from-oj-to-json).

- Breaking: the handler blocks of message handlers are methods, so a
  block with more required parameters than the message raises an
  `ArgumentError`.

- Breaking: a `CHECK` constraint on the `events` table refuses a
  `sequence_number` below 1. Requires running the Sequent migrations,
  which add it `NOT VALID`: validate it when convenient, see [Event
  store migrations](https://www.sequent.io/docs/upgrade-guide.html#event-store-migrations).

- Breaking: creating an event, command or value object with a Hash
  with string keys fails with an `ArgumentError` instead of silently
  ignoring those values. A `HashWithIndifferentAccess` still works.
  Load parsed JSON with `deserialize_from_json`.

- Breaking: `AttributeSupport::ClassMethods#numeric?` is removed. It was
  unused.

- Breaking: the rake tasks `sequent:aggregates:update_partition_keys`,
  `sequent:snapshots:take_snapshots`, `sequent:projectors:replay:replay`,
  `sequent:projectors:replay:catchup` and `sequent:migrate:unique_keys`
  fail with an `ArgumentError`
  when a numeric argument is not made of digits, instead of reading
  `abc` as 0 and `7x` as 7.

- Behaviour: the `AggregateSnapshotter` takes a snapshot from all events
  of the aggregate instead of from its previous snapshot and the events
  after it. See
  [Snapshotting](https://www.sequent.io/docs/concepts/snapshotting.html).

- Behaviour: a command keeps a `created_at` passed to `new` instead of
  replacing it with the current time, the same as an event, and
  `Command#update` keeps the `created_at` of the command it copies.

- Behaviour: an event created without a `created_at` gets `Sequent.now`,
  the current time cut off at the `time_precision` it is stored with,
  instead of `Time.now` with nanoseconds, so the aggregate applies the
  same time as projectors and a replay see. Use `Sequent.now` for other
  times you set to the current time. See [Storing
  events](https://www.sequent.io/docs/concepts/event.html#storing-events).

- Behaviour: the times the snapshot store writes to
  `aggregates_that_need_snapshots`, when it marks an aggregate for a
  snapshot, deletes its snapshots or schedules one, come from
  `Sequent.now`, so they are cut off at the `time_precision` instead of
  kept to the microsecond. This includes the default `snapshot_outdated_at`
  of `mark_aggregate_for_snapshotting`.

- Behaviour: `MessageRouter#match_message` returns a frozen empty set
  when no handler matches the message, instead of allocating a new set
  for every message handler that does not handle a message.

- Behaviour: `load_events` and `load_event` look up the events partition
  key of an aggregate first, so the events partitions can be pruned
  while planning, and `load_events` reads the events in sequence number
  order from the index. The read-only SQL functions are `STABLE` and
  the `enrich_*` functions `PARALLEL SAFE`. See [Storing and loading
  events](https://www.sequent.io/docs/concepts/event_store.html#storing-and-loading-events).

- Behaviour: `ReplayOptimizedPostgresPersistor#flush` loads the records
  of each table using `COPY`, also for small numbers of records, which
  makes flushing about four times as fast. A column without a value
  whose default the database computes is left out of the `COPY` instead
  of loaded as `NULL`, and an `id` with a value is no longer left out.
  See [Persistors](https://www.sequent.io/docs/concepts/projector.html#persistors).

- Behaviour: the `ActiveRecordPersistor` stores `created_at` as
  `updated_at` when creating a record with only `created_at`, so a
  replay no longer changes `updated_at`. The
  `ReplayOptimizedPostgresPersistor` keeps a given `updated_at`, and sets
  timestamps without a value to the current time instead of `NULL`. See
  [Persistors](https://www.sequent.io/docs/concepts/projector.html#persistors).

- Behaviour: the `ActiveRecordTransactionProvider` no longer starts a
  nested transaction (savepoint) by default, so an `ActiveRecord::Rollback`
  in a command no longer only rolls back that command. See
  [Transactions](https://www.sequent.io/docs/concepts/command-service.html#transactions).

- Behaviour: `after_commit` callbacks run when the database transaction
  is committed, using ActiveRecord's transaction callbacks, instead of
  when the block of the transaction provider ends.

- Behaviour: a change to the `events_partition_key` of an aggregate is
  recorded in `partition_key_changes`, and its events only move to the
  new partition when `rake sequent:aggregates:update_partition_keys[limit]`
  runs, which should be scheduled. See [Moving events to a new
  partition](https://www.sequent.io/docs/concepts/migrations.html#moving-events-to-a-new-partition).

- Behaviour: storing events locks the aggregate row, and concurrent
  writers to the same aggregate get an optimistic locking error instead
  of a deadlock.

- Behaviour: `snapshot_default_threshold` and `snapshot_version` are
  class attributes, so subclasses of an aggregate with `enable_snapshots`
  take snapshots too.

- Behaviour: the handler blocks of message handlers are methods, so
  `return` only leaves that block instead of skipping the other handlers
  of the message.

- Behaviour: `set_autoset_ignore_attributes` applies to the class it is
  called on and its subclasses, instead of to all classes.

- Behaviour: `then_events` compares the class of each event as well as
  its payload, and reports which event does not match.

- Behaviour: the `migrate:current_version`, `check_*` and
  `abort_if_pending_migrations` rake tasks no longer create or migrate
  the view schema or the versions table.

- Behaviour: `AggregateRepository#contains_aggregate?` is also true for
  aggregates that are added but not yet committed, and `stream_exists?`
  and `events_exists?` require the stream to have events.

- Behaviour: `rake sequent:db:schema:dump` excludes the replay and
  archive schemas, and the view schema only when `migrations_class` is
  set, which it is not by default. With the defaults `db/structure.sql`
  now includes the view schema, which it never did before.

- Behaviour: commands show their attributes in `to_s` and `inspect`, like
  events and value objects, and all three show the value of an attribute
  declared as `Sequent::Secret` as `[FILTERED]`. A command holds the
  secret unencrypted until the command service encrypts it, and the
  default `inspect` showed it.

- Behaviour: `ArrayWithType#to_s` returns `array(<item type>)` instead
  of Ruby code that creates it.

- Behaviour: a project generated by `sequent new` depends on
  `sequent ~> 9` and no longer constrains `json` to 2.x, since
  ActiveSupport 8.1.4 decodes JSON with json 3. Its app file connects
  to the database of `SEQUENT_ENV`, so code outside the specs and rake
  tasks, like a web app, no longer needs to connect itself, and its
  `post_records` migration defines `up` and `down` instead of `change`.
  Its `db` directory holds `database.yml` and the migrations only, no
  longer Sequent's own `structure.sql`, `sequent_schema.rb` and the SQL
  files of the Sequent 8 event store.
  See [Migrations](https://www.sequent.io/docs/concepts/migrations.html).

- Behaviour: the default event publisher is
  `StagedEventPublisher.with_phases`. A `StagedEventPublisher` queues the
  events published while handling events, and passes them to an
  `InlineEventPublisher` or `BulkEventPublisher` stage per phase, either
  right away or, for the deferred stages, when the `CommandService` has
  no more commands queued (using the new `defer_events` and
  `handle_deferred_events`). The `inline` phase passes each event to the
  projectors before the workflows. See [Event
  publishers](https://www.sequent.io/docs/upgrade-guide.html#event-publishers).

- Behaviour: the event publishers match each event handler once per
  event class, or once per event for handlers with other matchers, and
  pass the matched handler blocks on using
  `MessageHandler#handle_matched_message`. Publishing 1,000 events to
  100 projectors takes 7.5 ms instead of 37 ms.

- Breaking: storing events no longer starts a subtransaction to report
  a unique key held by another aggregate. A transaction that stored
  events more than 64 times overflowed PostgreSQL's subtransaction
  cache, which slows down every other session. The
  `AggregateKeyNotUniqueError` is built from the fields of the database
  error instead of parsed from its message: it has new readers `scope`,
  `key` and `existing_aggregate_id`,
  `AggregateKeyNotUniqueError.unique_key_error_message?` is removed and
  `AggregateKeyNotUniqueError.new(message)` no longer reads the aggregate
  from the message. Under `REPEATABLE READ` a concurrently claimed key
  fails with a serialization failure. Requires running the Sequent
  migrations. See [A unique key held by another
  aggregate](https://www.sequent.io/docs/concepts/aggregate-repository.html#a-unique-key-held-by-another-aggregate).

- Breaking: the `ActiveProjectorsEventPublisher` wraps an event
  publisher, by default `StagedEventPublisher.with_phases`;
  subclasses that override `process_event` must move this to a stage.
  Overriding how the `EventPublisher` dispatches events has no effect
  anymore. `EventPublisher::PublishEventError` is
  `Sequent::Core::PublishEventError`. See [Event
  publishers](https://www.sequent.io/docs/upgrade-guide.html#event-publishers).

- Breaking: `MessageHandler#dispatch_message` is removed, since it is
  not invoked for batch handler blocks; use the handler hooks instead.
  `handle_message` and the new `handle_messages` return the number of
  handler blocks invoked and take an `on_error` callable. See [Event
  publishers](https://www.sequent.io/docs/upgrade-guide.html#event-publishers).

- Deprecated: `Sequent::Core::Oj` warns, once, and calls
  `Sequent::Core::Json`. Use `Sequent::Core::Json`.

- Deprecated: `set_autoset_ignore_attributes` is an alias of
  `autoset_ignore_attributes=`, which does not warn. Use
  `autoset_ignore_attributes=`.

- Deprecated: the view schema migrations of Sequent 8: the
  `migrations_class` setting, `Sequent::Migrations::Projectors`,
  `ViewSchema` and the `sequent:migrate:online` and
  `sequent:migrate:offline` rake tasks. Setting a `migrations_class`
  warns, once. They will be removed in Sequent 10; use ActiveRecord
  migrations and the background replay instead. See
  [Migrations](https://www.sequent.io/docs/concepts/migrations.html).

- Deprecated: `Sequent::Test::DatabaseHelpers.maintain_test_database_schema`,
  since the view schema is created and replayed by the rake tasks and
  the background replay. It does not warn.

- Deprecated: `Sequent::Core::EventPublisher` warns, once, and publishes
  using a `StagedEventPublisher` with an `InlineEventPublisher` stage.
  Use `StagedEventPublisher.with_phases` instead.

- Feature: a record class that includes `Sequent::Core::ProjectionRecord`
  can only be written by projectors, unless writing is allowed using
  `Sequent::Core::ProjectionWrites`, and the `have_no_write_callbacks`
  matcher checks that it has no write callbacks or validations. See
  [Read-only records](https://www.sequent.io/docs/concepts/projector.html#read-only-records).

- Feature: message handlers (like projectors and workflows) support
  `before_handler`, `after_handler` and `around_handler` hooks that run
  around each invocation of a handler block, for example to add
  instrumentation. See
  [Hooks around message
  handlers](https://www.sequent.io/docs/concepts/advanced.html#hooks-around-message-handlers).

- Feature: when a snapshot cannot be loaded, the `AggregateRepository`
  calls the `snapshot_load_error_handler` with a
  `Sequent::Core::SnapshotLoadError`. It raises by default; when it
  returns, the aggregate is loaded from all its events. See [Snapshots
  that cannot be
  loaded](https://www.sequent.io/docs/concepts/snapshotting.html#snapshots-that-cannot-be-loaded).

- Feature: the `AggregateRepository` calls `invariants!` on an aggregate
  after loading it and before committing its events. An aggregate
  overrides it to check its state, and the
  `aggregate_invariant_violation_handler` setting decides what happens
  when it raises. See [Checking
  invariants](https://www.sequent.io/docs/concepts/aggregate-root.html#checking-invariants).

- Feature: Sequent supports zero-downtime deployments (rolling
  upgrades). The state and version of each projector are tracked in the
  `projector_states` table, and the `ActiveProjectorsEventPublisher`
  only publishes events to the active projectors. Set it as the
  `event_publisher` to use this. See [Projector
  states](https://www.sequent.io/docs/concepts/migrations.html#projector-states).

- Feature: projectors are replayed in the background, while the
  application keeps running, using `ProjectorsReplayer` and the
  `sequent:projectors:replay:*` rake tasks. `sequent:connect` connects
  to the database for your own tasks. See
  [Migrations](https://www.sequent.io/docs/concepts/migrations.html),
  [Replay hooks](https://www.sequent.io/docs/concepts/migrations.html#replay-hooks)
  and [Views, statistics and
  publications](https://www.sequent.io/docs/concepts/migrations.html#views-statistics-and-publications).

- Feature: snapshots are versioned using `enable_snapshots version: 2`,
  so the old and the new version of an application can take snapshots
  in their own format during a rolling upgrade. See [Versioned
  snapshots](https://www.sequent.io/docs/concepts/snapshotting.html#versioned-snapshots).

- Feature: `AggregateRepository#find_aggregates_by_unique_key_containing(scope,
  partial_key, clazz = nil)` loads every aggregate whose unique key in
  `scope` contains `partial_key`, using PostgreSQL's jsonb `@>`. See
  [Finding aggregates by unique
  key](https://www.sequent.io/docs/concepts/aggregate-repository.html#finding-aggregates-by-unique-key).

- Feature: `AggregateRepository#find_aggregate` and
  `#find_aggregate_by_unique_key` load an aggregate, or return `nil` when
  it does not exist. See [Finding aggregates by unique
  key](https://www.sequent.io/docs/concepts/aggregate-repository.html#finding-aggregates-by-unique-key).

- Feature: aggregate observers (`Sequent::AggregateObserver`, the
  `aggregate_observers` setting and the `when_event_observed` test helper)
  handle events synchronously as an aggregate applies them.

- Feature: `MessageHandler#handle_message!` raises an
  `UnhandledMessageError` when no handler handles the message.

- Feature: `execute_commands` takes a `validation_context:`, which is
  passed on to the validations of the commands.

- Feature: the transaction provider supports `before_commit` and
  `after_rollback` callbacks.

- Feature: `rake sequent:register:types` and
  `register:snapshot_versions` register the event, command and aggregate
  types and snapshot versions in the event store
  (`EventStore#register_types!`).

- Feature: `before_apply`, `after_apply` and `around_apply` hooks run
  code before, after or around each event an aggregate root applies,
  but not when it is loaded. See [hooks around applying
  events](https://www.sequent.io/docs/concepts/aggregate-root.html#hooks-around-applying-events).

- Feature: attributes can be typed with anonymous classes and any other
  type whose `to_s` is not a constant path.

- Feature: `register_snapshot_versions!` and
  `mark_aggregate_for_snapshotting` call the new stored procedures
  `register_snapshot_versions` and `mark_aggregate_for_snapshotting`, so
  every insert into `aggregates_that_need_snapshots` goes through a
  stored procedure, as the inserts when storing events and snapshots
  already did. Requires running the Sequent migrations.

- Feature: a new `UnbufferedPersistor` writes every change right away,
  like the `ActiveRecordPersistor`, without instantiating records. See
  [UnbufferedPersistor](https://www.sequent.io/docs/concepts/projector.html#unbufferedpersistor).

- Feature: a new `BufferedPersistor` buffers the changes of a projector until
  it is flushed, and combines inserts and updates. See
  [BufferedPersistor](https://www.sequent.io/docs/concepts/projector.html#bufferedpersistor).

- Feature: events are published in phases, declared using
  `self.phase = ...`: `bulk` projectors handle all events of a command at
  once, before the `inline` phase; `inline` (the default) handles the
  events one at a time, projectors before workflows; and `before_commit`
  workflows handle the events of all commands in the transaction at
  once, after the queued commands. Autoregistration fails on a phase
  without a stage. See [Event handler
  phases](https://www.sequent.io/docs/concepts/event-handler-phases.html).

  ```ruby
  class PostIndexWorkflow < Sequent::Workflow
    self.phase = :before_commit

    on PostAdded do |event|
      execute_commands IndexPost.new(aggregate_id: event.aggregate_id)
    end
  end
  ```

- Feature: projectors and workflows have a `lifetime`: `:singleton`
  registers a single instance, as before, and `:command` (in the
  `inline` and `bulk` phases) or `:transaction` (in every phase)
  registers the class, which gets a new instance for the events of
  every command, or one instance for the events of all commands of a
  transaction, like a controller for every request.
  `bulk` event handlers have the `:command` lifetime by default.
  Autoregistration fails on a lifetime that the phase does not allow,
  and on a registration that does not match the lifetime. Code that
  looks for instances in `Sequent.configuration.event_handlers` must use
  `event_handler_classes` instead. See
  [Lifetimes](https://www.sequent.io/docs/concepts/event-handler-phases.html#lifetimes).

- Feature: message handlers can handle a batch of messages at once
  using `on_batch`. `handle_messages` passes consecutive matching
  messages to these handlers as one batch, in order with the `on`
  handlers. The `bulk` and `before_commit` phases, and replaying, pass
  all their events at once.

  ```ruby
  on_batch PostAdded do |events|
    create_records(PostRecord, events.map { |event| {aggregate_id: event.aggregate_id} })
  end
  ```

- Feature: projectors with the `:command` lifetime, which `bulk`
  projectors have by default, use a `BufferedPersistor` by default
  (`Projector#default_persistor`), so the records they create in a
  table are inserted using a single statement, also when they handle
  one event at a time. In the `inline` phase their changes are written
  before a workflow handles an event and after the events of each
  command, so a workflow sees the changes of the event it handles and
  of the earlier events. Autoregistration and publishing fail when a
  registered projector instance uses a `BufferedPersistor`, since
  nothing flushes it. Buffering is opt-in for `inline` projectors: set
  `self.lifetime = :command` in their base class, and see [Buffered
  projectors](https://www.sequent.io/docs/upgrade-guide.html#buffered-projectors)
  for what code that reads projections must take into account. See
  [Buffering](https://www.sequent.io/docs/concepts/event-handler-phases.html#buffering).

- Bug: the `on_progress` callback of a replay received `nil` for the
  aggregate id of every replayed event, since the replay only selects
  the event type and JSON. The ids are taken from the events.

- Bug: `Sequent::Internal::PartitionedEvent#partitioned_aggregate`
  returned `nil` for an event that was not loaded through its aggregate,
  since its keys were swapped.

- Bug: `rake sequent:migrate:unique_keys` could store the unique keys of
  an aggregate that got new events after the task loaded it. It now
  retries the group, and no longer keeps every loaded aggregate in
  memory. Code that stores unique keys itself should use the new
  `AggregateRepository#update_unique_keys`. Requires running the Sequent
  migrations. See [Changing the unique keys of an
  aggregate](https://www.sequent.io/docs/concepts/aggregate-repository.html#changing-the-unique-keys-of-an-aggregate).

- Bug: the `FakeTransactionProvider` of
  `Sequent::Test::WorkflowHelpers` never cleared its `after_commit`
  blocks, so a second `when_event` ran the blocks of the first again.

- Bug: `valid_date?` returns `false` for values that are not strings,
  instead of raising a `NoMethodError`.

- Bug: `rake sequent:install:migrations` gave migrations invalid
  timestamps when copying them crossed a minute.

- Bug: a project generated by `sequent new` read `db/database.yml`
  without evaluating its ERB, so a value like
  `<%= ENV['DATABASE_PASSWORD'] %>` was used as literal text. Sequent 8
  evaluated it when it still connected to the database itself. See
  [Database
  connection](https://www.sequent.io/docs/concepts/configuration.html#database-connection).

- Bug: `sequent new` told to set up the test database with
  `sequent:db:create`, which leaves it empty. It now says
  `sequent:db:migrate`.

- Bug: the migration to Sequent 8 also works when the existing tables do
  not use a `uuid` for the `aggregate_id` yet.

- Bug: resetting the column information and table name of records
  using single table inheritance during a view schema migration.

- Bug: the event that fails is logged when replaying fails.

- Bug: the `ReplayOptimizedPostgresPersistor` no longer leaves lazy
  transactions disabled on its connection, which made ActiveRecord send
  BEGIN and COMMIT for every later transaction on that connection.

- Bug: the `ActiveRecordPersistor` set `updated_at` to the current time
  when a block given to `do_with_record`, `do_with_records` or
  `create_or_update_record` changed a record without setting
  `updated_at`, and when `update_record` changed a record whose
  `updated_at` was already the time of the event, so a replay gave
  another `updated_at`. See [Updating a
  record](https://www.sequent.io/docs/concepts/projector.html#updating-a-record).

- Bug: `register_snapshot_versions!` failed with a unique violation when
  code already running the new snapshot version stored events or a
  snapshot of an aggregate at the same time. See [Versioned
  snapshots](https://www.sequent.io/docs/concepts/snapshotting.html#versioned-snapshots).

- Bug: `permanently_delete_event_streams` and `store_snapshots` could
  deadlock with storing events of the same aggregates, since they did
  not lock the aggregates in the order of their ids. Requires running
  the Sequent migrations.

- Bug: `delete_all_snapshots` (`rake sequent:snapshots:delete_all`)
  deleted every snapshot in one transaction, which blocked storing
  events of every aggregate with a snapshot until it committed. It now
  deletes them in batches, each in a transaction of its own, so it is no
  longer atomic. Requires running the Sequent migrations. See [Deleting
  snapshots](https://www.sequent.io/docs/concepts/snapshotting.html#deleting-snapshots).

- Bug: `rake sequent:migrate:dryrun` failed with a `NameError`, and in
  the replay for every matching projector. It now uses its
  `group_target_size` argument, when given, instead of
  `replay_group_target_size`, and fails when it is not a number.

- Bug: `rake -T` showed the schema names and replay settings of the
  configuration at the time the tasks were defined in the descriptions
  of `sequent:projectors:replay:prepare`, `replay` and `catchup`, which
  could differ from the configuration the tasks run with. They now name
  the settings instead.

- Bug: `Sequent::Configuration.restore` kept the versions table of the
  configuration it replaced, so after `reset` and `restore`, as spec
  helpers do, a custom `versions_table_name` was no longer used.

- Bug: `Sequent::Test::WorkflowHelpers` shared the handler lists and the
  command middleware with the configuration it restores after each
  example, so an example that registered a handler or middleware changed
  that configuration too. Copying a `Configuration` with `dup` now copies
  these lists.

# Changelog 8.2.0

- The sequent gem now uses ActiveRecord migrations to handle the
  `sequent_schema`. The `view_schema` is still handled by sequent
  itself. You can install the sequent migrations in your project by
  running `rake sequent:install:migrations` which will copy the
  necessary files to your `db/migrate` directory.

  After upgrading Sequent you can run this task again to install any
  updates for the schema.

- There is a new rake task `sequent:migrate:unique_keys` which allows
  you to migrate aggregates when you change an aggregate's unique
  keys. The task loads each aggregate (optionally filtered by the
  type) from history, and updates the associated unique keys.

# Changelog 8.1.1

- Revert type id assignment changes as it introduces potential
  deadlocks when new types are added. If you already aplied the
  changes in release 8.1.0 you will have to execute the following
  SQL when upgrading:

  ```sql
  SET search_path TO sequent_schema;
  ALTER TABLE aggregate_types ALTER COLUMN id ADD GENERATED BY DEFAULT AS IDENTITY;
  ALTER TABLE command_types ALTER COLUMN id ADD GENERATED BY DEFAULT AS IDENTITY;
  ALTER TABLE event_types ALTER COLUMN id ADD GENERATED BY DEFAULT AS IDENTITY;

  SELECT setval('aggregate_types_id_seq', COALESCE((SELECT MAX(id) + 1 FROM aggregate_types), 1), false);
  SELECT setval('command_types_id_seq', COALESCE((SELECT MAX(id) + 1 FROM command_types), 1), false);
  SELECT setval('event_types_id_seq', COALESCE((SELECT MAX(id) + 1 FROM event_types), 1), false);
  ```

# Changelog 8.1.0 (changes since 8.0.2)

- Support specifying unique keys for aggregates that are checked when
  transaction is committed, reducing the need for having aggregates to
  ensure uniqueness or relying on projectors. See
  lib/sequent/core/helpers/unique_keys.rb for details.

  This feature requires a new database, you can find an example
  migration at `db/migrate/20250108162754_aggregate_unique_keys.rb`.
- `CommandHandlerHelpers` has been updated to:
  - Load aggregates using the `given_events` so that unique keys can
    be tested. This may require changing your test to correctly set up
    the given events.
  - Run your test using the real or fake event store.
  - Use RSpec matchers in `then_events`.
  - `then_events` now only checks the events since the last
    `when_command` call occurred.
- You can now retrieve the current position of the event store using
  `EventStore#position_mark` and load all the events since this
  position using `EventStore#load_events_since_marked_position`. This
  is used by `CommandHandlerHelpers` but in the future might have
  other uses (such as tailing the event store as events are being
  committed).
- Use `max(id) + 1` query to assign type ids to avoid exhausing the
  SMALLINT range. Sequences are not rolled back when a transaction is
  aborted so type ids may become exhausted. This is mainly a problem
  in development when running tests, but could occur in production if
  a transaction that adds a new type is buggy and gets rolled back
  multiple times.

  Re-apply the `sequent_pgsql.sql` file to your Sequent schema to
  apply this fix.

# Changelog 8.0.2 (changes since 8.0.1)

- Add support for ActiveRecord 8. Thanks evsasse.
- Improvements for internal testing of Sequent.

# Changelog 8.0.1 (changes since 8.0.0)

- Fix Sequent CLI

# Changelog 8.0.0 (changes since 7.2.0)

- Check the [upgrade guide](https://sequent.io/docs/upgrade-guide.html)
  for upgrading an existing application using Sequent < 8.
- Sequent now requires at least Ruby 3.2, ActiveRecord 7.1, and
  PostgreSQL 14.
- The internal database schema has been re-organized to support table
  partitioning so the events of related aggregates can be stored
  together. Partitioning is optional. You can override the
  `AggregateRoot#events_partition_key` method to return the partition
  key of an aggregate that will be used by PostgreSQL to store the
  events in the correct partition.
- Storage logic of Sequent is now done by PostgreSQL stored
  procedures. This reduces the number of round-trips necessary between
  the Ruby process and the PostgreSQL server and optimizes storage
  requirements.
- `AggregateRoot#take_snapshot!` has been replaced with
  `AggregateRoot#take_snapshot` which returns the snapshot instead of
  adding it to the uncommitted events. Snapshots can be stored using
  `EventStore#store_snapshots` method.
- The `stream_records`, `event_records`, and `command_records`
  relations are no longer tables but views on the underlying
  `aggregates`, `events`, and `commands` tables. These views take care
  of joining related tables using the correct partitioning key and
  type ids. The views are mainly for backwards compatibility with the
  `*Record` Ruby classes and can only be used for querying. For
  updates the `EventStore` (and higher-level `AggregateRepository`)
  classes should be used. New APIs have been added so there is no
  longer a need to use ActiveRecord methods directly to manage the
  event store.
- Events, commands, and snapshot are now serialized directly to a
  `JSON` or `JSONB` column. The `TEXT` column type is no longer
  supported. JSON size is minimized by extracting various repetitive
  fields (such as `aggregate_id`) into database columns.
- Snapshots are now stored into a separate `snapshot_records` table
  instead of being mixed in with events in the `events` table.  This
  also makes it possible to store snapshots without an associated
  command record. Aggregates that need snapshots are tracked in a
  separate `aggregates_that_need_snapshots` so that snapshots can be
  created more quickly by a background snapshotting process.
- The `parent`, `origin` and `children` methods of `CommandRecord` and
  `EventRecord` have been replaced by more specific methods
  (`origin_command`, `parent_event`, etc) and will always return a
  record of the appropriate type.
- Events that are updated or deleted (a rare occurrence) are archived
  into the `saved_event_records` table.
- The `id` column of `aggregates` has been removed and the primary
  key is now the `aggregate_id` column.
- The `id` column of `events` has been removed and the primary
  key are now the `aggregate_id` and `sequence_number` columns.

# Changelog 7.2.0 (changes since 7.1.1)

- Many documentation improvements.
- Other small bug fixes.

# Changelog 7.1.1 (changes since 7.1.0)

Small bugfix for metadata tables migrations. See https://github.com/zilverline/sequent/issues/418. Thanks evsasse.

# Changelog 7.1.0 (changes since 7.0.0)

**BREAKING CHANGE**:
- Replaying all events for the view schema (using `sequent:migrate:online` and `sequent:migrate:offline`) now make use of the PostgreSQL committed transaction id (`xact_id()`) to track events that have already been replayed.  The replayed ids table (specified by the removed `Sequent::configuration.replayed_ids_table_name` option) is no longer used and can be dropped from your database.
There is no activerecord migration provided for the event store to add the `xact_id` since depending on the size of the event store you may want to take run this migration yourself. Replace `SCHEMA_NAME` with the name of the sequent schema:

```postgresql
BEGIN;
ALTER TABLE SCHEMA_NAME.event_records ADD COLUMN xact_id bigint;
COMMIT;

BEGIN;
# SET max_parallel_maintenance_workers = 8; # optionally set this depending on size of your event_records
# ALTER TABLE SCHEMA_NAME.event_records SET (parallel_workers = 8); # optionally set this depending on size of your event_records
CREATE INDEX event_records_xact_id_idx ON SCHEMA_NAME.event_records (xact_id) WHERE xact_id IS NOT NULL;
# ALTER TABLE SCHEMA_NAME.event_records RESET (parallel_workers); # optionally set this depending on size of your event_records
COMMIT;

ALTER TABLE SCHEMA_NAME.event_records ALTER COLUMN xact_id SET DEFAULT pg_current_xact_id()::text::bigint;
```
Next to this migration make sure you copy over the new `sequent_schema.rb` into your project so when you regenerate the database from scratch
in for instance your development environment you have the correct version.

**Other notable changes**:
- The `MessageDispatcher` class has been removed.
- Instance-of routes in projectors and other message handlers now use an optimized lookup mechanism. These are the most common handlers (`on MyEvent do ... end`).
- Many optimizations were applied to the `ReplayOptimizedPostgresPersistor`:
  - Multi-value indexes are no longer supported, each column is now individually indexed. When a where clauses references multiple indexed columns all applicable indexes are used. For backwards compatibility multi-column index definitions are automatically changed to single-column indexes (one for each colum in the multi-column definition).
  - Default indexed columns can be specified when instantiating the `ReplayOptimizedPostgresPersistor`.
  - Indexed values are now automatically frozen.
  - Array matching and string/symbol matching in where-clauses now work for indexed columns as well.
  - The internal struct classes are now generated differently and these classes are no longer associated with a Ruby constant so cannot be referenced from your code.

# Changelog 7.0.0 (changes since 6.0.1)
- Added possibility `enable_autoregistration` for automatically registering all Command and EventHandlers
- In a Rails app all code will be eager loaded when `enable_autoregistration` is set to true upon sequent initialization via `Rails.autoloaders.main.eager_load(force: true)`. If other parts of your app (esp initializers) are dependent on code not being loaded yet you can ensure Sequent loads as last by renaming the initializer to e.g. `zz_sequent.rb` as Rails loads initializers in alphabetical order.

**BREAKING CHANGES**:
- Introduced `event_store_cache_event_types` as alternative for manually instantiating the EventStore yourself if you want to disable caching of event types.
- Calling `Sequent.configure` twice will now create a new instance of the configuration instead of changing the current instance. This is done to better support Rails apps and the reload functionality during development.

# Changelog 6.0.1 (changes since 6.0.0)
- Drop support for ruby < 3
- Upgraded ActiveStar
- Add support for ruby 3.2

# Changelog 6.0.0 (changes since 5.0.0)

- Changed the default type of `aggregate_id` in `sequent_schema` to `uuid` since Postgres support this for quite long.
- Added support for applications using ActiveRecord multiple database connections feature
- Improved out-of-the-box Rails support by fixing various bugs and providing Rake task to ease integration. See
  for more details: https://www.sequent.io/docs/rails-sequent.html
- Introduce `SEQUENT_ENV` instead of `RACK_ENV`. `SEQUENT_ENV` defaults to the value of `RAILS_ENV` or `RACK_ENV`.
- Introduce `Sequent.configuration.time_precision` which defaults to `ActiveSupport::JSON::Encoding.time_precision`
  which is the precision "after seconds" to store time in json format when an event is serialized.
- Custom command validations will now be translated according to the locale set by `Sequent.configuration.error_locale_resolver`

**BREAKING CHANGES**:

- Since `DateTime` is deprecated in the Ruby std lib the standard attribute `created_at` of `Event` and `Command` is now a `Time`.
  This should not be a problem when serializing an deserializing but might be breaking if you rely on the fact
  it being a `DateTime` rather than a `Time`.
- Renamed file of `Sequent::Test::WorkflowHelpers` to `workflow_helpers`. If you require this file manually you will need to update it's references
- You now must "tag" specs using `Sequent::Test::WorkflowHelpers` with the following metadata `workflows: true` to avoid collision with other specs
- Bugfix: `rake sequent:migrate:online` will now call `reset_column_information` when done. Otherwise a subsequent `sequent:migrate:offline` called in the same memory space fails.

# Changelog 5.0.0 (changes since 4.3.0)

- Introduce several advanced features for `Sequent::Core::Helpers::MessageHandler`s (ie. `Sequent::AggregateRoot`, `Sequent::Projector`, `Sequent::Workflow` and `Sequent::CommandHandler`), namely:
  - Message matching (see https://www.sequent.io/docs/concepts/advanced.html#message-matching)
  - Load time options (see https://www.sequent.io/docs/concepts/advanced.html#message-handler-load-time-options)
- `on MyEvent, MyEvent` will now raise an error stating the duplicate arguments
- `on` without arguments will now raise an error
- Declaring duplicate `attrs` will now raise an error

# Changelog 4.3.0 (changes since 4.2.0)

- Add ability to to load aggregates up until a certain point in time (use with caution)
- Support for ActiveStar 7.x
- Support for Ruby 3.1

# Changelog 4.2.0 (changes since 4.1.0)

- Various documentation fixes
- Upgrade to latest ar 6.1.4.x version
- Various setup fixes when doing `sequent new myapp`
- Improve `dry_run` feature by using real event store

# Changelog 4.1.0 (changes since 4.0)

- Improve performance when running specs by not using `descendants`
- Support for ActiveRecord 6.1.x
- Fixed some rake tasks for snapshotting (Thanks HEROGWP)
- Improve `ReplayOptimizedPostgresPersistor::Index`
- Various improvements to the database config (to use database url and aliases) (Thanks Bér Kessels)
- Allow for event upcasting
- Add rubocop

# Changelog 4.0 (changes since 3.5)

- Changed default ruby to 3.0.0 release
- Added `database_schema_directory` configuration parameter to determine where to
  find `sequent_schema.rb` and `sequent_migrations.rb`. Currently it has the same default as `database_config_directory`
- Dropped support for ruby < 2.7
- Moved to Github Actions for CI
- Allow splitting of indices and table definition in sql files
  to speed up replaying projectors

# Changes since 3.4

- Changed default ruby to latest 2.6 release
- Added support for ActiveRecord 6.0
- Added documentation for using with Rails

# Changes since 3.3

- Added [alter table](https://www.sequent.io/docs/concepts/migrations.html#2-altertable) capabilities to migrations. Useful for larger projections.
- Added `Sequent::Projector.manages_no_tables`.

# Changes since 3.2

- Introduced `strict_check_attributes_on_apply_events`. Sequent will fail when calling `apply` with unknown attributes.

# Changelog 3.2

Introduces optional `event_aggregate_id` and `event_sequence_number` columns to the `command_records` table.
This enables keeping track of events causing commands in workflows.

To add these columns to an existing event store you can use this sql to add them:

Please note these sql statements use the `uuid` type for `aggregate_id`.

```
ALTER TABLE command_records ADD COLUMN event_aggregate_id uuid;
ALTER TABLE command_records ADD COLUMN event_sequence_number integer;
CREATE INDEX CONCURRENTLY index_command_records_on_event ON command_records(event_aggregate_id, event_sequence_number);
```

# Changelog 3.1

The most notable changes are:

- Added more documentation on [https://www.sequent.io](https://www.sequent.io)
- Added support for AR 5.2
- Added rake task to support installation on existing databases

# Changelog 3.0

The most notable changes are:

- Added [extensive documentation](www.sequent.io/docs) for Sequent.
- Addition of more sophisticated way of replaying. See the documentation on how to configure.
- Dropped support for AR < 5.0
- Deprecated MigrateEvents as strategy for event migration
- Renamed Sequent::Core::BaseEventHandler to Sequent::Core::Projector
- Renamed Sequent::Core::Sessions::ActiveRecordSession to Sequent::Core::Persistors::ActiveRecordPersistor
- Renamed Sequent::Core::Sessions::ReplayEventsSession to Sequent::Core::Persistors::ReplayOptimzedPostgresPersistor

# Changelog 2.0

The most notable changes are:

## Addition of the queue-based command and event handling.

To illustrate the difference see example below:

```ruby
# command c1 results in event e1
on c1 do
  apply e1
end

# workflow: event e1 results in new command c3
on e1 do
  execute_commands(c3)
end

# main
execute_commands(c1, c2)
```

Prior to version 1.1 the order is as follows:

- `c1`
- `c3`
- `c2`
- `e1`

As you can see command `c3` is executed before `c2` although `c2` was scheduled before `c3`.

As of version 1.1 the order will be:

- `c1`
- `c2`
- `c3`
- `e1`

Commands and events are added to the queues as they occur and than handled in that order. If you have
never had workflows scheduling new commands in the foreground nothing changes. If you have used workflows
in the foreground the order will be different, so ensure your system still behaves correctly.

The `Sequent::Core::EventStore::PublishEventError` is renamed to `Sequent::Core::EventPublisher::PublishEventError`

## Global sequent config

Another possible breaking change is the way the config is setup. The sequent config now global, so some sequent classes
in the config do not take parameters anymore. You will need to change your sequent config, and will have affect
on your tests.
Please see [the docs](https://github.com/zilverline/sequent/blob/master/README.md) and the [example apps](https://github.com/zilverline/sequent-examples) for more information.

Full list of changes:

- New: Adding `TakeSnapshot` command to enable fine-grained support for snapshotting aggregates
  https://github.com/zilverline/sequent/pull/92
- Improvement: Minimize differences between test environment and normal environment
  https://github.com/zilverline/sequent/pull/93
- Bugfix: Fix query to load multiple aggregates of which one is snapshotted
  https://github.com/zilverline/sequent/pull/94
- Improvement: Speed up event query
  https://github.com/zilverline/sequent/pull/95
- New: Added `create_records` method available to `BaseEventHandlers` to insert multiple records in one go
  https://github.com/zilverline/sequent/pull/96
  https://github.com/zilverline/sequent/pull/100
- New: Added queue-based command and event publishing to ensure commands and events are handled in order they occurred
  https://github.com/zilverline/sequent/pull/97
- Improvement: Update `oj` to mimic ActiveSupport version 5. Thanks @respire!
  https://github.com/zilverline/sequent/pull/98
- Bugfixes: Fix sequent for AR => 5
  https://github.com/zilverline/sequent/pull/99
- Improvement: Global sequent config
  https://github.com/zilverline/sequent/pull/101
