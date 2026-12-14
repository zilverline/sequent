# frozen_string_literal: true

require 'active_record'
require_relative '../projection_writes'
require_relative 'persistor'
require_relative 'struct_record_support'
require_relative 'record_structs'
require_relative 'statements'

module Sequent
  module Core
    module Persistors
      #
      # Persistor that buffers the changes made by a projector and writes them to the database when +flush+ is called,
      # combining statements where this cannot change the outcome.
      #
      # Projectors that update a record with an event per changed attribute execute a statement per event with the
      # +ActiveRecordPersistor+. With this persistor the updates of a record are combined into a single statement.
      #
      # Reading is supported, like with the +UnbufferedPersistor+. A read of a table with pending changes first flushes
      # the whole buffer, in order, so the read sees the changes (and the database computes the columns of created
      # records); a read of a table without pending changes reads from the database directly. The changes that
      # +update_record+, +do_with_record+, +do_with_records+ and +create_or_update_record+ make to a record that was
      # read are buffered as an update by primary key, which can be combined with later updates as described below.
      # +execute_sql+ flushes the buffer before it executes the statement.
      #
      # A flush sets the primary key and the other columns that the database computes of the records it creates, like
      # the +UnbufferedPersistor+ does. Deleting a created record that is not flushed yet removes it from the buffer.
      #
      # Like the +ReplayOptimizedPostgresPersistor+, the created records are structs with all columns of the record
      # class, using the column defaults of the record class for the columns without a value, and +created_at+ as
      # +updated_at+. Like ActiveRecord, a nil in a column without a known default (like a serial primary key or a
      # default of +now()+) is left out of the insert, so the database uses its default. ActiveRecord does not know the
      # defaults of the columns of a view, so through a view a nil is the default of the table in any column.
      #
      # The statements are executed in the order in which they were made, except that:
      #
      # - Records of the same record class created in a table one after the other, with only statements for other
      #   tables in between, are inserted using a multi-row insert per consecutive records with the same columns.
      # - Updates of the same records (using an identical where clause) are combined into a single update.
      #
      # A statement is only moved before an earlier statement when the statements cannot affect each other. This is
      # decided using the column names only, so without comparing values: an update is moved before an earlier update
      # when neither one changes a column the other one uses. Statements for different tables are assumed not to
      # affect each other.
      #
      # Only the end state of the rows counts, as with the +ReplayOptimizedPostgresPersistor+, which keeps records in
      # memory and only writes their final state with +COPY+. Combined and moved statements can show a different state
      # in between to checks across rows: unique and exclusion constraints that are not deferred, foreign keys,
      # triggers (a replay never fires update or delete triggers either), row level security policies, and generated
      # columns used in a where clause. A projector whose tables rely on those uses the +UnbufferedPersistor+. When a
      # flush fails after statements were moved, its error says so.
      #
      # The statements are executed by +Statements+, as prepared statements, so no models are instantiated, and no
      # validations or callbacks are executed. An update that +Statements+ leaves to ActiveRecord, like one with a
      # range in its where clause, is never combined with another statement or moved before one.
      #
      # A BufferedPersistor is meant for a single batch of events: create a new one (and projector) for every batch, and
      # flush it after handling the events, inside the same transaction. The pending changes are lost when the buffer is
      # not flushed.
      #
      class BufferedPersistor
        include Persistor
        include StructRecordSupport

        ##
        # The number of times the buffer was flushed because a table with pending changes was read.
        attr_reader :read_flushes

        REORDERED_NOTE = 'The BufferedPersistor combined statements out of their original order. A projector whose ' \
                         'tables check across rows (constraints that are not deferred, triggers, row level security) ' \
                         'should use the UnbufferedPersistor.'
        private_constant :REORDERED_NOTE

        def initialize
          @buffer = []
          @read_flushes = 0
          @reordered = false
        end

        def create_record(record_class, values, &block)
          record = RecordStructs.create(record_class, values.symbolize_keys, &block)
          add(Statements::Insert.new(record_class, record, assign_computed: true))
          record
        end

        def create_records(record_class, array_of_value_hashes)
          records = array_of_value_hashes.map { |values| RecordStructs.create(record_class, values.symbolize_keys) }
          records.each { |record| add(Statements::Insert.new(record_class, record, assign_computed: true)) }
          nil
        end

        def update_all_records(record_class, where_clause, updates)
          add(Statements::Update.new(record_class, where_clause, updates))
          nil
        end

        def delete_all_records(record_class, where_clause)
          add(Statements::Delete.new(record_class, where_clause))
          nil
        end

        def delete_record(record_class, record)
          return if remove_pending_insert(record_class, record)

          add(Statements::Delete.new(record_class, primary_key_values(record_class, record.to_h)))
          nil
        end

        def execute_sql(statement)
          flush_for_read
          Sequent::ApplicationRecord.connection.execute(statement)
        end

        def prepare
          # noop
        end

        ##
        # Executes the buffered statements in the current transaction, or in a transaction of their own when there is
        # more than one, so either all changes are written or none. When a statement fails the buffer keeps all
        # statements. When statements were executed out of their original order, the error says so in its message.
        def flush
          ProjectionWrites.during_projection do
            if buffer.size > 1
              Sequent::ApplicationRecord.transaction { buffer.each(&:execute) }
            else
              buffer.each(&:execute)
            end
          end
          clear
        rescue StandardError => e
          raise unless @reordered

          raise e.exception("#{e.message}\n#{REORDERED_NOTE}"), cause: e.cause
        end

        ##
        # Discards the buffered statements.
        def clear
          @buffer = []
          @reordered = false
        end

        ##
        # The number of buffered statements.
        def pending_statements
          buffer.size
        end

        private

        attr_reader :buffer

        def select_records(record_class, where_clause, **)
          flush_for_read if buffer.any? { |statement| statement.table_name == record_class.table_name }
          Statements::Select.new(record_class, where_clause, **).execute
        end

        def write_update(statement)
          add(statement)
        end

        def flush_for_read
          return if buffer.empty?

          @read_flushes += 1
          flush
        end

        def add(operation)
          buffer << operation unless operation.mergeable? && merge_with_earlier(operation)
        end

        def remove_pending_insert(record_class, record)
          insert = buffer.find do |statement|
            statement.is_a?(Statements::Insert) && statement.record_class == record_class && statement.remove(record)
          end
          buffer.delete(insert) if insert&.records&.empty?
          insert
        end

        # Combines the +operation+ with an earlier operation when possible. Earlier operations are passed while the
        # +operation+ can be moved before them without changing the outcome.
        def merge_with_earlier(operation)
          buffer.reverse_each do |earlier|
            next unless earlier.table_name == operation.table_name

            if earlier.merge(operation)
              @reordered ||= !earlier.equal?(buffer.last)
              return true
            end
            return false unless operation.independent_of?(earlier)
          end
          false
        end
      end
    end
  end
end
