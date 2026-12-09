# frozen_string_literal: true

require 'spec_helper'
require 'prism'

module CodebaseRules
  module EventStoreWrites
    ROOT = File.expand_path('../..', __dir__)
    RULE = 'write through a stored procedure in db/migrate/sequent/, see CODING_STYLE.md'

    # Rake tasks are one-off maintenance an operator runs by hand, which the rule allows to access the tables directly.
    EXCLUDED_DIRECTORIES = %w[lib/sequent/rake/].freeze

    ALLOWED = {
      'lib/sequent/core/snapshot_store.rb' => [
        # Older methods that predate the rule.
        'SnapshotStore#clear_aggregate_for_snapshotting',
        'SnapshotStore#clear_aggregates_for_snapshotting_with_last_event_before',
        # Only called from the sequent:snapshots:delete_outdated_snapshot_versions maintenance task.
        'SnapshotStore#delete_outdated_snapshot_versions',
      ],
      'lib/sequent/internal/partition_key_change.rb' => [
        # Predates the rule.
        'PartitionKeyChange.update_aggregate_partition_keys',
      ],
    }.freeze

    TABLES = %w[
      events
      commands
      aggregates
      aggregate_unique_keys
      snapshot_records
      aggregates_that_need_snapshots
      partition_key_changes
      aggregate_types
      event_types
      command_types
    ].freeze

    SQL_WRITE = /
      \b(?:INSERT\s+INTO|UPDATE|DELETE\s+FROM|TRUNCATE(?:\s+TABLE)?|MERGE\s+INTO)\s+
      (?:ONLY\s+)?(?:\S+\.)?"?(?:#{TABLES.join('|')})"?(?![\w.])
    /ix

    WRITE_METHODS = %i[
      create
      create!
      create_or_find_by
      create_or_find_by!
      find_or_create_by
      find_or_create_by!
      insert
      insert!
      insert_all
      insert_all!
      upsert
      upsert_all
      update
      update!
      update_all
      update_column
      update_columns
      update_counters
      touch_all
      delete
      delete_all
      delete_by
      destroy
      destroy!
      destroy_all
      destroy_by
    ].to_set.freeze

    Violation = Data.define(:path, :line, :context, :what)

    module_function

    def record_class_names
      Sequent::ApplicationRecord.descendants.filter_map do |record_class|
        next unless record_class.name

        source = Object.const_source_location(record_class.name)&.first
        next unless source&.start_with?(File.join(ROOT, 'lib/'))
        next unless TABLES.include?(record_class.table_name.to_s.split('.').last)

        record_class.name.split('::').last
      end.to_set
    end

    def lib_files
      Dir[File.join(ROOT, 'lib/**/*.rb')]
        .map { |path| path.delete_prefix("#{ROOT}/") }
        .reject { |path| EXCLUDED_DIRECTORIES.any? { |directory| path.start_with?(directory) } }
        .sort
    end

    def violations(path, source = File.read(File.join(ROOT, path)))
      finder = Finder.new(path, record_class_names)
      Prism.parse(source).value.accept(finder)
      finder.violations
    end

    class Finder < Prism::Visitor
      attr_reader :violations

      def initialize(path, record_class_names)
        super()
        @path = path
        @record_class_names = record_class_names
        @scopes = []
        @method = nil
        @singleton = false
        @violations = []
      end

      def visit_class_node(node) = in_scope(node.constant_path) { super }
      def visit_module_node(node) = in_scope(node.constant_path) { super }

      def visit_singleton_class_node(node)
        singleton = @singleton
        @singleton = true
        super
      ensure
        @singleton = singleton
      end

      def visit_def_node(node)
        method = @method
        separator = @singleton || node.receiver.is_a?(Prism::SelfNode) ? '.' : '#'
        @method = "#{@scopes.last}#{separator}#{node.name}"
        super
      ensure
        @method = method
      end

      def visit_string_node(node)
        check_sql(node.unescaped, (node.content_loc || node.location).start_line)
        super
      end

      def visit_interpolated_string_node(node)
        text = node.parts.map { |part| part.is_a?(Prism::StringNode) ? part.unescaped : '?' }.join
        check_sql(text, (node.parts.first || node).location.start_line)
        node.parts.grep_v(Prism::StringNode).each { |part| part.accept(self) }
      end

      def visit_call_node(node)
        if WRITE_METHODS.include?(node.name) && @record_class_names.include?(receiver_class_name(node.receiver))
          add(node.message_loc.start_line, "#{receiver_class_name(node.receiver)}.#{node.name}")
        end
        super
      end

      private

      def in_scope(constant_path)
        @scopes.push(constant_path.slice.split('::').last)
        yield
      ensure
        @scopes.pop
      end

      def receiver_class_name(receiver)
        receiver = receiver.receiver while receiver.is_a?(Prism::CallNode) && receiver.receiver
        case receiver
        when nil, Prism::SelfNode, Prism::CallNode then @scopes.last
        when Prism::ConstantReadNode, Prism::ConstantPathNode then receiver.slice.split('::').last
        end
      end

      def check_sql(text, first_line)
        text.to_enum(:scan, SQL_WRITE).each do
          match = Regexp.last_match
          add(first_line + text[0...match.begin(0)].count("\n"), match[0].gsub(/\s+/, ' '))
        end
      end

      def add(line, what)
        violations << Violation.new(path: @path, line:, context: @method || @scopes.last, what:)
      end
    end
  end
end

RSpec.describe 'writes to the event store tables in lib/' do
  rules = CodebaseRules::EventStoreWrites

  it 'go through stored procedures' do
    violations = rules.lib_files.flat_map { |path| rules.violations(path) }.reject do |violation|
      rules::ALLOWED.fetch(violation.path, []).include?(violation.context)
    end

    message = violations.map do |violation|
      "#{violation.path}:#{violation.line} (#{violation.context}) writes #{violation.what}: #{rules::RULE}"
    end
    expect(violations).to be_empty, message.join("\n")
  end

  it 'are only allowed for methods that still write' do
    written = rules::ALLOWED.keys.flat_map { |path| rules.violations(path).map { [path, it.context] } }
    stale = rules::ALLOWED.flat_map { |path, methods| methods.map { |method| [path, method] } } - written

    expect(stale).to be_empty, "Remove from the allow-list, these no longer write: #{stale.map(&:last).join(', ')}"
  end

  it 'are found in SQL and through the record classes' do
    source = <<~RUBY
      module Sequent
        class Example
          def write_sql
            connection.exec_update("DELETE FROM \#{schema}.events WHERE aggregate_id = $1")
          end

          def write_record
            Internal::PartitionedAggregate.where(aggregate_id:).update_all(events_partition_key: '')
          end
        end
      end
    RUBY

    expect(rules.violations('example.rb', source).map(&:to_h)).to eq(
      [
        {path: 'example.rb', line: 4, context: 'Example#write_sql', what: 'DELETE FROM ?.events'},
        {path: 'example.rb', line: 8, context: 'Example#write_record', what: 'PartitionedAggregate.update_all'},
      ],
    )
  end
end
