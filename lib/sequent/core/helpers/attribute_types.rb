# frozen_string_literal: true

require 'bigdecimal'
require 'date'
require 'time'
require_relative '../ext/ext'
require_relative '../serialization_error'
require_relative 'array_with_type'

module Sequent
  module Core
    # Passed to +Sequent::Configuration#serialization_error_handler+ when a value loaded from JSON is not the JSON
    # form of the type declared for its attribute.
    class AttributeTypeError < SerializationError
      attr_reader :class_name, :attribute_name, :value, :type

      def initialize(class_name, attribute_name, value, type)
        @class_name = class_name
        @attribute_name = attribute_name
        @value = value
        @type = type
        super(
          "#{class_name}##{attribute_name}: #{short_inspect(value)} is not a valid #{type}. " \
          "Add an upcast to #{class_name} to convert the stored value, or declare #{attribute_name} with the " \
          'type of its stored values.',
        )
      end

      private

      def short_inspect(value)
        inspected = value.inspect
        inspected.length > 100 ? "#{inspected[0, 97]}..." : inspected
      end
    end

    module Helpers
      #
      # Converts the values of attributes loaded from JSON to their declared types. A value must be the JSON form of
      # its type, see +converter_for+. Any other value is passed in an AttributeTypeError to
      # +Sequent.configuration.serialization_error_handler+. When the handler returns, the value is converted
      # leniently by the +deserialize_from_json+ of the type, as Sequent did before 9.0.
      #
      module AttributeTypes
        TYPE_ERRORS_KEY = :sequent_attribute_type_errors
        NO_TYPE_ERRORS = [].freeze

        # Yields, and returns the [object, attribute name] of every value the block passed to a serialization error
        # handler that returned. Allocates nothing when there is none.
        def self.collect_type_errors
          previous = Thread.current[TYPE_ERRORS_KEY]
          Thread.current[TYPE_ERRORS_KEY] = NO_TYPE_ERRORS
          yield
          Thread.current[TYPE_ERRORS_KEY]
        ensure
          Thread.current[TYPE_ERRORS_KEY] = previous
        end

        class Converter
          attr_reader :type

          def initialize(type)
            @type = type
          end

          def invalid(value, owner, name, index)
            attribute_name = index ? "#{name}[#{index}]" : name.to_s
            Sequent.configuration.serialization_error_handler.call(
              AttributeTypeError.new(owner.class.name, attribute_name, value, type),
            )
            type_errors = Thread.current[TYPE_ERRORS_KEY]
            Thread.current[TYPE_ERRORS_KEY] = [*type_errors, [owner, attribute_name]] if type_errors
            type.deserialize_from_json(value)
          end
        end

        class StringConverter < Converter
          def from_json(value, owner, name, index = nil)
            return value if value.is_a?(String) || value.nil?

            invalid(value, owner, name, index)
          end
        end

        class IntegerConverter < Converter
          def from_json(value, owner, name, index = nil)
            return value if value.is_a?(Integer) || value.nil?

            invalid(value, owner, name, index)
          end
        end

        class FloatConverter < Converter
          def from_json(value, owner, name, index = nil)
            return value if value.is_a?(Float) || value.nil?
            return Float(value) if value.is_a?(Integer)

            invalid(value, owner, name, index)
          end
        end

        class BigDecimalConverter < Converter
          def from_json(value, owner, name, index = nil)
            return if value.nil?

            if value.is_a?(String)
              begin
                return BigDecimal(value)
              rescue ArgumentError
                return invalid(value, owner, name, index)
              end
            end
            return BigDecimal(value) if value.is_a?(Integer)

            invalid(value, owner, name, index)
          end
        end

        class BooleanConverter < Converter
          def from_json(value, owner, name, index = nil)
            return value if value.equal?(true) || value.equal?(false) || value.nil?

            invalid(value, owner, name, index)
          end
        end

        class SymbolConverter < Converter
          def from_json(value, owner, name, index = nil)
            return if value.nil?
            return value.to_sym if value.is_a?(String) && !value.empty?

            invalid(value, owner, name, index)
          end
        end

        # For Date, DateTime and Time, which are stored in ISO 8601.
        class Iso8601Converter < Converter
          def from_json(value, owner, name, index = nil)
            return if value.nil?

            if value.is_a?(String)
              begin
                return type.iso8601(value)
              rescue ArgumentError
                # Falls through to the error handler.
              end
            end
            invalid(value, owner, name, index)
          end
        end

        class InstanceConverter < Converter
          def from_json(value, owner, name, index = nil)
            return value if value.is_a?(type) || value.nil?

            invalid(value, owner, name, index)
          end
        end

        class ArrayWithTypeConverter < Converter
          def initialize(type)
            super
            @item_converter = AttributeTypes.converter_for(type.item_type)
          end

          def from_json(value, owner, name, index = nil)
            return if value.nil?
            return invalid(value, owner, name, index) unless value.is_a?(Array)

            item_name = index ? "#{name}[#{index}]" : name
            item_converter = @item_converter
            Array.new(value.size) { |i| item_converter.from_json(value[i], owner, item_name, i) }
          end
        end

        # A class that includes AttributeSupport, whose own attributes are checked when it is deserialized.
        class AttributesConverter < Converter
          def from_json(value, owner, name, index = nil)
            return type.deserialize_from_json(value) if value.is_a?(Hash)
            return if value.nil?

            invalid(value, owner, name, index)
          end
        end

        # A type Sequent does not know, or one that deserializes itself, such as Sequent::Secret.
        class UncheckedConverter < Converter
          def from_json(value, _owner, _name, _index = nil)
            type.deserialize_from_json(value)
          end
        end

        CONVERTER_CLASSES = {
          ::String => StringConverter,
          ::Integer => IntegerConverter,
          ::Float => FloatConverter,
          ::BigDecimal => BigDecimalConverter,
          ::Boolean => BooleanConverter,
          ::Symbol => SymbolConverter,
          ::Date => Iso8601Converter,
          ::DateTime => Iso8601Converter,
          ::Time => Iso8601Converter,
          ::Array => InstanceConverter,
          ::Hash => InstanceConverter,
        }.freeze

        # Returns the converter that deserializes the JSON values of an attribute of +type+.
        def self.converter_for(type)
          converter_class = CONVERTER_CLASSES[type]
          return converter_class.new(type).freeze if converter_class
          return ArrayWithTypeConverter.new(type).freeze if type.instance_of?(ArrayWithType)
          return AttributesConverter.new(type).freeze if deserializes_attributes?(type)

          UncheckedConverter.new(type).freeze
        end

        def self.deserializes_attributes?(type)
          type.is_a?(Module) && type.include?(AttributeSupport) &&
            type.method(:deserialize_from_json).owner == AttributeSupport::ClassMethods
        end
        private_class_method :deserializes_attributes?
      end
    end
  end
end
