# frozen_string_literal: true

require 'spec_helper'

describe Sequent::Test::CommandHandlerHelpers do
  include Sequent::Test::CommandHandlerHelpers

  it 'finds the named aggregate class of an event, not an anonymous one that handles it too' do
    event_class = stub_const('HelpersSpecCreated', Class.new(Sequent::Event))
    named = stub_const('HelpersSpecAggregate', Class.new(Sequent::AggregateRoot) { on(HelpersSpecCreated) {} })
    Class.new(Sequent::AggregateRoot) { on(HelpersSpecCreated) {} }

    expect(send(:aggregate_type_for_event, event_class.new(aggregate_id: Sequent.new_uuid, sequence_number: 1)))
      .to eq(named)
  end
end
