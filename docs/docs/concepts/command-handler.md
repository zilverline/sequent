---
title: CommandHandler
---

CommandHandlers respond to certain [Commands](command.html). CommandHandlers inherit from `Sequent::CommandHandler`.
To respond to a certain [Command](command.html), a CommandHandler needs to register a block containing the corresponding action to be taken.

```ruby
class UserCommandHandler < Sequent::CommandHandler
  on CreateUser do |command|
    repository.add_aggregate(User.new(
      aggregate_id: command.aggregate_id,
      firstname: command.firstname,
      lastname: command.lastname,
    ))
  end
end
```

The `Sequent::CommandHandler` exposes two convenience methods:

1.  `repository`, a shorthand for Sequent.configuration.aggregate_repository
2.  `do_with_aggregate`, basically a shorthand for `repository.load_aggregate`

A CommandHandler can respond to multiple commands:

```ruby
class UserCommandHandler < Sequent::CommandHandler
  on CreateUser do |command|
    repository.add_aggregate(User.new(
      aggregate_id: command.aggregate_id,
      firstname: command.firstname,
      lastname: command.lastname,
    ))
  end

  on ApplyForLicense do |command|
    do_with_aggregate(command, User) do |user|
      user.apply_for_license
    end
  end
end
```

A CommandHandler can of course communicate with multiple [AggregateRoots](aggregate-root.html).

```ruby
class UserCommandHandler < Sequent::CommandHandler
  on ApplyForLicense do |command|
    do_with_aggregate(command, User) do |user|
      license_server = repository.load_aggregate(command.license_server_id, LicenseServer)
      user.apply_for_license(license_server.generate_license_id)
    end
  end
end
```

If you didn't set `enable_autoregistration` to `true` you will need to add your CommandHandler manually to your Sequent configuration in order to use them.

```ruby
  Sequent.configure do |config|
    config.command_handlers = [
      UserCommandHandler.new
    ]
  end
```

### Testing your CommandHandlers

**Tip:** If you use rspec you can test your CommandHandler easily by including the `Sequent::Test::CommandHandlerHelpers` in your rspec config.
{: .notice--success}

You can then test your CommandHandlers via the stanza:

```ruby
it 'creates a user' do
  given_command CreateUser.new(args)
  then_events UserCreated
end
```

`then_events` takes an event class, an expected event or an RSpec matcher for each stored event. An
expected event must have the same attributes as the stored one, apart from `aggregate_id`,
`sequence_number` and `created_at`, compared strictly as `==` does: a `String` for a `Date`
attribute, or a time with more digits than the `time_precision`, fails. See [Expected events in
specs](/docs/upgrade-guide.html#expected-events-in-specs).
