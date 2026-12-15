# frozen_string_literal: true

module Sequent
  module Core
    module Helpers
      #
      # The event handlers in +Sequent.configuration.event_handlers+ are event handler instances or classes,
      # depending on their +lifetime+:
      #
      # - +:singleton+: an instance is registered, which handles the events of every command and thread.
      # - +:command+: the class is registered, and gets a new instance for the events of every command (see
      #   +EventHandlerDispatch+), like a controller is instantiated for every request. Only allowed in the
      #   +inline+ and +bulk+ phases.
      # - +:transaction+: the class is registered, and gets one instance for the events of all commands of the
      #   transaction, in every stage of a +StagedEventPublisher+. An event publisher used on its own gives it a
      #   new instance for every batch, like +:command+.
      #
      # So an event handler with the +:command+ or +:transaction+ lifetime can keep state in instance variables
      # while it handles these events.
      #
      module EventHandlers
        ##
        # The class of the given registered event handler (an event handler class or instance).
        def self.handler_class(event_handler)
          event_handler.is_a?(Class) ? event_handler : event_handler.class
        end

        LIFETIMES = %i[singleton command transaction].freeze

        # The phases in which an event handler may have a lifetime, for the lifetimes not allowed in every phase.
        LIFETIME_PHASES = {command: %i[inline bulk]}.freeze

        ##
        # The lifetime of the given event handler class: its +lifetime+, or +:command+ for an event handler in
        # the +bulk+ phase and +:singleton+ otherwise.
        #
        # @raise ArgumentError when the lifetime is unknown or not allowed in the phase of the event handler.
        def self.lifetime(handler_class)
          lifetime = handler_class.lifetime if handler_class.respond_to?(:lifetime)
          phase = phase(handler_class)
          lifetime ||= phase == :bulk ? :command : :singleton
          unless LIFETIMES.include?(lifetime)
            fail ArgumentError,
                 "lifetime #{lifetime.inspect} of #{handler_class} is not one of #{LIFETIMES.map(&:inspect).join(', ')}"
          end

          phases = LIFETIME_PHASES[lifetime]
          if phases && !phases.include?(phase)
            fail ArgumentError,
                 "lifetime #{lifetime.inspect} of #{handler_class} is only allowed in the phases " \
                 "#{phases.map(&:inspect).join(', ')}, not in its phase #{phase.inspect}"
          end

          lifetime
        end

        ##
        # Whether the event handler class is registered as a class, which the event publisher instantiates
        # for the events of every command or transaction, instead of as an instance.
        def self.registered_as_class?(handler_class)
          lifetime(handler_class) != :singleton
        end

        ##
        # The event handler to register for the given event handler class: the class itself when it has the
        # +:command+ or +:transaction+ lifetime, otherwise an instance.
        def self.registration(handler_class)
          registered_as_class?(handler_class) ? handler_class : handler_class.new
        end

        ##
        # Fails when an event handler is registered in a way that does not match its lifetime, or when a
        # registered projector instance uses a +BufferedPersistor+, which only the event publisher flushes.
        def self.ensure_valid!(event_handlers)
          event_handlers.each do |event_handler|
            handler_class = handler_class(event_handler)
            lifetime = lifetime(handler_class)
            if event_handler.is_a?(Class)
              next if lifetime != :singleton

              fail ArgumentError,
                   "#{handler_class} is registered as a class, so it must have the command or transaction " \
                   'lifetime (self.lifetime = :command), or register an instance instead'
            elsif lifetime != :singleton
              fail ArgumentError,
                   "#{handler_class} has the #{lifetime} lifetime, so register the class instead of an instance"
            end
          end
          ensure_no_buffered_instances!(event_handlers)
        end

        ##
        # Fails when a registered projector instance uses a +BufferedPersistor+. Only the event publisher
        # flushes, and only the projectors it instantiates, so the changes of such an instance would not be
        # written, and all threads would share its buffer.
        def self.ensure_no_buffered_instances!(event_handlers)
          event_handlers.each do |event_handler|
            next unless event_handler.is_a?(Projector) && event_handler.persistor.is_a?(Persistors::BufferedPersistor)

            fail ArgumentError,
                 "#{event_handler.class} is registered as an instance that uses a BufferedPersistor, which the event " \
                 'publisher only flushes for the projectors it instantiates: register the class with the command ' \
                 'lifetime (self.lifetime = :command) instead, or use another persistor'
          end
        end

        ##
        # The phase of the given registered event handler. Event handlers without a phase have the
        # +inline+ phase.
        def self.phase(event_handler)
          handler_class = handler_class(event_handler)
          handler_class.respond_to?(:phase) ? handler_class.phase : :inline
        end
      end
    end
  end
end
