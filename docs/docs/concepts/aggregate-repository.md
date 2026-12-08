---
title: AggregateRepository
---

The AggregateRepository is the interface for accessing Aggregates in the EventStore.

The AggregateRepository is typically used in [CommandHandlers](command-handler.html) to load and add [AggregateRoots](aggregate-root.html).

The AggregateRepository uses the Unit-Of-Work and Identity-Map patterns
to ensure each AggregateRoot is only loaded once per transaction,
and that you always get the same AggregateRoot instance back.

The AggregateRepository keeps track of the Unit-Of-Work per thread,
so can be shared between threads.

This also means that if you load an AggregateRoot in two different
threads it will be two copies of the same AggregateRoot. **Any changes
made to the AggregateRoot will not be synchronized between the threads**.
When both threads make changes to the AggregateRoot, upon commit one
of the threads will "win". The other thread will fail with a `Sequent::Core::EventStore::OptimisticLockingError`. 

When you use the `AggregateRepository` outside a CommandHandler
and therefore outside of the scope of the [CommandService](command-service.html), you need to manage
the state yourself.
{: .notice--danger}

You can access the AggregateRepository via `Sequent.aggregate_repository`

The public API of AggregateRepository:

## Adding an AggregateRoot

```ruby
Sequent.aggregate_repository.add_aggregate(..)
```

This adds the AggregateRoot in the AggregateRepository. If you
use the AggregateRepository outside a CommandHandler you need
to ensure the Unit-Of-Work is cleaned using `clear` or `clear!` (See section *Advanced usage outside the CommandService transaction* below).

## Loading AggregateRoots

```ruby
# load single AggregateRoot by id and type
Sequent.aggregate_repository.load_aggregate('23456', Invoice)

# or multiple in single call
Sequent.aggregate_repository.load_aggregates(['65432', '23456'], Invoice)

# load single AggregateRoot up until a moment in time, skipping possible 
# snapshotevents
Sequent.aggregate_repository.load_aggregate_for_snapshotting('12345', Invoice, load_until: '2022-02-14 13:20:48')
```

The second parameter, the type of AggregateRoot, is optional. If given,
it will fail if the type of the loaded AggregateRoot differs.

The third parameter, the load_until parameter, is also optional and only available
for the load_aggregate_for_snapshotting method. If given it will
load the AggregateRoot up until that moment in time.

The AggregateRepository calls `invariants!` on each AggregateRoot it loads from the event store,
see [Checking invariants](aggregate-root.html#checking-invariants).

`find_aggregate` loads an AggregateRoot like `load_aggregate`, but returns `nil` when it does not
exist:

```ruby
Sequent.aggregate_repository.find_aggregate('23456', Invoice)
```

## Finding aggregates by unique key

An AggregateRoot can declare unique keys with `unique_key` (see [Modelling the
domain](/docs/modelling-the-domain.html)). `find_aggregate_by_unique_key` loads the AggregateRoot
with a key in a scope, or returns `nil`:

```ruby
Sequent.aggregate_repository.find_aggregate_by_unique_key(:author_email, {email: 'ben@sequent.io'}, Author)
```

`find_aggregates_by_unique_key_containing(scope, partial_key, clazz = nil)` loads every
AggregateRoot whose unique key in `scope` contains `partial_key`, using PostgreSQL's jsonb `@>`
operator: a key `{employee_id: 'e1', period: '2024-01'}` is found by `{employee_id: 'e1'}`. An
optional block receives each matching key, parsed from JSON with symbolized names, and decides
which AggregateRoots are loaded, for conditions a containment check cannot express:

```ruby
Sequent.aggregate_repository.find_aggregates_by_unique_key_containing(:employee_period, {employee_id: 'e1'}) do |key|
  key[:period] <= '2024-06'
end
```

It returns the AggregateRoots in no particular order, or an empty array when none match. A GIN
index on the scope and key of the `aggregate_unique_keys` table makes the lookup efficient.

Both methods match the AggregateRoots already in the repository on their current unique keys. So
an AggregateRoot that is added but not yet committed is found, and one whose key changed since it
was loaded is only found by its new key. When `clazz` is given and an AggregateRoot found is of
another type, a `TypeError` is raised.

## A unique key held by another aggregate

Committing an AggregateRoot whose unique key another AggregateRoot already holds fails with a
`Sequent::Core::AggregateKeyNotUniqueError`, and none of the events are stored. Its readers say
which key could not be claimed and by whom:

- `aggregate_type` and `aggregate_id`: the AggregateRoot that could not claim the key.
- `scope` and `key`: the key, with symbolized names, as `unique_key` declares it.
- `existing_aggregate_id`: the AggregateRoot that holds the key. It is `nil` when the holder
  committed a change that removed the key while the commit was being stored: the key was still taken
  when the commit tried to claim it, and no longer by the time Sequent looked up its holder. Retrying
  the command can then succeed.

A key that moves from one AggregateRoot to another stored in the same commit is not a conflict.

Under the `REPEATABLE READ` and `SERIALIZABLE` isolation levels, a key claimed by a transaction
that committed after yours started fails with an `ActiveRecord::SerializationFailure` instead.
Retrying the transaction raises the `AggregateKeyNotUniqueError`.

## Changing the unique keys of an aggregate

The unique keys of an AggregateRoot are stored when its events are committed. After adding or
changing a `unique_key`, store the keys of the existing AggregateRoots with:

```sh
$ bundle exec rake sequent:migrate:unique_keys[Author,100]
```

The task loads the AggregateRoots of the given type, or of every type, in groups of the given size,
and stores their unique keys. It runs while the application keeps storing events: when an
AggregateRoot gets new events after the task loaded it, storing its keys fails with an
`OptimisticLockingError` instead of storing the keys of the older version, and the task loads the
group again, at most three times.

To store the keys from your own code, for instance from a background job, load the AggregateRoots
and pass them to `update_unique_keys`:

```ruby
authors = Sequent.aggregate_repository.load_aggregates(author_ids, Author)
Sequent.aggregate_repository.update_unique_keys(authors)
```

It checks each AggregateRoot against its `stored_sequence_number`, the sequence number of its last
event in the event store when it was loaded or committed, and fails with an `OptimisticLockingError`
when it got events since. Retry with freshly loaded AggregateRoots. It refuses AggregateRoots with
uncommitted events, whose keys would not match what is stored.

## Check if AggregateRoots exists

```ruby

# Will fail with AggregateNotFound if not found
Sequent.aggregate_repository.ensure_exists(aggregate_id, clazz)

# Returns true or false
Sequent.aggregate_repository.contains_aggregate?(aggregate_id)

```

`contains_aggregate?` is also true for an AggregateRoot that is added to the repository but not yet
committed. The event store's `stream_exists?` and `events_exists?` are only true when the stream
has events.

## Advanced usage outside the CommandService transaction

In some use cases you might want to read the AggregateRoots outside the transaction started by the CommandService. 
Valid use cases are for instance background [Workflows](workflow.html). When accessing the AggregateRepository in this case, you need to
manually clear the AggregateRepository, otherwise it will keep all the loaded
AggregateRoots in memory.

```ruby
# This will remove all loaded AggregateRoots from the Unit-of-Work cache
Sequent.aggregate_repository.clear

# Idem, but will fail if there are uncommitted events for an AggregateRoot
Sequent.aggregate_repository.clear!
```
