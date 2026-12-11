# frozen_string_literal: true

module Sequent
  module Core
    module Helpers
      module ApplyIfChanged
        protected

        # Only apply the event if one of the attributes of the event changed
        #
        # on NameSet do |event|
        #   @first_name = event.first_name
        #   @last_name = event.last_name
        # end
        #
        # # The event is applied
        # apply_if_changed NameSet, first_name: 'Ben', last_name: 'Vonk'
        #
        # # This event is not applied
        # apply_if_changed NameSet, first_name: 'Ben', last_name: 'Vonk'
        #
        def apply_if_changed(event_class, args = {})
          if args.empty?
            apply event_class
          elsif sequent_apply_if_changed_keys(event_class)
              .any? { |k| instance_variable_get(:"@#{k}") != args[k.to_sym] }
            apply event_class, args
          end
        end

        private

        def sequent_apply_if_changed_keys(event_class)
          self.class.event_attribute_keys(event_class)
        end
      end
    end
  end
end
