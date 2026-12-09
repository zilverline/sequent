# frozen_string_literal: true

require 'spec_helper'
require 'prism'

module CodebaseRules
  module StoredProcedures
    ROOT = File.expand_path('../..', __dir__)
    SQL_DIR = 'db/migrate/sequent'
    MIGRATIONS_DIR = 'db/migrate'
    STRUCTURE = 'db/structure.sql'

    # Routines a migration dropped on purpose, by name, with the reason. They are absent from db/structure.sql.
    DROPPED_ROUTINES = {}.freeze

    # Newest SQL files allowed an EXCEPTION block, by file name, with the reason.
    EXCEPTION_BLOCK_ALLOWED = {}.freeze

    SqlFile = Data.define(:path, :name, :version)
    SqlFileReference = Data.define(:migration, :name, :version, :line, :in_up)

    ROUTINE = /CREATE\s+(?:OR\s+REPLACE\s+)?(?:FUNCTION|PROCEDURE)\s+(?<schema>\w+\.)?(?<name>\w+)\s*\(/i
    SQLSTATE = /'(?<code>SQ[0-9A-Z]{3})'/
    SQLSTATE_CONSTANT = /\b(?<constant>[A-Z][A-Z0-9_]*)\s*=\s*['"](?<code>SQ[0-9A-Z]{3})['"]/

    module_function

    def read(path) = File.read(File.join(ROOT, path))

    def sql_files
      Dir[File.join(ROOT, SQL_DIR, '*.sql')].map do |absolute_path|
        path = absolute_path.delete_prefix("#{ROOT}/")
        match = File.basename(path).match(/\A(?<name>\w+?)_v(?<version>\d+(?:\.\d+)*)\.sql\z/)
        fail "#{path} is not named <name>_vNN.sql" unless match

        SqlFile.new(path:, name: match[:name], version: parse_version(match[:version]))
      end
    end

    def parse_version(version) = version.split('.').map { |segment| Integer(segment, 10) }

    def newest_sql_files
      sql_files.group_by(&:name).transform_values { |files| files.max_by(&:version) }
    end

    # The body between the dollar quotes of every function and procedure the SQL creates, by name.
    def routines(sql, schema: nil)
      sql.to_enum(:scan, ROUTINE).filter_map do
        match = Regexp.last_match
        next if schema && match[:schema] != "#{schema}."

        open = sql.match(/\$(\w*)\$/, match.end(0))
        close = sql.index(open[0], open.end(0))
        [match[:name], sql[open.end(0)...close]]
      end.to_h
    end

    def normalize(body) = body.gsub(/\s+/, ' ').strip

    def without_comments(sql) = sql.gsub(%r{/\*.*?\*/}m, '').gsub(/--[^\n]*/, '')

    def migrations
      Dir[File.join(ROOT, MIGRATIONS_DIR, '*.rb')].map { |path| path.delete_prefix("#{ROOT}/") }.sort
    end

    def sql_file_references
      migrations.flat_map do |migration|
        references = []
        find_sql_file_references(Prism.parse(read(migration)).value, migration, false, references)
        references
      end
    end

    def find_sql_file_references(node, migration, in_up, references)
      in_up ||= node.is_a?(Prism::DefNode) && node.name == :up
      if node.is_a?(Prism::CallNode) && node.name == :execute_sql_file
        name, options = node.arguments.arguments
        version = options.elements.find { |element| element.key.unescaped == 'version' }.value.value
        references << SqlFileReference.new(
          migration:,
          name: name.unescaped,
          version: [version],
          line: node.location.start_line,
          in_up:,
        )
      end
      node.compact_child_nodes.each { |child| find_sql_file_references(child, migration, in_up, references) }
    end
  end
end

RSpec.describe 'stored procedures in db/migrate/sequent' do
  rules = CodebaseRules::StoredProcedures

  it 'have their highest version in db/structure.sql' do
    structure_routines = rules.routines(rules.read(rules::STRUCTURE), schema: 'sequent_schema')

    failures = rules.newest_sql_files.values.flat_map do |file|
      rules.routines(rules.read(file.path)).filter_map do |name, body|
        next if rules::DROPPED_ROUTINES.key?(name)

        if !structure_routines.key?(name)
          "#{file.path} creates #{name}, which #{rules::STRUCTURE} does not have"
        elsif rules.normalize(structure_routines[name]) != rules.normalize(body)
          "#{name} in #{rules::STRUCTURE} differs from its highest version, #{file.path}"
        end
      end
    end

    expect(failures).to be_empty, <<~MESSAGE
      #{failures.join("\n")}
      Install the highest version in a migration and regenerate #{rules::STRUCTURE}.
    MESSAGE
  end

  it 'are each installed or reverted to by a migration' do
    referenced = rules.sql_file_references.to_set { |reference| [reference.name, reference.version] }
    unreferenced = rules.sql_files.reject { |file| referenced.include?([file.name, file.version]) }

    expect(unreferenced.map(&:path)).to be_empty, <<~MESSAGE
      No migration in #{rules::MIGRATIONS_DIR} runs these files with execute_sql_file:
      #{unreferenced.map(&:path).join("\n")}
    MESSAGE
  end

  it 'are installed at their highest version by the newest migration that installs them' do
    newest_installs = rules.sql_file_references.select(&:in_up).group_by(&:name).transform_values do |references|
      newest_migration = references.map(&:migration).max_by do |migration|
        Integer(File.basename(migration)[/\A\d+/], 10)
      end
      references.select { |reference| reference.migration == newest_migration }.last
    end

    failures = rules.newest_sql_files.filter_map do |name, file|
      install = newest_installs[name]
      if install.nil?
        "no migration installs #{file.path} in its up method"
      elsif install.version != file.version
        "#{install.migration}:#{install.line} installs #{name} version #{install.version.join('.')}, " \
          "but the highest version is #{file.path}"
      end
    end

    expect(failures).to be_empty, failures.join("\n")
  end

  it 'have no EXCEPTION block in their newest version, since it starts a subtransaction on every call' do
    failures = rules.newest_sql_files.values.filter_map do |file|
      next if rules::EXCEPTION_BLOCK_ALLOWED.key?(File.basename(file.path))

      sql = rules.without_comments(rules.read(file.path))
      "#{file.path} has an EXCEPTION block" if sql.match?(/\bEXCEPTION\s+WHEN\b/i)
    end

    expect(failures).to be_empty, <<~MESSAGE
      #{failures.join("\n")}
      Report a failure with RAISE ... USING ERRCODE and a constant in lib/ instead, see update_unique_keys.
    MESSAGE
  end

  it 'raise only the SQLSTATEs lib/ has a constant for, and lib/ has none they do not raise' do
    raised = rules.newest_sql_files.values.flat_map do |file|
      rules.without_comments(rules.read(file.path)).scan(rules::SQLSTATE).flatten.map { |code| [code, file.path] }
    end.to_h
    constants = Dir[File.join(rules::ROOT, 'lib/**/*.rb')].flat_map do |path|
      File.read(path).scan(rules::SQLSTATE_CONSTANT).map do |constant, code|
        [code, "#{constant} in #{path.delete_prefix("#{rules::ROOT}/")}"]
      end
    end.to_h

    without_constant = raised.except(*constants.keys).map { |code, path| "#{path} raises #{code}" }
    not_raised = constants.except(*raised.keys).map { |code, constant| "#{constant} is #{code}" }

    expect(without_constant).to be_empty, <<~MESSAGE
      #{without_constant.join("\n")}
      Add a constant for each SQLSTATE to lib/, so the Ruby code can tell the error apart.
    MESSAGE
    expect(not_raised).to be_empty, <<~MESSAGE
      #{not_raised.join("\n")}
      No newest version in #{rules::SQL_DIR} raises these, so the code that handles them is dead.
    MESSAGE
  end
end
