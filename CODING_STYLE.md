# Coding style

Rules for changes to Sequent itself. Reviewers, human and automated, check changes against them. Where a spec under
`spec/codebase/` or CI enforces a rule, this guide names the check and leaves the details to it.

## Ruby code

### Commands, events and value objects are value objects

Commands, events and value objects define `==`, `eql?` and `hash` with value object semantics: two instances are
equal when they are of the same class and every attribute is equal, compared strictly (`EqualSupport`). Code may
rely on that. Don't guard against subclasses that override `==` with identity or partial equality.

### Value classes

Define a class that only holds values with `Data.define`, as `EventStream` and the message matchers do. Use a
`Struct` only for an object that is changed in place, such as the rows of the replay persistor.

### Strict values

Don't convert input leniently: `to_i` reads `"abc"` as 0 and `"7x"` as 7, and `to_f` and `Time.parse` accept as much.
A stored value must be the JSON form of its declared type, and anything else fails (#600). Match a string that must
hold a number against its digits before `Integer(value, 10)`, as the rake tasks in
`lib/sequent/rake/migration_tasks.rb` do with their arguments. RuboCop's `Lint/NumberConversion` flags `to_i`, `to_f`
and similar; disable it inline only where leniency is the documented behaviour, as in `Integer.deserialize_from_json`.

### Time

Set a time that ends up in an event or command to `Sequent.now`. It is `Time.now` cut off at the `time_precision`
events are stored with, so the aggregate applies the same time that projectors see later. Measure a duration with
`Process.clock_gettime(Process::CLOCK_MONOTONIC)`, since `Time.now` follows adjustments of the system clock, and set a
deadline with `Sequent::Util::Deadline.in(duration)` rather than `duration.from_now`. The `Sequent/TimeNow` cop in
`cops/` flags `Time.now`, `Date.today`, `from_now`, `ago` and their variants in `lib/`; other stored times in `lib/`,
such as those of the snapshot bookkeeping, use `Sequent.now` too.

### Errors

A new error class subclasses `RuntimeError`, or `ArgumentError` when the caller passed invalid input, and is named
after the condition it reports. Data the caller needs to handle the error is available through readers, not only in
the message, as in `AggregateKeyNotUniqueError` in `lib/sequent/core/event_store.rb`. Existing error classes don't
all do this; the rule is for new ones.

### Output and secrets

Library code logs through `Sequent.logger` and does not `puts`; rake tasks and the generator may print. A value that
holds a secret shows it as `[FILTERED]` in `to_s` and `inspect`, as `StringSupport` does for `Sequent::Secret`
attributes, so it does not end up in error reports, consoles or spec failures.

### Deprecation

Tag a deprecated method `@deprecated` with its replacement, and have it `warn` a message that starts with
`[DEPRECATED]`. Warn only once when the deprecated code runs on every call or boot, as
`Configuration.warn_view_schema_migrations_deprecated` does. Add a `Deprecated:` changelog entry. Remove deprecated
API only in a major version.

### Comments

Code should explain itself, which is why `.rubocop.yml` disables `Style/Documentation`. Write a comment only to say
why code does something that looks arbitrary, or what a value must stay in sync with, such as the SQLSTATE constants
in `EventStore` and the procedures that raise them. Reasoning about a change belongs in the commit message and the
pull request.

## Event store, stored procedures and migrations

### Event store writes go through stored procedures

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
`PartitionKeyChange.update_aggregate_partition_keys`. Don't add to them. `spec/codebase/event_store_writes_spec.rb`
fails on other writes from Ruby in `lib/`.

### Changing a stored procedure

Add the next version, `<name>_vNN.sql`, and never edit a version that is on master: `rake sequent:install:migrations`
does not copy a SQL file an application already has. Define the function or procedure with
`CREATE OR REPLACE ... SET search_path FROM CURRENT`. Install it from a new migration with `execute_sql_file`, inside
`Sequent::Support::Database.with_search_path(Sequent.configuration.event_store_schema_name)`, and have `down` install
the previous version again, or drop a procedure the migration added. See
`db/migrate/20261208112533_sequent_snapshot_and_lock_order_fixes.rb`.

### Migrations

Name a migration `<timestamp>_sequent_<name>.rb`, with class `Sequent<Name>` inheriting from
`ActiveRecord::Migration[7.2]` like the existing ones. The install task recognises a migration an application already
has by the name after the timestamp, so never rename a migration that is on master. Commit the `db/structure.sql` that
`rake sequent:db:migrate` writes. `spec/codebase/stored_procedures_spec.rb` checks that the procedure files, the
migrations and `db/structure.sql` agree.

A migration that sets a search path defines `up` and `down`, not `change`: ActiveRecord runs the inverse of a `change`
after `with_search_path` has restored the search path, so a rollback would change a table in another schema.

Applications run the migrations before they deploy the new code, so the Ruby of the previous release runs against
the new procedures for a while. Keep a procedure that this Ruby still calls, as `delete_all_snapshots` was kept when
`SnapshotStore` stopped calling it.

### No subtransactions

A procedure has no `EXCEPTION` block and sets no savepoint. Either starts a subtransaction on every call, and once a
transaction has more than 64 of them every other session has to look up `pg_subtrans` when it takes a snapshot
(#603). Handle a conflict with `INSERT ... ON CONFLICT` instead. `spec/codebase/stored_procedures_spec.rb` fails on
an `EXCEPTION` block in the newest version of a procedure.

### Errors raised by procedures

A procedure raises an error that Ruby handles with a SQLSTATE of Sequent's own, `SQ0xx`, and puts the data Ruby needs
as JSON in `DETAIL`, as `update_unique_keys_v06.sql` does. Ruby recognises the error by its SQLSTATE, never by its
message text. `spec/codebase/stored_procedures_spec.rb` checks that each SQLSTATE has a constant in `lib/`.

### Locking

Lock aggregates in the order of their `aggregate_id`, as storing events does, so two procedures locking the same
aggregates cannot deadlock (#604). Take the lock in a statement of its own, before the query that reads what the lock
protects: a query that waits for a lock still reads the rows as they were when it started. The comment in
`update_unique_keys_v06.sql` explains this at the lock.

### Writes and long operations

Skip a write that would not change the row, since every update writes a new row version. An operation over the
whole event store works in batches that each commit on their own, so storing events waits only for the aggregates of
one batch at a time, as `SnapshotStore#delete_all_snapshots` does. Such a loop runs in Ruby, because a procedure can
only commit when it is not called inside a transaction.

## Specs

A fix of behaviour comes with a spec that fails on master's code or SQL and passes with the fix. Reproduce a
concurrency bug with real concurrent sessions, for instance one connection holding a lock while another runs the code
under test (#582, #604).

In such a spec, wait by polling a condition with a deadline, such as an ungranted lock in `pg_locks`, not with a fixed
`sleep`. Release the locks and join the threads in an `ensure` or `after` block, so a failing example leaves no
session holding locks and `join` raises an exception from the thread. Kill a thread that does not finish within its
deadline.

## Changelog and documentation

Every changelog entry starts with one of the labels listed at the top of `CHANGELOG.md`, which
`spec/codebase/changelog_spec.rb` checks. Removed or renamed API, and anything that now fails, is `Breaking:`. Say
what changed and what an upgrade has to do, and link to the documentation for how it works instead of explaining it
in the changelog (#587).

Change the documentation with the behaviour: the concept page in `docs/docs/concepts/`, and for a change an upgrade
has to act on, a section of `docs/docs/upgrade-guide.md`.

## Enforced by tooling

- RuboCop runs in CI at the version pinned in `sequent.gemspec`, and any offense fails the build. Its configuration
  is `.rubocop.yml`; Sequent's own cops are in `cops/`, each with a spec in `spec/cops/`.
- The specs in `spec/codebase/` check the rules above that they name.
- CI runs the specs in random order.
- The minimum Ruby and ActiveRecord versions are in `sequent.gemspec`; `.github/workflows/rspec.yml` tests the
  supported Ruby versions and the minimum PostgreSQL version. Raise a minimum there, in a `Requirement:` changelog
  entry and in the docs that name it, in the same change (#591).
- Pin a GitHub Action to a commit SHA with its version in a comment, as `.github/workflows/rspec.yml` does.
