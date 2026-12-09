---
title: Building a web application with Sequent
toc: true
toc_sticky: true
classes: []
---

The app we generated in [Getting Started](/docs/getting-started.html) and expanded
in [Modelling the Domain](/docs/modelling-the-domain.html) is now ready to be used by real Authors via the Web.
Sequent is not a web framework and can be used with any web framework of your choice. For this guide we
use [Sinatra](https://sinatrarb.com/).

## Installation

In your `Gemfile` add:

```ruby
gem 'sinatra'
gem 'sinatra-flash'
gem 'sinatra-contrib'
gem 'webrick'
gem 'rackup'
```

And then run `bundle install`. We will set up Sinatra to run as
a [modular application](https://github.com/sinatra/sinatra#serving-a-modular-application).

Create `app/web.rb`:

```ruby
require 'sinatra/base'
require 'sinatra/flash' # for displaying flash messages
require 'sinatra/reloader' # for hot reloading changes
require_relative '../blog'

class Web < Sinatra::Base
  enable :sessions
  register Sinatra::Flash

  configure :development do
    register Sinatra::Reloader
  end

  get '/' do
    "Welcome to Sequent!"
  end

  helpers ERB::Util
end
```

Create `config.ru`:

```ruby
require './app/web'

run Web
```

For now this is enough.

To run the application, execute on the command line:
```shell
bundle exec rackup -p 4567
```

Once WEBrick has started without errors, click:

[Open application](http://localhost:4567){: .btn .btn--info .btn--large target="_blank"}

If you see `"Welcome to Sequent!"`, we are good to go!

## Sign up as Author

For this guide we want to be able to sign up as an Author. In a later guide we will go full CRUD on the application
and actually create Posts with Authors.

_To keep focus on the usage of Sequent in a web application, this guide will not go into styling the web application._
{: .notice}

### Form

The `get '/'` method will serve a sign up/sign in form. This form ties to the `AddAuthor` command.

First we change the `get '/'` method to serve us an `erb` containing an html form, allowing us to post a form with
the `name` and `email` values that the `AddAuthor` command requires.

In `app/web.rb` change the `get '/'` to:

```ruby
get '/' do
  erb :index
end
```

Create `app/views/index.erb` with:

```erb
<html>
  <body>
    <pre><%= flash.inspect %></pre>
    <form method="post" action="/authors">
      <div>
        <label for="name">Name</label>
        <input id="name" name="name" type="text"/>
      </div>
      <div>
        <label for="email">Email</label>
        <input id="email" name="email" type="email"/>
      </div>
      <button>Create author</button>
    </form>
  </body>
</html>
```

When opening [our web application](http://localhost:4567), we see a simple form that allows us
to submit values for creating a new Author.

![signup author form]({{ site.url }}{{ site.baseurl }}/assets/images/signup_author_form.png){: .align-center width="636"}

In order to achieve the functionality of actually creating an author, we need to respond to the `post '/authors'`
method. We need to parse the post `params` and construct a `Sequent::Command` that we will pass into
the [CommandService](concepts/command-service.html).

In `app/web.rb` add:

```ruby
post '/authors' do
  author_id = Sequent.new_uuid
  command = AddAuthor.from_params(params.merge(aggregate_id: author_id))
  Sequent.command_service.execute_commands *command

  flash[:notice] = 'Account created'
  redirect "/"
end
```

{% capture calling-a-command-signature %}
Calling a command in Sequent generally follows the code signature as seen above:
1. Parse parameters to the relevant `Command`
2. Execute Command
3. Redirect (or do whatever you like)
{% endcapture %}

<div class="notice--info">
  {{ calling-a-command-signature | markdownify }}
</div>

Since we are using ActiveRecord outside Rails we need to set up connection handling ourselves.

### Booting the web application

`blog.rb` requires `config/initializers/active_record.rb`, which reads `db/database.yml` and connects
to the database of the environment in `SEQUENT_ENV`:

```ruby
ActiveRecord::Base.configurations = YAML.safe_load(ERB.new(File.read('db/database.yml')).result, aliases: true)
ActiveRecord::Tasks::DatabaseTasks.env = Sequent.env
ActiveRecord::Tasks::DatabaseTasks.db_dir = 'db'
ActiveRecord::Base.establish_connection(Sequent.env&.to_sym)
```

To set the environment before the app is loaded we add a file `boot.rb`. This will contain
all the code needed to require and boot our app. In the case that the `SEQUENT_ENV` is unset, we set it equal to
`development`, so the app connects to the development database.

Create `boot.rb`:

```ruby
ENV['SEQUENT_ENV'] ||= 'development'

require './app/web'
```

Update `config.ru` to:

```ruby
require './boot'

run Web
```

Since we are using Sinatra, we also need to give the transaction back to the pool after each request. So we need to add
an `after` block in our `app/web.rb`.

Update `app/web.rb` with:

```ruby
after do
  Sequent::ApplicationRecord.connection_handler.clear_active_connections!
end
```

If you are using the multiple db feature and have more than one role for your database, you need to clear the connection
for each role:

```ruby
after do
  Sequent::ApplicationRecord.connection_handler.all_connection_pools.map(&:role).each do |role|
    Sequent::ApplicationRecord.connection_handler.clear_active_connections!(role)
  end
end
```

Restart your web application if it's running.

### Final test

Now try filling in a name and e-mail address [in the application](http://localhost:4567),
and submit the form.

Success! It works when you see
![signup author created]({{ site.url }}{{ site.baseurl }}/assets/images/signup_author_created.png){: style="margin-top: 1em"}
{: .notice--success}

We successfully transformed an html form to a `Command` and executed it.

When the name and/or e-mail field is empty when submitting the form, you will see a `CommandNotValid` error. This is the
error Sequent raises when `Command` validations fail. You can handle these exceptions any way you like.
{: .notice}

### Inspect the events

Let's inspect the `sequent_schema` and see if the events are actually stored in the database.

1. Run:
```bash
psql blog_development
```
1. Execute the query:
```sql
select aggregate_id, sequence_number, event_type from sequent_schema.event_records order by aggregate_id, sequence_number;
```
1. This should display:
```text
                aggregate_id             | sequence_number |    event_type
--------------------------------------+-----------------+------------------
 a8b1a534-f50b-4173-a73b-5b4a8bbcdd12 |               1 | AuthorAdded
 a8b1a534-f50b-4173-a73b-5b4a8bbcdd12 |               2 | AuthorNameSet
 a8b1a534-f50b-4173-a73b-5b4a8bbcdd12 |               3 | AuthorEmailSet
(3 rows)
```
{: .no-copy}

We can see all our events are stored in the event store. The column `event_json` is left out of the query for
readability.

## Store Author records

Next we will project the Author events to records in the database. In Sequent this is done in the following steps.

### Create the `AuthorRecord`

Since we are using `ActiveRecord`, we need to create a record class corresponding to `Author` that we will call
the `AuthorRecord`.

Create `app/records/author_record.rb`:

```ruby
class AuthorRecord < Sequent::ApplicationRecord
end
```

### Create the corresponding ActiveRecord migration file

Create `db/migrate/20250819150000_create_author_records.rb`:

```ruby
class CreateAuthorRecords < ActiveRecord::Migration[8.1]
  def up
    Sequent::Support::Database.with_search_path(Sequent.configuration.view_schema_name) do
      create_table :author_records, id: :uuid, primary_key: :aggregate_id do |t|
        t.text :name
        t.text :email
      end
    end
  end

  def down
    Sequent::Support::Database.with_search_path(Sequent.configuration.view_schema_name) do
      drop_table :author_records
    end
  end
end
```

The migration defines `up` and `down` instead of `change`, because a `change` would be rolled back
outside the search path that `with_search_path` sets (see
[Migrations](concepts/migrations.html)).

### Create the [Projector](concepts/projector.html)

In order to create an `AuthorRecord` based on the events we need to create the `AuthorProjector`.

Create `app/projectors/author_projector.rb`:

```ruby
require_relative '../records/author_record'
require_relative '../../lib/author/events'

class AuthorProjector < Sequent::Projector
  manages_tables AuthorRecord

  on AuthorAdded do |event|
    create_record(
      AuthorRecord,
      aggregate_id: event.aggregate_id
    )
  end

  on AuthorNameSet do |event|
    update_all_records(
      AuthorRecord,
      { aggregate_id: event.aggregate_id },
      event.attributes.slice(:name)
    )
  end

  on AuthorEmailSet do |event|
    update_all_records(
      AuthorRecord,
      { aggregate_id: event.aggregate_id },
      event.attributes.slice(:email)
    )
  end
end
```

Ensure it's being required in `blog.rb`:

``` ruby
require_relative 'app/projectors/author_projector'
```

### Run the database migration

To migrate the database, run:

```bash
bundle exec rake sequent:db:migrate
```

To backfill the new projection using the already existing events run:


```bash
bundle exec rake sequent:projectors:replay:all
```

```text
I, [..]  INFO -- : replay state: prepared at [..], continue at xact_id: 0, projectors: AuthorProjector, PostProjector
I, [..]  INFO -- : Start replaying an estimated [..] events in 1 groups
I, [..]  INFO -- : replaying 1st group [...]
[..]
I, [..]  INFO -- : preparing replayed tables for activation
[..]
I, [..]  INFO -- : activating replayed projectors
[..]
I, [..]  INFO -- : replayed projectors are now live (previous data saved in the archive schema)
```
{: .no-copy}

See [Migrations](concepts/migrations.html) for the steps this runs.

### Inspect the events

Let's inspect the database again:

```bash
psql blog_development
```
```sql
select * from view_schema.author_records;
```
```text
             aggregate_id             | name |     email
--------------------------------------+------+----------------
 a8b1a534-f50b-4173-a73b-5b4a8bbcdd12 | ben  | ben@sequent.io
```
{: .no-copy}

We have authors in the database! This means we can also display them in our app.

## Displaying the Authors

### Author list

To show a list of authors and allow navigation inside the web app we add the following methods and views.

In `app/web.rb` add:

```ruby
get '/authors' do
  @authors = AuthorRecord.all
  erb :'authors/index'
end
```

In `app/views/index.erb` add this right after the `<body>`:

```erb
<nav style="border-bottom: 1px solid #333; padding-bottom: 1rem;">
  <a href="/authors">All authors</a>
</nav>
```

Create `app/views/authors/index.erb` with:

```erb
<html>
  <body>
    <p>
      Back to <a href="/">index</a>
    </p>
    <table class="table">
      <thead>
        <tr>
          <th>ID</th>
          <th>Name</th>
          <th>E-mail</th>
        </tr>
      </thead>
      <tbody>
        <% @authors.each do |author| %>
          <tr>
            <td>
              <a href="/authors/<%= author.aggregate_id %>"><%= h author.aggregate_id %></a>
            </td>
            <td><%= h author.name %></td>
            <td><%= h author.email %></td>
          </tr>
        <% end %>
      </tbody>
    </table>
  </body>
</html>
```

Restart your web application if it's still running to make sure any changes to `blog.rb` or the Sequent config are
propagated.

Open [your application](http://localhost:4567), click on
[All authors](http://localhost:4567/authors) and you should see all author records:

![author list]({{ site.url }}{{ site.baseurl }}/assets/images/author_list.png)

### Author details
Let's create a new view to display the details of an individual author.

In `app/web.rb` add:

```ruby
get '/authors/:author_id' do
  @author = AuthorRecord.find_by(aggregate_id: params[:author_id])
  erb :'authors/show'
end
```

Create `app/views/authors/show.erb` with:

```erb
<html>
  <body>
    <h1>Author <%= h @author.name %> </h1>
    <p>Email: <%= h @author.email %></p>
    <p>
      <a href="/authors">Show all</a>
    </p>
  </body>
</html>
```

In [your application](http://localhost:4567), click on
[All authors](http://localhost:4567/authors). You should now be able to view the details of an author
by clicking on the ID:

![author details]({{ site.url }}{{ site.baseurl }}/assets/images/author_details.png)


## Summary

In this guide we learned:

1. How to execute a Sequent command in a Sinatra web application
2. Establish a connection to a database
3. Store database records with a Projector and Migration
4. Display the database records

The full source code of the web application is available in the
[sequent-examples repository](https://github.com/zilverline/sequent-examples/tree/master/building-a-web-application).

We will continue with this web application in the
[Finishing the web application](finishing-the-web-application.html) guide.
