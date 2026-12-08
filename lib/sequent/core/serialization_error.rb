# frozen_string_literal: true

module Sequent
  module Core
    # Base class of the errors passed to +Sequent::Configuration#serialization_error_handler+.
    class SerializationError < RuntimeError; end
  end
end
