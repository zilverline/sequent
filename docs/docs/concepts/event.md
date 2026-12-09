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
the `time_precision`, symbols as strings and hashes with string keys. The event store
therefore publishes the Events as they are loaded from it, so Projectors and Workflows see the same
values when the Events are stored and when they are replayed. The AggregateRoot keeps the values it
applied.

`Sequent.now` returns the current time cut off at the `time_precision`, the way it is stored. An
Event created without a `created_at` gets it. Use it for other times you set to the current time, so
the AggregateRoot applies the same time that Projectors and a replay see:

```ruby
apply InvoicePaid, paid_at: Sequent.now
```

Storing an Event compares it with the Event as it is loaded. When it changes other than by truncating
its times, such as a `Symbol` in a `String` attribute, a `Sequent::Core::EventSerializationError`
listing the differences is passed to the [serialization error handler](#serialization-errors), which
raises it by default and so fails the command. Fix the domain code to apply the values it stores.

Storing an Event fails with an `ArgumentError`, instead of converting a value, when:

- its `created_at` is not a `Time` or `ActiveSupport::TimeWithZone`, such as a `String`, `Date` or
  `DateTime`,
- its `sequence_number` is not a positive `Integer`,
- its `aggregate_id` is not a lowercase UUID, such as one in uppercase (the test event store accepts
  any `aggregate_id`),
- its `aggregate_id` differs from that of its event stream (also in the test event store and the
  dry run).

The `events` table also has a `CHECK` constraint that refuses a `sequence_number` below 1.

Storing an Event loads it once, so a value that is not the JSON form of its type, such as an `Integer`
in a `String` attribute, fails when it is stored as well (see [Loading events](#loading-events)).

PostgreSQL keeps times to the microsecond, so a `time_precision` above 6 is not supported. Setting
`Sequent.configuration.time_precision` above 6 fails, and so does storing Events while it is above
6, also when it is taken from `ActiveSupport::JSON::Encoding.time_precision`.

## Loading events

Loading an Event, Command or [ValueObject](value-object.html) from JSON accepts only the JSON form of
the type of each attribute. `nil` is accepted for every type and stays `nil`.

| Type                         | Accepted JSON value                                                     |
|------------------------------|-------------------------------------------------------------------------|
| `String`                     | a string                                                                |
| `Integer`                    | an integer                                                              |
| `Float`                      | a number                                                                |
| `BigDecimal`                 | a string that `BigDecimal()` parses, or an integer                      |
| `Boolean`                    | `true` or `false`                                                       |
| `Symbol`                     | a string that is not empty                                              |
| `Date`, `DateTime`, `Time`   | an ISO 8601 string, read with `Date.iso8601`, `DateTime.iso8601` or `Time.iso8601` |
| `Array`, `Hash`              | an array, an object                                                     |
| `array(type)`                | an array whose items are accepted for `type`                            |
| a `ValueObject`              | an object, whose attributes follow the same rules                       |

Other types, such as `Sequent::Secret` or a class with its own `deserialize_from_json`, deserialize the
value themselves.

Any other value, such as `"7"` or `""` for an `Integer`, `"true"` for a `Boolean` or `12` for a
`String`, is passed in a `Sequent::Core::AttributeTypeError` to the [serialization error
handler](#serialization-errors). The error names the class, the attribute (with the index of an item
of an `array(type)`, such as `lines[2]`), the value and the type. The default handler raises it.

To load a stored value that is not the JSON form of its type, convert it with an
[upcast](advanced.html#upcasting) on the class the error names:

```ruby
class InvoiceSent < Sequent::Event
  attrs amount: Integer

  upcast do |hash|
    hash['amount'] = Integer(hash['amount'], 10) if hash['amount'].is_a?(String)
  end
end
```

When the stored values are right and the declared type is not, for instance an id that an external
system sends as a number while the attribute is declared `String`, declare the attribute with the type
of its stored values instead, here `Integer`. New events then store that type too, so the code that
receives the attribute, expected events in specs and snapshots that hold it follow the new type. Use an
upcast when the declared type is right and only some values were stored wrongly, and for the values
that still have another type when the stored values are mixed.

## Serialization errors

Both errors, the `EventSerializationError` of [storing an Event](#storing-events) and the
`AttributeTypeError` of [loading one](#loading-events), are passed to the `serialization_error_handler`
of the [configuration](configuration.html). Both are a `Sequent::Core::SerializationError`. The default
handler raises the error. A handler that returns, for instance one that reports the error in
production, lets Sequent continue: an Event that changes is stored anyway, and a value that is not the
JSON form of its type is converted leniently, as Sequent 8 did (`"7x"` becomes `7`, `""` becomes `nil`
and a time that is not ISO 8601 is parsed in the local time zone).

```ruby
config.serialization_error_handler = ->(error) { ErrorReporter.report(error) }
```

A handler can tell the errors apart by their class, for instance to raise an `EventSerializationError`
and only report an `AttributeTypeError`.

When an Event applied with a value of the wrong type, such as `"4"` for an `Integer`, is stored, the
handler gets the `AttributeTypeError` for it, and the `EventSerializationError` leaves that attribute
out, so one mistake is reported once.
