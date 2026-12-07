---
title: ValueObject
---

ValueObjects are convenience objects that can be used to group certain attributes that
are always used together. ValueObjects can be nested.
A ValueObject must inherit from `Sequent::ValueObject`.

An example of a ValueObject is an address:

```ruby
class Address < Sequent::ValueObject
  attrs line_1: String, line_2: String, city: String, country_code: String
  validates_presence_of: :line_1, :city, :country_code
end
```

## Equality

`==`, `eql?` and `hash` of ValueObjects, [Events](event.html) and [Commands](command.html) are
strict. Two objects are equal when they are of the same class and their attributes are strictly
equal. The attributes are taken from the instance variables, not through the readers. Strictly
equal means:

- The values are of the same class: 1 is not 1.0, a `HashWithIndifferentAccess` is not a `Hash`,
  and a `DateTime` is only equal to a `DateTime`.
- A `Time` and an `ActiveSupport::TimeWithZone` are equal when they are the same instant at full
  precision, and so are two `DateTime`s.
- Hashes are equal when they have the same keys and their values are strictly equal, whatever the
  order of the keys. A symbol key is not a string key, and a hash with a default value or default
  proc is not equal to one without. Arrays are compared element by element.
- Other values are compared with their own `==`.

This applies to `Set`, hash keys, `uniq` and comparisons in specs. Create values of the declared
type, and define `==` on a ValueObject that needs another equality.
