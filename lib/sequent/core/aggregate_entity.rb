# frozen_string_literal: true

require_relative 'entity'

module Sequent
  module Core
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

        creators = @entity_classes.flat_map { |entity_class| entity_class.created_by.map { [it, entity_class] } }
        creators.group_by(&:first).each do |event_class, pairs|
          next if pairs.one?

          fail "#{event_class} creates both #{pairs.map(&:last).join(' and ')} in #{@root_class}"
        end

        @entity_classes.each do |entity_class|
          entity_class.removed_by.each do |event_class|
            creator = creators.assoc(event_class)&.last
            fail "#{event_class} both creates #{creator} and removes #{entity_class} in #{@root_class}" if creator
          end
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

      ##
      # Adds an entity of +entity_class+ with +id+ to the aggregate while it handles an event, without
      # an event of the entity: for example from a handler of an event of the aggregate root that
      # holds the state of several entities. +initialize+ does not run, so the block, which runs on
      # the entity, sets its state, the id of its parent included. Returns the entity.
      #
      def add_entity(entity_class, id, &block)
        fail "#{self} can only add an entity while it handles an event" unless handling_event?
        fail "#{self.class} does not contain #{entity_class}" unless self.class.contains_entity?(entity_class)
        fail "#{self} already has an entity #{id}" if sequent_entities.key?(id)

        entity = entity_class.allocate
        entity.__send__(:attach, self, id)
        entity.instance_exec(&block) if block
        add_child(entity)
        sequent_entities[id] = entity
      end

      ##
      # Removes the entity with +id+ from the aggregate while it handles an event, without an event of
      # the entity. Returns the entity.
      #
      def remove_entity(id)
        fail "#{self} can only remove an entity while it handles an event" unless handling_event?

        entity = sequent_entities.fetch(id) { fail "#{self} has no entity #{id} to remove" }
        fail "#{entity} still has children and cannot be removed" if children?(id)

        sequent_entities.delete(id)
        remove_child(entity.parent_id, entity)
        entity
      end

      # Not kept while no event is handled, so a snapshot does not contain it.
      def handling_event
        handling = handling_event?
        @sequent_handling_event = true
        yield
      ensure
        remove_instance_variable(:@sequent_handling_event) if !handling && handling_event?
      end

      def handling_event?
        instance_variable_defined?(:@sequent_handling_event)
      end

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

      # +applying_entity+ is the entity that applies the event, if any. When that is the +created_by+
      # event, from its +initialize+, that instance is added to the aggregate, while a +created_by+
      # event loaded from the event store allocates a new one.
      def route_to_entities(event, applying_entity)
        self.class.entity_configuration.entity_classes.each do |entity_class|
          next unless entity_class.routes?(event)

          id_attribute = entity_class.entity_id_attribute
          unless event.respond_to?(id_attribute)
            fail "#{event.class} has no attribute #{id_attribute} to route it to a #{entity_class} of #{self}"
          end

          route_to_entity(entity_class, event.public_send(id_attribute), event, applying_entity)
        end
      end

      def route_to_entity(entity_class, id, event, applying_entity)
        if entity_class.creates?(event)
          fail "#{self} already has an entity #{id}" if sequent_entities.key?(id)

          entity = if applying_entity.instance_of?(entity_class) && applying_entity.aggregate_root.equal?(self) &&
                      applying_entity.id == id
                     applying_entity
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
        return unless sequent_entities[id].equal?(entity)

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
      include Entity

      class_attribute :entity_id_attribute,
                      :created_by,
                      :removed_by,
                      :parent_attribute,
                      instance_reader: false,
                      instance_writer: false

      class << self
        ##
        # Declares the event attribute that holds the id of the entity, the events that create it and,
        # optionally, the events that remove it. +created_by+ and +removed_by+ each take an event class
        # or an array of event classes.
        #
        def entity_id(attribute, created_by:, removed_by: nil)
          self.entity_id_attribute = attribute
          self.created_by = event_classes(:created_by, created_by, attribute)
          self.removed_by = removed_by.nil? ? [].freeze : event_classes(:removed_by, removed_by, attribute)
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
          created_by.include?(event.class)
        end

        def removes?(event)
          removed_by.include?(event.class)
        end

        def new(...)
          entity = super
          unless entity.__send__(:attached?)
            fail "#{self}.new must apply its created_by event #{created_by.join(' or ')}"
          end

          entity
        end

        private

        def event_classes(option, value, attribute)
          event_classes = value.is_a?(Array) ? value : [value]
          fail ArgumentError, "#{option} needs at least one event class" if event_classes.empty?
          if event_classes.uniq.size != event_classes.size
            fail ArgumentError, "#{option} lists an event class more than once"
          end

          event_classes.each do |event_class|
            unless event_class.is_a?(Class) && event_class < Event && event_class.types.key?(attribute)
              fail ArgumentError, "#{event_class} is not an event with the attribute #{attribute}"
            end
          end
          event_classes.dup.freeze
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

      protected

      def identity
        [aggregate_root.id, id]
      end

      def apply(event_class, params = {})
        unless aggregate_root.class.contains_entity?(self.class)
          fail "#{aggregate_root.class} does not contain #{self.class}"
        end
        if !attached? && !self.class.created_by.include?(event_class)
          fail "#{self.class} must apply its created_by event #{self.class.created_by.join(' or ')} " \
               "before #{event_class}"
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

        aggregate_root.__send__(:apply_entity_event, event, self)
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

      def add_entity(...)
        aggregate_root.__send__(:add_entity, ...)
      end

      def remove_entity(id)
        aggregate_root.__send__(:remove_entity, id)
      end
    end
  end
end
