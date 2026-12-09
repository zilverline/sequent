---
title: AggregateEntity
---

An aggregate often consists of more than one entity. An invoice has lines, and each line has an
identity and behaviour of its own. Only the [AggregateRoot](aggregate-root.html) has an event
stream, but an entity inside the aggregate can apply its own events: the aggregate root stores them,
and routes them back to the entity when the aggregate is loaded.

Entities inherit from `Sequent::AggregateEntity` and declare the event attribute that holds their
id. The aggregate root declares the entities it is the parent of with `children`:

```ruby
class LineAdded < Sequent::Event
  attrs line_id: String, amount: Integer
end

class LineAmountChanged < Sequent::Event
  attrs line_id: String, amount: Integer
end

class LineRemoved < Sequent::Event
  attrs line_id: String
end

class Invoice < Sequent::AggregateRoot
  children :lines, 'InvoiceLine'

  def add_line(line_id, amount)
    InvoiceLine.new(self, line_id, amount)
  end

  def change_line_amount(line_id, amount)
    fetch_entity(line_id).change_amount(amount)
  end

  on LineAdded, LineAmountChanged, LineRemoved do
    @total = lines.sum(&:amount)
  end
end

class InvoiceLine < Sequent::AggregateEntity
  attr_reader :amount

  entity_id :line_id, created_by: LineAdded, removed_by: LineRemoved

  def initialize(invoice, line_id, amount)
    super(invoice, line_id)
    apply LineAdded, amount:
  end

  def change_amount(amount)
    apply LineAmountChanged, amount:
  end

  def remove
    apply LineRemoved
  end

  on LineAdded, LineAmountChanged do |event|
    @amount = event.amount
  end
end
```

`entity_id` takes:

- the event attribute that holds the id of the entity. Every event the entity applies carries it:
  `apply` in an entity fills it in.
- `created_by:`, the event that creates the entity, or a list of them.
- `removed_by:` (optional), the event that removes the entity from the aggregate, after the entity
  handled it, or a list of them.

An event creates or removes the entity when its class is in the list, not a subclass of one. An event
class can create only one entity class of an aggregate, and cannot both create and remove entities.

A list lets an aggregate change over the years. When an entity gets a new creating event, say
`LineImported` next to `LineAdded`, the old event stays in the list as long as events of it are
stored:

```ruby
entity_id :line_id, created_by: [LineAdded, LineImported], removed_by: LineRemoved
```

The aggregate root keeps all its entities by id, so **an id must be unique within the aggregate**,
also across entity classes. `entity(id)` returns the entity with that id or `nil`, and
`fetch_entity(id)` fails when there is none.

## Declaring the entities

`children :lines, 'InvoiceLine'` defines a reader `lines` for the entities of that class whose
parent is the aggregate root, as an `Entities`: `lines.fetch(id)`, `lines[id]`, `lines.ids`,
`lines.size`, and the methods of `Enumerable` over the entities, in the order in which they were
added. `child :payment_terms, 'PaymentTerms'` defines a reader for a single child, or `nil`, and
adding a second one fails.

Entities declare their own children in the same way. Together these declarations are the structure
of the aggregate: the entity classes of an aggregate root are the classes its declarations reach,
directly or through the declarations of its entities.

The class can be given as a class or as its name. A name is resolved in the namespace of the
declaring class, then in the namespaces around it. A name starting with `::` is resolved from the
top level. The names are resolved, and the declarations checked, when the aggregate root is first
used, so the classes of an aggregate can be defined in any order. `Invoice.check_entities!` checks
them right away, for example in a spec.

## Creating an entity

Like an AggregateRoot, an entity applies its creation event from `initialize`, which must call
`super(aggregate_root, id)` and apply one of its `created_by` events before any other event. `new`
returns the entity, already added to the aggregate.

When the aggregate is loaded, `initialize` does not run: its `created_by` event creates the entity
without calling it. So all state of an entity must be set by the handlers of its events, never
directly in `initialize`.

**Important**: The aggregate always loads the entity as an instance of the declared class. Creating
an instance of a subclass fails.
{: .notice--warning}

## Routing

When an event is applied or loaded, it goes to the entities before the handlers of the aggregate root
run, so the root sees the new state of the entity. An event goes to an entity class when it is one
of its `created_by` or `removed_by` events, or when the class has a handler for it, and to the entity
with the id in its `entity_id` attribute. Applying or loading an event for an entity that is not there
fails.

An entity can only apply events it handles, so every event it applies also reaches it when the
aggregate is loaded.

## Parents

An entity can have another entity of the aggregate as its parent. The parent is state of the entity
like any other: `parent :line, id: :line_id` declares that the instance variable `@line_id` holds the
id of the parent, which the handlers of its events set. It defines the readers `line` and `line_id`.
An entity without a parent belongs to the aggregate root.

```ruby
class DiscountAdded < Sequent::Event
  attrs discount_id: String, line_id: String, percentage: Integer
end

class DiscountMoved < Sequent::Event
  attrs discount_id: String, line_id: String
end

class InvoiceLine < Sequent::AggregateEntity
  children :discounts, 'Discount'
end

class Discount < Sequent::AggregateEntity
  entity_id :discount_id, created_by: DiscountAdded
  parent :line, id: :line_id

  def initialize(invoice, discount_id, line, percentage)
    super(invoice, discount_id)
    apply DiscountAdded, line_id: line.id, percentage:
  end

  def move_to(line)
    apply DiscountMoved, line_id: line.id
  end

  on DiscountAdded do |event|
    @line_id = event.line_id
    @percentage = event.percentage
  end

  on DiscountMoved do |event|
    @line_id = event.line_id
  end
end
```

`discount.line` returns the line, and `discount.parent` the line or, for an entity without a parent,
the aggregate root.

The aggregate root keeps track of the children after every event, so moving an entity is an event
that changes its parent. The events of the entity keep carrying only its own id. The parent must be
an instance of a class that declares the entity as `children` or `child`, which for an entity without
a parent is the aggregate root, and it must not be the entity or one of its children. An entity with
children cannot be removed.

## Adding and removing entities from a handler

Usually every entity is created and removed by events of its own. Sometimes one event holds the
state of several entities:

- An aggregate that existed before it had entities kept them in events of the aggregate root, like
  `LinesSet lines: [...]`.
- When two aggregates are merged, one event carries the whole state of the other.

A handler can then add and remove the entities itself with `add_entity` and `remove_entity`. Both
are available in the handlers of the aggregate root and of its entities:

```ruby
class LineValue < Sequent::ValueObject
  attrs line_id: String, amount: Integer
end

class LinesSet < Sequent::Event
  attrs lines: array(LineValue)
end

class Invoice < Sequent::AggregateRoot
  children :lines, 'InvoiceLine'

  on LinesSet do |event|
    lines.ids.each { |line_id| remove_entity(line_id) }
    event.lines.each do |line|
      add_entity(InvoiceLine, line.line_id) { @amount = line.amount }
    end
  end
end
```

`add_entity(entity_class, id)` adds an entity of that class with that id and returns it. It does
not call `new`, so `initialize` does not run. The block runs on the new entity and sets its state,
the instance variable that holds the id of its parent included. Then the entity is added to the
children of its parent, with the same checks as when its parent changes. `add_entity` fails when the
aggregate does not contain the class or already has an entity with that id.

`remove_entity(id)` removes the entity with that id and returns it. It fails when there is none,
or when the entity still has children.

Both only work while the aggregate root handles an event, when it is applied or when it is loaded,
from the start or after a snapshot. Anywhere else they fail. So the entities still follow from the
events, and loading the aggregate gives the same entities as applying the events did.

After that an entity added this way is like any other: it applies and handles its own events, its
`removed_by` events remove it, and its invariants are checked. No hooks run for `add_entity` or
`remove_entity` themselves, since they are not events.

## Invariants

An entity can override `invariants!` to raise when its state is invalid, like an
[AggregateRoot](aggregate-root.html#checking-invariants). The AggregateRepository checks the
invariants of all entities of an aggregate before those of its aggregate root, so the aggregate root
can check the rules that span several entities and rely on each entity being valid.

## Hooks around applying events

An entity can declare `before_apply`, `after_apply` and `around_apply` hooks, like an
[AggregateRoot](aggregate-root.html#hooks-around-applying-events). They run for the events the entity
applies, its `created_by` event included, inside the hooks of the aggregate root, and only when the
event is applied, not when the aggregate is loaded.

## Equality

An entity is equal to another entity of the same class with the same id in the same aggregate, also
when it is another instance, for example after the aggregate was loaded again. An aggregate root is
equal to another aggregate root of the same class with the same id. Both can be used as keys of a
`Hash`.

## Snapshots

Entities are part of the state of the aggregate root, so a [snapshot](snapshotting.html) contains
them. A change to the state of an entity changes the snapshot format just like a change to the
aggregate root does, and requires a new snapshot `version`.

## Grouping an aggregate in a module

A module named after the aggregate, in the plural, can hold its aggregate root, entities, events
and commands. The module is then the namespace of the aggregate:

```ruby
# invoices/invoice.rb
module Invoices
  class Invoice < Sequent::AggregateRoot
    children :lines, 'Line'
  end
end

# invoices/line.rb
module Invoices
  class Line < Sequent::AggregateEntity
    children :discounts, 'Discount'
  end
  private_constant :Line
end

# invoices/discount.rb
module Invoices
  class Discount < Sequent::AggregateEntity
  end
  private_constant :Discount
end

# invoices/events.rb
module Invoices
  class LineAdded < Sequent::Event
    attrs line_id: String, amount: Integer
  end
end

# invoices/commands.rb
module Invoices
  class AddLine < Sequent::Command
    attrs line_id: String, amount: Integer
  end
end
```

- The aggregate root keeps the name of the aggregate, `Invoices::Invoice`, so logs, errors and
  `load_aggregate(id, Invoices::Invoice)` name it.
- A module can be reopened in any order, so the files have no load order. They need no
  `require_relative` between them, with Zeitwerk or with a plain `Dir.glob`.
- Write `module Invoices` with the classes inside it, not `class Invoices::Line`. The short form
  leaves `Invoices` out of the lexical scope, so the classes cannot refer to each other by their
  short names.
- `children :lines, 'Line'` in `Invoices::Invoice` resolves `'Line'` to `Invoices::Line`, because a
  name is resolved in the namespaces around the declaring class.
- `private_constant :Line` stops code outside `Invoices` from referring to `Invoices::Line`: it
  raises a `NameError`. That code can still use the entities the aggregate root returns, like
  `invoice.lines`. Inside the module, `Line` works as usual: `children` finds it by name or by class,
  and snapshots contain its instances.
- Keep the events and commands public. Projectors, workflows and other code refer to them.
- The event store stores the full class names: `Invoices::Invoice` as the aggregate type and
  `Invoices::LineAdded` as the event type. Moving an existing aggregate or event into a module
  renames a stored type, and the events and aggregates already stored keep the old name.
