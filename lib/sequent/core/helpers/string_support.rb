# frozen_string_literal: true

module Sequent
  module Core
    module Helpers
      #
      # You typically do not need to include this module in your classes. If you extend from
      # Sequent::Core::ValueObject, Sequent::Core::Event or Sequent::Core::BaseCommand you will
      # get this functionality for free.
      #
      # The values of attributes declared as Sequent::Secret are filtered, since a command holds the secret
      # unencrypted until the command service encrypts it.
      #
      module StringSupport
        FILTERED = '[FILTERED]'

        def to_s
          secrets = secret_instance_variables
          s = "#{self.class.name}: "
          instance_variables.each do |name|
            value = secrets.include?(name) ? FILTERED : instance_variable_get(name)
            s += "#{name}=[#{value}], "
          end
          "{#{s.chomp(', ')}}"
        end

        alias inspect to_s

        private

        def secret_instance_variables
          return [] unless self.class.respond_to?(:types)

          self.class.types.filter_map { |name, type| :"@#{name}" if type == Sequent::Core::Helpers::Secret }
        end
      end
    end
  end
end
