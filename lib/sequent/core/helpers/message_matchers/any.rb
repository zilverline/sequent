# frozen_string_literal: true

module Sequent
  module Core
    module Helpers
      module MessageMatchers
        # Subclassed so new can also take the except option as keywords, which the new of Data.define rejects.
        class Any < Data.define(:opts) # rubocop:disable Style/DataInheritance
          include ExceptOpt

          def self.new(opts = nil, **except) = super(opts: opts || except.presence)

          def matches_message?(message)
            return false if excluded?(message)

            true
          end

          def to_s
            "any#{matcher_arguments}"
          end

          private

          def matcher_arguments
            "(except: #{except})" if except
          end
        end
      end
    end
  end
end

Sequent::Core::Helpers::MessageMatchers.register_matcher(
  :any,
  Sequent::Core::Helpers::MessageMatchers::Any,
)
