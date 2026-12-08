---
title: Upgrade Guide
---

## Upgrade to Sequent 9.x from 8.x

Sequent 9 requires PostgreSQL 16.13 or later, Ruby 3.4 or later and ActiveRecord 8.1.3 or later. The
[changelog](https://github.com/zilverline/sequent/blob/master/CHANGELOG.md) lists every change,
starting with the ones that need work when upgrading. This section describes the steps that take
more than a line.

### Event store migrations

Install the new event store migrations and run them:

```sh
bundle exec rake sequent:install:migrations
bundle exec rake sequent:db:migrate
```

Run them on a copy of your production database first, to see how long they take. Most of them
are quick, but a few need attention:

- One migration creates the `btree_gin` extension in the event store schema, with `CREATE
  EXTENSION IF NOT EXISTS`, for the index on the unique keys used by
  [`find_aggregates_by_unique_key_containing`](/docs/concepts/aggregate-repository.html#finding-aggregates-by-unique-key).
  The database user that runs the migrations must be allowed to create it. `btree_gin` is a
  trusted extension, so the owner of the database can. The index is built concurrently, so it does
  not block writes.
- The migration that adds `aggregate_type_id` to `aggregates_that_need_snapshots` fills it with
  one lookup in `aggregates` per row, in a single transaction that holds an exclusive lock on
  `aggregates_that_need_snapshots` until it commits. Until then, storing events that mark an
  aggregate for snapshotting, storing snapshots and the snapshotter all wait. On a big event
  store, run it during downtime, or split it: add the column nullable together with the new
  `store_aggregates` and `store_snapshots`, fill it in batches, then make it `NOT NULL`, add the
  foreign key and install the remaining functions (`aggregates_that_need_snapshots` and
  `select_aggregates_for_snapshotting`).
- The migration that adds `aggregate_type_id` to `aggregate_unique_keys` fills it the same way,
  holding an exclusive lock on `aggregate_unique_keys` until it commits. Until then storing any
  events waits, since storing events updates the unique keys of every aggregate involved. On a big
  event store, run it during downtime, or split it: add the column nullable together with the new
  `update_unique_keys`, fill it in batches, then make it `NOT NULL` and add the foreign key.
- The migration that adds the `CHECK` constraint refusing a `sequence_number` below 1 on the
  `events` table adds it `NOT VALID`, so it does not check the events already stored and takes
  its lock only briefly. Validate it when convenient, which reads every event:

  ```sql
  ALTER TABLE sequent_schema.events VALIDATE CONSTRAINT events_sequence_number_check;
  ```

### Snapshots

A snapshot is the aggregate serialized with `Marshal`. Snapshots taken by Sequent 8 contain the
`Sequent::Core::EventStream` of the aggregate, whose members changed in 9, and `Marshal` cannot load
a `Data` object whose members changed: loading such a snapshot fails with `TypeError: struct
Sequent::Core::EventStream not compatible (struct size differs)`. Delete all snapshots when deploying
9.0, before the new code loads aggregates:

```sh
$ bundle exec rake sequent:snapshots:delete_all
```

Aggregates load from their events until the snapshotter takes new snapshots. Snapshots taken by 9.0
no longer contain the `EventStream`.

Instead of deleting the snapshots, you can set a `snapshot_load_error_handler` that does not raise,
for instance one that reports the error (see [Snapshots that cannot be
loaded](/docs/concepts/snapshotting.html#snapshots-that-cannot-be-loaded)). An aggregate whose
snapshot cannot be loaded is then loaded from all its events. This also covers snapshots that the
old code takes during a rolling deploy. The old snapshots stay until newer snapshots replace them,
so each load of such an aggregate first reads its old snapshot.

### Serialization errors

Sequent 9 loads only the JSON form of the type of an attribute (see [Loading
events](/docs/concepts/event.html#loading-events)), where Sequent 8 converted any value, so `"7"`
became `7` for an `Integer`. It also compares every event it stores with the event as it is loaded
(see [Storing events](/docs/concepts/event.html#storing-events)). Both fail by default: loading an
event stored with such a value, and storing an event that changes, such as one with a `Symbol` or an
`Integer` in a `String` attribute. To find and fix them:

1. Set a `serialization_error_handler` that reports the error and returns (see [Serialization
   errors](/docs/concepts/event.html#serialization-errors)). Sequent then converts the values as
   Sequent 8 did and stores the events that change.
2. For every error reported, fix the domain code that applies the wrong value, or add an
   [upcast](/docs/concepts/advanced.html#upcasting) to the class an `AttributeTypeError` names,
   converting the stored value to the JSON form of its type.
3. Remove the handler, so the default raises again.

### Database connection

Sequent no longer connects to the database itself. Rails does this for you, and with Sinatra the
`sinatra-activerecord` gem can. Otherwise see [Database
connection](/docs/concepts/configuration.html#database-connection).

The configuration options `database_config_directory`, `database_schema_directory`,
`primary_database_key`, `primary_database_role`, `enable_multiple_database_support` and
`can_use_multiple_databases?` are removed, and so are the constants
`DEFAULT_DATABASE_CONFIG_DIRECTORY`, `DEFAULT_DATABASE_SCHEMA_DIRECTORY` and
`MIGRATIONS_CLASS_NAME`. `Sequent::Support::Database.establish_connection` and `connect!` no
longer read `database.yml`: they pass the environment to `ActiveRecord::Base.establish_connection`.
`ViewSchema.new` and `DryRun::ViewSchema.new` no longer take `db_config:`.

### Replayers and event publishers

Replaying passes the replayed events directly to the projectors instead of using an event
publisher. A subclass of a replayer can no longer use `with_sequent_config`, and `replay_events`
takes the projectors instead of the replay persistor. Create these using `replay_projectors`:

```ruby
projectors = replay_projectors(replay_persistor, projector_classes)
replay_events(get_events, projectors, &on_progress)
```

`EventStore#replay_events_from_cursor` takes a block that receives the events of each block, as
an alternative to an `event_publisher`. `ViewSchema#replay!` moved to
`Sequent::Migrations::EventReplayer`, and its `projectors:` keyword is a required
`projector_classes:`.

A custom event publisher that overrides private methods of `Sequent::Core::EventPublisher` must
follow their new signatures:

- `process_event(event)` is `process_event(event_handlers, event)`.
- The former `process_events`, which handled the queued events, is
  `process_events_if_not_already_processing`. Override that one instead.
- A new `process_events(event_handlers, events)` handles a batch of events. This is what
  `ActiveProjectorsEventPublisher` overrides.
- The events queue is an `Array` instead of a `Queue`.

A `ProjectorMigrationError` raised by an event handler is raised as is, instead of wrapped in a
`PublishEventError`.

### From Oj to json

Sequent uses Ruby's `json` gem instead of Oj to write and load events, commands and snapshots.
`Sequent::Core::Json` replaces `Sequent::Core::Oj`, which warns once and calls
`Sequent::Core::Json`. Sequent no longer depends on Oj and no longer sets `Oj.default_options`.
An application that uses Oj itself must depend on it and configure it: without `mode: :rails`,
`Oj.dump` writes a symbol key like `:foo` as `":foo"` instead of `"foo"`.

The JSON differs from what Oj wrote and loaded:

- Numbers in untyped values, such as in a `Hash` attribute, load as `Float`, also when they have
  more digits than a `Float` keeps. Oj loaded those as `BigDecimal`. `BigDecimal` attributes are
  written as strings and load as before.
- `<`, `>`, `&`, U+2028 and U+2029 in strings are written as they are instead of escaped. The
  values are the same once loaded.
- Times are written using `Sequent.configuration.time_precision`, also when it differs from
  ActiveSupport's, and always in ISO 8601, also when
  `ActiveSupport.use_standard_json_time_format` is disabled.
- With json 3, `Sequent::Core::Json.strict_load` fails with a `JSON::ParserError` on an object
  with a duplicate key, where Oj kept the last value. Stored events have none, since `jsonb`
  keeps one value per key, but other JSON loaded with it, also through `Sequent::Core::Oj`, can.
- JSON nested more than 100 levels deep fails with a `JSON::NestingError`, when writing as well
  as when loading.

## Upgrade to Sequent 8.x from older versions

**IMPORTANT**: Ensure you are on the latest released 7.x version first.

Sequent 8 remodels the PostgreSQL event store to allow partitioning of
the aggregates, commands, and events tables. Furthermore, it contains
various storage optimizations. To migrate your older Sequent database
we advise you to **run the migration first on a copy of your production
database!** This will give you a good indication on how long the 
migration will take so you can schedule downtime appropriately.
Next to that it will ensure all data in your event store is compatible 
with Sequent 8. Normally this won't be a problem
unless you somehow have corrupted data in your event store.

To run the upgrade:
1. Update Sequent to version 8 in your Gemfile
2. Run the `bundle exec sequent migrate` command from your project directory.

This command will help you perform the database upgrade step by step 
by providing you with a default schema and database upgrade script that you can
customize to match your desired partitioning setup, although the
default configuration will work for many cases as well.

**IMPORTANT**: If the migration succeeds and you COMMIT the results
you must vacuum (e.g. using VACUUM VERBOSE ANALYZE) the new tables to
ensure good performance!

To make use of partitioning you will have to adjust your aggregates by
overriding the `events_partition_key` method to indicate in which
partition the aggregate's events should be stored. For example, if you
wish to store your events in yearly partitions you might do something
like:

```ruby
class MyAggregate < Sequent::Core::Aggregate
  def events_partition_key
    "Y#{@created_at.strftime('%y')}"
  end
end
```

The partition key should be a string that:

- is short (to optimize storage and indexing)
- put related aggregates together (e.g. based on user, time, tenant,
  client, etc).
