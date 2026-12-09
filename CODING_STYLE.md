# Coding style

Rules for changes to Sequent itself. Reviewers, human and automated, check changes against them.

## Commands, events and value objects are value objects

Commands, events and value objects define `==`, `eql?` and `hash` with value object semantics: two instances are
equal when they are of the same class and every attribute is equal, compared strictly (`EqualSupport`). Code may
rely on that. Don't guard against subclasses that override `==` with identity or partial equality.

## Event store writes go through stored procedures

Every write to the event store tables (`events`, `commands`, `aggregates`, `aggregate_unique_keys`,
`snapshot_records`, `aggregates_that_need_snapshots`, `partition_key_changes` and the type tables) goes through a
stored procedure in `db/migrate/sequent/`, called with `call_procedure`. Don't add an INSERT, UPDATE or DELETE on
these tables to Ruby code, whether as SQL or through an ActiveRecord model. All writes then go through code an
application can keep its own versions of. Sequent's procedures run with the rights of the caller (`SECURITY
INVOKER`), so a role that calls them still needs write rights on the tables; to give a role EXECUTE only, an
application defines its versions as `SECURITY DEFINER`, owned by a role that has those rights, with a fixed
`search_path`.

Database migrations and one-off maintenance tasks, such as a rake task an operator runs by hand, may access the
tables directly.

Some older methods still write from Ruby: `clear_aggregate_for_snapshotting` and
`clear_aggregates_for_snapshotting_with_last_event_before` in `SnapshotStore`, and
`PartitionKeyChange.update_aggregate_partition_keys`. Don't add to them.
