---
title: Event handler phases
---

The events of a command are published to the [Projectors](projector.html) and [Workflows](workflow.html)
in phases. Each event handler declares its phase, and each phase has its own way of passing the events
on: one event at a time, or all events of a command or transaction at once. This page describes the
phases, what each event handler sees of the projections, when buffered changes are written, and how
long an event handler instance lives.

## The phases

The default event publisher, `Sequent::Core::StagedEventPublisher.with_phases`, has three phases. They
run in this order for every command:

| Phase           | Event handlers                    | Handles                                                 |
|-----------------|-----------------------------------|---------------------------------------------------------|
| `bulk`          | projectors, opt-in                | all events of a command at once                         |
| `inline`        | projectors and workflows, default | each event in turn, the projectors before the workflows |
| `before_commit` | workflows, opt-in                 | all events of all commands in the transaction at once   |

An event handler declares its phase with `self.phase`:

```ruby
class PostIndexWorkflow < Sequent::Workflow
  self.phase = :before_commit

  on_batch PostAdded do |events|
    execute_commands IndexPosts.new(aggregate_ids: events.map(&:aggregate_id).uniq)
  end
end
```

Autoregistration fails on a phase the event publisher has no stage for.

### inline

The default phase. For each event of a command, the `inline` projectors handle the event first, and then
the `inline` workflows. Use it for every projector and workflow that has no reason to be elsewhere.

### bulk

For set-based projectors, which do better with all events of a command at once, for example to insert a
record for each event using a single statement with `on_batch`:

```ruby
class PostProjector < Sequent::Projector
  self.phase = :bulk
  manages_tables PostRecord

  on_batch PostAdded do |events|
    create_records(PostRecord, events.map { |event| {aggregate_id: event.aggregate_id, title: event.title} })
  end
end
```

Each `bulk` projector handles all events of the command before the next one starts, and all `bulk`
projectors are done before the `inline` phase starts. Do not use `bulk` for a workflow: it would run
before the `inline` projectors have handled the events.

### before_commit

For workflows that need the events of the whole transaction, such as a workflow that executes one
command for all aggregates changed in the transaction instead of one per event. The `before_commit`
workflows run when the `CommandService` has no more commands queued, with the events of all commands
executed so far. The commands they execute are processed next, their events go through the `bulk` and
`inline` phases, and then through `before_commit` again.

Do not use `before_commit` for a projector: the command handlers of the next commands in the
transaction read its projections.

**A workflow that needs the events of the whole command or transaction belongs in `before_commit`.** An
`inline` workflow handling an event does not know whether more events of the command or transaction
follow, so it cannot tell when it has seen all of them, also when it keeps the events it handled using
the `:transaction` lifetime.

When events are published outside the `CommandService`, for example directly in a spec, all phases
handle them right away.

## What each event handler sees

- A `bulk` projector sees the changes of the `bulk` projectors before it, for all events of the command,
  and of all earlier commands.
- An `inline` projector sees its own changes up to the event it handles, the changes of the `bulk`
  projectors for all events of the command, and the changes of all earlier commands.
- An `inline` workflow handling event *k* of a command sees the changes of every `inline` projector for
  events 1 to *k*, and not of later events. It sees the changes of the `bulk` projectors for all events
  of the command.
- The command handler of the next command, also one in the same `execute_commands` call, sees the
  changes of all projectors for all earlier commands.
- A `before_commit` workflow sees the changes of all projectors for all commands.

A projector only reads the records it manages. A projector that reads the table of another projector
does not see that projector's pending changes, see [Buffering](#buffering).

## Buffering

A projector with the `:command` or `:transaction` lifetime (see [Lifetimes](#lifetimes)) writes through a
`Sequent::Core::Persistors::BufferedPersistor` by default. It keeps the changes in memory until they are
written, and combines inserts and updates, see [BufferedPersistor](projector.html#bufferedpersistor).
Buffering pays off for projectors that write the same records several times per command; the fewer
workflows and reads of their own tables flush the buffer in between, the more. See
[When buffering pays off](projector.html#when-buffering-pays-off) for measurements.

Buffering is opt-in for `inline` projectors. Turn it on for all projectors in their base class:

```ruby
class ApplicationProjector < Sequent::Projector
  self.abstract_class = true
  self.lifetime = :command
end
```

`bulk` projectors have the `:command` lifetime, and so buffer, by default. A projector that overrides
`default_persistor`, or is created with a persistor, keeps that persistor.

### When the changes are written

The event publisher writes the pending changes of the buffered projectors:

- in the `inline` phase, right before it passes an event to the first event handler that is not a
  projector, so the workflows see the changes of the event they handle. Consecutive events that only
  projectors handle are written together;
- after the events of each command, so the next command, the `before_commit` workflows and the commit
  see all changes;
- in the `bulk` phase, after each projector has handled the events of the command.

The persistor itself writes its pending changes when the projector reads a table it has pending changes
for, and before `execute_sql`, see [BufferedPersistor](projector.html#bufferedpersistor). So a projector
always sees its own changes.

When handling the events fails, the pending changes are not written, and the transaction is rolled back.

Code outside the projector, other than the event handlers of a later phase or event, does not see the
pending changes. This includes a projector reading another projector's table, and code that reads the
records directly while the events are published.

## Lifetimes

An event handler's `lifetime` says how long an instance lives, and so how it is registered:

| Lifetime       | Instance                                                                       | Phases              | Registered as |
|----------------|--------------------------------------------------------------------------------|---------------------|---------------|
| `:singleton`   | one instance per Sequent configuration, shared by every thread and command     | all                 | an instance   |
| `:command`     | a new instance for the events of every command                                 | `inline` and `bulk` | the class     |
| `:transaction` | one instance for the events of all commands of the transaction, in every phase | all                 | the class     |

Without a `lifetime`, event handlers in the `bulk` phase have the `:command` lifetime, and all others the
`:singleton` lifetime. A lifetime that the phase does not allow, `:command` in `before_commit`, fails with
an `ArgumentError`.

An instance with the `:command` or `:transaction` lifetime can keep state in instance variables while it
handles its events, and its `BufferedPersistor` is never shared between threads or transactions. A
`:singleton` instance is shared by every thread, so it must not keep such state. Registering a projector
instance that uses a `BufferedPersistor` fails, since the event publisher only writes the changes of the
projectors it instantiates.

### The transaction lifetime

Use `:transaction` for state that is useful across the commands of a transaction, for example a
projector that caches the records it read, or an `inline` workflow that does something once per
transaction:

```ruby
class AuditWorkflow < Sequent::Workflow
  self.lifetime = :transaction

  on PostAdded do |event|
    next if @recorded

    @recorded = true
    after_commit { AuditLog.record(event.aggregate_id) }
  end
end
```

The `StagedEventPublisher` keeps the instance for the whole transaction: the `bulk`, `inline` and
`before_commit` phases of every command of the transaction use the same one. A buffered projector with
the `:transaction` lifetime still writes its changes at the same points as one with the `:command`
lifetime, since the next command reads its projections; writing them empties the buffer and keeps the
instance. The instance is discarded when the `CommandService` has handled all commands of the outermost
transaction, whether it commits or fails, so the next transaction gets a new one. Events published
outside the `CommandService` get a new instance for every publish.

**The state of a `:transaction` instance must not depend on rows that a nested transaction may roll
back**, such as one started with `requires_new: true`. The instance outlives the rollback of the nested
transaction: only the end of the outermost transaction discards it. A cache of records that a rolled
back nested transaction wrote would still hold them.

An `InlineEventPublisher` or `BulkEventPublisher` used on its own, without a `StagedEventPublisher`, does
not know the transaction, and gives a `:transaction` event handler a new instance for every batch of
events, like `:command`.

### Registration

Autoregistration registers the class for the `:command` and `:transaction` lifetimes and an instance for
`:singleton`, and fails when the configuration registers an event handler otherwise. Register them the
same way by hand:

```ruby
Sequent.configure do |config|
  config.event_handlers = [
    PostProjector,          # :command
    SendEmailWorkflow.new,  # :singleton
  ]
end
```

## on_batch

A handler declared with `on_batch` receives an array of events instead of a single event:

```ruby
on_batch PostAdded do |events|
  create_records(PostRecord, events.map { |event| {aggregate_id: event.aggregate_id} })
end
```

Consecutive events that match the handler are passed as one batch, in order with the `on` handlers of
the same event handler. How many events a batch holds depends on the phase: one in `inline`, all events
of the command in `bulk`, and all events of the transaction in `before_commit`. A replay passes the
events of each block it replays.

## Specs

A spec that creates a projector with the `:command` or `:transaction` lifetime gets a `BufferedPersistor`,
so the records are only written when the projector is flushed:

```ruby
projector = PostProjector.new
projector.handle_message(post_added)
projector.flush

expect(PostRecord.count).to eq 1
```

Or pass a persistor that writes right away:
`PostProjector.new(Sequent::Core::Persistors::ActiveRecordPersistor.new)`.
