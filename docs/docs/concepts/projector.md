---
title: Projector
---

**Important**: Please take note for the current [known limitations](#known-limitations) when working with Projectors and Record classes.
{: .notice--warning}

Projectors are responsible for creating projections based on events. Projections are records in tables.
Sequent uses `ActiveRecord` for CRUD-ing records in the database. Sequent uses the term `Records` to
describe the Projections. In Sequent, Projectors inherit from `Sequent::Projector`. To store something
in a Projection you need 3 things in `Sequent`:

1. A Projector. Responsible for creating Projections. We are discussing Projectors in this chapter.
2. A Record class. This is a `Sequent::ApplicationRecord` class, subclassing `ActiveRecord::Base`. In Sequent, Records can **only be updated/created/deleted
    inside Projectors**. The rest of the application needs to regard these objects as **read-only**.
    Sequent enforces this for Record classes that include `Sequent::Core::ProjectionRecord`,
    see [Read-only records](#read-only-records).
3. An SQL file. The SQL contains the table definition in which the Record will be stored. Please check out the chapter
    on [Migrations](migrations.html) for an in-depth description on how migrations work in Sequent.

The nature of view state in event sourced applications is not compatible with the `ActiveRecord` migration
model, therefore it is not used. In event sourced applications the view state is **always derived**
from Events. When you want to have another view state (maybe you add a column, or group some attributes), 
you replay the affected Projectors.
{: .notice--info}

In Sequent a Projector is defined as follows:
```ruby
class UserProjector < Sequent::Projector
  manages_tables UserRecord
end
```

`Sequent::Projector` exposes the `manages_tables` method in which you state which
Records this Projector manages. There are two important things you need to know:

1. A Record can only be managed by one Projector.
  A Projector can however manage multiple Records.
2. A Projector should only access Records it manages.

A Projector is used in two different stages in your application.

1. During normal operation. This is when your application is running and Events are
  coming in. The Projector updates the Records as you specified.
2. During migrations. During a migration some Projectors are rebuilt in
  the background to build up new projections. Because of this, a Projector
  can only access Records it manages, since another Projector might not
  be finished rebuilding. In Sequent we replay on a **per aggregate**
  basis.

If you didn't set `enable_autoregistration` to `true` you will need to add your Projectors manually to your Sequent configuration in order to use them.

```ruby
  Sequent.configure do |config|
    config.event_handlers = [
      UserProjector.new
    ]
  end
```

## Creating a Record

To create a Record in Sequent, you add a code block that listens to
the appropriate Event and creates a Record in the database.

```ruby
class UserProjector < Sequent::Projector
  on UserCreated do |event|
    create_record(UserRecord, {aggregate_id: event.aggregate_id, created_at: event.created_at})
  end
end
```

A Record whose table has a `created_at` column must be created with a `created_at`, usually the
`created_at` of the Event, otherwise creating it fails with a `Sequent::Core::Persistors::MissingCreatedAtError`.
Its `updated_at` is the same unless it is given. The persistors would otherwise use the current time, so the
Record would get other timestamps when the Events are replayed. A block given to `create_record` can also set it.

Internally a Projector uses a `Sequent::Core::Persistors::Persistor` to access the database.
During normal operations this is the `ActiveRecordPersistor`. This means the above code
is eventually translated to:

```ruby
user_record = UserRecord.new(aggregate_id: event.aggregate_id, created_at: event.created_at)
user_record.save!
```

`Sequent::Projector` provides a set of methods to create/read/update/delete Records as wrapper
around `ActiveRecord`. The reason for the extra abstraction is performance during migration of Projectors.
During a [migration](migrations.html), a highly optimized Persistor - the `ReplayOptimizedPostgresPersistor` - 
is used to speed up bulk inserting. A third Persistor, the [`UnbufferedPersistor`](#unbufferedpersistor), writes
every change right away like the `ActiveRecordPersistor`, without instantiating Records.
Because of the abstraction, you need to use the provided wrapper methods.
This poses some restrictions on how you can use `ActiveRecord` functionality.
For instance you can not add `child` relations via the parent, as you might be used to in a "normal" ActiveRecord application.

```ruby
parent = ParentRecord.new
parent << ChildRecord.new
parent.save!
```

In Sequent this will **not work**. You need to persist child records the same
as you would persist the parent record.

```ruby
class UserProjector < Sequent::Projector
  on ParentCreated do |event|
    create_record(ParentRecord, {aggregate_id: event.aggregate_id, created_at: event.created_at})
    event.children.each do |child|
      create_record(
        ChildRecord,
        {parent_record_id: event.aggregate_id, child_id: child.child_id, created_at: event.created_at},
      )
    end
  end
end
```


## Updating a record

To update a Record in Sequent, use the `update_all_records` method. This method has 3 parameters:

 - the Record class
 - the where clause as a `Hash` (generally using the `aggregate_id` attribute)
 - the updates as a `Hash`

```ruby
class UserProjector < Sequent::Projector
  on UserNameSet do |event|
    update_all_records(
      UserRecord,
      event.attributes.slice(:aggregate_id), # the where clause as a hash
      event.attributes.slice(:firstname, :lastname) # the updates as a hash
    )
  end
end
```

**Tip**: You can access all `attrs` from an Event via the `attributes` method. This returns a `Hash` on
which you can call `slice`, which in turn returns a `Hash` containing the key value pairs of the
keys you requested. This is extra handy if the key names in the `attrs` are the same as the column
names in your table definition.
{: .notice--success}

A Record updated using a block (with `update_record`, `do_with_record`, `do_with_records` or
`create_or_update_record`) only gets a new `updated_at` when it is set: `update_record` sets it to the
time of the Event, and other blocks have to set it themselves. So the projected `updated_at` does not
depend on when the Events are handled, and is the same after a replay.

## Deleting a record

To delete a Record in Sequent, use the `delete_all_records` method. This method has 2 parameters:

- the Record class
- the where clause as a `Hash` (generally using the `aggregate_id` attribute)

```ruby
class UserProjector < Sequent::Projector
  on UserDeleted do |event|
    delete_all_records(
      UserRecord,
      event.attributes.slice(:aggregate_id), # the where clause as a hash
    )
  end
end
```

## Reading a record

You can also read a Record in a Projector by using the `get_record` method. 
This method has 2 parameters:

- the Record class
- the where clause as a `Hash` (generally using the `aggregate_id` attribute)

It is not a very common use case, but handy from time to time.
For instance you could update the search column for a record for easy searching.

```ruby
class UserProjector < Sequent::Projector
  on UserNameSet do |event|
    user_record = get_record!(UserRecord, event.attributes.slice(:aggregate_id))
    search_field = "#{user_record.search_field} #{event.firstname} #{event.lastname}"

    update_all_records(
      UserRecord,
      event.attributes.slice(:aggregate_id), # the where clause as a hash
      event.attributes.slice(:firstname, :lastname).merge(search_field: search_field) # the updates as a hash
    )
  end
end
```

## Read-only records

Records written outside their Projector, for instance by a CommandHandler or a Workflow, are silently
undone by the next replay, since a replay rebuilds a Projection from Events only. To prevent this,
include `Sequent::Core::ProjectionRecord` in your Record classes:

```ruby
class UserRecord < Sequent::ApplicationRecord
  include Sequent::Core::ProjectionRecord
end
```

The Records of such a class can then only be written by Projectors:

- Saving, updating or destroying a Record fails with an `ActiveRecord::ReadOnlyRecord` error.
- Deleting a Record, or writing Records without instantiating them (like `insert_all`,
  `upsert_all`, `update_all` and `delete_all`), fails with a
  `Sequent::Core::ProjectionWrites::ForbiddenError`.

Avoid callbacks that run when writing Records (like `before_save` or `after_commit`) and validations
in such a Record class. These only run when a Projector saves a Record using the
`ActiveRecordPersistor`. They do not run with the `ReplayOptimizedPostgresPersistor`, the
`UnbufferedPersistor` or the `BufferedPersistor`, so their logic belongs in the Projector, where it
runs whichever persistor is used. Callbacks that run when reading Records, like `after_find` and
`after_initialize`, are fine. A spec can check this for all Record classes of Projections using the
`have_no_write_callbacks` matcher of `Sequent::Test::ProjectionRecordHelpers`, which ignores the
callbacks ActiveRecord adds itself, for instance for associations:

```ruby
require 'sequent/test'

describe 'projection records' do
  ActiveRecord::Base.descendants.select { |record_class| record_class < Sequent::Core::ProjectionRecord }
    .each do |record_class|
      it "#{record_class} has no write callbacks" do
        expect(record_class).to have_no_write_callbacks
      end
    end
end
```

Callbacks that must be kept anyway, like callbacks added by a gem, can be allowed by their method
name, a regular expression matching it, or the class of the validator:

```ruby
expect(UserRecord).to have_no_write_callbacks(allow: [:audit_changes, /\Aaudit_/, SomeGem::SomeValidator])
```

Projectors can always write the Records they manage, whichever persistor they use, also while
the `CommandService` executes commands. Outside Projectors, writing is forbidden, unless it is allowed
using `Sequent::Core::ProjectionWrites`. Record classes that do not include
`Sequent::Core::ProjectionRecord` can be written as before.

### Specs

Specs usually set up a Projection by creating its Records directly. Allow this for every example
in your `spec_helper.rb`:

```ruby
RSpec.configure do |config|
  config.around { |example| Sequent::Core::ProjectionWrites.allow { example.run } }
end
```

Writing is forbidden again while the specs execute commands, so a CommandHandler or Workflow that
writes Records directly still fails, like it would in production.

### Writing Records outside a Projector

Sometimes Records must be written outside their Projector on purpose, for instance when deleting
all data of a customer, including the Events, or in a one-off data fix. Do this in
`Sequent::Core::ProjectionWrites.during_projection`, which also applies when using a persistor directly:

```ruby
Sequent::Core::ProjectionWrites.during_projection do
  UserRecord.where(aggregate_id: user_id).delete_all
end
```

A replay rebuilds the Records from the Events, so these changes do not survive it: the Events must
also be deleted, or skipped while replaying, otherwise the Records reappear. See [GDPR](gdpr.html)
for ways to delete the data of a customer. To keep a change after a replay, record it in an Event that
the Projector handles instead.

Writing Records using SQL directly (like `ActiveRecord::Base.connection.execute`) is not detected.

## Persistors

A Projector writes its Records through a persistor. During normal operation this is the
`ActiveRecordPersistor`, or the `BufferedPersistor` for a Projector with the `:command` or `:transaction`
lifetime, see [Buffering](event-handler-phases.html#buffering). A [replay](migrations.html) uses a new instance of the
`online_replay_persistor_class` for the initial replay, and of the `offline_replay_persistor_class`
for catching up and going live. Both are the `ActiveRecordPersistor` by default. A persistor that
batches its writes, like the `ReplayOptimizedPostgresPersistor`, writes them in `flush`.
A custom persistor implements `flush`.

Both persistors store the same timestamps. A Record created with a `created_at` and without an
`updated_at` gets the `created_at` as its `updated_at`, and a given `updated_at` is kept. When
`record_timestamps` is enabled for the Record class, timestamps that still have no value are set
to the current time, like ActiveRecord does.

The `ReplayOptimizedPostgresPersistor` keeps the Records in memory and loads them into the database
when it is flushed, using `COPY`. Values that already have the Ruby class of their column type
(integers, decimals, dates, timestamps, booleans and strings) are encoded by the C encoders of the
`pg` gem. All other values are serialized by ActiveRecord, so the stored values are the same as with
the `ActiveRecordPersistor`. A column without a value whose default the database computes (like a
serial column, including `id`, or a default of `now()`) is left out of the `COPY`, so the database
computes its value, like ActiveRecord does. Records that leave out different columns are loaded
using a `COPY` per set of columns, in a single transaction per table. A computed column that a
Projector updated to `nil` is loaded as `NULL`, like ActiveRecord updates it.

### UnbufferedPersistor

The `UnbufferedPersistor` writes every change to the database right away, like the
`ActiveRecordPersistor`. It keeps Records as structs, like the `ReplayOptimizedPostgresPersistor`,
and does not instantiate the Record class. It creates Records the same way as the
`ReplayOptimizedPostgresPersistor`. Columns without a value get the column default of the Record
class. The `created_at` is also the `updated_at`, unless an `updated_at` is given. A `nil` in a
column without a default that ActiveRecord knows gets the default of the database.

It reads and writes Records with prepared statements, with the values as binds. Statements of the
same shape, like updates of the same columns of a table, have the same SQL, so the database reuses
the prepared statement. Reading returns structs with all columns. A value assigned to a Record
keeps its Ruby class. It is cast to the column type when it is written, so the stored value is the
same as with the `ActiveRecordPersistor`. No callbacks or validations of the Record class run, the
same as in a replay with the `ReplayOptimizedPostgresPersistor`.

To use it, pass it to the `new` of the Projector:

```ruby
Sequent.configure do |config|
  config.event_handlers = [
    UserProjector.new(Sequent::Core::Persistors::UnbufferedPersistor.new),
  ]
end
```

A Projector created without a persistor, as autoregistration does, uses its `default_persistor`, see
[Buffering](event-handler-phases.html#buffering). A base class of the Projectors can override it:

```ruby
class ApplicationProjector < Sequent::Projector
  self.abstract_class = true

  def default_persistor
    Sequent::Core::Persistors::UnbufferedPersistor.new
  end
end
```

Sequent checks the persistors with the same specs. They store the same values, defaults and timestamps,
and read and update Records the same way, so one can replace another without changing the
projected data.

### BufferedPersistor

The `BufferedPersistor` keeps the changes of a Projector in a buffer and writes them when it is
flushed. It keeps Records as structs and creates them the same way as the
[`UnbufferedPersistor`](#unbufferedpersistor). It also reads and updates Records the same way, using
`StructRecordSupport`, which both include.

It executes the buffered statements in the order in which they were made, except that:

- Records of the same Record class created in a table, without another statement on that table in
  between, are inserted together, with one multi-row insert for each run of Records with the same columns.
- Updates of the same Records, with where clauses that bind the same values, are combined into one
  update. A Projector that changes one column of a Record per Event can then execute one update for
  all Events of the batch.

An update is only combined with an earlier one when it can be moved before the statements in
between, because they cannot affect each other. This is decided on the column names only, without
comparing values: an update moves before an earlier update of the same table when neither changes a
column the other uses. Statements on different tables are assumed not to affect each other. An
update with a where clause that is not a plain value, like a range, is never combined or moved.

Only the end state of the rows counts, as with the `ReplayOptimizedPostgresPersistor`, which keeps
Records in memory and only writes their final state with `COPY`. Combined and moved statements can
show a different state in between to checks across rows: unique and exclusion constraints that are
not deferred, foreign keys, triggers (a replay never fires update or delete triggers either), row
level security policies, and generated columns used in a where clause. A Projector whose tables rely
on those uses the `UnbufferedPersistor`. When a flush fails after statements were moved, its error
says so.

Reading a table with pending changes first flushes the whole buffer, in order, so the read sees the
changes, including the columns the database computes for created Records. Reading a table without
pending changes reads from the database directly. `execute_sql` also flushes the buffer before it
executes the statement.

A flush sets the primary key and the other columns that the database computes of the Records it
creates, so they can be deleted after the flush. Deleting a created Record before the flush removes
it from the buffer.

A `BufferedPersistor` is meant for one batch of Events. Create a new one, and a new Projector, for
every batch, and flush it after handling the Events, in the same transaction. Changes that are not
flushed are lost. The event publisher does this for Projectors with the `:command` or `:transaction`
lifetime, see [Buffering](event-handler-phases.html#buffering).

#### When buffering pays off

Buffering saves a round trip to the database for every statement it combines, so it pays off for
Projectors that write the same Records several times per batch, or create many Records of one table:
for example a Projector that sets one column per Event. It pays off less the more often the buffer is
flushed before a batch ends, because a Projector reads a table with pending changes or an event
handler reads its Records in between.

`benchmarks/unbuffered_persistor.rb` runs a workload shaped like a Projector: per aggregate a Record is
created, updated with `update_all_records` several times, updated once with `update_record` (read,
change and write), read back, and every tenth Record is deleted, with the statements of 100 aggregates
in one transaction. Its write-only variant leaves out the reads. One run with 5,000 aggregates, on a
development machine with PostgreSQL on the same host:

| Persistor               | Projector workload   | Write-only workload   |
|-------------------------|----------------------|-----------------------|
| `ActiveRecordPersistor` | 1193 µs/operation    | 557 µs/operation      |
| `UnbufferedPersistor`   | 534 µs/operation     | 459 µs/operation      |
| `BufferedPersistor`     | 318 µs/operation     | 155 µs/operation      |

In the Projector workload the two reads per aggregate flush the buffer twice, which leaves the
`BufferedPersistor` about 1.7 times as fast as the `UnbufferedPersistor`; without reads it is about
3 times as fast. The absolute numbers depend on the machine and vary between runs (the
`ActiveRecordPersistor` most), so compare persistors within one run:

```bash
ruby benchmarks/unbuffered_persistor.rb 5000 active_record unbuffered buffered \
  active_record_writes unbuffered_writes buffered_writes
```

## Known limitations

1. You can not use `belongs_to` in your Record classes as these will fail if a parent relation does not exist. In a
normal application flow this is not a problem, only when replaying Projections this can become a problem due to the
order in which events are replayed. The only guarantee Sequent gives is that Events are replayed in order for a single
Aggregate, but there is no guaranteed order between different Aggregates.
2. For the same reason you can not use `belongs_to` you also can't use foreign key constraints in your view schema.
Relations between Aggregates are typically enforced in the Domain, so foreign key constraints are obsolete in the view schema.
For performance reasons you can of course still add indices on your foreign key columns.

