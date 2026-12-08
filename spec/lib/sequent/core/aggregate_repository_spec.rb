# frozen_string_literal: true

require 'spec_helper'

require 'securerandom'

describe Sequent::Core::AggregateRepository do
  context 'Aggregate repository unit tests' do
    class DummyAggregate < Sequent::Core::AggregateRoot
      attr_reader :loaded_events
      attr_writer :uncommitted_events

      def load_from_history(stream, events)
        super
        @event_stream = stream
        @loaded_events = events
      end
    end

    class DummyAggregate2 < Sequent::Core::AggregateRoot
      attr_reader :loaded_events
      attr_writer :uncommitted_events

      def load_from_history(stream, events)
        super
        @event_stream = stream
        @loaded_events = events
      end
    end

    before do
      Sequent.configuration.event_store = event_store
      repository.clear
    end
    after do
      repository.clear
    end

    let(:event_store) { double }
    let(:repository) { Sequent.configuration.aggregate_repository }
    let(:aggregate) { DummyAggregate.new(Sequent.new_uuid) }
    let(:events) do
      [Sequent::Core::Event.new(aggregate_id: aggregate.id, sequence_number: 1)]
    end

    it 'should track added aggregates by id' do
      allow(event_store).to receive(:load_events_for_aggregates).with([]).and_return([]).once

      repository.add_aggregate aggregate
      expect(repository.load_aggregate(aggregate.id, DummyAggregate)).to be(aggregate)
    end

    it 'should load an aggregate from the event store' do
      allow(event_store).to receive(:load_events_for_aggregates).with([:id]).and_return(
        [
          [
            aggregate.event_stream,
            events,
          ],
        ],
      )

      loaded = repository.load_aggregate(:id, DummyAggregate)

      expect(loaded.event_stream).to eq(aggregate.event_stream)
      expect(loaded.loaded_events).to eq(events)
    end

    it 'should not require expected aggregate class' do
      allow(event_store).to receive(:load_events_for_aggregates).with([:id]).and_return(
        [
          [
            aggregate.event_stream,
            events,
          ],
        ],
      )
      loaded = repository.load_aggregate(:id)
      expect(loaded.class).to eq(DummyAggregate)
    end

    it 'should load a subclass aggregate' do
      allow(event_store).to receive(:load_events_for_aggregates).with([:id]).and_return(
        [
          [
            aggregate.event_stream,
            events,
          ],
        ],
      )
      loaded = repository.load_aggregate(:id, Sequent::Core::AggregateRoot)
      expect(loaded.class).to be < Sequent::Core::AggregateRoot
    end

    it 'should fail when the expected type does not match the stored type' do
      allow(event_store).to receive(:load_events_for_aggregates).with([:id]).and_return(
        [
          [
            aggregate.event_stream,
            events,
          ],
        ],
      )
      expect { repository.load_aggregate(:id, DummyAggregate2) }.to raise_error TypeError
    end

    it 'should commit and clear events from aggregates in the identity map' do
      repository.add_aggregate aggregate
      aggregate.uncommitted_events = [:event]
      allow(event_store).to receive(:commit_events).with(:command, [[aggregate.event_stream, [:event]]]).once

      repository.commit(:command)

      expect(aggregate.uncommitted_events).to be_empty
    end

    context 'clear!' do
      it 'fails when uncommitted events are present' do
        repository.add_aggregate aggregate
        aggregate.uncommitted_events = [:event]

        expect { repository.clear! }.to raise_error Sequent::Core::AggregateRepository::HasUncommittedEvents
        expect(Thread.current[Sequent::Core::AggregateRepository::AGGREGATES_KEY]).to_not be_nil
      end

      it 'clears unit of work when no uncommitted events' do
        repository.add_aggregate aggregate

        expect { repository.clear! }.to_not raise_error
        expect(Thread.current[Sequent::Core::AggregateRepository::AGGREGATES_KEY]).to be_nil
      end
    end

    it 'should return aggregates from the identity map after loading from the event store' do
      allow(event_store).to receive(:load_events_for_aggregates).with([aggregate.id]).and_return(
        [
          [
            aggregate.event_stream, events
          ],
        ],
      ).once
      allow(event_store).to receive(:load_events_for_aggregates).with([]).and_return([]).once

      a = repository.load_aggregate(aggregate.id, DummyAggregate)
      b = repository.load_aggregate(aggregate.id, DummyAggregate)
      expect(a).to equal(b)
    end

    it 'should check type when returning aggregate from identity map' do
      allow(event_store).to receive(:load_events_for_aggregates).with([]).and_return([]).once

      repository.add_aggregate aggregate
      expect { repository.load_aggregate(aggregate.id, String) }.to raise_error { |error|
        expect(error).to be_a TypeError
      }
    end

    it 'should prevent different aggregates with the same id from being added' do
      another = DummyAggregate.new(aggregate.id)

      repository.add_aggregate aggregate
      expect do
        repository.add_aggregate another
      end.to raise_error Sequent::Core::AggregateRepository::NonUniqueAggregateId
    end

    it 'should indicate if a aggregate exists' do
      allow(event_store).to receive(:load_events_for_aggregates).with([]).and_return([]).once

      repository.add_aggregate aggregate
      expect(repository.ensure_exists(aggregate.id, DummyAggregate)).to be_truthy
    end

    it 'should raise exception if a aggregate does not exists' do
      allow(event_store).to receive(:load_events_for_aggregates).with([aggregate.id]).and_return([]).once

      expect { repository.ensure_exists(aggregate.id, DummyAggregate) }.to raise_exception Sequent::Core::AggregateRepository::AggregateNotFound
    end

    it 'contains an aggregate' do
      allow(event_store).to receive(:stream_exists?).with(aggregate.id).and_return(true)

      expect(repository.contains_aggregate?(aggregate.id)).to eq(true)
    end

    it 'does not contain an aggregate' do
      allow(event_store).to receive(:stream_exists?).with(aggregate.id).and_return(false)

      expect(repository.contains_aggregate?(aggregate.id)).to eq(false)
    end

    describe '#load_aggregate_for_snapshotting' do
      class MyEvent < Sequent::Core::Event
      end

      context 'without snapshot events' do
        let(:event_1) { MyEvent.new(aggregate_id: aggregate.id, sequence_number: 1) }
        let(:aggregate_stream_with_events) { [aggregate.event_stream, event_1] }

        it 'returns the stream' do
          allow(event_store).to receive(:find_event_stream)
            .with(aggregate.id).and_return(aggregate.event_stream)

          allow(event_store).to receive(:stream_events_for_aggregate)
            .with(aggregate.id, load_until: nil)
            .and_return(aggregate_stream_with_events)

          loaded_aggregate = repository.load_aggregate_for_snapshotting(aggregate.id)
          loaded_aggregate.stream_from_history(aggregate_stream_with_events)

          expect(loaded_aggregate.event_stream).to eq(aggregate.event_stream)
        end
      end
    end

    describe '#load_aggregates' do
      context 'arguments' do
        it 'fails when aggregate_ids is nil' do
          expect { repository.load_aggregates(nil) }.to raise_error ArgumentError
        end

        it 'returns an empty list when aggregate_ids is empty ' do
          expect(repository.load_aggregates([])).to be_empty
        end
      end

      context 'with an empty store' do
        it 'raises an error when nothing is found' do
          allow(event_store).to receive(:load_events_for_aggregates).with([aggregate.id]).and_return([]).once

          expect do
            repository.load_aggregates([aggregate.id])
          end.to raise_error Sequent::Core::AggregateRepository::AggregateNotFound
        end

        it 'returns nil when nothing is found' do
          allow(event_store).to receive(:load_events_for_aggregates).with([aggregate.id]).and_return([]).once

          expect(repository.find_aggregate(aggregate.id)).to be_nil
        end
      end

      context 'with aggregates in the event store' do
        let(:aggregate_stream_with_events) { [aggregate.event_stream, events] }

        let(:aggregate_2) { DummyAggregate.new(Sequent.new_uuid) }
        let(:events_2) { [Sequent::Core::Event.new(aggregate_id: aggregate_2.id, sequence_number: 1)] }
        let(:aggregate_2_stream_with_events) { [aggregate_2.event_stream, events_2] }

        let(:aggregate_3) { DummyAggregate2.new(Sequent.new_uuid) }
        let(:events_3) { [Sequent::Core::Event.new(aggregate_id: aggregate_3.id, sequence_number: 1)] }
        let(:aggregate_3_stream_with_events) { [aggregate_3.event_stream, events_3] }

        it 'returns all the aggregates found' do
          allow(event_store)
            .to(
              receive(:load_events_for_aggregates)
                .with([aggregate.id, aggregate_2.id])
                .and_return([aggregate_stream_with_events, aggregate_2_stream_with_events])
                .once,
            )

          aggregates = repository.load_aggregates([aggregate.id, aggregate_2.id])
          expect(aggregates).to have(2).items

          expect(aggregates[0].event_stream).to eq aggregate.event_stream
          expect(aggregates[0].loaded_events).to eq(events)

          expect(aggregates[1].event_stream).to eq aggregate_2.event_stream
          expect(aggregates[1].loaded_events).to eq(events_2)
        end

        it 'can find an existing aggregate' do
          allow(event_store).to receive(:load_events_for_aggregates)
            .with([aggregate.id])
            .and_return([aggregate_stream_with_events]).once

          expect(repository.find_aggregate(aggregate.id)).to be_present
        end

        it 'raises error even if only one aggregate cannot be found' do
          allow(event_store).to(
            receive(:load_events_for_aggregates)
            .with([aggregate.id, :foo])
            .and_return([aggregate_stream_with_events])
            .once,
          )

          expect do
            repository.load_aggregates(
              [
                aggregate.id,
                :foo,
              ],
            )
          end.to raise_error(
            Sequent::Core::AggregateRepository::AggregateNotFound,
            'Aggregate with id [:foo] not found',
          )
        end

        it 'can handle duplicate input for load_aggregates' do
          allow(event_store).to(
            receive(:load_events_for_aggregates)
            .with([aggregate.id])
            .and_return([aggregate_stream_with_events])
            .once,
          )

          aggregates = repository.load_aggregates([aggregate.id, aggregate.id])
          expect(aggregates).to have(1).items
        end

        it 'fails if one if the aggregates in the identity map is of incorrect type' do
          allow(event_store)
            .to(
              receive(:load_events_for_aggregates)
                .with([aggregate.id])
                .and_return([aggregate_stream_with_events])
                .once,
            )

          expect { repository.load_aggregates([aggregate.id], DummyAggregate2) }.to raise_error TypeError
        end

        it 'fails if one if the aggregates in the events store is not of the requested type' do
          allow(event_store)
            .to(
              receive(:load_events_for_aggregates)
                .with([aggregate.id, aggregate_3.id])
                .and_return([aggregate_stream_with_events, aggregate_3_stream_with_events])
                .once,
            )

          expect { repository.load_aggregates([aggregate.id, aggregate_3.id], DummyAggregate) }.to raise_error TypeError
        end

        it 'can return multiple aggregates of different types' do
          allow(event_store)
            .to(
              receive(:load_events_for_aggregates)
                .with([aggregate.id, aggregate_3.id])
                .and_return([aggregate_stream_with_events, aggregate_3_stream_with_events])
                .once,
            )

          aggregates = repository.load_aggregates([aggregate.id, aggregate_3.id])
          expect(aggregates).to have(2).items

          expect(aggregates[0].event_stream).to eq aggregate.event_stream
          expect(aggregates[0].loaded_events).to eq(events)

          expect(aggregates[1].class).to eq DummyAggregate2
          expect(aggregates[1].event_stream).to eq aggregate_3.event_stream
          expect(aggregates[1].loaded_events).to eq(events_3)
        end

        context 'loaded in the identity map' do
          before :each do
            allow(event_store).to receive(:load_events_for_aggregates).with([]).and_return([]).once
          end

          it 'does not query the event store again' do
            allow(event_store)
              .to(
                receive(:load_events_for_aggregates)
                  .with([aggregate.id, aggregate_2.id])
                  .and_return([aggregate_stream_with_events, aggregate_2_stream_with_events])
                  .once,
              )

            aggregates_1 = repository.load_aggregates([aggregate.id, aggregate_2.id])
            aggregates_2 = repository.load_aggregates([aggregate.id, aggregate_2.id])

            expect(aggregates_1[0]).to equal(aggregates_2[0])
            expect(aggregates_1[1]).to equal(aggregates_2[1])

            # Contains does not query the event store since they are in the identity map already
            expect(repository.contains_aggregate?(aggregate.id)).to be_present
            expect(repository.contains_aggregate?(aggregate_2.id)).to be_present
          end

          it 'fails if one of the aggregates in the identity map is not of the correct type' do
            allow(event_store)
              .to(
                receive(:load_events_for_aggregates)
                  .with([aggregate.id, aggregate_3.id])
                  .and_return([aggregate_stream_with_events, aggregate_3_stream_with_events])
                  .once,
              )

            repository.load_aggregates([aggregate.id, aggregate_3.id])
            expect do
              repository.load_aggregates([aggregate.id, aggregate_3.id], DummyAggregate)
            end.to raise_error TypeError
          end
        end
      end
    end
  end

  context 'Aggregate repository integration test' do
    class DummyCreated < Sequent::Core::Event; end
    class DummyPinged < Sequent::Core::Event; end
    class DummyCommand < Sequent::Core::BaseCommand; end
    class DummyAggregate3 < Sequent::Core::AggregateRoot
      attr_reader :pinged

      enable_snapshots

      def initialize(id)
        super
        apply DummyCreated
      end

      def ping
        apply DummyPinged
      end

      on DummyCreated do
      end

      on DummyPinged do
        @pinged ||= 0
        @pinged += 1
      end
    end

    before do
      repository.clear
    end

    let(:repository) { Sequent.configuration.aggregate_repository }
    let(:aggregate) { DummyAggregate3.new(Sequent.new_uuid) }

    context 'invariants!' do
      class InvariantViolated < StandardError; end
      class DummyInvariantBroken < Sequent::Core::Event; end
      class DummyAggregateWithInvariants < Sequent::Core::AggregateRoot
        attr_reader :invariant_checks

        def initialize(id)
          super
          apply DummyCreated
        end

        def break_invariant
          apply DummyInvariantBroken
        end

        def invariants!
          @invariant_checks = (@invariant_checks || 0) + 1
          fail InvariantViolated, id if @broken
        end

        on DummyCreated do
        end

        on DummyInvariantBroken do
          @broken = true
        end
      end

      class DummyAggregateApplyingInInvariants < Sequent::Core::AggregateRoot
        def initialize(id)
          super
          apply DummyCreated
        end

        def invariants!
          apply DummyPinged
        end

        on DummyCreated do
        end

        on DummyPinged do
        end
      end

      let(:aggregate) { DummyAggregateWithInvariants.new(Sequent.new_uuid) }

      def store_broken_aggregate
        aggregate.break_invariant
        Sequent.configuration.aggregate_invariant_violation_handler = ->(_aggregate, _exception, _phase) {}
        repository.add_aggregate(aggregate)
        repository.commit(DummyCommand.new)
        repository.clear
        Sequent.configuration.aggregate_invariant_violation_handler =
          Sequent::Configuration::DEFAULT_AGGREGATE_INVARIANT_VIOLATION_HANDLER
      end

      it 'checks an aggregate with uncommitted events on commit' do
        repository.add_aggregate(aggregate)
        repository.commit(DummyCommand.new)

        expect(aggregate.invariant_checks).to eq(1)
      end

      it 'does not check an aggregate without uncommitted events on commit' do
        repository.add_aggregate(aggregate)
        repository.commit(DummyCommand.new)
        repository.commit(DummyCommand.new)

        expect(aggregate.invariant_checks).to eq(1)
      end

      it 'checks an aggregate loaded from the event store' do
        repository.add_aggregate(aggregate)
        repository.commit(DummyCommand.new)
        repository.clear

        expect(repository.load_aggregate(aggregate.id).invariant_checks).to eq(1)
      end

      it 'does not check an aggregate loaded from the unit of work' do
        repository.add_aggregate(aggregate)
        repository.commit(DummyCommand.new)
        repository.clear
        repository.load_aggregate(aggregate.id)

        expect(repository.load_aggregate(aggregate.id).invariant_checks).to eq(1)
      end

      it 'raises a violation on commit and stores no events by default' do
        aggregate.break_invariant
        repository.add_aggregate(aggregate)

        expect { repository.commit(DummyCommand.new) }.to raise_error(
          an_instance_of(Sequent::Core::AggregateInvariantViolationError)
            .and(having_attributes(aggregate_type: 'DummyAggregateWithInvariants', aggregate_id: aggregate.id))
            .and(having_attributes(phase: :commit, cause: an_instance_of(InvariantViolated))),
        )
        expect(Sequent.configuration.event_store.stream_exists?(aggregate.id)).to be_falsey
      end

      it 'raises a violation on load by default' do
        store_broken_aggregate

        expect { repository.load_aggregate(aggregate.id) }.to raise_error(
          Sequent::Core::AggregateInvariantViolationError,
          "Invariant violated by aggregate DummyAggregateWithInvariants #{aggregate.id} on load: #{aggregate.id}",
        )
      end

      it 'passes a violation on commit to the configured handler' do
        violations = []
        Sequent.configuration.aggregate_invariant_violation_handler = ->(aggregate, exception, phase) do
          violations << [aggregate, exception, phase]
        end
        aggregate.break_invariant
        repository.add_aggregate(aggregate)
        repository.commit(DummyCommand.new)

        expect(violations).to match([[aggregate, an_instance_of(InvariantViolated), :commit]])
        expect(Sequent.configuration.event_store.stream_exists?(aggregate.id)).to be_truthy
      end

      it 'passes a violation on load to the configured handler' do
        store_broken_aggregate
        violations = []
        Sequent.configuration.aggregate_invariant_violation_handler = ->(aggregate, exception, phase) do
          violations << [aggregate, exception, phase]
        end

        loaded = repository.load_aggregate(aggregate.id)

        expect(violations).to match([[loaded, an_instance_of(InvariantViolated), :load]])
      end

      it 'raises when invariants! applies an event on commit and stores no events' do
        applying = DummyAggregateApplyingInInvariants.new(Sequent.new_uuid)
        repository.add_aggregate(applying)

        expect { repository.commit(DummyCommand.new) }.to raise_error(
          Sequent::Core::AggregateRepository::InvariantsAppliedEvents,
          "DummyAggregateApplyingInInvariants: #{applying.id} applied DummyPinged in invariants!",
        )
        expect(Sequent.configuration.event_store.stream_exists?(applying.id)).to be_falsey
      end

      it 'raises when invariants! applies an event on load' do
        applying = DummyAggregateApplyingInInvariants.new(Sequent.new_uuid)
        Sequent.configuration.event_store.commit_events(
          DummyCommand.new,
          [[applying.event_stream, applying.uncommitted_events]],
        )

        expect { repository.load_aggregate(applying.id) }.to raise_error(
          Sequent::Core::AggregateRepository::InvariantsAppliedEvents,
        )
      end
    end

    context 'with a snapshot that cannot be loaded' do
      let(:dummy_aggregate) { DummyAggregate3.new(Sequent.new_uuid) }

      before do
        dummy_aggregate.ping
        repository.add_aggregate(dummy_aggregate)
        repository.commit(DummyCommand.new)
        snapshot = dummy_aggregate.take_snapshot
        snapshot.data = Base64.encode64('not a marshaled aggregate')
        Sequent.configuration.event_store.store_snapshots([snapshot])
        dummy_aggregate.ping
        repository.commit(DummyCommand.new)
        repository.clear
      end

      it 'raises a SnapshotLoadError by default' do
        expect { repository.load_aggregate(dummy_aggregate.id) }.to raise_error(
          an_instance_of(Sequent::Core::SnapshotLoadError).and(
            having_attributes(
              aggregate_type: 'DummyAggregate3',
              aggregate_id: dummy_aggregate.id,
              snapshot_sequence_number: 3,
              cause: an_instance_of(TypeError),
            ),
          ),
        )
      end

      it 'loads the aggregate from all its events when the handler does not raise' do
        errors = []
        Sequent.configuration.snapshot_load_error_handler = ->(error) { errors << error }

        expect(repository.load_aggregate(dummy_aggregate.id).pinged).to eq(2)
        expect(errors).to match([an_instance_of(Sequent::Core::SnapshotLoadError)])
      end
    end

    context '#load_aggregate_for_snapshotting' do
      it 'loads the aggregate' do
        dummy_aggregate = DummyAggregate3.new(Sequent.new_uuid)

        Sequent.aggregate_repository.add_aggregate(dummy_aggregate)
        Sequent.aggregate_repository.commit(DummyCommand.new)
        Sequent.aggregate_repository.clear

        aggregate = Sequent.aggregate_repository.load_aggregate_for_snapshotting(dummy_aggregate.id)

        expect(aggregate.pinged).to eq(dummy_aggregate.pinged)
      end

      it 'streams the aggregate up until time given' do
        dummy_aggregate = DummyAggregate3.new(Sequent.new_uuid)

        Timecop.travel(1.hour.ago)
        dummy_aggregate.ping
        Timecop.travel(1.hour)
        dummy_aggregate.ping

        Sequent.aggregate_repository.add_aggregate(dummy_aggregate)
        Sequent.aggregate_repository.commit(DummyCommand.new)
        Sequent.aggregate_repository.clear

        aggregate = Sequent.aggregate_repository.load_aggregate_for_snapshotting(
          dummy_aggregate.id,
          load_until: Time.now - 30.minutes,
        )
        expect(aggregate.pinged).to eq(1)
      end

      it 'streams all events, ignoring snapshots' do
        dummy_aggregate = DummyAggregate3.new(Sequent.new_uuid)
        Timecop.travel(1.hour.ago)
        dummy_aggregate.ping

        Sequent.aggregate_repository.add_aggregate(dummy_aggregate)
        Sequent.aggregate_repository.commit(DummyCommand.new)
        snapshot = dummy_aggregate.take_snapshot
        Sequent.configuration.event_store.store_snapshots([snapshot])

        Timecop.travel(30.minutes)
        dummy_aggregate.ping
        Sequent.aggregate_repository.commit(DummyCommand.new)
        Sequent.aggregate_repository.clear

        aggregate = Sequent.aggregate_repository.load_aggregate_for_snapshotting(
          dummy_aggregate.id,
          load_until: Time.now - 10.minutes,
        )
        expect(aggregate.pinged).to eq(1)
      end

      it 'loads the current aggregate' do
        dummy_aggregate = DummyAggregate3.new(Sequent.new_uuid)
        dummy_aggregate.ping
        Sequent.aggregate_repository.add_aggregate(dummy_aggregate)
        Sequent.aggregate_repository.commit(DummyCommand.new)
        snapshot = dummy_aggregate.take_snapshot
        Sequent.configuration.event_store.store_snapshots([snapshot])
        dummy_aggregate.ping
        Sequent.aggregate_repository.commit(DummyCommand.new)
        Sequent.aggregate_repository.clear

        aggregate = Sequent.aggregate_repository.load_aggregates([dummy_aggregate.id])
        expect(aggregate.first.pinged).to eq(2)
      end
    end

    context 'with unique keys' do
      let(:user_id_1) { Sequent.new_uuid }
      let(:user_id_2) { Sequent.new_uuid }

      let(:user_1) { DummyAggregateWithUniqueKeys.new(user_id_1, ssn: '123', email: 'alice@example.com') }
      let(:user_2) { DummyAggregateWithoutEmail.new(user_id_2, ssn: '123') }

      class DummyWithUniqueKeysCreated < Sequent::Core::Event
        attrs ssn: String, email: String
      end

      class DummyAggregateWithUniqueKeys < Sequent::Core::AggregateRoot
        unique_key :user_email, email: -> { @email }
        unique_key :user_ssn, :ssn

        attr_reader :ssn

        def initialize(id, ssn:, email:)
          super(id)
          apply DummyWithUniqueKeysCreated, ssn:, email:
        end

        on DummyWithUniqueKeysCreated do |event|
          @email = event.email
          @ssn = event.ssn
        end
      end

      class DummyWithoutEmailCreated < Sequent::Core::Event
        attrs ssn: String
      end

      class DummyAggregateWithoutEmail < Sequent::Core::AggregateRoot
        # Scopes are enforced across different aggregate types
        unique_key :user_ssn, :ssn

        attr_reader :ssn

        def initialize(id, ssn:)
          super(id)
          apply DummyWithoutEmailCreated, ssn:
        end

        # Just for testing, so no need to use an event to change the state
        def change_ssn(ssn)
          @ssn = ssn
        end

        on DummyWithoutEmailCreated do |event|
          @ssn = event.ssn
        end
      end

      it 'enforces key uniqueness when adding a new aggregate' do
        Sequent.aggregate_repository.add_aggregate(user_1)
        Sequent.aggregate_repository.commit(DummyCommand.new)

        Sequent.aggregate_repository.add_aggregate(user_2)

        expect { Sequent.aggregate_repository.commit(DummyCommand.new) }.to raise_error(
          an_instance_of(Sequent::Core::AggregateKeyNotUniqueError)
            .and(having_attributes(message: /#{user_id_2}/))
            .and(having_attributes(message: /DummyAggregateWithoutEmail/)),
        )
      end

      it 'enforces key uniqueness with the same key scope across different aggregate types' do
        Sequent.aggregate_repository.add_aggregate(user_1)
        Sequent.aggregate_repository.add_aggregate(user_2)

        expect { Sequent.aggregate_repository.commit(DummyCommand.new) }
          .to raise_error Sequent::Core::AggregateKeyNotUniqueError
      end

      describe '#update_unique_keys' do
        def stored_unique_keys
          Sequent::Core::AggregateUniqueKey.where(aggregate_id: user_id_1).pluck(:scope, :key).to_h
        end

        before do
          Sequent.aggregate_repository.add_aggregate(user_1)
          Sequent.aggregate_repository.commit(DummyCommand.new)
          Sequent.aggregate_repository.clear
          Sequent::Core::AggregateUniqueKey.where(aggregate_id: user_id_1).delete_all
        end

        it 'stores the unique keys of the loaded aggregates' do
          user = Sequent.aggregate_repository.load_aggregate(user_id_1)
          Sequent.aggregate_repository.update_unique_keys([user])

          expect(stored_unique_keys).to eq(
            'user_email' => {'email' => 'alice@example.com'},
            'user_ssn' => {'ssn' => '123'},
          )
        end

        it 'fails when the aggregate got events after it was loaded' do
          user = Sequent.aggregate_repository.load_aggregate(user_id_1)
          Sequent.configuration.event_store.commit_events(
            DummyCommand.new,
            [
              [
                Sequent::Core::EventStream.new(aggregate_type: 'DummyAggregateWithUniqueKeys', aggregate_id: user_id_1),
                [
                  DummyWithUniqueKeysCreated.new(
                    aggregate_id: user_id_1,
                    sequence_number: 2,
                    ssn: '456',
                    email: 'b@example.com',
                  ),
                ],
              ],
            ],
          )

          expect { Sequent.aggregate_repository.update_unique_keys([user]) }
            .to raise_error(Sequent::Core::EventStore::OptimisticLockingError)
        end

        it 'fails when an aggregate has events that are not stored' do
          user = DummyAggregateWithUniqueKeys.new(Sequent.new_uuid, ssn: '789', email: 'c@example.com')

          expect { Sequent.aggregate_repository.update_unique_keys([user]) }
            .to raise_error(Sequent::Core::AggregateRepository::HasUncommittedEvents)
        end

        it 'records the committed events as stored' do
          expect(user_1.stored_sequence_number).to eq(1)
        end
      end

      it 'can update unique keys without having to store events' do
        user_a = DummyAggregateWithoutEmail.new(user_id_1, ssn: '456')
        user_b = DummyAggregateWithoutEmail.new(user_id_2, ssn: '123')
        Sequent.aggregate_repository.add_aggregate(user_a)
        Sequent.aggregate_repository.add_aggregate(user_b)
        Sequent.aggregate_repository.commit(DummyCommand.new)

        user_b.change_ssn(user_a.ssn)

        expect do
          Sequent.configuration.event_store.update_unique_keys([user_b.event_stream])
        end.to raise_error(
          an_instance_of(Sequent::Core::AggregateKeyNotUniqueError)
            .and(having_attributes(message: /#{user_id_2}/))
            .and(having_attributes(message: /DummyAggregateWithoutEmail/))
            .and(having_attributes(aggregate_type: 'DummyAggregateWithoutEmail'))
            .and(having_attributes(aggregate_id: user_id_2))
            .and(having_attributes(scope: :user_ssn, key: {ssn: '456'}, existing_aggregate_id: user_id_1)),
        )
      end
    end
  end
end
