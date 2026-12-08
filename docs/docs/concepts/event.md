---
title: Event
---

An Event describes something that happened. They are named in past tense e.g. `UserCreated`.
In Sequent, Events are simple data objects with logical names describing what happened.
Events inherit from `Sequent::Event`, which adds 2 extra attributes: `aggregate_id` and `sequence_number`.
Both form the unique key of an Event. Events are stored in the [EventStore](event_store.html#event_records).

An example of an Event in Sequent:

```ruby
class UserNameSet < Sequent::Event
  attrs name: String
end
```

To declare attributes you need to use the `attrs` keyword and provide it with a list of key value pairs
containing the name and [Type](types.html) of the attribute.

It is possible to add multiple attributes to an Event:

```ruby
class UserNameSet < Sequent::Event
  attrs firstname: String, lastname: String
end
```

You can also use `attrs` multiple times:

```ruby
class UserNameSet < Sequent::Event
  attrs firstname: String
  attrs lastname: String
end
```

The `attrs` will respect inheritance hierarchies.

You can also use [ValueObject](value-object.html) in Events.

```ruby
class Name < Sequent::ValueObject
  attrs firstname: String, lastname: String
end

class UserNameSet < Sequent::Event
  attrs name: Name
end
```

Sequent provides a whole set of built-in [Types](types.html) you can use
for defining your attributes.

<div class="notice--info">
<strong>Recommendations:</strong>
  <ul>
    <li>Keep Events small.</li>
    <li>When an attribute changes, use the same event.
        This makes it easier to keep track of state changes in Projectors or Workflows.</li>
    <li>Keep events as flat as possible. Overly nested <code>ValueObject</code>s might seem to remove duplication, but is not always practical in usage.</li>
  </ul>
</div>


**Renaming Events**: When running in production and you decide to rename an Event, you **must** also
update all [EventRecords](event_store.html#event_records) for this Event's type.
{: .notice--warning}

**Renaming attributes in Events**: Since Events are stored as JSON in the EventStore, renaming
attributes in Events will break deserializing. If you want to change an attribute's name
anyway, you **must** also update all Events in your EventStore.
{: .notice--warning}

## Storing events

Events are stored as JSON, so a replay sees the values as they are deserialized: times truncated to
the `time_precision`, symbols as strings and attributes cast to their type. The event store
therefore publishes the Events as they are loaded from it, so Projectors and Workflows see the same
values when the Events are stored and when they are replayed. The AggregateRoot keeps the values it
applied.

`Sequent.now` returns the current time cut off at the `time_precision`, the way it is stored. An
Event created without a `created_at` gets it. Use it for other times you set to the current time, so
the AggregateRoot applies the same time that Projectors and a replay see:

```ruby
apply InvoicePaid, paid_at: Sequent.now
```

Set `Sequent.configuration.verify_event_serialization` in your specs to fail when an Event changes
when it is stored, other than by truncating its times, so the domain code can be fixed. In
production you can report the error without failing the command:

```ruby
config.event_serialization_error_handler = ->(error) { ErrorReporter.report(error) }
```

Storing an Event fails with an `ArgumentError`, instead of converting a value, when:

- its `created_at` is not a `Time` or `ActiveSupport::TimeWithZone`, such as a `String`, `Date` or
  `DateTime`,
- its `sequence_number` is not a positive `Integer`,
- its `aggregate_id` is not a lowercase UUID, such as one in uppercase (the test event store accepts
  any `aggregate_id`),
- its `aggregate_id` differs from that of its event stream (also in the test event store and the
  dry run).

The `events` table also has a `CHECK` constraint that refuses a `sequence_number` below 1.

PostgreSQL keeps times to the microsecond, so a `time_precision` above 6 is not supported. Setting
`Sequent.configuration.time_precision` above 6 fails, and so does storing Events while it is above
6, also when it is taken from `ActiveSupport::JSON::Encoding.time_precision`.
