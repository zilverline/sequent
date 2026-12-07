# frozen_string_literal: true

require 'active_support'
require_relative '../ext/ext'
require_relative 'array_with_type'
require_relative 'attribute_types'
require_relative 'default_validators'
require_relative 'type_conversion_support'
require_relative 'date_time_validator'
require_relative 'time_validator'
require_relative 'association_validator'

module Sequent
  module Core
    module Helpers
      # Provides functionality for defining attributes with their types.
      #
      # Since our Commands and ValueObjects are not backed by a database like e.g. Rails
      # we can not infer their types. We need the types to be able to parse from and to json.
      # You typically do not need to include this module in your classes. If you extend from
      # Sequent::ValueObject, Sequent::Event or Sequent::Command you will
      # get this functionality for free.
      #
      # Example:
      #
      #   attrs name: String, age: Integer, born: Date
      #
      # Currently Sequent supports the following types:
      #
      # - String
      # - Integer
      # - Boolean
      # - Date
      # - DateTime
      # - Subclasses of Sequent::ValueObject
      # - Lists defined as `array(String)`
      # - BigDecimal
      # - Sequent::Secret
      #
      module AttributeSupport
        class UnknownAttributeError < StandardError; end

        # module containing class methods to be added
        module ClassMethods
          attr_reader :types

          # Called when this module is included or when a class which includes this module is inherited from.
          #
          # All declared attrs are merged into @types in order to prevent superfluous calculation of types in a class
          # hierarchy.
          def initialize_types
            @types = inherited_types
            @attribute_ivars = nil
          end

          def attrs(args)
            validate_attrs!(args)

            @types.merge!(args)
            @attribute_ivars = nil
            associations = []
            args.each do |attribute, type|
              attr_accessor attribute

              if include?(Sequent::Core::Helpers::TypeConversionSupport)
                Sequent::Core::Helpers::DefaultValidators.for(type).add_validations_for(self, attribute)
              end

              is_array = type.instance_of?(Sequent::Core::Helpers::ArrayWithType)
              needs_validation = !is_array && include?(ActiveModel::Validations) &&
                                 type.include?(Sequent::Core::Helpers::AttributeSupport)

              associations << attribute if is_array || needs_validation
            end

            if include?(ActiveModel::Validations) && associations.present?
              validates_with Sequent::Core::Helpers::AssociationValidator, associations: associations
            end
            define_attribute_setters
          end

          #
          # Allows you to define something is an array of a type
          # Example:
          #
          #   attrs trainees: array(Person)
          #
          def array(type)
            ArrayWithType.new(type)
          end

          def attribute_ivars
            @attribute_ivars ||= types.keys.map { |name| :"@#{name}" }.freeze
          end

          def deserialize_from_json(args)
            unless args.nil?
              obj = allocate

              upcast!(args)

              obj.update_all_attributes_from_json(args)
              obj
            end
          end

          def upcast(&block)
            @upcasters ||= []
            @upcasters.push(block)
          end

          private

          # Generated from the attribute names, since direct assignments are much faster than instance_variable_set;
          # the converters of the types come from a constant, so the names of the types need not be valid Ruby.
          def define_attribute_setters
            remove_const(:SEQUENT_ATTRIBUTE_CONVERTERS) if const_defined?(:SEQUENT_ATTRIBUTE_CONVERTERS, false)
            converters = @types.values.map { |type| AttributeTypes.converter_for(type) }
            const_set(:SEQUENT_ATTRIBUTE_CONVERTERS, converters.freeze)
            private_constant :SEQUENT_ATTRIBUTE_CONVERTERS

            attributes = @types.keys.map(&:to_sym)

            class_eval <<~RUBY, __FILE__, __LINE__ + 1
              def update_all_attributes(attrs)
                super if defined?(super)
                check_attribute_keys(attrs)
                #{attributes.map { |attribute| "@#{attribute} = attrs[#{attribute.inspect}]" }.join("\n")}
                self
              end

              def update_all_attributes_from_json(attrs)
                super if defined?(super)
                #{attributes.each_with_index.map do |attribute, index|
                  "@#{attribute} = SEQUENT_ATTRIBUTE_CONVERTERS[#{index}]" \
                    ".from_json(attrs[#{attribute.to_s.inspect}], self, #{attribute.inspect})"
                end.join("\n")}
              end
            RUBY
          end

          def inherited_types
            merged_types = is_a?(Class) && superclass.respond_to?(:types) ? superclass.types.dup : {}

            included_modules
              .select { |m| m.include? Sequent::Core::Helpers::AttributeSupport }
              .reduce(merged_types) do |memo, mod|
                memo.merge(mod.types)
              end
          end

          def upcast!(hash)
            return if @upcasters.nil?

            @upcasters.each do |upcaster|
              upcaster.call(hash)
            end
          end

          def validate_attrs!(args)
            duplicate_attrs = types.keys & args.keys

            fail ArgumentError, "Attributes already defined: #{duplicate_attrs.join(', ')}" if duplicate_attrs.any?
          end

          def inherited(subclass)
            super

            subclass.initialize_types
          end
        end

        # extend host class with class methods when we're included
        def self.included(host_class)
          host_class.extend(ClassMethods)
          host_class.initialize_types
        end

        def attributes
          hash = HashWithIndifferentAccess.new
          self.class.types.each_key do |name|
            value = instance_variable_get("@#{name}")
            hash[name] = if value.respond_to?(:attributes)
                           value.attributes
                         else
                           value
                         end
          end
          hash
        end

        def as_json(opts = {})
          hash = HashWithIndifferentAccess.new
          self.class.types.each_key do |name|
            hash[name] = value_as_json(instance_variable_get("@#{name}"), opts)
          end
          hash
        end

        def update(changes)
          self.class.new(attributes.merge(changes))
        end

        def validation_errors(prefix = nil)
          result = errors.to_hash
          self.class.types.each do |field|
            value = instance_variable_get("@#{field[0]}")
            if value.respond_to? :validation_errors
              value.validation_errors.each { |k, v| result["#{field[0]}_#{k}".to_sym] = v }
            elsif field[1].instance_of?(ArrayWithType) && value.present?
              value
                .select { |val| val.respond_to?(:validation_errors) }
                .each_with_index do |val, index|
                  val.validation_errors.each do |k, v|
                    result["#{field[0]}_#{index}_#{k}".to_sym] = v
                  end
                end
            end
          end
          prefix ? HashWithIndifferentAccess[result.map { |k, v| ["#{prefix}_#{k}", v] }] : result
        end

        def ensure_known_attributes(attrs)
          unknowns = attrs.keys.map(&:to_s) - self.class.types.keys.map(&:to_s)
          if unknowns.any?
            fail UnknownAttributeError, "#{self.class.name} does not specify attrs: #{unknowns.join(', ')}"
          end
        end

        private

        def check_attribute_keys(attrs)
          types = self.class.types
          attrs.each_key do |key|
            next if types.key?(key)

            check_unexpected_attribute_keys(attrs)
            break
          end
        end

        def check_unexpected_attribute_keys(attrs)
          ensure_known_attributes(attrs)

          # The setters read symbol keys, so a value under a string key is lost unless the hash, like a
          # HashWithIndifferentAccess, returns it for the symbol as well.
          string_keys = attrs.keys.select { |key| key.is_a?(String) && !attrs[key.to_sym].equal?(attrs[key]) }
          return if string_keys.empty?

          fail ArgumentError,
               "#{self.class.name} must be given symbol keys, got string keys: #{string_keys.join(', ')}. " \
               'Use deserialize_from_json to create it from parsed JSON.'
        end

        def value_as_json(value, opts)
          case value
          when String, Integer, NilClass, TrueClass, FalseClass then value
          when Array then value.map { |v| value_as_json(v, opts) }
          when Hash then value.to_h { |k, v| [k.to_s, value_as_json(v, opts)] }
          when DateTime then value.xmlschema(Sequent.configuration.time_precision)
          else
            # Not a `when Time`: ActiveSupport defines `Time.===` in Ruby, which makes it several times slower.
            if value.is_a?(Time)
              value.xmlschema(Sequent.configuration.time_precision)
            elsif value.respond_to?(:as_json)
              value.as_json(opts)
            else
              value
            end
          end
        end
      end
    end
  end
end
