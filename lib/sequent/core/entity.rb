# frozen_string_literal: true

require_relative 'helpers/message_handler'
require_relative 'helpers/autoset_attributes'
require_relative 'helpers/apply_if_changed'
require_relative 'helpers/apply_hooks'

module Sequent
  module Core
    ##
    # A read-only view of entities, keyed by id.
    class Entities
      include Enumerable

      def initialize(entities)
        @entities = entities
      end

      def [](id)
        @entities[id]
      end

      def fetch(id, ...)
        @entities.fetch(id, ...)
      end

      def key?(id)
        @entities.key?(id)
      end

      def ids
        @entities.keys
      end

      def each(&block)
        return enum_for(:each) unless block

        @entities.each_value(&block)
        self
      end

      def size
        @entities.size
      end

      def empty?
        @entities.empty?
      end
    end

    ##
    # Declares the entities an aggregate root or entity is the parent of, and defines a reader for
    # them:
    #
    #   class InvoiceLine < Sequent::AggregateEntity
    #     children :discounts, 'Discount'
    #     child :delivery_address, 'DeliveryAddress'
    #   end
    #
    # +children+ returns an Entities, +child+ the single child or nil. The class can be given as a
    # class or as its name, which is resolved on first use in the namespace of the declaring class and
    # the namespaces around it, so the classes of an aggregate can be defined in any order.
    #
    # The children of the aggregate root are the entities without a parent. Together the declarations
    # define which entities an aggregate root contains, and which parents they can have.
    #
    module EntityChildren
      class ChildDeclaration
        attr_reader :name, :declarer

        def initialize(name, reference, single, declarer)
          @name = name
          @reference = reference
          @single = single
          @declarer = declarer
        end

        def single?
          @single
        end

        def entity_class
          @entity_class ||= resolve
        end

        private

        def resolve
          entity_class = @reference.is_a?(Class) ? @reference : resolve_name(@reference.to_s)
          fail "#{declarer} declares #{name} as #{@reference}, which is not defined" if entity_class.nil?
          unless entity_class.is_a?(Class) && entity_class < AggregateEntity
            fail "#{declarer} declares #{name} as #{entity_class}, which is not a Sequent::Core::AggregateEntity"
          end

          entity_class
        end

        def resolve_name(name)
          first, *rest = name.delete_prefix('::').split('::')
          scope = scopes(name).find { |namespace| namespace.const_defined?(first, false) }
          return nil if scope.nil?

          rest.reduce(scope.const_get(first, false)) do |namespace, part|
            return nil unless namespace.is_a?(Module) && namespace.const_defined?(part, false)

            namespace.const_get(part, false)
          end
        end

        def scopes(name)
          return [Object] if name.start_with?('::') || declarer.name.nil?

          parts = declarer.name.split('::')
          parts.size.downto(1).map { |size| Object.const_get(parts.take(size).join('::')) } + [Object]
        end
      end

      module ClassMethods
        def children(name, entity_class)
          declare_child(name, entity_class, single: false)
        end

        def child(name, entity_class)
          declare_child(name, entity_class, single: true)
        end

        private

        def declare_child(name, reference, single:)
          unless reference.is_a?(Class) || reference.is_a?(String) || reference.is_a?(Symbol)
            fail ArgumentError, "#{reference} is not a class or the name of a class"
          end
          fail ArgumentError, "#{self} already defines #{name}" if method_defined?(name)

          declaration = ChildDeclaration.new(name, reference, single, self)
          self.child_declarations = [*child_declarations, declaration].freeze

          define_method(name) do
            children = aggregate_root.__send__(:children_of, children_key, declaration.entity_class)
            single ? children.each_value.first : Entities.new(children)
          end
        end
      end

      def self.included(host_class)
        host_class.extend(ClassMethods)

        host_class.class_attribute :child_declarations,
                                   default: [].freeze,
                                   instance_reader: false,
                                   instance_writer: false
      end
    end

    ##
    # What an AggregateRoot and an AggregateEntity have in common: both are entities of an aggregate,
    # which apply and handle events, have children and an identity. The aggregate root is the entity
    # whose identity is unique across all aggregates; the identity of an AggregateEntity is unique
    # within its aggregate.
    #
    # Two entities are equal when they are of the same class and have the same identity, also when
    # they are different instances, for example after loading the aggregate again.
    #
    # The +before_apply+, +after_apply+ and +around_apply+ hooks of Helpers::ApplyHooks run for the
    # events an entity applies, inside the hooks of the aggregate root.
    #
    module Entity
      def self.included(host_class)
        host_class.include Helpers::MessageHandler
        host_class.include Helpers::AutosetAttributes
        host_class.include Helpers::ApplyIfChanged
        host_class.include Helpers::ApplyHooks
        host_class.include EntityChildren
      end

      # Override to raise when the state of this entity is invalid. The AggregateRepository checks the
      # invariants of an aggregate root and its entities, see AggregateRoot#check_invariants!, after
      # loading the aggregate from the event store and before committing its uncommitted events.
      def invariants!; end

      def ==(other)
        other.instance_of?(self.class) && other.identity == identity
      end

      alias eql? ==

      def hash
        [self.class, identity].hash
      end

      def to_s
        "#{self.class.name}: #{id}"
      end
    end
  end
end
