---
title: Snapshotting
---

Snapshotting is an optimization where the [AggregateRoot's](aggregate-root.html) state is saved in the event stream. With snapshotting the state of an aggregate can be restored from a snapshot rather than by replaying all of its events.
In general there is no need for snapshotting when you have less than 100 Events in an AggregateRoot. By default snapshotting is turned off in Sequent.

Sequent supports snapshots on Aggregates that call `enable_snapshots` with a default threshold.

```ruby
class UserNames < Sequent::AggregateRoot
  enable_snapshots default_threshold: 100, version: 1
end
```

Whenever more events are stored for an aggregate than its snapshot
threshold a record is stored in the `aggregates_that_need_snapshots`
table. You can use the rake `sequent:snapshots:take_snapshots[limit]`
task to snapshot up to `limit` highest priority aggregates.

You can schedule this task to run in the background regularly as it
will simply do nothing if there are no aggregates that need a new
snapshot.

A snapshot is taken from all events of the aggregate, not from its previous snapshot, so state
that a previous snapshot holds but the events do not build, for instance from a bug in an event
handler that has since been fixed, is not carried over to the new snapshot.

The threshold and version are class attributes, so subclasses of an aggregate that calls
`enable_snapshots` take snapshots too, with the same threshold and version, unless they call
`enable_snapshots` themselves.

## Versioned snapshots

The snapshot format is versioned, with the default version being 1. If the implementation of an
aggregate changes (e.g. a new field is added, or a hash changed into an array, etc) the snapshot
format becomes incompatible. Either increase the version, or delete all snapshots when the new
version of your application is deployed. The [entities](aggregate-entity.html) of an aggregate are
part of its snapshot, so this also applies to a change to an entity.

Increasing the version supports rolling upgrades, where the old and the new version of your
application run at the same time:

```ruby
class UserNames < Sequent::AggregateRoot
  enable_snapshots default_threshold: 100, version: 2
end
```

The old code keeps loading and taking snapshots with version 1, while the new code only loads and
takes snapshots with version 2. An aggregate can need a snapshot for each version, and
`aggregates_that_need_snapshots` has a row for each.

The `aggregate_snapshot_versions` setting decides which version the event store uses for an
aggregate. It is a proc that takes an aggregate class and returns a Hash from that class and each
of its descendants that take snapshots to its snapshot version. By default this is
`Sequent::Core::AggregateRoots.snapshot_version_by_type`, which returns the version given to
`enable_snapshots`. An aggregate type without a version in the Hash uses version 1.

`bundle exec rake sequent:register:snapshot_versions` (`EventStore#register_snapshot_versions!`)
marks every aggregate that needs a snapshot for another version as needing one for its current
version, so the snapshotter starts taking snapshots with the new version.
`Sequent.activate_current_configuration!` does this as well. Load all aggregate classes before
running the task.

`bundle exec rake sequent:snapshots:delete_outdated_snapshot_versions`
(`EventStore#delete_outdated_snapshot_versions`) deletes, for every aggregate, the rows in
`aggregates_that_need_snapshots` whose version is lower than the current version of its aggregate
type (version 1 for a type without one), and with them the snapshots of those versions. Versions
newer than the current one are kept, since a deployment running newer code may still use them, so
run it once the old version of your application no longer runs.

## Snapshots that cannot be loaded

A snapshot is the AggregateRoot serialized with `Marshal`. When a class in its state changes
incompatibly, for instance a `Data` or `Struct` that gets another member, or a class that is
renamed or removed, `Marshal` cannot load the snapshot. The AggregateRepository then calls the
`snapshot_load_error_handler` of the [configuration](configuration.html) with a
`Sequent::Core::SnapshotLoadError`, which has the `aggregate_type`, `aggregate_id`,
`snapshot_sequence_number` and the error `Marshal.load` raised as its `cause`.

By default the handler raises the error, so loading the AggregateRoot fails. A handler that returns
lets the repository load the AggregateRoot from all its events instead, for instance one that
reports the error:

```ruby
Sequent.configure do |config|
  config.snapshot_load_error_handler = ->(error) { ErrorReporter.report(error) }
end
```

The snapshot stays in the event store, so every load of the AggregateRoot reads it again until a
newer snapshot replaces it. Increase the snapshot version of the AggregateRoot (see [Versioned
snapshots](#versioned-snapshots)) or delete its snapshots when you change its state incompatibly.

## Deleting snapshots

Instead of increasing the version you can delete all snapshots whenever a new version of your
application is deployed. This will cause a temporary drop in performance when loading previously
snapshotted aggregates, since all events will have to be reloaded and replayed when an aggregate
is accessed.

To delete all snapshots, you can execute `bundle exec rake sequent:snapshots:delete_all`
(`EventStore#delete_all_snapshots`). It deletes the snapshots in batches of 2000 aggregates
(`batch_size:`), each in a transaction of its own, so storing events only waits for the aggregates
of one batch. The deletion is therefore not atomic: while it runs, some aggregates are loaded
without a snapshot and others still with one. Called inside a transaction, all batches run in that
transaction.
