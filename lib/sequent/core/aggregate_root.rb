# frozen_string_literal: true

require 'base64'
require_relative 'helpers/unique_keys'
require_relative 'entity'
require_relative 'aggregate_entity'
require_relative 'stream_record'
require_relative 'aggregate_roots'

module Sequent
  module Core
    module SnapshotConfiguration
      module ClassMethods
        ##
        # Enable snapshots for this aggregate. The aggregate instance
        # must define the *take_snapshot* method.
        #
        def enable_snapshots(default_threshold: 20, version: 1)
          self.snapshot_default_threshold = default_threshold
          self.snapshot_version = version
        end

        def snapshots_enabled?
          !snapshot_default_threshold.nil?
        end
      end

      def take_snapshot
        fail 'subclass responsibility'
      end

      def self.included(host_class)
        host_class.extend(ClassMethods)

        host_class.class_attribute :snapshot_default_threshold,
                                   :snapshot_version,
                                   instance_reader: false,
                                   instance_writer: false
      end
    end

    # Raised when the snapshot of an aggregate cannot be unmarshaled, for instance because a class in the aggregate's
    # state changed since the snapshot was taken. Its +cause+ is the error +Marshal.load+ raised.
    class SnapshotLoadError < RuntimeError
      attr_reader :aggregate_type, :aggregate_id, :snapshot_sequence_number

      def initialize(aggregate_type, snapshot_event, exception)
        @aggregate_type = aggregate_type
        @aggregate_id = snapshot_event.aggregate_id
        @snapshot_sequence_number = snapshot_event.sequence_number
        super(
          "Cannot load the snapshot of #{aggregate_type} #{aggregate_id} at sequence number " \
          "#{snapshot_sequence_number}: #{exception.message}",
        )
      end
    end

    # Base class for all your domain classes.
    #
    # +load_from_history+ functionality to be loaded_from_history, meaning a stream of events.
    #
    class AggregateRoot
      include Entity
      include Helpers::UniqueKeys
      include SnapshotConfiguration
      extend ActiveSupport::DescendantsTracker

      # +stored_sequence_number+ is the sequence number of the last event of this aggregate in the event store, as far
      # as this instance knows, or 0 when it has none.
      attr_reader :id, :uncommitted_events, :sequence_number, :stored_sequence_number
      attr_accessor :latest_snapshot_sequence_number

      ##
      # Resolves and checks the +children+ and +child+ declarations of this aggregate root and its
      # entities. This happens on first use, so calling it is only needed to check them earlier.
      #
      def self.check_entities!
        entity_configuration
      end

      def self.entity_configuration # :nodoc:
        @entity_configuration ||= EntityConfiguration.new(self)
      end

      def self.load_from_history(stream, events)
        first, *rest = events
        if first.is_a? SnapshotEvent
          fail "snapshots not supported by #{self}" unless snapshots_enabled?

          if first.snapshot_version != snapshot_version
            fail "incompatible snapshot version #{first.snapshot_version}, expected #{snapshot_version}"
          end

          aggregate_root = begin
            # rubocop:disable-next Security/MarshalLoad
            Marshal.load(Base64.decode64(first.data))
          rescue StandardError => e
            raise SnapshotLoadError.new(name, first, e)
          end
          aggregate_root.latest_snapshot_sequence_number = first.sequence_number
          rest.each { |x| aggregate_root.apply_event(x) }
          aggregate_root.events_stored!
        else
          aggregate_root = allocate # allocate without calling new
          aggregate_root.load_from_history(stream, events)
        end
        aggregate_root
      end

      def initialize(id)
        @id = id
        @uncommitted_events = []
        @sequence_number = 1
        @stored_sequence_number = 0
      end

      def load_from_history(_stream, events)
        fail 'Empty history' if events.empty?

        @id = events.first.aggregate_id
        @uncommitted_events = []
        @sequence_number = 1
        events.each { |event| apply_event(event) }
        events_stored!
      end

      def initialize_for_streaming(_stream)
        @uncommitted_events = []
        @sequence_number = 1
        @stored_sequence_number = 0
      end

      def stream_from_history(stream_events)
        _stream, event = stream_events
        fail 'Empty history' if event.blank?

        @id ||= event.aggregate_id
        apply_event(event)
      end

      def self.stream_from_history(stream)
        aggregate_root = allocate
        aggregate_root.initialize_for_streaming(stream)
        aggregate_root
      end

      def entity(id)
        sequent_entity_registry&.entity(id)
      end

      def fetch_entity(id)
        registry = sequent_entity_registry
        return registry.fetch(id) if registry

        fail "#{self} has no entity #{id}"
      end

      # Checks the invariants of the entities of this aggregate, the children of an entity before the entity, and then
      # those of the aggregate root itself. Each can then rely on the state of its children being valid.
      def check_invariants!
        sequent_entity_registry&.check_invariants!
        invariants!
      end

      def event_stream
        EventStream.new(
          aggregate_type: self.class.name,
          aggregate_id: id,
          events_partition_key: events_partition_key,
          snapshot_outdated_at: snapshot_outdated? ? Sequent.now : nil,
          snapshot_version: self.class.snapshot_version,
          unique_keys:,
        )
      end

      # Provide the partitioning key for storing events. This value
      # must be a string and will be used by PostgreSQL to store the
      # events in the right partition.
      #
      # The value may change over the lifetime of the aggregate, old
      # events will be moved to the correct partition after a
      # change. This can be an expensive database operation.
      def events_partition_key
        nil
      end

      def clear_events
        @uncommitted_events = []
      end

      # Records that the events applied so far are in the event store, and clears the uncommitted events. Called after
      # loading the aggregate and when its events are committed; +sequence_number+ is the number of the next event.
      def events_stored!
        @stored_sequence_number = @sequence_number - 1
        clear_events
      end

      def snapshot_outdated?
        snapshot_threshold = self.class.snapshot_default_threshold
        events_since_latest_snapshot = @sequence_number - (latest_snapshot_sequence_number || 1)
        snapshot_threshold.present? && events_since_latest_snapshot >= snapshot_threshold
      end

      def take_snapshot
        fail "snapshots not supported by #{self.class}" unless self.class.snapshots_enabled?
        fail "#{self} cannot take a snapshot while it handles an event" if sequent_handling_event?

        build_event SnapshotEvent,
                    snapshot_version: self.class.snapshot_version,
                    data: Base64.encode64(Marshal.dump(self))
      end

      def apply_event(event)
        sequent_handling_event do
          applying_entity = take_applying_entity
          sequent_entity_registry&.route(event, applying_entity)
          handle_message(event)
        end
        @sequence_number = event.sequence_number + 1
      end

      protected

      def build_event(event, params = {})
        event.new(params.merge({aggregate_id: @id, sequence_number: @sequence_number}))
      end

      # Provide subclasses nice DSL to 'apply' events via:
      #
      #   def send_invoice
      #     apply InvoiceSentEvent, sent_at: Sequent.now
      #   end
      #
      def apply(event, params = {})
        event = build_event(event, params) if event.is_a?(Class)
        applying_entity = take_applying_entity
        run_apply_hooks(event) do
          if applying_entity
            applying_entity.__send__(:run_apply_hooks, event) do
              @sequent_applying_entity = applying_entity
              apply_event(event)
            end
          else
            apply_event(event)
          end
        end
        @uncommitted_events << event
        Sequent.configuration.aggregate_observers.each { |observer| observer.handle_message(event) }
      end

      private

      ##
      # Adds an entity of +entity_class+ with +id+ to the aggregate while it handles an event, without
      # an event of the entity: for example from a handler of an event of the aggregate root that
      # holds the state of several entities. +initialize+ does not run, so the block, which runs on
      # the entity, sets its state, the id of its parent included. Returns the entity.
      #
      def add_entity(entity_class, id, &)
        registry = sequent_entity_registry
        return registry.add(entity_class, id, &) if registry

        fail "#{self} can only add an entity while it handles an event" unless sequent_handling_event?

        fail "#{self.class} does not contain #{entity_class}"
      end

      ##
      # Removes the entity with +id+ from the aggregate while it handles an event, without an event of
      # the entity. Returns the entity.
      #
      def remove_entity(id)
        registry = sequent_entity_registry
        return registry.remove(id) if registry

        fail "#{self} can only remove an entity while it handles an event" unless sequent_handling_event?

        fail "#{self} has no entity #{id} to remove"
      end

      # Nil for an aggregate root without entity classes, so its snapshot does not contain a registry.
      def sequent_entity_registry
        return @sequent_entity_registry if defined?(@sequent_entity_registry)
        return if self.class.entity_configuration.entity_classes.empty?

        @sequent_entity_registry = AggregateEntity::Registry.new(self)
      end

      # Not kept while no event is handled, so a snapshot does not contain it.
      def sequent_handling_event
        handling = sequent_handling_event?
        @sequent_handling_event = true
        yield
      ensure
        remove_instance_variable(:@sequent_handling_event) if !handling && sequent_handling_event?
      end

      def sequent_handling_event?
        instance_variable_defined?(:@sequent_handling_event)
      end

      # The entity is passed in an instance variable so +apply+ and +apply_event+, which subclasses may
      # override, keep their signatures.
      def apply_entity_event(event, applying_entity)
        @sequent_applying_entity = applying_entity
        apply(event)
      ensure
        take_applying_entity
      end

      def take_applying_entity
        remove_instance_variable(:@sequent_applying_entity) if instance_variable_defined?(:@sequent_applying_entity)
      end
    end
  end
end
