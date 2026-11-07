# frozen_string_literal: true

require_relative 'helpers/message_handler'
require_relative 'helpers/autoset_attributes'
require_relative 'helpers/apply_if_changed'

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
    # The entity classes of an aggregate root and the parents they can have, collected from the
    # +children+ and +child+ declarations of the aggregate root and its entities.
    #
    class EntityConfiguration
      attr_reader :entity_classes

      def initialize(root_class)
        @root_class = root_class
        @entity_classes = []
        @declarations = {}
        collect(root_class)
        check!
        @entity_classes.freeze
        @declarations.freeze
      end

      def contains?(entity_class)
        @declarations.key?(entity_class)
      end

      # The declaration under which +entity_class+ can be a child of +parent_class+, or nil.
      def declaration(entity_class, parent_class)
        @declarations.fetch(entity_class).find { |declarer, _| parent_class <= declarer }&.last
      end

      private

      def collect(declarer)
        declarer.child_declarations.each do |declaration|
          entity_class = declaration.entity_class
          by_declarer = (@declarations[entity_class] ||= {})
          fail "#{declarer} declares #{entity_class} as children more than once" if by_declarer.key?(declarer)

          by_declarer[declarer] = declaration
          next if @entity_classes.include?(entity_class)

          @entity_classes << entity_class
          collect(entity_class)
        end
      end

      def check!
        @entity_classes.each do |entity_class|
          fail "#{entity_class} has no entity_id" if entity_class.entity_id_attribute.nil?

          parents = @declarations.fetch(entity_class).keys.reject { |declarer| declarer <= AggregateRoot }
          if parents.any? && entity_class.parent_attribute.nil?
            fail "#{entity_class} is declared as children of #{parents.join(', ')} but declares no parent"
          end
        end

        @entity_classes.group_by(&:created_by).each do |created_by, entity_classes|
          next if entity_classes.one?

          fail "#{created_by} creates both #{entity_classes.join(' and ')} in #{@root_class}"
        end
      end
    end

    ##
    # Keeps the entities of an aggregate root by their id, which is unique within the aggregate. Every
    # event is routed to the entity classes that handle it, and to the entity with the id in the
    # event's +entity_id+ attribute, before the handlers of the aggregate root run. See AggregateEntity.
    #
    module EntityRegistry
      EMPTY = {}.freeze

      module ClassMethods
        ##
        # Resolves and checks the +children+ and +child+ declarations of this aggregate root and its
        # entities. This happens on first use, so calling it is only needed to check them earlier.
        #
        def entity_configuration
          @entity_configuration ||= EntityConfiguration.new(self)
        end

        alias check_entities! entity_configuration

        def contains_entity?(entity_class)
          entity_configuration.contains?(entity_class)
        end
      end

      def self.included(host_class)
        host_class.extend(ClassMethods)
      end

      def entity(id)
        sequent_entities[id]
      end

      def fetch_entity(id)
        sequent_entities.fetch(id) { fail "#{self} has no entity #{id}" }
      end

      private

      def aggregate_root
        self
      end

      def children_key
        nil
      end

      def sequent_entities
        @sequent_entities ||= {}
      end

      # Parent id (nil for the aggregate root) => entity class => id => entity
      def sequent_children
        @sequent_children ||= {}
      end

      def children_of(parent_id, entity_class)
        sequent_children.dig(parent_id, entity_class) || EMPTY
      end

      def children?(parent_id)
        sequent_children.key?(parent_id)
      end

      # +created_entity+ is the entity that applies its +created_by+ event from its +initialize+. That
      # instance is added to the aggregate, while a +created_by+ event loaded from the event store
      # allocates a new one.
      def route_to_entities(event, created_entity)
        self.class.entity_configuration.entity_classes.each do |entity_class|
          next unless entity_class.routes?(event)

          id_attribute = entity_class.entity_id_attribute
          unless event.respond_to?(id_attribute)
            fail "#{event.class} has no attribute #{id_attribute} to route it to a #{entity_class} of #{self}"
          end

          route_to_entity(entity_class, event.public_send(id_attribute), event, created_entity)
        end
      end

      def route_to_entity(entity_class, id, event, created_entity)
        if entity_class.creates?(event)
          fail "#{self} already has an entity #{id}" if sequent_entities.key?(id)

          entity = if created_entity.instance_of?(entity_class) && created_entity.aggregate_root.equal?(self) &&
                      created_entity.id == id
                     created_entity
                   else
                     entity_class.allocate
                   end
          entity.__send__(:attach, self, id)
          sequent_entities[id] = entity
        else
          entity = sequent_entities.fetch(id) { fail "#{self} has no entity #{id} to handle #{event.class}" }
          fail "#{self} has no #{entity_class} #{id} to handle #{event.class}" unless entity.instance_of?(entity_class)

          parent_id_before = entity.parent_id
        end

        removes = entity_class.removes?(event)
        fail "#{entity} still has children and cannot be removed by #{event.class}" if removes && children?(id)

        entity.handle_message(event)

        if removes
          sequent_entities.delete(id)
          remove_child(parent_id_before, entity)
        elsif entity_class.creates?(event)
          add_child(entity)
        elsif entity.parent_id != parent_id_before
          remove_child(parent_id_before, entity)
          add_child(entity)
        end
      end

      def add_child(entity)
        parent_id = entity.parent_id
        parent = parent_id.nil? ? self : sequent_entities[parent_id]
        fail "#{self} has no entity #{parent_id} as parent of #{entity}" if parent.nil?

        declaration = self.class.entity_configuration.declaration(entity.class, parent.class)
        fail "#{entity} cannot be a child of #{parent}" if declaration.nil?
        if declaration.single? && children_of(parent_id, entity.class).any?
          fail "#{parent} already has its #{declaration.name}"
        end

        ancestor = parent
        while ancestor.is_a?(AggregateEntity)
          fail "#{entity} cannot be a descendant of itself" if ancestor.equal?(entity)

          ancestor = ancestor.parent
        end

        ((sequent_children[parent_id] ||= {})[entity.class] ||= {})[entity.id] = entity
      end

      def remove_child(parent_id, entity)
        of_parent = sequent_children.fetch(parent_id)
        of_class = of_parent.fetch(entity.class)
        of_class.delete(entity.id)
        of_parent.delete(entity.class) if of_class.empty?
        sequent_children.delete(parent_id) if of_parent.empty?
      end
    end

    ##
    # Base class for the entities inside an aggregate. An entity applies its own events, which the
    # aggregate root stores and routes back to the entity when the aggregate is loaded:
    #
    #   class Invoice < Sequent::AggregateRoot
    #     children :lines, 'InvoiceLine'
    #   end
    #
    #   class InvoiceLine < Sequent::AggregateEntity
    #     entity_id :line_id, created_by: LineAdded
    #     children :discounts, 'Discount'
    #   end
    #
    #   class Discount < Sequent::AggregateEntity
    #     entity_id :discount_id, created_by: DiscountAdded, removed_by: DiscountRemoved
    #     parent :line, id: :line_id
    #
    #     def initialize(invoice, discount_id, line, percentage)
    #       super(invoice, discount_id)
    #       apply DiscountAdded, line_id: line.id, percentage:
    #     end
    #
    #     def move_to(line)
    #       apply DiscountMoved, line_id: line.id
    #     end
    #
    #     on DiscountAdded do |event|
    #       @line_id = event.line_id
    #       @percentage = event.percentage
    #     end
    #
    #     on DiscountMoved do |event|
    #       @line_id = event.line_id
    #     end
    #   end
    #
    # Every event the entity applies carries its id in the +entity_id+ attribute. Like an aggregate
    # root, +initialize+ only runs when the entity is created, not when it is loaded, so all of its
    # state must be set by the handlers of its events. +initialize+ must apply the +created_by+ event
    # before any other event.
    #
    class AggregateEntity
      include Helpers::MessageHandler
      include Helpers::AutosetAttributes
      include Helpers::ApplyIfChanged
      include EntityChildren

      class_attribute :entity_id_attribute,
                      :created_by,
                      :removed_by,
                      :parent_attribute,
                      instance_reader: false,
                      instance_writer: false

      class << self
        ##
        # Declares the event attribute that holds the id of the entity, the event that creates it and,
        # optionally, the event that removes it.
        #
        def entity_id(attribute, created_by:, removed_by: nil)
          [created_by, removed_by].compact.each do |event_class|
            unless event_class.is_a?(Class) && event_class < Event && event_class.types.key?(attribute)
              fail ArgumentError, "#{event_class} is not an event with the attribute #{attribute}"
            end
          end

          self.entity_id_attribute = attribute
          self.created_by = created_by
          self.removed_by = removed_by
        end

        ##
        # Declares the parent of the entity: +id+ names the instance variable that holds the id of the
        # parent, which the handlers of its events set, and +name+ a reader for the parent. Which
        # classes the parent can have follows from the +children+ and +child+ declarations. An entity
        # without a parent is a child of the aggregate root.
        #
        def parent(name, id:)
          fail ArgumentError, "#{self} already declares a parent" if parent_attribute
          fail ArgumentError, "#{self} already defines #{name}" if method_defined?(name)

          self.parent_attribute = :"@#{id}"
          define_method(name) { parent_id && aggregate_root.fetch_entity(parent_id) }
          attr_reader id unless method_defined?(id)
        end

        def routes?(event)
          creates?(event) || removes?(event) || handles_message?(event)
        end

        def creates?(event)
          event.instance_of?(created_by)
        end

        def removes?(event)
          !removed_by.nil? && event.instance_of?(removed_by)
        end

        def new(...)
          entity = super
          fail "#{self}.new must apply its created_by event #{created_by}" unless entity.__send__(:attached?)

          entity
        end
      end

      attr_reader :id, :aggregate_root

      def initialize(aggregate_root, id)
        unless aggregate_root.is_a?(AggregateRoot)
          fail ArgumentError, "#{self.class} must be created with its aggregate root, not #{aggregate_root}"
        end

        @aggregate_root = aggregate_root
        @id = id
      end

      def parent_id
        self.class.parent_attribute && instance_variable_get(self.class.parent_attribute)
      end

      # The parent entity, or the aggregate root for an entity without a parent.
      def parent
        parent_id.nil? ? aggregate_root : aggregate_root.fetch_entity(parent_id)
      end

      def to_s
        "#{self.class.name}: #{@id}"
      end

      protected

      def apply(event_class, params = {})
        unless aggregate_root.class.contains_entity?(self.class)
          fail "#{aggregate_root.class} does not contain #{self.class}"
        end
        if !attached? && event_class != self.class.created_by
          fail "#{self.class} must apply its created_by event #{self.class.created_by} before #{event_class}"
        end
        if attached? && !aggregate_root.entity(id).equal?(self)
          fail "#{self} is removed from #{aggregate_root} and cannot apply #{event_class}"
        end

        id_attribute = self.class.entity_id_attribute
        unless event_class.types.key?(id_attribute)
          fail "#{event_class} has no attribute #{id_attribute} to route it to #{self}"
        end

        event = event_class.new(
          params.merge(
            id_attribute => id,
            aggregate_id: aggregate_root.id,
            sequence_number: aggregate_root.sequence_number,
          ),
        )
        fail "#{self.class} does not handle #{event_class}" unless self.class.routes?(event)

        aggregate_root.__send__(:apply_entity_event, event, attached? ? nil : self)
      end

      private

      def attach(aggregate_root, id)
        @aggregate_root = aggregate_root
        @id = id
        @sequent_attached = true
      end

      def attached?
        @sequent_attached == true
      end

      def children_key
        id
      end
    end
  end
end
