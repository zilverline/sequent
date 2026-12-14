---
title: Migrations
---

The projector migration process has changed significantly since Sequent 8. See [Migrations (Sequent
8)](/docs/concepts/migrations-sequent-8.html) for the previous, deprecated mechanism.
{: .notice--info}


When you want to add or change Projections you need to migrate your view model. Normal database
migrations (creating tables, adding columns, etc) can be done using ActiveRecord migrations.

Since the view tables are normally in a separate table you must use the
`Sequent::Support::Database.with_search_path` helper to manage tables in the correct schema. Below is
an example:

```ruby
class CreatePostRecords < ActiveRecord::Migration[8.1]
  def up
    Sequent::Support::Database.with_search_path(Sequent.configuration.view_schema_name) do
      create_table :post_records, id: :uuid, primary_key: :aggregate_id do |t|
        t.text :author
        t.text :title
        t.text :content
      end
    end
  end

  def down
    Sequent::Support::Database.with_search_path(Sequent.configuration.view_schema_name) do
      drop_table :post_records
    end
  end
end
```

Define `up`, and `down` if you need to roll back, instead of `change`. ActiveRecord rolls back a
`change` migration by running the inverse of its commands after the method returns, when
`with_search_path` has already restored the search path, so the `drop_table` drops the first
`post_records` table in the connection's search path, which can be a table in another schema.

Run the rake `db:migrate` or `sequent:db:migrate` commands to apply your changes to the schema
before replay.

Your existing application can keep running if your database migrations are back- and
forward-compatible!
{: .notice--info}


During normal operation the projectors run within the Sequent transaction to update
the view tables as events are committed. In other words, the view tables are fully consistent with
the event store.

However, when you add a new projector or update a projector to process events that were not
processed before you can *replay* the projector. This is done using the following steps:

```sh
$ bundle exec rake sequent:projectors:replay:prepare[AutherProjector,PostProjector]
```

This step creates a new schema (default `replay_schema`) and copies the *table definitions* of the
tables managed by the projectors from the view schema, including constraints. This is done using
`pg_dump` and `psql`, so these programs must be available. If you do not specify any projectors all
projectors will be included.

Note that the replay schema is *DROPPED* before creating the new tables
{: .notice--info}

Index definitions are not copied (except those needed to enforce constraints) as these slow down
database inserts during replay. If your projector relies on a particular index for data lookups you
can specify these using:

```ruby
class MyProjector < Sequent::Core::Projector
  # Can be a regexp or a list of index names and regexps
  self.additional_replay_indexes = %w[post_by_author_idx]
end
```

After the replay schema has been prepared the initial replay can be performed:

```sh
$ bundle exec rake sequent:projectors:replay:replay[100000,8]
```

The first parameter specifies how many events should be included in a single database transaction
(approximately) and the second parameter is the number of concurrent replay processes. If not
specified these parameters default to the Sequent configuration.

The initial replay uses an optimized persistence algorithm (keeping all records in memory and then
using a single database operation to insert every record) that can only be used when the replay
tables are still empty.

If the initial replay takes a long time and/or many new events are inserted by the running system
while the replay is taking place you can catchup to the most recent events incrementally using:

```sh
$ bundle exec rake sequent:projectors:replay:catchup[100000,8]
```

To complete the replay it is necessary to first prepare and optimize the tables, and build
additional indexes. This is done using:

```sh
$ bundle exec rake sequent:projectors:replay:optimize
```

Building indexes can take some time (and will also impact the running system). In additional, the
tables are [CLUSTER](https://www.postgresql.org/docs/current/sql-cluster.html)ed,
[VACUUM](https://www.postgresql.org/docs/current/sql-vacuum.html)ed, and
[ANALYZE](https://www.postgresql.org/docs/current/sql-analyze.html)d. This ensures the tables are
fully ready for use by the live system.

You are now ready to replace the existing tables in the view schema with the replayed tables. This
requires some locking and will stop the live system from updating projections, so it is important to
minimize the work done. It is *recommended* to run an incremental replay again before running:

```sh
$ bundle exec rake sequent:projectors:replay:golive
```

This step moves the existing view schema tables to the archive schema (default is `archive_schema`)
and moves the replayed tables to the view schema.

Note that the archive schema is *DROPPED* before moving the existing tables, so any old archived
data is lost!  {: .notice--danger}

Once the replayed tables are active in the view schema your code can now use the new projections.

A change to the view schema tables after preparing the replay, such as a migration that adds a
column, is not in the replayed tables and would be lost when they replace the view schema tables.
`optimize` and `golive` therefore compare the view schema tables with the `pg_dump` taken when the
replay was prepared, and refuse to continue when they changed. Abort the replay and prepare it again
in that case. Changing the replay schema tables after preparing is allowed.

`bundle exec rake sequent:projectors:replay:all` runs `prepare` for all projectors, `replay`,
`catchup`, `optimize`, `catchup` again for the events stored while optimizing, and `golive`.

## Replay hooks

Three configuration options change how a replay is prepared and goes live:

- `projectors_replayer_after_prepare_hook` is called without arguments at the end of `prepare`,
  after the tables are created in the replay schema and the indexes that are not needed while
  replaying are dropped.
- `projectors_replayer_after_activate_hook` is called without arguments during `golive`, after the
  replayed tables are moved to the view schema and the old tables to the archive schema, in the
  same transaction. After the hook, `golive` fails when a database object outside the managed
  tables, such as a view, still depends on an archived table. Use this hook to recreate such
  objects on the replayed tables.
- `projectors_replayer_total_lock_timeout` (default 10 seconds) is how long `golive` and the
  changes to the projector states keep trying to take their locks. Each attempt waits at most 0.1
  seconds, so these do not block a running system that holds a lock for a long time.

## Views, statistics and publications

A projector can manage a view instead of a table, for instance to rename a column while staying
compatible with both the old and the new version of a projector. A replay then also copies, and
moves when going live, the view schema tables that the view selects from.

The extended statistics objects (`CREATE STATISTICS`) of the managed tables are kept. They are
copied to the replay schema when preparing, so `ANALYZE` in `optimize` fills them, and moved along
with their tables when going live. Preparing and going live fail when a statistics object on a
managed table lives outside the view schema. Drop it and recreate it in the view schema before
preparing the replay, or after going live.

Going live fails when a publication lists a managed table by name (`CREATE PUBLICATION ... FOR
TABLE`). The publication would keep the archived table and stop publishing the replayed one.
Remove the table from the publication before going live, and resynchronize the subscribers
afterwards. Publications `FOR ALL TABLES` or `FOR TABLES IN SCHEMA` include the replayed tables by
themselves.

## Projector states

Sequent keeps the state of each projector in the `projector_states` table: the version that is
active, the version that is replaying and the version that is activating. `bundle exec rake
sequent:projectors:status` shows them. Preparing a replay marks its projectors as replaying, and
going live marks them as active.

The version of a projector is set in the projector, and defaults to the version of the
`migrations_class`, or 1 when there is none:

```ruby
class PostProjector < Sequent::Projector
  self.version = 2
end
```

The default event publisher publishes events to every registered projector, whatever its state.
To publish events only to active projectors, wrap it in an `ActiveProjectorsEventPublisher`, which
wraps `StagedEventPublisher.with_phases` unless it is given another event publisher:

```ruby
Sequent.configure do |config|
  config.event_publisher = Sequent::Core::ActiveProjectorsEventPublisher.new
end
```

It publishes the events in a transaction, and only to the projectors that are active with the
version of the running code. Workflows and other event handlers get every event. A projector
without an active version, like a new projector that is being replayed, does not get events.
Publishing an event fails:

- with an `UnknownActiveProjectorError` when a projector is active or activating that is not
  registered in the configuration of the running code,
- with a `ProjectorIsActivatingError` while a registered projector is activating,
- with a `DifferentProjectorVersionIsActiveError` when another version of a registered projector is
  active.

Replaying does not use the event publisher, so it does not check the projector states.

This supports deployments without downtime (rolling upgrades). The new version of your application
can be deployed while the old version still runs and processes events. Replay the new and changed
projectors in the background. When the replay goes live, the old code can no longer publish events,
since it does not know the new projectors or has another version of the changed ones, and the new
code starts publishing them. This is the moment to send all traffic to the new version. Until then,
new code that changed the version of an active projector cannot publish events.

With a `migrations_class` ([Sequent 8 migrations](migrations-sequent-8.html)),
`bundle exec rake sequent:migrate:offline` activates the projectors: it calls
`Sequent.activate_current_configuration!`, which marks all registered projectors active with
their current version. `Sequent.activate_current_configuration!` also registers the types and the
[snapshot versions](snapshotting.html#versioned-snapshots) in the event store. Without a
`migrations_class` it only does the latter.

`bundle exec rake sequent:projectors:deactivate[Projector,...]` stops projectors from processing
events, and `bundle exec rake sequent:projectors:deactivate_unknown_projectors` does so for the
projectors that are not registered in the configuration. Their tables stay, but are no longer
updated. A deactivated projector is only activated again by replaying it and going live.

## Moving events to a new partition

An aggregate chooses the partition of its events with `events_partition_key` (see the [upgrade
guide](/docs/upgrade-guide.html#upgrade-to-sequent-8x-from-older-versions)). When the key of an
existing aggregate changes, storing its events records the change in the `partition_key_changes`
table. Its events, including the new ones, stay in the old partition until the change is applied.
Apply the changes by scheduling:

```sh
$ bundle exec rake sequent:aggregates:update_partition_keys[1000]
```

Each run applies at most `limit` changes, each in its own transaction, so choose a limit that suits
the number of events of your aggregates. Aggregates that another transaction has locked, for
instance because it is storing events for them, are skipped instead of waited for.

Events must not move while a replay reads them. While a replay or catchup runs, the task logs an
error and stops without applying changes. With a `migrations_class` the same holds while a Sequent
8 view schema migration runs. `Sequent::Internal::PartitionKeyChange.update_aggregate_partition_keys`
does this by locking the replay states in `ROW EXCLUSIVE` mode and raising a
`Sequent::Migrations::ConcurrentMigration` when `Sequent::Migrations::ReplayState.replaying` finds
a replay. An application that moves partition keys itself should take the same lock and check
`ReplayState.replaying` in the same transaction.

## Handling errors

If the replay process fails at any point you can use:

```sh
$ bundle exec rake sequent:projectors:replay:abort
```

To abort the current replay process. The replay schema is dropped and all replayed data is
removed. You can then start again after fixing the problem that caused the replay failure.

If you need to know the status of the current replay process you can run:

```sh
$ bundle exec rake sequent:projectors:replay:status
```

for some additional information.
