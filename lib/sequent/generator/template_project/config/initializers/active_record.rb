# frozen_string_literal: true

require 'erb'
require 'yaml'

ActiveRecord::Base.configurations = YAML.safe_load(ERB.new(File.read('db/database.yml')).result, aliases: true)
ActiveRecord::Tasks::DatabaseTasks.env = Sequent.env
ActiveRecord::Tasks::DatabaseTasks.db_dir = 'db'
ActiveRecord::Base.establish_connection(Sequent.env&.to_sym)
