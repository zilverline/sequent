# frozen_string_literal: true

require 'spec_helper'

RSpec.configure do |config|
  config.include Sequent::Test::CommandHandlerHelpers
  config.include Sequent::Test::WorkflowHelpers, workflows: true
end

describe 'Test Helpers' do
  after do
    # assert that sequent configuration is correctly reset after tagged group
    expect(Sequent.command_service.class).to_not eq(Sequent::Test::WorkflowHelpers::FakeCommandService)
  end

  let(:spec) { double }

  let(:price_class) { Class.new(Sequent::ValueObject) { attrs currency: String } }
  let(:typed_event_class) do
    price = price_class
    Class.new(Sequent::Event) { attrs on: Date, at: Time, name: String, price:, tags: array(String) }
  end
  let(:typed_attributes) do
    {
      on: Date.new(2026, 1, 2),
      at: Time.utc(2026, 1, 2, 3, 4, 5.123456r),
      name: 'foo',
      price: price_class.new(currency: 'EUR'),
      tags: %w[a b],
    }
  end

  def typed_event(**attributes)
    typed_event_class.new(aggregate_id: '1', sequence_number: 1, **typed_attributes, **attributes)
  end

  shared_examples 'strict then_events' do
    it 'passes when the attributes are strictly equal' do
      then_events(typed_event)
    end

    it 'fails on a String in a Date attribute' do
      expect { then_events(typed_event(on: '2026-01-02')) }
        .to raise_error(RSpec::Expectations::ExpectationNotMetError) { |error|
          expect(error.message).to eq <<~MESSAGE
            event 1 (#{typed_event_class}) does not match strictly:
              on: expected String "2026-01-02", got Date #{Date.new(2026, 1, 2).inspect}
          MESSAGE
        }
    end

    it 'fails on a time with more precision than is stored' do
      expect { then_events(typed_event(at: Time.utc(2026, 1, 2, 3, 4, 5.1234567r))) }
        .to raise_error(RSpec::Expectations::ExpectationNotMetError) { |error|
          expect(error.message).to include(
            'at: expected Time 2026-01-02 03:04:05.1234567 UTC, got Time 2026-01-02 03:04:05.123456 UTC',
          )
        }
    end

    it 'names the path of every difference, in value objects and arrays too' do
      expected = typed_event(name: :foo, price: price_class.new(currency: :EUR), tags: ['a', :b])

      expect { then_events(expected) }.to raise_error(RSpec::Expectations::ExpectationNotMetError) { |error|
        expect(error.message).to eq <<~MESSAGE
          event 1 (#{typed_event_class}) does not match strictly:
            name: expected Symbol :foo, got String "foo"
            price.currency: expected Symbol :EUR, got String "EUR"
            tags[1]: expected Symbol :b, got String "b"
        MESSAGE
      }
    end

    it 'passes when only the type is expected' do
      then_events(typed_event_class)
    end
  end

  describe 'strict comparison of secret attributes' do
    let(:secret_event_class) do
      Class.new(Sequent::Event) do
        attrs password: Sequent::Secret, logins: array(Sequent::Secret), keyrings: array(array(Sequent::Secret))
      end
    end

    def secret_event(**attributes)
      secret_event_class.new(
        aggregate_id: '1',
        sequence_number: 1,
        password: nil,
        logins: nil,
        keyrings: nil,
        **attributes,
      )
    end

    def strict_difference(expected, actual)
      Sequent::Test::CommandHandlerHelpers.expect_strictly_equal_payload(expected, actual, 1)
    rescue RSpec::Expectations::ExpectationNotMetError => e
      e.message
    end

    it 'does not show the values of a secret attribute' do
      message = strict_difference(
        secret_event(password: Sequent::Secret.new(:hunter2)),
        secret_event(password: Sequent::Secret.new('hunter2')),
      )

      expect(message).to include('password: expected Sequent::Core::Helpers::Secret [FILTERED]')
      expect(message).not_to include('hunter2')
    end

    it 'does not show an expected value of another type in a secret attribute' do
      message = strict_difference(
        secret_event(password: 'hunter2', logins: ['swordfish']),
        secret_event(password: Sequent::Secret.new('hunter2'), logins: [Sequent::Secret.new('swordfish')]),
      )

      expect(message).to include('password: expected String [FILTERED], got Sequent::Core::Helpers::Secret [FILTERED]')
      expect(message).to include('logins[0]: expected String [FILTERED], got Sequent::Core::Helpers::Secret [FILTERED]')
      expect(message).not_to include('hunter2')
      expect(message).not_to include('swordfish')
    end

    it 'does not show secrets in nested arrays' do
      array_subclass = Class.new(Array)
      message = strict_difference(
        secret_event(keyrings: array_subclass.new([[Sequent::Secret.new('hunter2')]])),
        secret_event(keyrings: [[Sequent::Secret.new('hunter2')]]),
      )

      expect(message).to include('keyrings: expected')
      expect(message).not_to include('hunter2')
    end
  end

  it 'fails then trying to include without WorkflowHelpers without metadata argument workflows' do
    allow(spec).to receive(:metadata).and_return({})

    expect do
      Sequent::Test::WorkflowHelpers.included(spec)
    end.to raise_error(/Missing metadata argument `workflows: true` when including Sequent::Test::WorkflowHelpers/)
  end

  context Sequent::Test::WorkflowHelpers, workflows: true do
    it 'uses the FakeCommandService in specs tagged with workflows' do
      expect(Sequent.command_service.class).to eq(Sequent::Test::WorkflowHelpers::FakeCommandService)
    end

    it 'does not change the handlers of the configuration it restores afterwards' do
      projector = Class.new(Sequent::Projector) { manages_no_tables }.new
      middleware = ->(*, &invoker) { invoker.call }

      Sequent.configuration.event_handlers << projector
      Sequent.configuration.command_middleware.add(middleware)

      expect(old_config.event_handlers).not_to include(projector)
      expect(old_config.command_middleware.entries).not_to include(middleware)
    end

    context 'when_event' do
      class AfterCommitCommand < Sequent::Command; end

      class AfterCommitWorkflow < Sequent::Workflow
        on Sequent::Fixtures::Event1 do |event|
          after_commit { execute_commands AfterCommitCommand.new(aggregate_id: event.aggregate_id) }
        end
      end

      let(:workflow) { AfterCommitWorkflow.new }

      it 'runs the after_commit blocks of each event once' do
        when_event Sequent::Fixtures::Event1.new(aggregate_id: '1', sequence_number: 1)
        when_event Sequent::Fixtures::Event1.new(aggregate_id: '2', sequence_number: 1)

        expect(fake_command_service.recorded_commands.map(&:aggregate_id)).to eq %w[1 2]
      end
    end
  end

  context 'then_events', workflows: true do
    let(:event_class) do
      Class.new(Sequent::Event) do
        attrs at: Time
      end
    end

    around do |example|
      precision = ActiveSupport::JSON::Encoding.time_precision
      example.run
    ensure
      ActiveSupport::JSON::Encoding.time_precision = precision
    end

    before do
      Sequent.configuration.time_precision = 6
      ActiveSupport::JSON::Encoding.time_precision = 3
      Sequent.configuration.event_store = double(
        stored_events: [
          event_class.new(aggregate_id: '1', sequence_number: 1, at: Time.utc(2026, 1, 2, 3, 4, 5.123456r)),
        ],
      )
    end

    it 'passes when the events are equal' do
      then_events(event_class.new(aggregate_id: '2', sequence_number: 3, at: Time.utc(2026, 1, 2, 3, 4, 5.123456r)))
    end

    it 'fails when the events differ in the microseconds' do
      expect do
        then_events(event_class.new(aggregate_id: '1', sequence_number: 1, at: Time.utc(2026, 1, 2, 3, 4, 5.123999r)))
      end.to raise_error(RSpec::Expectations::ExpectationNotMetError)
    end

    context 'with typed attributes' do
      before do
        Sequent.configuration.event_store = double(stored_events: [typed_event])
      end

      include_examples 'strict then_events'
    end
  end

  context Sequent::Test::CommandHandlerHelpers do
    it 'does not conflict with Sequent::Test::WorkflowHelpers' do
      expect(Sequent.command_service.class).to eq(Sequent::Core::CommandService)
    end

    context Sequent::Test::CommandHandlerHelpers::FakeEventStore do
      let(:event_store) { Sequent::Test::CommandHandlerHelpers::FakeEventStore.new }
      let(:published_events) { [] }
      let(:event) { Sequent::Fixtures::Event4.new(aggregate_id: '1', sequence_number: 1, name: :foo) }

      before do
        events = published_events
        Sequent.configuration.event_publisher = Class.new do
          define_method(:publish_events) { |published| events.concat(published) }
        end.new
      end

      def commit(event)
        event_store.commit_events(
          Sequent::Core::BaseCommand.new,
          [[Sequent::Core::EventStream.new(aggregate_type: 'Aggregate', aggregate_id: '1'), [event]]],
        )
      end

      it 'publishes the events as they are stored, like the event store' do
        Sequent.configuration.serialization_error_handler = ->(_error) {}
        commit(event)

        expect(published_events.sole.name).to eq 'foo'
      end

      it 'fails on an event with another aggregate_id than its stream, and stores nothing' do
        stream = Sequent::Core::EventStream.new(aggregate_type: 'Aggregate', aggregate_id: '2')

        expect { event_store.commit_events(Sequent::Core::BaseCommand.new, [[stream, [event]]]) }
          .to raise_error(ArgumentError, /aggregate_id of Sequent::Fixtures::Event4 is "1", not "2" of its stream/)
        expect(event_store.stream_exists?('2')).to be false
        expect(event_store.position_mark).to eq 0
        expect(published_events).to be_empty
      end

      it 'fails on an event that changes when it is stored' do
        expect { commit(event) }.to raise_error(Sequent::Core::EventSerializationError, /name: :foo is stored as "foo"/)
      end

      it 'keeps its state when an event changes when it is stored' do
        expect { commit(event) }.to raise_error(Sequent::Core::EventSerializationError)

        expect(event_store.stream_exists?('1')).to be false
        expect(event_store.position_mark).to eq 0
        expect(published_events).to be_empty
        commit(Sequent::Fixtures::Event4.new(aggregate_id: '1', sequence_number: 1, name: 'foo'))
        expect(published_events.sole.name).to eq 'foo'
      end
    end

    context 'then_events' do
      let(:actual_events) do
        [
          Sequent::Fixtures::Event1.new(aggregate_id: '1', sequence_number: 1),
          Sequent::Fixtures::Event4.new(aggregate_id: '1', sequence_number: 2, name: 'foo'),
        ]
      end
      before do
        allow(Sequent.configuration.event_store)
          .to receive(:load_events_since_marked_position)
          .and_return([actual_events])
      end

      context 'when number of events does not match' do
        it 'shows a nice error message' do
          expect { then_events([]) }.to raise_error(RSpec::Expectations::ExpectationNotMetError) { |error|
            expect(error.message)
              .to include('Actual [Sequent::Fixtures::Event1, Sequent::Fixtures::Event4] expected []')
          }
        end

        context 'when there are no events' do
          let(:actual_events) { [] }

          it 'shows a nice error message' do
            expect do
              then_events(
                Sequent::Fixtures::Event1.new(
                  aggregate_id: '1',
                  sequence_number: 1,
                ),
              )
            end.to raise_error(RSpec::Expectations::ExpectationNotMetError) { |error|
              expect(error.message)
                .to include('Number of actual events (0) is not equal to expected events (1)')
            }
          end
        end
      end

      it 'can match by type only' do
        expect { then_events(Sequent::Fixtures::Event1, Sequent::Fixtures::Event2) }
          .to raise_error(RSpec::Expectations::ExpectationNotMetError) do |error|
            expect(error.message).to start_with('event 2 has incorrect type')
          end
      end

      it 'can match using a matcher' do
        expect { then_events(have_attributes(aggregate_id: '1'), have_attributes(aggregate_id: '2')) }
          .to raise_error(RSpec::Expectations::ExpectationNotMetError) do |error|
            expect(error.message).to start_with('event 2 does not match')
          end
      end

      context 'when an event does not match' do
        let(:expected_events) do
          [
            Sequent::Fixtures::Event1.new(aggregate_id: '1', sequence_number: 1),
            Sequent::Fixtures::Event4.new(aggregate_id: '1', sequence_number: 2, name: 'bar'),
          ]
        end
        it 'shows a nice error message using the differ' do
          expect { then_events(expected_events) }.to raise_error(RSpec::Expectations::ExpectationNotMetError) do |error|
            expect(error.message).to start_with('event 2 does not match').and(include('Diff'))
          end
        end
      end

      context 'with typed attributes' do
        let(:actual_events) { [typed_event] }

        include_examples 'strict then_events'

        it 'passes a matcher' do
          then_events(have_attributes(name: 'foo'))
        end
      end
    end
  end
end
