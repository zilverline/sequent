# frozen_string_literal: true

require 'spec_helper'
require_relative '../../../fixtures/for_attribute_support'

describe Sequent::Core::Event do
  class TestEventEvent < Sequent::Core::Event
    attrs organization_id: String, name: String, date_time: DateTime, owner: Person
  end

  class EventWithDate < Sequent::Core::Event
    attrs date_of_birth: Date, organization_id: String
  end

  class FooType
  end
  class EventWithUnknownAttributeType < Sequent::Core::Event
    attrs name: FooType, organization_id: String
  end

  class EventWithSymbol < Sequent::Core::Event
    attrs status: Symbol, organization_id: String
  end

  class EventWithFloat < Sequent::Core::Event
    attrs latitude: Float, longitude: Float
  end

  let(:created_at) { Time.utc(2026, 1, 2, 3, 4, 5) }

  it 'does not include aggregate_id and sequence_number in payload' do
    expect(
      TestEventEvent.new(
        {aggregate_id: 123, sequence_number: 7, organization_id: 'bar', name: 'foo'},
      ).payload,
    ).to eq({name: 'foo', date_time: nil, owner: nil, organization_id: 'bar'})
  end

  it 'deserializes DateTime using iso8601' do
    now = DateTime.now
    val = now.iso8601
    event = TestEventEvent.deserialize_from_json(
      'aggregate_id' => 'bla', 'sequence_number' => 1, 'created_at' => val,
    )
    expect(event.created_at.iso8601).to eq val
  end

  it 'events are equal when deserialized from same attributes' do
    event1 = TestEventEvent.new(aggregate_id: 'foo', organization_id: 'bar', sequence_number: 1, created_at: created_at)
    created_at = event1.created_at.iso8601(Sequent.configuration.time_precision)

    event2 = TestEventEvent.deserialize_from_json(
      'aggregate_id' => 'foo',
      'organization_id' => 'bar',
      'sequence_number' => 1,
      'created_at' => created_at,
    )
    expect(event1).to eq event2
  end

  it 'is converted from and to json and ignore validation stuff from activemodel' do
    person = Person.new({name: 'foo'})
    person.valid?
    event = TestEventEvent.new(
      aggregate_id: '123', organization_id: 'bar', sequence_number: 7, owner: person, created_at: created_at,
    )
    json = Sequent::Core::Json.dump(event)
    other = TestEventEvent.deserialize_from_json(Sequent::Core::Json.strict_load(json))
    expect(other).to eq event
  end

  it 'is be able to converted from and to json with a date' do
    today = Date.today
    event = EventWithDate.new(
      aggregate_id: '123', organization_id: 'bar', sequence_number: 7, date_of_birth: today, created_at: created_at,
    )
    other = EventWithDate.deserialize_from_json(Sequent::Core::Json.strict_load(Sequent::Core::Json.dump(event)))
    expect(other).to eq event
  end

  it 'fails when converting to and from Json when type is not supported' do
    event = EventWithUnknownAttributeType.new(
      aggregate_id: '123', organization_id: 'bar', sequence_number: 7, name: FooType.new,
    )
    expect do
      EventWithUnknownAttributeType.deserialize_from_json(Sequent::Core::Json.strict_load(Sequent::Core::Json.dump(event)))
    end
      .to raise_exception(NoMethodError)
  end

  it 'converts symbols' do
    event = EventWithSymbol.new(
      aggregate_id: '123',
      sequence_number: 7,
      organization_id: 'bar',
      status: :foo,
      created_at: created_at,
    )
    other = EventWithSymbol.deserialize_from_json(Sequent::Core::Json.strict_load(Sequent::Core::Json.dump(event)))
    expect(event).to eq other
  end

  it 'converts floats' do
    event = EventWithFloat.new(
      aggregate_id: 'X',
      sequence_number: 1,
      latitude: 52.370146,
      longitude: 4.953977,
      created_at: created_at,
    )
    deserialized = EventWithFloat.deserialize_from_json(Sequent::Core::Json.strict_load(Sequent::Core::Json.dump(event)))
    expect(event).to eq(deserialized)
  end

  it 'deserializes nil symbols' do
    event = EventWithSymbol.new(aggregate_id: '123', organization_id: 'bar', sequence_number: 7, created_at: created_at)
    other = EventWithSymbol.deserialize_from_json(Sequent::Core::Json.strict_load(Sequent::Core::Json.dump(event)))
    expect(event).to eq other
  end

  context '.attributes' do
    it 'ignores non attrs like @valid' do
      person = Person.new(name: 'foo')
      person.valid?
      event = TestEventEvent.new(aggregate_id: '1', sequence_number: 2, organization_id: '3', owner: person)
      expect(event.attributes[:owner]).to_not have_key(:errors)
      expect(event.attributes[:owner]).to_not have_key(:validation_context)
    end
  end

  context 'created_at time' do
    let(:stored_with_date) do
      Sequent::Core::Json.strict_load(
        Sequent::Core::Json.dump({created_at: Date.new(2022, 1, 1), sequence_number: 1, aggregate_id: '1'}),
      )
    end

    it 'does not load a date that is stored as the created_at' do
      expect { Sequent::Core::Event.deserialize_from_json(stored_with_date) }
        .to raise_error(Sequent::Core::AttributeTypeError, /Sequent::Core::Event#created_at: "2022-01-01"/)
    end

    it 'parses a stored date in the local time zone when the attribute type error handler returns' do
      Sequent.configuration.attribute_type_error_handler = ->(_error) {}

      deserialized_event = Sequent::Core::Event.deserialize_from_json(stored_with_date)
      expect(deserialized_event.created_at).to eq Time.parse('2022-01-01')
    end
  end

  it 'creates created_at at the time precision, so the event equals its stored copy' do
    event = Sequent::Core::Event.new(aggregate_id: Sequent.new_uuid, sequence_number: 1)
    store = Object.new.extend(Sequent::Core::Helpers::EventSerialization)

    expect(event.created_at).to eq(event.created_at.floor(Sequent.configuration.time_precision))
    expect(store.stored_event(event)).to eq(event)
  end
end
