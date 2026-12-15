# frozen_string_literal: true

require 'active_record'
require 'concurrent/map'
require_relative 'record_structs'

module Sequent
  module Core
    module Persistors
      #
      # The statements that the persistors that keep records as structs execute to write and read records. These
      # generate their SQL, which is the same for every statement of the same shape, and execute it through ActiveRecord
      # as a prepared statement with the values as binds. Where clauses that cannot be written like that, like one with
      # a range, are left to ActiveRecord. Like +insert_all+ and +update_all+, these do not instantiate models, so no
      # validations or callbacks are executed.
      #
      module Statements
        # The most values PostgreSQL accepts as parameters of one statement.
        MAX_BIND_PARAMETERS = 65_535

        # The classes of values that are written to a column or compared with it as a bind. Other values, like a range
        # or an Arel node in a where clause, are left to ActiveRecord.
        SCALARS = [String, Symbol, Numeric, Date, Time, TrueClass, FalseClass].freeze

        # The generated SQL, so the same statement shape always has the same SQL text, which lets the database reuse
        # the prepared statement.
        SQL = Concurrent::Map.new

        # Records created in the same table. With +assign_computed+, the records get the values the database computes
        # for their primary key and other computed columns that were left to the database, like ActiveRecord sets them.
        class Insert
          attr_reader :record_class, :records

          def initialize(record_class, *records, assign_computed: false)
            @record_class = record_class
            @records = records
            @assign_computed = assign_computed
          end

          def table_name = record_class.table_name

          def mergeable? = true

          def merge(later)
            return false unless later.is_a?(Insert) && later.record_class == record_class

            records.concat(later.records)
            true
          end

          ##
          # Removes the +record+, compared by identity, and returns whether it was one of the records.
          def remove(record)
            !records.reject! { |pending| pending.equal?(record) }.nil?
          end

          # Moving past an insert of another record class on the same table would change the order of the rows.
          def independent_of?(_earlier) = false

          ##
          # Inserts the records, and returns the +ActiveRecord::Result+ with the values of the +returning+ columns, in
          # the order of the records. Columns without a value that the database can default are left out of the
          # statement, so consecutive records with different columns are inserted by separate statements, which keeps
          # their order. Separate statements are executed in a transaction, so either all records are inserted or none.
          def execute(returning: false)
            statements = statements_to_execute
            if statements.size > 1
              record_class.transaction { statements.map { |statement| insert(*statement, returning) }.last }
            elsif statements.one?
              insert(*statements.first, returning)
            end
          end

          private

          def insert(method, columns, rows, returning)
            return send(method, columns, rows.map(&:last), returning) unless @assign_computed

            computed = computed_columns(columns)
            result = send(method, columns, rows.map(&:last), computed.presence || false)
            assign(rows.map(&:first), computed, result) if computed.any?
            result
          end

          # The primary key and the other columns that the database computes, which were left out of the insert.
          def computed_columns(columns)
            record_columns = RecordStructs.record_class(record_class)
            computed = [*Array(record_class.primary_key).map(&:to_sym), *record_columns.computed_columns].uniq
            computed & (record_columns.column_names.map(&:to_sym) - columns)
          end

          def assign(records, columns, result)
            unless result.rows.size == records.size
              fail "Inserting #{records.size} records into #{table_name} returned #{result.rows.size} rows"
            end

            types = columns.map { |column| record_class.type_for_attribute(column.to_s) }
            records.zip(result.rows) do |record, values|
              columns.each_with_index { |column, index| record[column] = types[index].deserialize(values[index]) }
            end
          end

          # The inserts as [method, columns, [[record, row]]].
          def statements_to_execute
            default_columns = RecordStructs.record_class(record_class).default_columns
            rows = records.map do |record|
              row = record.to_h.reject do |column, value|
                (type = default_columns[column]) && Statements.without_value?(type, value)
              end
              [record, row]
            end
            rows.chunk_while { |(_, row), (_, next_row)| row.keys == next_row.keys }.flat_map do |group|
              columns = group.first.last.keys
              if group.size > 1 && Statements.unnestable?(record_class, columns)
                [[:insert_unnest, columns, group]]
              else
                slices(group, columns).map { |slice| [:insert_values, columns, slice] }
              end
            end
          end

          def slices(rows, columns)
            return rows.map { |row| [row] } if columns.empty?

            rows.each_slice(MAX_BIND_PARAMETERS / columns.size)
          end

          def insert_values(columns, rows, returning)
            returning = returning ? Array(returning) : []
            sql = Statements.cached(:insert, record_class, columns, rows.size, returning) do
              Statements.insert_sql(record_class, columns, rows.size, returning)
            end
            binds = rows.flat_map { |row| columns.map { |column| Statements.bind(record_class, column, row[column]) } }
            Statements.execute(record_class, sql, binds, 'Insert', prepare: rows.size == 1)
          end

          def insert_unnest(columns, rows, returning)
            returning = returning ? Array(returning) : []
            sql = Statements.cached(:insert_unnest, record_class, columns, returning) do
              Statements.unnest_sql(record_class, columns, returning)
            end
            binds = columns.map do |column|
              Statements.unnest_bind(
                record_class,
                column,
                rows.map do |row|
                  row[column]
                end,
              )
            end
            Statements.execute(record_class, sql, binds, 'Insert')
          end
        end

        class Update
          attr_reader :record_class, :where_clause, :updates, :where_columns, :update_columns, :where_values

          def initialize(record_class, where_clause, updates)
            @record_class = record_class
            @where_clause = where_clause
            @updates = updates

            return unless Statements.conditions(record_class, where_clause) && sql_updates?

            @where_clause = where_clause.stringify_keys
            @updates = updates.stringify_keys
            @where_values = Statements.database_values(record_class, Statements.conditions(record_class, @where_clause))
            @where_columns = @where_clause.keys.to_set
            @update_columns = @updates.keys.to_set
            @combinable = !@where_columns.intersect?(@update_columns)
          end

          def table_name = record_class.table_name

          def mergeable? = combinable?

          # Whether this update can be combined with other updates, or moved before them. This is only possible when
          # it is written as SQL with binds, and does not change a column of its own where clause. An update that is
          # left to ActiveRecord can use anything, so it stays where it is.
          def combinable? = @combinable || false

          def merge(later)
            return false unless combinable? && later.is_a?(Update) && later.combinable?
            return false unless later.record_class == record_class && later.where_values == where_values

            @updates = updates.merge(later.updates)
            @update_columns = @updates.keys.to_set
            true
          end

          def independent_of?(earlier)
            return false unless combinable? && earlier.is_a?(Update) && earlier.combinable?

            !update_columns.intersect?(earlier.update_columns) &&
              !update_columns.intersect?(earlier.where_columns) &&
              !earlier.update_columns.intersect?(where_columns)
          end

          def execute
            conditions = Statements.conditions(record_class, where_clause)
            return record_class.unscoped.where(where_clause).update_all(updates) unless conditions && sql_updates?

            columns = updates.keys
            sql = Statements.cached(:update, record_class, columns, Statements.shape(conditions)) do
              sets = columns.each_with_index.map do |column, index|
                "#{Statements.quote(record_class, column)} = $#{index + 1}"
              end
              "UPDATE #{record_class.quoted_table_name} SET #{sets.join(', ')}" \
                "#{Statements.where_sql(record_class, conditions, columns.size)}"
            end
            binds = updates.map { |column, value| Statements.bind(record_class, column, value) }
            binds.concat(Statements.condition_binds(record_class, conditions))
            Statements.execute(record_class, sql, binds, 'Update').affected_rows
          end

          private

          def sql_updates?
            updates.is_a?(Hash) && updates.any? &&
              updates.all? do |column, value|
                record_class.columns_hash.key?(column.to_s) && !value.is_a?(Arel::Nodes::Node) &&
                  !value.is_a?(Arel::Attributes::Attribute) && !value.is_a?(Arel::Nodes::SqlLiteral)
              end
          end
        end

        class Delete
          attr_reader :record_class, :where_clause

          def initialize(record_class, where_clause)
            @record_class = record_class
            @where_clause = where_clause
          end

          def table_name = record_class.table_name

          def mergeable? = false

          def merge(_later) = false

          # Deletes do not affect each other.
          def independent_of?(earlier) = earlier.is_a?(Delete)

          def execute
            conditions = Statements.conditions(record_class, where_clause)
            return record_class.unscoped.where(where_clause).delete_all unless conditions

            sql = Statements.cached(:delete, record_class, Statements.shape(conditions)) do
              "DELETE FROM #{record_class.quoted_table_name}#{Statements.where_sql(record_class, conditions, 0)}"
            end
            Statements.execute(record_class, sql, Statements.condition_binds(record_class, conditions), 'Delete')
              .affected_rows
          end
        end

        # Reads the records that match the where clause, ordered by primary key in +direction+ when it is given, as
        # structs with all columns.
        class Select
          attr_reader :record_class, :where_clause, :direction, :limit

          def initialize(record_class, where_clause, direction: nil, limit: nil)
            @record_class = record_class
            @where_clause = where_clause
            @direction = direction
            @limit = limit
          end

          def execute
            columns = RecordStructs.record_class(record_class)
            conditions = Statements.conditions(record_class, where_clause)
            result = conditions ? select(columns, conditions) : relation_values(columns)
            result.map { |values| columns.struct.new(*values) }
          end

          private

          def select(columns, conditions)
            shape = Statements.shape(conditions)
            sql = Statements.cached(:select, record_class, columns.column_names, shape, direction, limit) do
              sql = "SELECT #{columns.column_names.map { |name| Statements.quote(record_class, name) }.join(', ')} " \
                    "FROM #{record_class.quoted_table_name}#{Statements.where_sql(record_class, conditions, 0)}"
              sql += " ORDER BY #{order_sql}" if order_sql
              sql += " LIMIT #{Integer(limit)}" if limit
              sql
            end
            result = Statements.execute(
              record_class,
              sql,
              Statements.condition_binds(record_class, conditions),
              'Load',
            )
            rows = result.cast_values(columns.column_names.map { |name| record_class.type_for_attribute(name) })
            columns.column_names.size == 1 ? rows.map { |value| [value] } : rows
          end

          def order_sql
            primary_key = record_class.primary_key
            return unless direction && primary_key

            Array(primary_key).map do |column|
              "#{Statements.quote(record_class, column)} #{direction.to_s.upcase}"
            end.join(', ')
          end

          def relation_values(columns)
            relation = record_class.unscoped.where(where_clause)
            primary_key = record_class.primary_key
            if direction && primary_key
              relation = relation.order(Array(primary_key).to_h { |column| [column, direction] })
            end
            relation = relation.limit(limit) if limit
            rows = relation.pluck(*columns.column_names)
            columns.column_names.size == 1 ? rows.map { |value| [value] } : rows
          end
        end

        # The conditions of a where clause that can be written as SQL with binds, as [column, value, kind]; nil
        # when ActiveRecord has to handle the where clause.
        def self.conditions(record_class, where_clause)
          return unless where_clause.is_a?(Hash)

          where_clause.map do |column, value|
            name = column.to_s
            return nil unless record_class.columns_hash.key?(name)

            kind = condition_kind(array_column?(record_class, name), value) or return nil
            [name, value, kind]
          end
        end

        def self.condition_kind(array_column, value)
          case value
          when nil then :null
          when Array
            return if array_column
            return unless value.all? { |element| element.nil? || scalar?(element) }

            present = value.compact
            nil_included = present.size != value.size
            return nil_included ? :null : :none if present.empty?

            nil_included ? :any_or_null : :any
          else
            :eq if scalar?(value)
          end
        end

        def self.scalar?(value)
          SCALARS.any? { |scalar| value.is_a?(scalar) }
        end

        # The values of the conditions as they are bound, by column, to compare where clauses: values that Ruby
        # considers equal, like 1 and 1.0, can select different rows, as in a text column.
        def self.database_values(record_class, conditions)
          conditions.to_h do |name, value, kind|
            type = record_class.type_for_attribute(name)
            values = Array(value).map { |element| type.serialize(type.cast(element)) }
            [name, [kind, value.is_a?(Array) ? values : values.first]]
          end
        end

        def self.shape(conditions)
          conditions.map { |name, _value, kind| [name, kind] }
        end

        def self.where_sql(record_class, conditions, offset)
          return '' if conditions.empty?

          index = offset
          sql = conditions.map do |name, _value, kind|
            column = quote(record_class, name)
            case kind
            when :null then "#{column} IS NULL"
            when :none then 'FALSE'
            when :eq then "#{column} = $#{index += 1}"
            when :any then "#{column} = ANY($#{index += 1})"
            when :any_or_null then "(#{column} = ANY($#{index += 1}) OR #{column} IS NULL)"
            end
          end
          " WHERE #{sql.join(' AND ')}"
        end

        def self.condition_binds(record_class, conditions)
          conditions.filter_map do |name, value, kind|
            case kind
            when :eq then bind(record_class, name, value)
            when :any, :any_or_null then array_bind(record_class, name, value.compact)
            end
          end
        end

        def self.insert_sql(record_class, columns, row_count, returning)
          sql = "INSERT INTO #{record_class.quoted_table_name}"
          if columns.empty?
            sql += ' DEFAULT VALUES'
          else
            index = 0
            rows = Array.new(row_count) { "(#{Array.new(columns.size) { "$#{index += 1}" }.join(', ')})" }
            sql += " (#{columns.map { |column| quote(record_class, column) }.join(', ')}) VALUES #{rows.join(', ')}"
          end
          sql += " RETURNING #{returning.map { |column| quote(record_class, column) }.join(', ')}" if returning.any?
          sql
        end

        # Whether rows with these columns can be inserted with +unnest+, which flattens multi-dimensional arrays, so
        # not when a column is an array itself. Rows without columns are inserted with +DEFAULT VALUES+.
        def self.unnestable?(record_class, columns)
          columns.any? && columns.none? { |column| array_column?(record_class, column.to_s) }
        end

        # Whether the column is an array. The type of its attribute need not be an array type, as with +normalizes+.
        def self.array_column?(record_class, name)
          record_class.columns_hash.fetch(name).array?
        end

        # The arrays are cast to the types of the columns without their length, precision or scale: an explicit cast
        # truncates a string that is too long, where inserting it fails, as it does with the other inserts. The rows are
        # inserted in the order of the arrays, and so returned in that order.
        def self.unnest_sql(record_class, columns, returning)
          arrays = columns.each_with_index.map do |column, index|
            "$#{index + 1}::#{base_type(record_class, column)}[]"
          end
          quoted_columns = columns.map { |name| quote(record_class, name) }.join(', ')
          sql = "INSERT INTO #{record_class.quoted_table_name} (#{quoted_columns}) "
          return sql + "SELECT * FROM unnest(#{arrays.join(', ')})" if returning.empty?

          values = Array.new(columns.size) { |index| "v#{index + 1}" }.join(', ')
          sql + "SELECT #{values} FROM unnest(#{arrays.join(', ')}) WITH ORDINALITY AS input(#{values}, position) " \
                "ORDER BY position RETURNING #{returning.map { |column| quote(record_class, column) }.join(', ')}"
        end

        # The qualified name of the type of the column, without its length, precision or scale. The name that
        # +format_type+ gives without them is not that type for every column: +character+ is +character(1)+.
        def self.base_type(record_class, column)
          oid = Integer(record_class.columns_hash.fetch(column.to_s).sql_type_metadata.oid)
          record_class.connection.select_value(<<~SQL, 'SCHEMA')
            SELECT format('%I.%I', nspname, typname) FROM pg_type JOIN pg_namespace ON pg_namespace.oid = typnamespace
             WHERE pg_type.oid = #{oid}
          SQL
        end

        # The bind with the +values+ of a column, one for every row. A JSON value that is an array would be read as
        # a dimension of the bind, so JSON values are serialized first and bound as text, which the cast in the SQL
        # reads as JSON.
        def self.unnest_bind(record_class, column, values)
          name = column.to_s
          type = record_class.type_for_attribute(name)
          return array_bind(record_class, name, values) unless %i[json jsonb].include?(type.type)

          texts = ActiveModel::Type::String.new
          array_type = ActiveRecord::ConnectionAdapters::PostgreSQL::OID::Array.new(texts)
          ActiveRecord::Relation::QueryAttribute.new(name, values.map { |value| type.serialize(value) }, array_type)
        end

        def self.quote(record_class, column)
          record_class.connection.quote_column_name(column)
        end

        def self.bind(record_class, column, value)
          name = column.to_s
          ActiveRecord::Relation::QueryAttribute.new(name, value, record_class.type_for_attribute(name))
        end

        def self.array_bind(record_class, column, values)
          name = column.to_s
          type = ActiveRecord::ConnectionAdapters::PostgreSQL::OID::Array.new(record_class.type_for_attribute(name))
          ActiveRecord::Relation::QueryAttribute.new(name, values, type)
        end

        # The table name is part of the key, since it changes for the same record class, as during a view schema
        # migration.
        def self.cached(name, record_class, *key, &)
          SQL.compute_if_absent([name, record_class, record_class.quoted_table_name, *key], &)
        end

        # Executes the +sql+ with the +binds+ through ActiveRecord, which prepares it when +prepare+ is true and
        # clears the query cache.
        def self.execute(record_class, sql, binds, name, prepare: true)
          log_name = "#{record_class.name || record_class.table_name} #{name}"
          record_class.connection.exec_query(sql, log_name, binds, prepare:)
        end

        # Whether the +value+ is nil after casting it to +type+, like an empty string in an integer column. Only strings
        # are cast, since values of other classes are not cast to nil.
        def self.without_value?(type, value)
          value.nil? || (value.is_a?(String) && type.serialize(value).nil?)
        end
      end
    end
  end
end
