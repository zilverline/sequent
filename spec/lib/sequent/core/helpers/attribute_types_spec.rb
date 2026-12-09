# frozen_string_literal: true

require 'spec_helper'

describe Sequent::Core::Helpers::AttributeTypes do
  let(:address_class) do
    Class.new do
      include Sequent::Core::Helpers::AttributeSupport

      attrs street: String, number: Integer
    end
  end

  before { stub_const('TypedAddress', address_class) }

  def typed_class(type)
    stub_const('Typed', Class.new { include Sequent::Core::Helpers::AttributeSupport })
    Typed.attrs value: type
    Typed
  end

  def load(type, value)
    typed_class(type).deserialize_from_json({'value' => value}).value
  end

  def array_of(type) = Sequent::Core::Helpers::ArrayWithType.new(type)

  def errors_when_handler_returns
    errors = []
    Sequent.configuration.serialization_error_handler = ->(error) { errors << error }
    errors
  end

  accepted = [
    [String, 'text', 'text'],
    [String, '', ''],
    [Integer, 7, 7],
    [Float, 1.5, 1.5],
    [Float, 2, 2.0],
    [BigDecimal, '12.5', BigDecimal('12.5')],
    [BigDecimal, '0.125e2', BigDecimal('12.5')],
    [BigDecimal, 3, BigDecimal(3)],
    [Boolean, true, true],
    [Boolean, false, false],
    [Symbol, 'name', :name],
    [Date, '2026-01-02', Date.new(2026, 1, 2)],
    [DateTime, '2026-01-02T03:04:05+01:00', DateTime.new(2026, 1, 2, 3, 4, 5, '+01:00')],
    [Time, '2026-01-02T03:04:05.123Z', Time.utc(2026, 1, 2, 3, 4, 5.123r)],
    [Array, [1, 'a'], [1, 'a']],
    [Hash, {'a' => 1}, {'a' => 1}],
  ]

  accepted.each do |type, json, expected|
    it "loads #{json.inspect} as a #{type}" do
      loaded = load(type, json)

      expect(loaded).to eq expected
      expect(loaded).to be_a(type) unless type == Boolean
    end
  end

  [String, Integer, Float, BigDecimal, Boolean, Symbol, Date, DateTime, Time, Array, Hash].each do |type|
    it "loads nil as nil for a #{type}" do
      expect(load(type, nil)).to be_nil
    end
  end

  it 'loads a BigDecimal as it is stored' do
    amount = BigDecimal('-1234567890.000000000001')

    expect(load(BigDecimal, Sequent::Core::Json.strict_load(Sequent::Core::Json.dump([amount])).first)).to eq amount
  end

  # The type, the rejected JSON value and what it is loaded as when the handler returns, as before strict loading.
  rejected = [
    [String, 12, '12'],
    [String, true, 'true'],
    [Integer, '7', 7],
    [Integer, '7x', 7],
    [Integer, '', nil],
    [Integer, 7.5, 7],
    [Float, '1.5', 1.5],
    [Float, '', nil],
    [Boolean, 'true', 'true'],
    [Boolean, 'false', 'false'],
    [Boolean, '', false],
    [Boolean, 0, 0],
    [Symbol, '', nil],
    [Symbol, 5, nil],
    [Date, '', nil],
    [Date, 20_260_102, nil, TypeError],
    [DateTime, '', nil],
    [Time, '', nil],
    [Time, '2026-01-02 03:04:05', Time.parse('2026-01-02 03:04:05')],
    [Array, 'a', 'a'],
    [Hash, [1], [1]],
    [BigDecimal, 'abc', nil, ArgumentError],
    [BigDecimal, '', nil, ArgumentError],
    [BigDecimal, 1.5, BigDecimal('1.5')],
    [Date, '2026-13-01', nil, Date::Error],
  ]

  rejected.each do |type, json, lenient, lenient_error|
    context "with #{json.inspect} for a #{type}" do
      it 'raises an AttributeTypeError with the default handler' do
        expect { load(type, json) }.to raise_error(Sequent::Core::AttributeTypeError) { |error|
          expect(error).to have_attributes(class_name: 'Typed', attribute_name: 'value', value: json, type:)
          expect(error.message).to eq(
            "Typed#value: #{json.inspect} is not a valid #{type}. Add an upcast to Typed to convert the stored " \
            'value, or declare value with the type of its stored values.',
          )
        }
      end

      if lenient_error
        it 'passes the error to a handler that returns, then converts the value as before' do
          errors = errors_when_handler_returns

          expect { load(type, json) }.to raise_error(lenient_error)
          expect(errors.sole).to have_attributes(attribute_name: 'value', value: json, type:)
        end
      else
        it 'passes the error to a handler that returns, and converts the value as before' do
          errors = errors_when_handler_returns

          expect(load(type, json)).to eq lenient
          expect(errors.sole).to be_a(Sequent::Core::AttributeTypeError)
          expect(errors.sole).to have_attributes(class_name: 'Typed', attribute_name: 'value', value: json, type:)
        end
      end
    end
  end

  context 'with an array(type)' do
    it 'loads an array whose items are the JSON form of the type' do
      expect(load(array_of(Integer), [1, 2, nil])).to eq [1, 2, nil]
      expect(load(array_of(Date), ['2026-01-02'])).to eq [Date.new(2026, 1, 2)]
    end

    it 'names the index of an item that is not the JSON form of the type' do
      expect { load(array_of(Integer), [1, 2, '3']) }.to raise_error(Sequent::Core::AttributeTypeError) { |error|
        expect(error).to have_attributes(class_name: 'Typed', attribute_name: 'value[2]', value: '3', type: Integer)
        expect(error.message).to start_with('Typed#value[2]: "3" is not a valid Integer.')
      }
    end

    it 'names both indexes of an item in a nested array' do
      expect { load(array_of(array_of(Integer)), [[1], [2, '3']]) }
        .to raise_error(Sequent::Core::AttributeTypeError) { |error|
          expect(error.attribute_name).to eq 'value[1][1]'
        }
    end

    it 'converts the items as before when the handler returns' do
      errors = errors_when_handler_returns

      expect(load(array_of(Integer), ['1', 2, '3x'])).to eq [1, 2, 3]
      expect(errors.map(&:attribute_name)).to eq %w[value[0] value[2]]
    end

    it 'does not accept another value than an array' do
      expect { load(array_of(Integer), '1') }.to raise_error(Sequent::Core::AttributeTypeError) { |error|
        expect(error).to have_attributes(attribute_name: 'value', value: '1')
        expect(error.type.to_s).to eq 'array(Integer)'
      }
    end
  end

  context 'with a class that includes AttributeSupport' do
    it 'loads it from a hash' do
      address = load(TypedAddress, {'street' => 'Main', 'number' => 1})

      expect(address).to be_a(TypedAddress)
      expect(address).to have_attributes(street: 'Main', number: 1)
    end

    it 'names the nested class and its attribute when one of its values is not the JSON form of its type' do
      expect { load(TypedAddress, {'street' => 'Main', 'number' => '1'}) }
        .to raise_error(Sequent::Core::AttributeTypeError) { |error|
          expect(error).to have_attributes(class_name: 'TypedAddress', attribute_name: 'number', value: '1')
          expect(error.message).to include('Add an upcast to TypedAddress')
        }
    end

    it 'names the nested class in an array' do
      expect { load(array_of(TypedAddress), [{'number' => 1}, {'number' => 'one'}]) }
        .to raise_error(Sequent::Core::AttributeTypeError) { |error|
          expect(error).to have_attributes(class_name: 'TypedAddress', attribute_name: 'number', value: 'one')
        }
    end

    it 'does not accept another value than a hash' do
      expect { load(TypedAddress, 'Main') }.to raise_error(Sequent::Core::AttributeTypeError) { |error|
        expect(error).to have_attributes(class_name: 'Typed', attribute_name: 'value', type: TypedAddress)
      }
    end

    it 'deserializes another value as before when the handler returns' do
      errors = errors_when_handler_returns

      expect(load(TypedAddress, 'Main')).to have_attributes(class: TypedAddress, street: nil)
      expect(errors.sole.value).to eq 'Main'
    end

    it 'leaves the value to a class that deserializes itself' do
      address_class.define_singleton_method(:deserialize_from_json) do |value|
        allocate.tap { |address| address.street = value }
      end

      expect(load(TypedAddress, 'Main').street).to eq 'Main'
    end
  end

  it 'leaves a Sequent::Secret to its own deserialization' do
    expect(load(Sequent::Secret, 'secret')).to eq Sequent::Secret.new('secret')
  end

  it 'leaves a type it does not know to its own deserialization' do
    stub_const('Untyped', Class.new { def self.deserialize_from_json(value) = "untyped #{value.inspect}" })

    expect(load(Untyped, 1)).to eq 'untyped 1'
  end

  it 'shortens a long value in the message' do
    expect { load(String, ['x' * 200]) }.to raise_error(Sequent::Core::AttributeTypeError) { |error|
      expect(error.message).to include("[\"#{'x' * 95}...")
      expect(error.value).to eq ['x' * 200]
    }
  end

  context 'with an event' do
    before do
      stub_const(
        'AmountChanged',
        Class.new(Sequent::Core::Event) { attrs amount: Integer },
      )
    end

    let(:stored_json) do
      {'aggregate_id' => 'a', 'sequence_number' => 1, 'created_at' => '2026-01-02T03:04:05Z', 'amount' => '7'}
    end

    it 'names the event class' do
      expect { AmountChanged.deserialize_from_json(stored_json) }.to raise_error(
        Sequent::Core::AttributeTypeError,
        'AmountChanged#amount: "7" is not a valid Integer. Add an upcast to AmountChanged to convert the stored ' \
        'value, or declare amount with the type of its stored values.',
      )
    end

    it 'loads a value that an upcast converts to the JSON form of its type' do
      AmountChanged.upcast do |hash|
        hash['amount'] = Integer(hash['amount'], 10) if hash['amount'].is_a?(String)
      end

      expect(AmountChanged.deserialize_from_json(stored_json).amount).to eq 7
    end
  end
end
