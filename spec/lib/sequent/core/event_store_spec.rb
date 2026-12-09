# frozen_string_literal: true

require 'spec_helper'
require 'sequent/support'
require 'postgresql_cursor'

describe Sequent::Core::EventStore do
  class MyEvent < Sequent::Core::Event
    attrs data: String
  end

  class MyAggregate < Sequent::Core::AggregateRoot
    enable_snapshots version: 42, default_threshold: 1

    def event = apply(MyEvent, data: '123')

    on MyEvent do
    end
  end

  after { MyAggregate.enable_snapshots(version: 42, default_threshold: 1) }

  let(:event_store) { Sequent.configuration.event_store }
  let(:aggregate_id) { Sequent.new_uuid }

  def commit_with_unique_keys(aggregate_id, unique_keys)
    event_store.commit_events(
      Sequent::Core::Command.new(aggregate_id:),
      [
        [
          Sequent::Core::EventStream.new(aggregate_type: 'MyAggregate', aggregate_id:, unique_keys:),
          [MyEvent.new(aggregate_id:, sequence_number: 1)],
        ],
      ],
    )
  end

  # Runs the block while another transaction holds the lock +hold_sql+ takes on the row of +held_id+, and returns
  # whether +probe_sql+ could lock the row of +probed_id+ once the block waits for the held lock.
  def lock_available_while_waiting(hold_sql, held_id, probe_sql, probed_id, &)
    held = Queue.new
    release = Queue.new
    holder = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        connection.transaction do
          connection.exec_query(hold_sql, 'hold', [held_id])
          held << true
          release.pop
        end
      end
    end
    held.pop
    worker = Thread.new { ActiveRecord::Base.connection_pool.with_connection(&) }

    connection = ActiveRecord::Base.connection
    50.times do
      break if connection.select_value('SELECT count(*) FROM pg_locks WHERE NOT granted').positive?

      sleep 0.1
    end
    available = true
    connection.transaction do
      connection.exec_query(probe_sql, 'probe', [probed_id])
      fail ActiveRecord::Rollback
    rescue ActiveRecord::LockWaitTimeout
      available = false
      raise ActiveRecord::Rollback
    end
    available
  ensure
    release << true
    [holder, worker].compact.each(&:join)
  end

  context '.configure' do
    it 'can be configured using a ActiveRecord class' do
      Sequent.configuration.stream_record_class = :foo
      expect(Sequent.configuration.stream_record_class).to eq :foo
    end

    it 'can be configured with event_handlers' do
      event_handler_class = Class.new
      Sequent.configure do |config|
        config.event_handlers = [event_handler_class]
      end
      expect(Sequent.configuration.event_handlers).to eq [event_handler_class]
    end

    it 'configuring a second time will reset the configuration' do
      foo = Class.new
      bar = Class.new
      Sequent.configure do |config|
        config.event_handlers = [foo]
      end
      expect(Sequent.configuration.event_handlers).to eq [foo]
      Sequent.configure do |config|
        config.event_handlers << bar
      end
      expect(Sequent.configuration.event_handlers).to eq [bar]
    end
  end

  context 'snapshotting' do
    before do
      event_store.commit_events(
        Sequent::Core::Command.new(aggregate_id: aggregate_id),
        [
          [
            Sequent::Core::EventStream.new(
              aggregate_type: MyAggregate.name,
              aggregate_id: aggregate_id,
            ),
            [
              MyEvent.new(
                aggregate_id: aggregate_id,
                sequence_number: 1,
                created_at: Time.parse('2024-02-29T01:10:12Z'),
                data: "with ' unsafe SQL characters;\n",
              ),
            ],
          ],
        ],
      )
    end

    let(:aggregate) do
      stream, events = event_store.load_events(aggregate_id)
      MyAggregate.load_from_history(stream, events)
    end

    let(:snapshot) do
      snapshot = aggregate.take_snapshot
      snapshot.created_at = Time.parse('2024-02-28T04:12:33Z')
      snapshot
    end

    it 'keeps the precision of the snapshot created_at' do
      Sequent.configuration.time_precision = 6
      precision = ActiveSupport::JSON::Encoding.time_precision
      ActiveSupport::JSON::Encoding.time_precision = 3
      snapshot.created_at = Time.utc(2026, 1, 2, 3, 4, 5.123456r)

      event_store.store_snapshots([snapshot])

      expect(Sequent::Core::SnapshotRecord.where(aggregate_id:).pick(:created_at)).to eq(snapshot.created_at)
    ensure
      ActiveSupport::JSON::Encoding.time_precision = precision
    end

    it 'can mark aggregates for snapshotting when storing new events' do
      aggregate.event # Generate an event so the snapshot is outdated

      event_store.commit_events(
        Sequent::Core::Command.new(aggregate_id: aggregate_id),
        [
          [
            aggregate.event_stream,
            aggregate.uncommitted_events,
          ],
        ],
      )
      expect(event_store.aggregates_that_need_snapshots(nil)).to include(aggregate_id)

      event_store.store_snapshots([snapshot])
      expect(event_store.aggregates_that_need_snapshots(nil)).to be_empty
    end

    context 'storing events of an aggregate with an outdated snapshot' do
      def commit_event(sequence_number, snapshot_outdated_at:)
        event_store.commit_events(
          Sequent::Core::Command.new(aggregate_id:),
          [
            [
              Sequent::Core::EventStream.new(
                aggregate_type: MyAggregate.name,
                aggregate_id:,
                snapshot_outdated_at:,
                snapshot_version: MyAggregate.snapshot_version,
              ),
              [MyEvent.new(aggregate_id:, sequence_number:, data: 'more')],
            ],
          ],
        )
      end

      def snapshot_row
        ActiveRecord::Base.connection.select_one(<<~SQL, 'snapshot_row', [aggregate_id])
          SELECT ctid::text, xmin::text, snapshot_outdated_at FROM aggregates_that_need_snapshots WHERE aggregate_id = $1
        SQL
      end

      it 'keeps the earliest outdated time without writing the row again' do
        commit_event(2, snapshot_outdated_at: Time.parse('2024-03-01T10:00:00Z'))
        stored = snapshot_row

        commit_event(3, snapshot_outdated_at: Time.parse('2024-03-01T11:00:00Z'))

        expect(snapshot_row).to eq(stored)
      end

      it 'stores an earlier outdated time' do
        commit_event(2, snapshot_outdated_at: Time.parse('2024-03-01T10:00:00Z'))
        commit_event(3, snapshot_outdated_at: Time.parse('2024-03-01T09:00:00Z'))

        expect(snapshot_row['snapshot_outdated_at']).to eq(Time.parse('2024-03-01T09:00:00Z'))
      end

      it 'marks the snapshot outdated again after a snapshot was stored' do
        commit_event(2, snapshot_outdated_at: Time.parse('2024-03-01T10:00:00Z'))
        event_store.store_snapshots([snapshot])
        expect(snapshot_row['snapshot_outdated_at']).to be_nil

        commit_event(3, snapshot_outdated_at: Time.parse('2024-03-01T11:00:00Z'))

        expect(snapshot_row['snapshot_outdated_at']).to eq(Time.parse('2024-03-01T11:00:00Z'))
      end
    end

    it 'keeps the earliest outdated time when marking an aggregate for snapshotting again' do
      [Time.parse('2024-03-01T10:00:00Z'), Time.parse('2024-03-01T11:00:00Z')].each do |snapshot_outdated_at|
        event_store.mark_aggregate_for_snapshotting(
          aggregate_id,
          snapshot_version: MyAggregate.snapshot_version,
          snapshot_outdated_at:,
        )
      end

      expect(
        ActiveRecord::Base.connection.select_value(
          'SELECT snapshot_outdated_at FROM aggregates_that_need_snapshots WHERE aggregate_id = $1',
          'snapshot_outdated_at',
          [aggregate_id],
        ),
      ).to eq(Time.parse('2024-03-01T10:00:00Z'))
    end

    it 'limits the number of concurrent aggregates scheduled for snapshotting' do
      event_store.mark_aggregate_for_snapshotting(
        aggregate_id,
        snapshot_version: MyAggregate.snapshot_version,
        snapshot_outdated_at: 1.hour.ago,
      )

      aggregate_id_2 = Sequent.new_uuid
      event_store.commit_events(
        Sequent::Core::Command.new(aggregate_id: aggregate_id_2),
        [
          [
            Sequent::Core::EventStream.new(
              aggregate_type: MyAggregate.name,
              aggregate_id: aggregate_id_2,
              snapshot_outdated_at: 2.minutes.ago,
              snapshot_version: MyAggregate.snapshot_version,
            ),
            [
              MyEvent.new(
                aggregate_id: aggregate_id_2,
                sequence_number: 1,
                created_at: Time.parse('2024-02-30T01:10:12Z'),
                data: "another event\n",
              ),
            ],
          ],
        ],
      )

      expect(event_store.select_aggregates_for_snapshotting(limit: 1)).to include(
        Sequent::Core::AggregateSnapshotNeeded.new(aggregate_id, MyAggregate.name, 42),
      )
      expect(event_store.select_aggregates_for_snapshotting(limit: 1)).to be_empty

      event_store.store_snapshots([snapshot])

      expect(event_store.select_aggregates_for_snapshotting(limit: 1)).to include(
        Sequent::Core::AggregateSnapshotNeeded.new(aggregate_id_2, MyAggregate.name, 42),
      )
      expect(event_store.select_aggregates_for_snapshotting(limit: 1)).to be_empty

      event_store.mark_aggregate_for_snapshotting(
        aggregate_id,
        snapshot_version: MyAggregate.snapshot_version,
        snapshot_outdated_at: 1.minute.ago,
      )

      expect(event_store.select_aggregates_for_snapshotting(limit: 10, reschedule_snapshots_scheduled_before: Time.now))
        .to include(
          Sequent::Core::AggregateSnapshotNeeded.new(aggregate_id, MyAggregate.name, 42),
          Sequent::Core::AggregateSnapshotNeeded.new(aggregate_id_2, MyAggregate.name, 42),
        )
    end

    it 'can no longer find the aggregates that are cleared for snapshotting' do
      event_store.store_snapshots([snapshot])

      event_store.clear_aggregate_for_snapshotting(aggregate_id)
      expect(event_store.aggregates_that_need_snapshots(nil)).to be_empty
      expect(event_store.load_latest_snapshot(aggregate_id)).to eq(nil)

      event_store.mark_aggregate_for_snapshotting(aggregate_id, snapshot_version: MyAggregate.snapshot_version)
      expect(event_store.aggregates_that_need_snapshots(nil)).to include(aggregate_id)
    end

    it 'can no longer find aggregates that are cleared for snapshotting based on latest event timestamp' do
      event_store.store_snapshots([snapshot])

      event_store.clear_aggregates_for_snapshotting_with_last_event_before(Time.now)
      expect(event_store.aggregates_that_need_snapshots(nil)).to be_empty
      expect(event_store.load_latest_snapshot(aggregate_id)).to eq(nil)
    end

    it 'can store and delete snapshots' do
      event_store.store_snapshots([snapshot])

      expect(event_store.aggregates_that_need_snapshots(nil)).to be_empty
      expect(event_store.select_aggregates_for_snapshotting(limit: 1)).to be_empty
      expect(event_store.load_latest_snapshot(aggregate_id)).to eq(snapshot)

      event_store.delete_snapshots_before(aggregate_id, snapshot.sequence_number + 1)

      expect(event_store.load_latest_snapshot(aggregate_id)).to eq(nil)
      expect(event_store.aggregates_that_need_snapshots(nil)).to include(aggregate_id)
      expect(event_store.select_aggregates_for_snapshotting(limit: 1)).to include(
        Sequent::Core::AggregateSnapshotNeeded.new(aggregate_id, MyAggregate.name, 42),
      )
    end

    it 'stores the snapshots of several aggregates given in any order' do
      other_aggregate = MyAggregate.new(Sequent.new_uuid)
      other_aggregate.event
      event_store.commit_events(
        Sequent::Core::Command.new(aggregate_id: other_aggregate.id),
        [[other_aggregate.event_stream, other_aggregate.uncommitted_events]],
      )
      other_snapshot = other_aggregate.take_snapshot
      other_snapshot.created_at = Time.parse('2024-02-28T04:12:33Z')
      snapshots = [snapshot, other_snapshot].sort_by(&:aggregate_id).reverse

      event_store.store_snapshots(snapshots)

      expect(snapshots.map { |s| event_store.load_latest_snapshot(s.aggregate_id) }).to eq(snapshots)
      expect(event_store.aggregates_that_need_snapshots(nil)).to be_empty
    end

    it 'stores snapshots in the order of their aggregate ids' do
      other_aggregate = MyAggregate.new(Sequent.new_uuid)
      other_aggregate.event
      event_store.commit_events(
        Sequent::Core::Command.new(aggregate_id: other_aggregate.id),
        [[other_aggregate.event_stream, other_aggregate.uncommitted_events]],
      )
      snapshots = [snapshot, other_aggregate.take_snapshot].sort_by(&:aggregate_id)
      snapshots.each do |s|
        event_store.mark_aggregate_for_snapshotting(s.aggregate_id, snapshot_version: MyAggregate.snapshot_version)
      end

      available = lock_available_while_waiting(
        'SELECT FROM aggregates_that_need_snapshots WHERE aggregate_id = $1 FOR UPDATE',
        snapshots.first.aggregate_id,
        'SELECT FROM aggregates_that_need_snapshots WHERE aggregate_id = $1 FOR UPDATE NOWAIT',
        snapshots.last.aggregate_id,
      ) do
        event_store.store_snapshots(snapshots.reverse)
      end

      expect(available).to be true
      expect(event_store.aggregates_that_need_snapshots(nil)).to be_empty
    end

    it 'can delete all snapshots' do
      event_store.store_snapshots([snapshot])

      expect(event_store.aggregates_that_need_snapshots(nil)).to be_empty
      expect(event_store.load_latest_snapshot(aggregate_id)).to eq(snapshot)
      expect(event_store.select_aggregates_for_snapshotting(limit: 1)).to be_empty

      event_store.delete_all_snapshots

      expect(event_store.load_latest_snapshot(aggregate_id)).to eq(nil)
      expect(event_store.aggregates_that_need_snapshots(nil)).to include(aggregate_id)
      expect(event_store.select_aggregates_for_snapshotting(limit: 1)).to include(
        Sequent::Core::AggregateSnapshotNeeded.new(aggregate_id, MyAggregate.name, 42),
      )
    end

    context 'deleting all snapshots in batches' do
      let(:aggregates) do
        Array.new(3) do
          MyAggregate.new(Sequent.new_uuid).tap do |aggregate|
            aggregate.event
            event_store.commit_events(
              Sequent::Core::Command.new(aggregate_id: aggregate.id),
              [[aggregate.event_stream, aggregate.uncommitted_events]],
            )
          end
        end
      end

      before do
        event_store.store_snapshots([snapshot, *aggregates.map(&:take_snapshot)])
      end

      def snapshot_count = Sequent::Core::SnapshotRecord.count

      def outdated_aggregate_ids
        ActiveRecord::Base.connection.select_values(
          'SELECT aggregate_id FROM aggregates_that_need_snapshots WHERE snapshot_outdated_at IS NOT NULL',
        )
      end

      it 'deletes every snapshot and marks it outdated' do
        expect(snapshot_count).to eq(4)

        event_store.delete_all_snapshots(batch_size: 3)

        expect(snapshot_count).to eq(0)
        expect(outdated_aggregate_ids).to contain_exactly(aggregate_id, *aggregates.map(&:id))
      end

      it 'locks the aggregates of a batch in the order of their ids' do
        first_id, *, last_id = [aggregate_id, *aggregates.map(&:id)].sort

        available = lock_available_while_waiting(
          'SELECT FROM aggregates_that_need_snapshots WHERE aggregate_id = $1 FOR NO KEY UPDATE',
          first_id,
          'SELECT FROM aggregates_that_need_snapshots WHERE aggregate_id = $1 FOR NO KEY UPDATE NOWAIT',
          last_id,
        ) do
          event_store.delete_all_snapshots(batch_size: 4)
        end

        expect(available).to be true
        expect(snapshot_count).to eq(0)
      end

      it 'locks in the order of the aggregate ids inside a transaction' do
        first_id, *, last_id = [aggregate_id, *aggregates.map(&:id)].sort

        available = lock_available_while_waiting(
          'SELECT FROM aggregates_that_need_snapshots WHERE aggregate_id = $1 FOR NO KEY UPDATE',
          first_id,
          'SELECT FROM aggregates_that_need_snapshots WHERE aggregate_id = $1 FOR NO KEY UPDATE NOWAIT',
          last_id,
        ) do
          ActiveRecord::Base.transaction { event_store.delete_all_snapshots(batch_size: 1) }
        end

        expect(available).to be true
        expect(snapshot_count).to eq(0)
      end
    end

    context 'aggregate type of aggregates that need snapshots' do
      let(:other_aggregate_id) { Sequent.new_uuid }

      def type_id(aggregate_type)
        ActiveRecord::Base.connection.select_value(
          'SELECT id FROM aggregate_types WHERE type = $1',
          'type_id',
          [aggregate_type],
        )
      end

      def stored_type_ids
        ActiveRecord::Base.connection.select_rows(
          'SELECT aggregate_id, snapshot_version, aggregate_type_id FROM aggregates_that_need_snapshots',
        ).to_h { |id, version, type_id| [[id, version], type_id] }
      end

      def commit_other_aggregate
        event_store.commit_events(
          Sequent::Core::Command.new(aggregate_id: other_aggregate_id),
          [
            [
              Sequent::Core::EventStream.new(
                aggregate_type: 'MyOtherAggregate',
                aggregate_id: other_aggregate_id,
                snapshot_outdated_at: Time.now,
                snapshot_version: 1,
              ),
              [MyEvent.new(aggregate_id: other_aggregate_id, sequence_number: 1, data: 'other')],
            ],
          ],
        )
      end

      it 'is stored when storing events of an aggregate that needs a snapshot' do
        commit_other_aggregate

        expect(type_id('MyOtherAggregate')).not_to eq(type_id('MyAggregate'))
        expect(stored_type_ids).to eq({[other_aggregate_id, 1] => type_id('MyOtherAggregate')})
      end

      it 'is stored when storing a snapshot' do
        event_store.store_snapshots([snapshot])

        expect(stored_type_ids).to eq({[aggregate_id, 42] => type_id('MyAggregate')})
      end

      it 'is stored when marking an aggregate for snapshotting' do
        commit_other_aggregate
        event_store.mark_aggregate_for_snapshotting(aggregate_id, snapshot_version: 7)

        expect(stored_type_ids).to eq(
          {
            [other_aggregate_id, 1] => type_id('MyOtherAggregate'),
            [aggregate_id, 7] => type_id('MyAggregate'),
          },
        )
      end

      it 'is copied when registering a new snapshot version' do
        commit_other_aggregate
        event_store.mark_aggregate_for_snapshotting(aggregate_id, snapshot_version: 7)

        MyAggregate.enable_snapshots version: 8
        event_store.register_snapshot_versions!

        expect(stored_type_ids).to eq(
          {
            [other_aggregate_id, 1] => type_id('MyOtherAggregate'),
            [aggregate_id, 7] => type_id('MyAggregate'),
            [aggregate_id, 8] => type_id('MyAggregate'),
          },
        )
      end

      it 'registers a snapshot version while another transaction stores the same version' do
        event_store.mark_aggregate_for_snapshotting(aggregate_id, snapshot_version: 7)
        MyAggregate.enable_snapshots version: 8

        stored = Queue.new
        release = Queue.new
        other = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            ActiveRecord::Base.transaction do
              event_store.mark_aggregate_for_snapshotting(aggregate_id, snapshot_version: 8)
              stored << true
              release.pop
            end
          end
        end
        stored.pop
        releaser = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do |connection|
            50.times do
              break if connection.select_value('SELECT count(*) FROM pg_locks WHERE NOT granted').positive?

              sleep 0.1
            end
            release << true
          end
        end

        expect { event_store.register_snapshot_versions! }.not_to raise_error
        expect(stored_type_ids.keys).to contain_exactly([aggregate_id, 7], [aggregate_id, 8])
      ensure
        release << true
        [other, releaser].compact.each(&:join)
      end

      it 'is used to delete the snapshot versions that are not registered' do
        commit_other_aggregate
        event_store.mark_aggregate_for_snapshotting(aggregate_id, snapshot_version: 7)
        event_store.mark_aggregate_for_snapshotting(aggregate_id, snapshot_version: 42)

        MyAggregate.enable_snapshots version: 42
        event_store.delete_outdated_snapshot_versions

        expect(stored_type_ids.keys).to contain_exactly([other_aggregate_id, 1], [aggregate_id, 42])
      end
    end

    context 'versioned snapshots' do
      let(:snapshot_v1) do
        snapshot = aggregate.take_snapshot
        snapshot.created_at = Time.parse('2024-02-28T04:12:33Z')
        snapshot.snapshot_version = 1
        snapshot
      end

      let(:snapshot_v2) do
        snapshot = aggregate.take_snapshot
        snapshot.created_at = Time.parse('2024-02-28T04:12:33Z')
        snapshot.snapshot_version = 2
        snapshot
      end

      SnapshotRecord = Sequent::Core::SnapshotRecord

      it 'can store both snapshot versions' do
        event_store.store_snapshots([snapshot_v1, snapshot_v2])

        MyAggregate.enable_snapshots version: 1
        expect(event_store.load_latest_snapshot(aggregate_id)).to eq(snapshot_v1)

        MyAggregate.enable_snapshots version: 2
        expect(event_store.load_latest_snapshot(aggregate_id)).to eq(snapshot_v2)
      end

      it 'can delete lower snapshot versions' do
        event_store.store_snapshots([snapshot_v1, snapshot_v2])

        MyAggregate.enable_snapshots version: 2
        expect { subject.delete_outdated_snapshot_versions }.to change(SnapshotRecord, :count).by(-1)

        expect(SnapshotRecord.find_by(aggregate_id:)).to have_attributes(snapshot_version: 2)

        MyAggregate.enable_snapshots version: 3
        expect { subject.delete_outdated_snapshot_versions }.to change(SnapshotRecord, :count).by(-1)
      end

      it 'keeps higher snapshot versions, which newer code may still use' do
        event_store.store_snapshots([snapshot_v1, snapshot_v2])

        MyAggregate.enable_snapshots version: 1
        expect { subject.delete_outdated_snapshot_versions }.not_to change(SnapshotRecord, :count)
      end

      it 'deletes the lower snapshot versions under the deprecated name, with a warning' do
        event_store.store_snapshots([snapshot_v1, snapshot_v2])

        MyAggregate.enable_snapshots version: 2
        expect { subject.delete_unknown_snapshot_versions }
          .to change(SnapshotRecord, :count).by(-1)
          .and output(/\[DEPRECATED\] use `delete_outdated_snapshot_versions`/).to_stderr
      end

      it 'loads the event stream using the correct snapshot version' do
        event_store.store_snapshots([snapshot_v1, snapshot_v2])

        MyAggregate.enable_snapshots version: 4
        expect(subject.load_events(aggregate_id)[1][0]).to be_a(MyEvent)

        MyAggregate.enable_snapshots version: 1
        expect(subject.load_events(aggregate_id)[1][0])
          .to be_a(Sequent::Core::SnapshotEvent).and(have_attributes(snapshot_version: 1))

        MyAggregate.enable_snapshots version: 2
        expect(subject.load_events(aggregate_id)[1][0])
          .to be_a(Sequent::Core::SnapshotEvent).and(have_attributes(snapshot_version: 2))
      end

      it 'selects aggregates for snapshotting using the correct snapshot version' do
        expect(event_store.select_aggregates_for_snapshotting(limit: 1)).to be_empty

        event_store.mark_aggregate_for_snapshotting(aggregate_id, snapshot_version: 2)

        MyAggregate.enable_snapshots version: 1
        expect(event_store.select_aggregates_for_snapshotting(limit: 1)).to be_empty

        MyAggregate.enable_snapshots version: 2
        expect(event_store.select_aggregates_for_snapshotting(limit: 1)).to contain_exactly(
          Sequent::Core::AggregateSnapshotNeeded.new(aggregate_id, MyAggregate.name, 2),
        )
      end

      it 'marks aggregates for snapshotting using the correct snapshot version when storing events' do
        MyAggregate.enable_snapshots version: 2

        event_store.commit_events(
          Sequent::Core::Command.new(aggregate_id:),
          [
            [
              Sequent::Core::EventStream.new(
                aggregate_type: 'MyAggregate',
                aggregate_id:,
                snapshot_outdated_at: Time.now,
                snapshot_version: MyAggregate.snapshot_version,
              ),
              [
                MyEvent.new(
                  aggregate_id:,
                  sequence_number: 2,
                  created_at: Time.parse('2024-02-30T01:10:12Z'),
                  data: "another event\n",
                ),
              ],
            ],
          ],
        )

        expect(event_store.select_aggregates_for_snapshotting(limit: 1)).to contain_exactly(
          Sequent::Core::AggregateSnapshotNeeded.new(aggregate_id, MyAggregate.name, 2),
        )

        MyAggregate.enable_snapshots version: 1
        expect(event_store.select_aggregates_for_snapshotting(limit: 1)).to be_empty

        MyAggregate.enable_snapshots version: 3
        expect(event_store.select_aggregates_for_snapshotting(limit: 1)).to be_empty

        subject.register_snapshot_versions!
        expect(event_store.select_aggregates_for_snapshotting(limit: 1)).to contain_exactly(
          Sequent::Core::AggregateSnapshotNeeded.new(aggregate_id, MyAggregate.name, 3),
        )
      end
    end
  end

  describe '#register_types!' do
    it 'registers the aggregate, command and event types' do
      stub_const('RegisterTypesAggregate', Class.new(Sequent::Core::AggregateRoot))
      stub_const('RegisterTypesCommand', Class.new(Sequent::Core::Command))
      stub_const('RegisterTypesEvent', Class.new(Sequent::Core::Event))

      event_store.register_types!(
        aggregate_classes: [RegisterTypesAggregate],
        command_classes: [RegisterTypesCommand],
        event_classes: [RegisterTypesEvent],
      )

      expect(Sequent::Internal::AggregateType.where(type: 'RegisterTypesAggregate')).to exist
      expect(Sequent::Internal::CommandType.where(type: 'RegisterTypesCommand')).to exist
      expect(Sequent::Internal::EventType.where(type: 'RegisterTypesEvent')).to exist
    end
  end

  describe '#update_unique_keys' do
    before do
      event_store.commit_events(
        Sequent::Core::Command.new(aggregate_id:),
        [
          [
            Sequent::Core::EventStream.new(aggregate_type: 'MyAggregate', aggregate_id:),
            [MyEvent.new(aggregate_id:, sequence_number: 1, created_at: Time.parse('2024-02-29T01:10:12Z'))],
          ],
        ],
      )
    end

    let(:event_stream) do
      Sequent::Core::EventStream.new(
        aggregate_type: 'MyAggregate',
        aggregate_id:,
        unique_keys: {email: 'a@example.com'},
      )
    end

    it 'stores the unique keys of an aggregate loaded at its latest version' do
      event_store.update_unique_keys([event_stream.with(aggregate_version: 1)])

      expect(event_store.find_aggregate_id_by_unique_key(:email, 'a@example.com')).to eq(aggregate_id)
    end

    it 'fails when events were stored after the version the aggregate was loaded at' do
      expect { event_store.update_unique_keys([event_stream.with(aggregate_version: 0)]) }
        .to raise_error(Sequent::Core::EventStore::OptimisticLockingError)

      expect(event_store.find_aggregate_id_by_unique_key(:email, 'a@example.com')).to be_nil
    end

    it 'fails when events are stored while it waits for the lock on the aggregate' do
      stored = Queue.new
      release = Queue.new
      other = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ActiveRecord::Base.transaction do
            event_store.commit_events(
              Sequent::Core::Command.new(aggregate_id:),
              [
                [
                  Sequent::Core::EventStream.new(aggregate_type: 'MyAggregate', aggregate_id:),
                  [MyEvent.new(aggregate_id:, sequence_number: 2, created_at: Time.parse('2024-02-29T01:10:13Z'))],
                ],
              ],
            )
            stored << true
            release.pop
          end
        end
      end
      stored.pop
      releaser = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |connection|
          50.times do
            break if connection.select_value('SELECT count(*) FROM pg_locks WHERE NOT granted').positive?

            sleep 0.1
          end
          release << true
        end
      end

      expect { event_store.update_unique_keys([event_stream.with(aggregate_version: 1)]) }
        .to raise_error(Sequent::Core::EventStore::OptimisticLockingError)
    ensure
      release << true
      [other, releaser].compact.each(&:join)
    end

    it 'fails with OptimisticLockingError when a concurrent call stores a key of the same aggregate' do
      stored = Queue.new
      release = Queue.new
      other = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ActiveRecord::Base.transaction do
            event_store.update_unique_keys([event_stream])
            stored << true
            release.pop
          end
        end
      end
      stored.pop
      releaser = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |connection|
          50.times do
            break if connection.select_value('SELECT count(*) FROM pg_locks WHERE NOT granted').positive?

            sleep 0.1
          end
          release << true
        end
      end

      expect { event_store.update_unique_keys([event_stream.with(unique_keys: {email: 'b@example.com'})]) }
        .to raise_error(Sequent::Core::EventStore::OptimisticLockingError) { |error|
          expect(error.cause).to be_a(ActiveRecord::RecordNotUnique)
          expect(error.cause.message).to include('aggregate_unique_keys_pkey')
        }
    ensure
      release << true
      [other, releaser].compact.each(&:join)
    end

    context 'with a key held by another aggregate' do
      let(:other_aggregate_id) { Sequent.new_uuid }

      before { commit_with_unique_keys(other_aggregate_id, {email: 'a@example.com'}) }

      it 'fails and names the aggregate that holds the key' do
        expect { event_store.update_unique_keys([event_stream]) }.to raise_error(
          an_instance_of(Sequent::Core::AggregateKeyNotUniqueError).and(
            having_attributes(
              message: "duplicate unique key value for aggregate MyAggregate #{aggregate_id}",
              aggregate_type: 'MyAggregate',
              aggregate_id:,
              scope: :email,
              key: 'a@example.com',
              existing_aggregate_id: other_aggregate_id,
            ),
          ),
        )
      end

      it 'stores the key when the other aggregate gives it up in the same call' do
        other_stream = Sequent::Core::EventStream.new(
          aggregate_type: 'MyAggregate',
          aggregate_id: other_aggregate_id,
          unique_keys: {email: 'b@example.com'},
        )

        event_store.update_unique_keys([event_stream, other_stream])

        expect(event_store.find_aggregate_id_by_unique_key(:email, 'a@example.com')).to eq(aggregate_id)
        expect(event_store.find_aggregate_id_by_unique_key(:email, 'b@example.com')).to eq(other_aggregate_id)
      end

      it 'swaps keys between aggregates in the same call' do
        event_store.update_unique_keys([event_stream.with(unique_keys: {email: 'b@example.com'})])
        other_stream = Sequent::Core::EventStream.new(
          aggregate_type: 'MyAggregate',
          aggregate_id: other_aggregate_id,
          unique_keys: {email: 'b@example.com'},
        )

        event_store.update_unique_keys([event_stream, other_stream])

        expect(event_store.find_aggregate_id_by_unique_key(:email, 'a@example.com')).to eq(aggregate_id)
        expect(event_store.find_aggregate_id_by_unique_key(:email, 'b@example.com')).to eq(other_aggregate_id)
      end
    end

    it 'fails when the aggregate does not exist' do
      expect { event_store.update_unique_keys([event_stream.with(aggregate_id: Sequent.new_uuid)]) }
        .to raise_error(ActiveRecord::InvalidForeignKey, /update_unique_keys: aggregate .* does not exist/)
    end

    it 'replaces a changed key' do
      event_store.update_unique_keys([event_stream])
      event_store.update_unique_keys([event_stream.with(unique_keys: {email: 'b@example.com'})])

      expect(event_store.find_aggregate_id_by_unique_key(:email, 'a@example.com')).to be_nil
      expect(event_store.find_aggregate_id_by_unique_key(:email, 'b@example.com')).to eq(aggregate_id)
    end

    it 'does not rewrite an unchanged key' do
      stored_row_version = -> { Sequent::Core::AggregateUniqueKey.where(aggregate_id:).pick(Arel.sql('xmin::text')) }
      event_store.update_unique_keys([event_stream])
      row_version = stored_row_version.call

      event_store.update_unique_keys([event_stream])

      expect(stored_row_version.call).to eq(row_version)
    end
  end

  describe '#commit_events' do
    before do
      event_store.commit_events(
        Sequent::Core::Command.new(aggregate_id: aggregate_id),
        [
          [
            Sequent::Core::EventStream.new(
              aggregate_type: 'MyAggregate',
              aggregate_id: aggregate_id,
              snapshot_outdated_at: Time.now,
            ),
            [
              MyEvent.new(
                aggregate_id: aggregate_id,
                sequence_number: 1,
                created_at: Time.parse('2024-02-29T01:10:12Z'),
                data: "with ' unsafe SQL characters;\n",
              ),
            ],
          ],
        ],
      )
    end

    it 'can store events' do
      stream, events = event_store.load_events aggregate_id

      expect(stream.aggregate_type).to eq('MyAggregate')
      expect(stream.aggregate_id).to eq(aggregate_id)
      expect(events.first.aggregate_id).to eq(aggregate_id)
      expect(events.first.sequence_number).to eq(1)
      expect(events.first.data).to eq("with ' unsafe SQL characters;\n")
    end

    it 'stores the event as JSON object' do
      # Test to ensure stored data is not accidentally doubly-encoded,
      # so query database directly instead of using `load_event`.
      row = ActiveRecord::Base.connection.exec_query(
        "SELECT event_json, event_json->>'data' AS data FROM event_records \
          WHERE aggregate_id = $1 and sequence_number = $2",
        'query_event',
        [aggregate_id, 1],
      ).first

      expect(row['data']).to eq("with ' unsafe SQL characters;\n")
      json = Sequent::Core::Json.strict_load(row['event_json'])
      expect(json['aggregate_id']).to eq(aggregate_id)
      expect(json['sequence_number']).to eq(1)
    end

    it 'fails with AggregateKeyNotUniqueError when another aggregate holds a unique key' do
      holder_id = Sequent.new_uuid
      claimant_id = Sequent.new_uuid
      commit_with_unique_keys(holder_id, {email: 'a@example.com'})

      expect { commit_with_unique_keys(claimant_id, {email: 'a@example.com'}) }.to raise_error(
        an_instance_of(Sequent::Core::AggregateKeyNotUniqueError)
          .and(having_attributes(aggregate_id: claimant_id, existing_aggregate_id: holder_id)),
      )
      expect(event_store.load_events(claimant_id)).to be_nil
    end

    it 'stores events with unique keys without starting a subtransaction' do
      subtransactions = ActiveRecord::Base.transaction do
        3.times { commit_with_unique_keys(Sequent.new_uuid, {email: Sequent.new_uuid}) }
        ActiveRecord::Base.connection.select_value(<<~SQL)
          SELECT s.subxact_count
            FROM pg_stat_get_backend_idset() AS b (id), pg_stat_get_backend_subxact(b.id) AS s
           WHERE pg_stat_get_backend_pid(b.id) = pg_backend_pid()
        SQL
      end

      expect(subtransactions).to eq(0)
    end

    it 'fails with OptimisticLockingError when RecordNotUnique' do
      expect do
        event_store.commit_events(
          Sequent::Core::Command.new(aggregate_id:),
          [
            [
              Sequent::Core::EventStream.new(
                aggregate_type: 'MyAggregate',
                aggregate_id:,
              ),
              [
                MyEvent.new(aggregate_id:, sequence_number: 2),
                MyEvent.new(aggregate_id:, sequence_number: 2),
              ],
            ],
          ],
        )
      end.to raise_error(Sequent::Core::EventStore::OptimisticLockingError) { |error|
        expect(error.cause).to be_a(ActiveRecord::RecordNotUnique)
      }
    end

    it 'can query events stored since a marked position' do
      event = MyEvent.new(
        aggregate_id:,
        sequence_number: 2,
        created_at: Time.parse('2024-02-29T02:10:12Z'),
        data: "another event\n",
      )
      mark = event_store.position_mark

      event_store.commit_events(
        Sequent::Core::Command.new(aggregate_id:),
        [
          [
            Sequent::Core::EventStream.new(
              aggregate_type: 'MyAggregate',
              aggregate_id:,
              snapshot_outdated_at: Time.now,
            ),
            [event],
          ],
        ],
      )

      events, updated_mark = event_store.load_events_since_marked_position(mark)

      expect(updated_mark).to_not eq(mark)
      expect(events).to eq([event])

      expect(event_store.load_events_since_marked_position(updated_mark)[0]).to be_empty
    end

    it 'fails if the first event does not have sequence number 1' do
      new_id = Sequent.new_uuid
      expect do
        event_store.commit_events(
          Sequent::Core::Command.new(aggregate_id:),
          [
            [
              Sequent::Core::EventStream.new(
                aggregate_type: 'MyAggregate',
                aggregate_id: new_id,
              ),
              [
                MyEvent.new(
                  aggregate_id: new_id,
                  sequence_number: 2,
                  created_at: Time.parse('2024-02-29T02:10:12Z'),
                  data: "another event\n",
                ),
              ],
            ],
          ],
        )
      end.to raise_error(ActiveRecord::StatementInvalid)
    end

    it 'fails if the next event has a sequence number gap with the last event' do
      new_id = Sequent.new_uuid
      stream = Sequent::Core::EventStream.new(
        aggregate_type: 'MyAggregate',
        aggregate_id: new_id,
      )
      event = MyEvent.new(
        aggregate_id: new_id,
        sequence_number: 1,
        created_at: Time.parse('2024-02-29T02:10:12Z'),
        data: "another event\n",
      )

      event_store.commit_events(
        Sequent::Core::Command.new(aggregate_id:),
        [
          [stream, [event]],
        ],
      )

      expect do
        event_store.commit_events(
          Sequent::Core::Command.new(aggregate_id:),
          [
            [stream, [event.copy(sequence_number: 3)]],
          ],
        )
      end.to raise_error(ActiveRecord::StatementInvalid)
    end

    it 'https://github.com/zilverline/sequent/issues/514 is fixed' do
      new_id = Sequent.new_uuid
      stream = Sequent::Core::EventStream.new(
        aggregate_type: 'MyAggregate',
        aggregate_id: new_id,
      )
      events = (1..8).map { |i| MyEvent.new(aggregate_id: new_id, sequence_number: i) }

      event_store.commit_events(
        Sequent::Core::Command.new(aggregate_id:),
        [
          [stream, events],
        ],
      )

      expect do
        event_store.commit_events(
          Sequent::Core::Command.new(aggregate_id:),
          [
            [
              stream,
              [
                MyEvent.new(aggregate_id: new_id, sequence_number: 9),
                MyEvent.new(aggregate_id: new_id, sequence_number: 10),
              ],
            ],
          ],
        )
      end.to change(Sequent::Core::EventRecord, :count).by(2)
    end
  end

  describe '#permanently_delete_events' do
    before do
      event_store.commit_events(
        Sequent::Core::Command.new(aggregate_id:),
        [
          [
            Sequent::Core::EventStream.new(
              aggregate_type: 'MyAggregate',
              aggregate_id:,
            ),
            [MyEvent.new(aggregate_id:, sequence_number: 1)],
          ],
        ],
      )
    end

    context 'should save deleted and updated events' do
      it 'saves updated events into separate table' do
        ActiveRecord::Base.connection.exec_update(
          "UPDATE events SET event_json = '{}' WHERE aggregate_id = $1",
          'update event',
          [aggregate_id],
        )

        saved_events = ActiveRecord::Base.connection.exec_query(
          'SELECT * FROM saved_event_records WHERE aggregate_id = $1',
          'saved_events',
          [aggregate_id],
        ).to_a

        expect(saved_events.size).to eq(1)
        expect(saved_events[0]['operation']).to eq('U')
        expect(saved_events[0]['event_type']).to eq('MyEvent')
        expect(saved_events[0]['sequence_number']).to eq(1)
        expect(saved_events[0]['event_json']).to eq('{"data": null}')
      end
      it 'saves deleted events into separate table' do
        event_store.permanently_delete_event_stream(aggregate_id)

        saved_events = ActiveRecord::Base.connection.exec_query(
          'SELECT * FROM saved_event_records WHERE aggregate_id = $1',
          'saved_events',
          [aggregate_id],
        ).to_a

        expect(saved_events.size).to eq(1)
        expect(saved_events[0]['operation']).to eq('D')
        expect(saved_events[0]['event_type']).to eq('MyEvent')
        expect(saved_events[0]['sequence_number']).to eq(1)
        expect(saved_events[0]['event_json']).to eq('{"data": null}')
      end
    end

    it 'deletes the event streams of several aggregates given in any order' do
      other_ids = Array.new(3) { Sequent.new_uuid }
      other_ids.each do |id|
        event_store.commit_events(
          Sequent::Core::Command.new(aggregate_id: id),
          [
            [
              Sequent::Core::EventStream.new(aggregate_type: 'MyAggregate', aggregate_id: id),
              [MyEvent.new(aggregate_id: id, sequence_number: 1)],
            ],
          ],
        )
      end
      deleted_ids = [aggregate_id, *other_ids.first(2)].sort.reverse

      event_store.permanently_delete_event_streams(deleted_ids)

      expect(deleted_ids.map { |id| event_store.stream_exists?(id) }).to all(be false)
      expect(event_store.stream_exists?(other_ids.last)).to be true
    end

    it 'locks the aggregates in the order of their ids' do
      # Sorts before aggregate_id while its row comes after it in the table.
      other_id = '00000000-0000-4000-8000-000000000000'
      event_store.commit_events(
        Sequent::Core::Command.new(aggregate_id: other_id),
        [
          [
            Sequent::Core::EventStream.new(aggregate_type: 'MyAggregate', aggregate_id: other_id),
            [MyEvent.new(aggregate_id: other_id, sequence_number: 1)],
          ],
        ],
      )
      first_id, last_id = [aggregate_id, other_id].sort

      available = lock_available_while_waiting(
        'SELECT FROM aggregates WHERE aggregate_id = $1 FOR NO KEY UPDATE',
        first_id,
        'SELECT FROM aggregates WHERE aggregate_id = $1 FOR NO KEY UPDATE NOWAIT',
        last_id,
      ) do
        event_store.permanently_delete_event_streams([last_id, first_id])
      end

      expect(available).to be true
      expect([first_id, last_id].map { |id| event_store.stream_exists?(id) }).to all(be false)
    end

    context '#events_exists?' do
      it 'gets true for an existing aggregate' do
        expect(event_store.events_exists?(aggregate_id)).to eq(true)
      end

      it 'gets false for an non-existing aggregate' do
        expect(event_store.events_exists?(Sequent.new_uuid)).to eq(false)
      end

      it 'gets false after deletion' do
        event_store.permanently_delete_event_stream(aggregate_id)
        expect(event_store.events_exists?(aggregate_id)).to eq(false)
      end
    end
  end

  describe 'event_streams' do
    context '#stream_exists?' do
      before do
        event_store.commit_events(
          Sequent::Core::Command.new(aggregate_id: aggregate_id),
          [
            [
              Sequent::Core::EventStream.new(
                aggregate_type: 'MyAggregate',
                aggregate_id: aggregate_id,
              ),
              [MyEvent.new(aggregate_id: aggregate_id, sequence_number: 1)],
            ],
          ],
        )
      end

      it 'gets true for an existing aggregate' do
        expect(event_store.stream_exists?(aggregate_id)).to eq(true)
      end

      it 'gets false for an non-existing aggregate' do
        expect(event_store.stream_exists?(Sequent.new_uuid)).to eq(false)
      end

      it 'gets false after deletion' do
        event_store.permanently_delete_event_stream(aggregate_id)
        expect(event_store.stream_exists?(aggregate_id)).to eq(false)
      end
    end

    context '#event_streams_enumerator' do
      let(:event_streams) do
        Array.new(20) do |i|
          Sequent::Core::EventStream.new(
            aggregate_type: "MyAggregate#{i / 10}",
            aggregate_id: Sequent.new_uuid,
            events_partition_key: (i / 5).to_s,
          )
        end
      end
      let(:ordered_aggregate_ids) do
        event_streams
          .map(&:aggregate_id)
          .sort
      end

      let(:group_size) { 100 }

      before do
        event_store.commit_events(
          Sequent::Core::Command.new(aggregate_id:),
          event_streams.map do |s|
            [s, [MyEvent.new(aggregate_id: s.aggregate_id, sequence_number: 1)]]
          end,
        )
      end

      context 'fewer aggregates than group size' do
        let(:group_size) { 100 }

        it 'finds all event streams at once' do
          subject = event_store.event_streams_enumerator(group_size:)
          aggregate_ids = subject.next
          expect(aggregate_ids).to eq(ordered_aggregate_ids)
          expect { subject.next }.to raise_error(StopIteration)
        end

        it 'finds all event streams of a specific type' do
          subject = event_store.event_streams_enumerator(aggregate_type: 'MyAggregate0', group_size:)
          aggregate_ids = subject.next
          expect(aggregate_ids).to eq(
            event_streams
              .select { |s| s.aggregate_type == 'MyAggregate0' }
              .map(&:aggregate_id)
              .sort,
          )
          expect { subject.next }.to raise_error(StopIteration)
        end
      end

      context 'more aggregates than group size' do
        let(:group_size) { 15 }

        it 'finds all event streams' do
          subject = event_store.event_streams_enumerator(group_size:)
          aggregate_ids = subject.next
          expect(aggregate_ids).to eq(ordered_aggregate_ids[0...group_size])
          aggregate_ids = subject.next
          expect(aggregate_ids).to eq(ordered_aggregate_ids[group_size..])
          expect { subject.next }.to raise_error(StopIteration)
        end

        it 'finds all event streams of a specific type' do
          subject = event_store.event_streams_enumerator(aggregate_type: 'MyAggregate1', group_size:)
          aggregate_ids = subject.next
          expect(aggregate_ids).to eq(
            event_streams
              .select { |s| s.aggregate_type == 'MyAggregate1' }
              .map(&:aggregate_id)
              .sort,
          )
          expect { subject.next }.to raise_error(StopIteration)
        end
      end
    end
  end

  describe '#load_events' do
    it 'returns nil for non existing aggregates' do
      stream, events = event_store.load_events(aggregate_id)
      expect(stream).to be_nil
      expect(events).to be_nil
    end

    it 'returns the stream and events for existing aggregates' do
      event_store.commit_events(
        Sequent::Core::Command.new(aggregate_id: aggregate_id),
        [
          [
            Sequent::Core::EventStream.new(aggregate_type: 'MyAggregate', aggregate_id: aggregate_id),
            [MyEvent.new(aggregate_id: aggregate_id, sequence_number: 1)],
          ],
        ],
      )
      stream, events = event_store.load_events(aggregate_id)
      expect(stream).to be
      expect(events).to be

      expect(event_store.load_event(aggregate_id, events.first.sequence_number)).to eq(events.first)
    end

    context 'with a time precision that differs from ActiveSupport' do
      around do |example|
        precision = ActiveSupport::JSON::Encoding.time_precision
        example.run
      ensure
        ActiveSupport::JSON::Encoding.time_precision = precision
      end

      it 'keeps the precision of the event created_at' do
        Sequent.configuration.time_precision = 6
        ActiveSupport::JSON::Encoding.time_precision = 3
        created_at = Time.utc(2026, 1, 2, 3, 4, 5.123456r)

        event_store.commit_events(
          Sequent::Core::Command.new(aggregate_id: aggregate_id),
          [
            [
              Sequent::Core::EventStream.new(aggregate_type: 'MyAggregate', aggregate_id: aggregate_id),
              [MyEvent.new(aggregate_id: aggregate_id, sequence_number: 1, created_at: created_at)],
            ],
          ],
        )

        _, events = event_store.load_events(aggregate_id)
        expect(events.first.created_at).to eq(created_at)
      end
    end

    context 'changing the partition_key and loading concurrently' do
      before do
        event_store.commit_events(
          Sequent::Core::Command.new(aggregate_id: aggregate_id),
          [
            [
              Sequent::Core::EventStream.new(
                aggregate_type: 'MyAggregate',
                aggregate_id: aggregate_id,
                events_partition_key: 'Y24',
              ),
              [MyEvent.new(aggregate_id: aggregate_id, sequence_number: 1)],
            ],
          ],
        )
      end
      let(:thread_stopper) do
        Class.new do
          def initialize
            @stop = false
          end
          def stopped?
            @stop
          end
          def stop
            @stop = true
          end
        end
      end

      it 'will still allow to load the events' do
        stopper = thread_stopper.new

        reader_thread = Thread.new do
          events = []
          ActiveRecord::Base.connection_pool.with_connection do
            until stopper.stopped?
              ActiveRecord::Base.transaction do
                events << event_store.load_events(aggregate_id)&.first
              end
              sleep(0.001)
            end
          end
          events
        end
        updater_thread = Thread.new do
          1000.times do |_i|
            ActiveRecord::Base.connection_pool.with_connection do |c|
              c.exec_update(
                'UPDATE aggregates SET events_partition_key = $1 WHERE aggregate_id = $2',
                'aggregates',
                [('aa'..'zz').to_a.sample, aggregate_id],
              )
              sleep(0.0005)
            end
          end
        end
        updater_thread.join
        stopper.stop
        # wait for t1 to stop and collect its return value
        events = reader_thread.value
        # check that our test pool has some meaningful size
        expect(events.length).to be > 100

        misses = events.select(&:nil?).length
        expect(misses).to eq(0), <<~EOS
          Expected the events can always be loaded when the partition key is changed. But there are #{misses} misses.
        EOS
      end
    end
  end

  describe '#load_events_for_aggregates' do
    let(:aggregate_id_1) { Sequent.new_uuid }
    let(:aggregate_id_2) { Sequent.new_uuid }

    before :each do
      event_store.commit_events(
        Sequent::Core::Command.new(aggregate_id: aggregate_id),
        [
          [
            Sequent::Core::EventStream.new(aggregate_type: 'MyAggregate', aggregate_id: aggregate_id_1),
            [MyEvent.new(aggregate_id: aggregate_id_1, sequence_number: 1)],
          ],
          [
            Sequent::Core::EventStream.new(aggregate_type: 'MyAggregate', aggregate_id: aggregate_id_2),
            [MyEvent.new(aggregate_id: aggregate_id_2, sequence_number: 1)],
          ],
        ],
      )
    end
    it 'returns the stream and events for multiple aggregates' do
      streams_with_events = event_store.load_events_for_aggregates([aggregate_id_1, aggregate_id_2])

      expect(streams_with_events).to have(2).items
      expect(streams_with_events[0]).to have(2).items
      expect(streams_with_events[1]).to have(2).items
    end
  end

  describe 'stream events for aggregate' do
    let(:aggregate_id_1) { Sequent.new_uuid }
    let(:frozen_time) { Time.parse('2022-02-08 14:15:00 +0200') }
    let(:event_stream) { instance_of(Sequent::Core::EventStream) }
    let(:event_1) { MyEvent.new(aggregate_id: aggregate_id_1, sequence_number: 1, created_at: frozen_time) }
    let(:event_2) do
      MyEvent.new(aggregate_id: aggregate_id_1, sequence_number: 2, created_at: frozen_time + 5.minutes)
    end
    let(:event_3) do
      MyEvent.new(aggregate_id: aggregate_id_1, sequence_number: 3, created_at: frozen_time + 10.minutes)
    end
    let(:snapshot_event) do
      Sequent::Core::SnapshotEvent.new(
        aggregate_id: aggregate_id_1,
        snapshot_version: MyAggregate.snapshot_version,
        sequence_number: 3,
        created_at: frozen_time + 8.minutes,
      )
    end

    context 'with a snapshot event' do
      before :each do
        event_store.commit_events(
          Sequent::Core::Command.new(aggregate_id: aggregate_id),
          [
            [
              Sequent::Core::EventStream.new(
                aggregate_type: 'MyAggregate',
                aggregate_id: aggregate_id_1,
              ),
              [
                event_1,
                event_2,
                event_3,
              ],
            ],
          ],
        )
        event_store.store_snapshots([snapshot_event])
      end

      context 'returning events except snapshot events in order of sequence_number' do
        it 'all events up until now' do
          expect do |block|
            event_store.stream_events_for_aggregate(aggregate_id_1, load_until: Time.now, &block)
          end.to yield_successive_args([event_stream, event_1], [event_stream, event_2], [event_stream, event_3])
        end

        it 'all events if no load_until is passed' do
          expect do |block|
            event_store.stream_events_for_aggregate(aggregate_id_1, &block)
          end.to yield_successive_args([event_stream, event_1], [event_stream, event_2], [event_stream, event_3])
        end

        it 'events up until the specified time for the aggregate' do
          expect do |block|
            event_store.stream_events_for_aggregate(aggregate_id_1, load_until: frozen_time + 1.minute, &block)
          end.to yield_successive_args([event_stream, event_1])
        end
      end

      context 'failure' do
        it 'argument error for no events' do
          expect do |block|
            event_store.stream_events_for_aggregate(aggregate_id_1, load_until: frozen_time - 1.year, &block)
          end.to raise_error(ArgumentError, 'no events for this aggregate')
        end
      end

      it 'returns all events from the snapshot onwards for #load_events_for_aggregates' do
        streamed_events = event_store.load_events_for_aggregates([aggregate_id_1])
        expect(streamed_events).to have(1).items
        expect(streamed_events[0]).to have(2).items
        expect(streamed_events[0][1]).to have(2).items
      end
    end
  end

  describe 'publishing the stored events' do
    class SerializedEvent < Sequent::Core::Event
      attrs name: String, count: Integer, at: Time, payload: Hash, tags: array(String)
    end

    let(:published_events) { [] }
    let(:time) { Time.utc(2026, 1, 2, 3, 4, 5, 123_456.789r) }

    before do
      events = published_events
      Sequent.configuration.event_publisher = Class.new do
        define_method(:publish_events) { |published| events.concat(published) }
      end.new
    end

    def commit(event)
      event_store.commit_events(
        Sequent::Core::Command.new(aggregate_id:),
        [[Sequent::Core::EventStream.new(aggregate_type: 'MyAggregate', aggregate_id:), [event]]],
      )
    end

    def event(**attributes)
      SerializedEvent.new({aggregate_id:, sequence_number: 1, created_at: time}.merge(attributes))
    end

    it 'publishes the events with the values that are loaded from the event store, like a replay' do
      Sequent.configuration.serialization_error_handler = ->(_error) {}
      commit(event(name: :symbol, count: 4, at: time, payload: {key: :value}))

      _, loaded_events = event_store.load_events(aggregate_id)
      expect(published_events).to eq loaded_events
      expect(published_events.sole).to have_attributes(
        name: 'symbol',
        count: 4,
        at: Time.utc(2026, 1, 2, 3, 4, 5, 123_000),
        created_at: Time.utc(2026, 1, 2, 3, 4, 5, 123_000),
        payload: {'key' => 'value'},
      )
    end

    it 'publishes the created_at as it is loaded from its column' do
      created_at = Time.new(2026, 1, 2, 0, 30, 0, '+01:00')
      commit(event(created_at:, name: 'name'))

      _, loaded_events = event_store.load_events(aggregate_id)
      expect(published_events.sole.created_at.utc_offset).to eq loaded_events.sole.created_at.utc_offset
      expect(published_events.sole.created_at.to_date).to eq loaded_events.sole.created_at.to_date
      expect(published_events).to eq loaded_events
    end

    [Date.new(2022, 1, 1), '2022-01-01T00:00:00Z', DateTime.new(2022, 1, 1)].each do |created_at|
      it "fails on a created_at that is a #{created_at.class}, and stores nothing" do
        expect { commit(event(created_at:, name: 'name')) }
          .to raise_error(ArgumentError, /created_at of SerializedEvent must be a Time/)
        expect(event_store.stream_exists?(aggregate_id)).to be_falsey
        expect(published_events).to be_empty
      end
    end

    {
      'in uppercase' => :upcase.to_proc,
      'in braces' => ->(id) { "{#{id}}" },
      'without hyphens' => ->(id) { id.delete('-') },
      'not a UUID' => ->(_) { 'not-a-uuid' },
    }.each do |description, spelling|
      it "fails on an aggregate_id #{description}, and stores nothing" do
        expect { commit(event(aggregate_id: spelling.call(aggregate_id), name: 'name')) }
          .to raise_error(ArgumentError, /aggregate_id of SerializedEvent must be a lowercase UUID/)
        expect(event_store.stream_exists?(aggregate_id)).to be_falsey
        expect(published_events).to be_empty
      end
    end

    ['1', 1.0, 0, -1].each do |sequence_number|
      it "fails on a sequence_number that is #{sequence_number.inspect}, and stores nothing" do
        expect { commit(event(sequence_number:, name: 'name')) }
          .to raise_error(ArgumentError, /sequence_number of SerializedEvent must be a positive Integer/)
        expect(event_store.stream_exists?(aggregate_id)).to be_falsey
        expect(published_events).to be_empty
      end
    end

    it 'fails on an event with another aggregate_id than its stream, and stores nothing' do
      other_id = Sequent.new_uuid
      stream = Sequent::Core::EventStream.new(aggregate_type: 'MyAggregate', aggregate_id: other_id)

      expect do
        event_store.commit_events(Sequent::Core::Command.new(aggregate_id:), [[stream, [event(name: 'name')]]])
      end.to raise_error(ArgumentError, /aggregate_id of SerializedEvent is "#{aggregate_id}", not "#{other_id}"/)
      expect(event_store.stream_exists?(aggregate_id)).to be_falsey
      expect(event_store.stream_exists?(other_id)).to be_falsey
      expect(published_events).to be_empty
    end

    it 'fails on an event with another aggregate_id than its stream when storing events without publishing them' do
      other_id = Sequent.new_uuid
      stream = Sequent::Core::EventStream.new(aggregate_type: 'MyAggregate', aggregate_id: other_id)

      expect do
        event_store.send(
          :store_events,
          Sequent::Core::Command.new(aggregate_id:),
          [[stream, [event(name: 'name')]]],
        )
      end.to raise_error(ArgumentError, /not "#{other_id}" of its stream/)
      expect(event_store.stream_exists?(other_id)).to be_falsey
    end

    it 'fails on a created_at that is not a Time when storing events without publishing them' do
      expect do
        event_store.send(
          :store_events,
          Sequent::Core::Command.new(aggregate_id:),
          [
            [
              Sequent::Core::EventStream.new(aggregate_type: 'MyAggregate', aggregate_id:),
              [event(created_at: Date.new(2022, 1, 1), name: 'name')],
            ],
          ],
        )
      end.to raise_error(ArgumentError, /must be a Time/)
    end

    context 'with a time precision of Sequent that differs from the one of ActiveSupport' do
      around do |example|
        time_precision = ActiveSupport::JSON::Encoding.time_precision
        ActiveSupport::JSON::Encoding.time_precision = 3
        example.run
      ensure
        ActiveSupport::JSON::Encoding.time_precision = time_precision
      end

      it 'publishes the created_at with the time precision of Sequent' do
        Sequent.configuration.time_precision = 6
        commit(event(created_at: Time.utc(2026, 1, 2, 3, 4, 5.123456r), name: 'name'))

        _, loaded_events = event_store.load_events(aggregate_id)
        expect(published_events.sole.created_at).to eq loaded_events.sole.created_at
        expect(published_events.sole.created_at.nsec).to eq 123_456_000
      end
    end

    context 'with a time precision of ActiveSupport beyond microseconds' do
      around do |example|
        time_precision = ActiveSupport::JSON::Encoding.time_precision
        ActiveSupport::JSON::Encoding.time_precision = 9
        example.run
      ensure
        ActiveSupport::JSON::Encoding.time_precision = time_precision
      end

      it 'does not store the events' do
        expect { commit(event(name: 'name')) }.to raise_error(ArgumentError, /microsecond/)
        expect(published_events).to be_empty
      end

      it 'stores the events with the time precision of Sequent' do
        Sequent.configuration.time_precision = 6
        commit(event(name: 'name'))

        _, loaded_events = event_store.load_events(aggregate_id)
        expect(published_events.sole.created_at).to eq loaded_events.sole.created_at
      end
    end

    context 'verifying the serialization of events' do
      it 'fails when an event changes when it is stored' do
        expect { commit(event(name: :symbol, count: 4, payload: {key: 'value'}, tags: [:tag])) }
          .to raise_error(Sequent::Core::EventSerializationError) { |error|
            expect(error.message).to include(
              'name: :symbol is stored as "symbol"',
              "payload: #{{key: 'value'}.inspect} is stored as #{{'key' => 'value'}.inspect}",
              'tags[0]: :tag is stored as "tag"',
            )
            expect(error.message).not_to include('created_at')
          }
      end

      it 'fails on a value that is stored in the JSON form of another type, before comparing the event' do
        expect { commit(event(name: 'name', count: '4')) }
          .to raise_error(Sequent::Core::AttributeTypeError, /SerializedEvent#count: "4" is not a valid Integer/)

        expect(event_store.stream_exists?(aggregate_id)).to be false
      end

      it 'stores nothing when an event changes when it is stored, so the sequence number can be used again' do
        expect { commit(event(name: :symbol)) }.to raise_error(Sequent::Core::EventSerializationError)

        expect(event_store.stream_exists?(aggregate_id)).to be false
        expect(published_events).to be_empty

        commit(event(name: 'symbol'))

        _, loaded_events = event_store.load_events(aggregate_id)
        expect(loaded_events.map(&:name)).to eq ['symbol']
        expect(published_events.map(&:name)).to eq ['symbol']
      end

      it 'passes the error to the serialization error handler instead of failing' do
        errors = []
        Sequent.configuration.serialization_error_handler = ->(error) { errors << error }
        applied = event(name: :symbol, count: 4, payload: {}, tags: [])

        expect { commit(applied) }.not_to raise_error

        expect(errors.size).to eq 1
        expect(errors.first).to be_a(Sequent::Core::EventSerializationError)
        expect(errors.first.event).to equal applied
        expect(errors.first.differences).to eq ['name: :symbol is stored as "symbol"']
        expect(published_events.sole.name).to eq 'symbol'
      end

      it 'fails when a hash changes its class or a time in it becomes a string' do
        expect { commit(event(payload: {'key' => 'value'}.with_indifferent_access)) }
          .to raise_error(Sequent::Core::EventSerializationError, /payload/)
        expect { commit(event(sequence_number: 2, payload: {'at' => time})) }
          .to raise_error(Sequent::Core::EventSerializationError, /payload/)
      end

      it 'fails when an Array subclass is stored as an Array' do
        list = Class.new(Array).new([1, 2])

        expect { commit(event(name: 'name', count: 4, payload: {'list' => list}, tags: [])) }
          .to raise_error(Sequent::Core::EventSerializationError, /payload\["list"\]: \[1, 2\] is stored as \[1, 2\]/)
      end

      it 'fails when a hash loses its default value or default proc when it is stored' do
        expect { commit(event(name: 'name', count: 4, payload: Hash.new(0), tags: [])) }
          .to raise_error(Sequent::Core::EventSerializationError, /payload: \{\} is stored as \{\}/)
        expect { commit(event(sequence_number: 2, name: 'name', count: 4, payload: Hash.new { 1 }, tags: [])) }
          .to raise_error(Sequent::Core::EventSerializationError, /payload: \{\} is stored as \{\}/)
      end

      it 'does not change the times of the event' do
        at = Time.new(2026, 1, 2, 3, 4, 5, '+01:00').freeze
        stored = event(name: 'name', count: 4, at:, payload: {}, tags: [])

        commit(stored)

        expect(stored.at).to be_frozen
        expect(stored.at.utc_offset).to eq 3600
      end

      context 'with lines' do
        let(:line_class) { Class.new(Sequent::Core::ValueObject) { attrs amount: Integer, unit: String } }

        before do
          stub_const('SerializedLine', line_class)
          stub_const('EventWithLines', Class.new(Sequent::Core::Event) { attrs lines: array(SerializedLine) })
        end

        def event_with_lines(*lines)
          EventWithLines.new(aggregate_id:, sequence_number: 1, lines: lines.map { |line| line_class.new(**line) })
        end

        it 'reports the path to a difference in a nested value' do
          expect { commit(event_with_lines({amount: 4, unit: :kg})) }
            .to raise_error(Sequent::Core::EventSerializationError, /lines\[0\]\.unit: :kg is stored as "kg"/)
        end

        it 'does not report a nested value again as a difference after its type error' do
          errors = []
          Sequent.configuration.serialization_error_handler = ->(error) { errors << error }

          commit(event_with_lines({amount: 4, unit: 'kg'}, {amount: '5', unit: :kg}))

          expect(errors.map(&:class)).to eq [Sequent::Core::AttributeTypeError, Sequent::Core::EventSerializationError]
          expect(errors.first).to have_attributes(class_name: 'SerializedLine', attribute_name: 'amount', value: '5')
          expect(errors.last.differences).to eq ['lines[1].unit: :kg is stored as "kg"']
        end
      end

      context 'with a serialization error handler that returns' do
        let(:errors) { [] }

        before { Sequent.configuration.serialization_error_handler = ->(error) { errors << error } }

        it 'passes both kinds of error to it, which have a common base class' do
          commit(event(name: :symbol, count: 4, at: time, payload: {}, tags: []))
          commit(event(sequence_number: 2, name: 'name', count: '4', at: time, payload: {}, tags: []))

          expect(errors).to all(be_a(Sequent::Core::SerializationError))
          expect(errors.map(&:class))
            .to eq [Sequent::Core::EventSerializationError, Sequent::Core::AttributeTypeError]
          expect(published_events.map(&:count)).to eq [4, 4]
        end

        it 'reports a value that is a type error when it is stored once, as a type error' do
          commit(event(name: :symbol, count: '4', at: time, payload: {}, tags: []))

          expect(errors.map(&:class)).to eq [Sequent::Core::AttributeTypeError, Sequent::Core::EventSerializationError]
          expect(errors.first).to have_attributes(attribute_name: 'count', value: '4')
          expect(errors.last.differences).to eq ['name: :symbol is stored as "symbol"']
        end

        it 'reports only the type error when nothing else changes' do
          commit(event(name: 'name', count: '4', at: time, payload: {}, tags: []))

          expect(errors.map(&:class)).to eq [Sequent::Core::AttributeTypeError]
        end
      end

      it 'accepts a value object that is stored in another form when its own equality says it is the same' do
        amount_class = Class.new(Sequent::Core::ValueObject) do
          attrs amount: String

          def as_json(*) = {'amount' => BigDecimal(amount).to_s}

          def ==(other) = other.instance_of?(self.class) && BigDecimal(amount) == BigDecimal(other.amount)
        end
        stub_const('SerializedAmount', amount_class)
        stub_const('EventWithAmount', Class.new(Sequent::Core::Event) { attrs amount: SerializedAmount })

        amount = amount_class.new(amount: '1.50')

        expect { commit(EventWithAmount.new(aggregate_id:, sequence_number: 1, amount:)) }.not_to raise_error
      end

      it 'compares the values the event keeps, not the values its readers return' do
        event_class = Class.new(Sequent::Core::Event) do
          attrs ids: array(String)

          def ids = @ids.map(&:upcase)
        end
        stub_const('EventWithReader', event_class)

        expect { commit(EventWithReader.new(aggregate_id:, sequence_number: 1)) }.not_to raise_error
      end

      it 'fails when a DateTime is stored as a Time, since they behave differently' do
        expect { commit(event(name: 'name', count: 4, at: time.to_datetime, payload: {}, tags: [])) }
          .to raise_error(Sequent::Core::EventSerializationError, /at: .* is stored as /)
      end

      it 'accepts an ActiveSupport::TimeWithZone for a Time, since a Time is stored as one' do
        at = time.in_time_zone('Amsterdam')

        expect { commit(event(name: 'name', count: 4, at:, payload: {}, tags: [])) }.not_to raise_error
      end

      it 'accepts times that are only truncated to the time precision' do
        expect { commit(event(name: 'name', count: 4, at: time, payload: {'key' => 'value'}, tags: ['tag'])) }
          .not_to raise_error
      end
    end
  end

  describe 'error handling for publishing events' do
    class TestRecord; end
    class RecordingHandler < Sequent::Core::Projector
      manages_tables TestRecord
      attr_reader :recorded_events

      def initialize
        super
        @recorded_events = []
      end

      on MyEvent do |e|
        @recorded_events << e
      end
    end

    class TestRecord; end
    class FailingHandler < Sequent::Core::Projector
      manages_tables TestRecord
      class Error < RuntimeError
      end

      on MyEvent do |_|
        fail Error, 'Handler error'
      end
    end

    before do
      Sequent.configure do |c|
        c.event_handlers << handler
      end
    end

    context 'given a handler for MyEvent' do
      let(:handler) { RecordingHandler.new }

      it 'calls an event handler that handles the event' do
        my_event = MyEvent.new(aggregate_id: aggregate_id, sequence_number: 1)
        event_store.commit_events(
          Sequent::Core::Command.new(aggregate_id: aggregate_id),
          [
            [
              Sequent::Core::EventStream.new(
                aggregate_type: 'MyAggregate',
                aggregate_id: aggregate_id,
              ),
              [my_event],
            ],
          ],
        )
        expect(handler.recorded_events).to eq([event_store.load_event(aggregate_id, 1)])
      end

      context 'Sequent.configuration.disable_event_handlers = true' do
        it 'does not publish any events' do
          Sequent.configuration.disable_event_handlers = true
          my_event = MyEvent.new(aggregate_id: aggregate_id, sequence_number: 1)
          event_store.commit_events(
            Sequent::Core::Command.new(aggregate_id: aggregate_id),
            [
              [
                Sequent::Core::EventStream.new(
                  aggregate_type: 'MyAggregate',
                  aggregate_id: aggregate_id,
                ),
                [my_event],
              ],
            ],
          )
          expect(handler.recorded_events).to eq([])
        end
      end
    end

    context 'given a failing event handler' do
      let(:handler) { FailingHandler.new }
      let(:my_event) { MyEvent.new(aggregate_id: aggregate_id, sequence_number: 1) }
      subject(:publish_error) do
        event_store.commit_events(
          Sequent::Core::Command.new(aggregate_id: aggregate_id),
          [
            [
              Sequent::Core::EventStream.new(
                aggregate_type: 'MyAggregate',
                aggregate_id: aggregate_id,
              ),
              [my_event],
            ],
          ],
        )
      rescue StandardError => e
        e
      end

      it { is_expected.to be_a(Sequent::Core::EventPublisher::PublishEventError) }

      it 'preserves its cause' do
        expect(publish_error.cause).to be_a(FailingHandler::Error)
        expect(publish_error.cause.message).to eq('Handler error')
      end

      it 'specifies the event handler that failed' do
        expect(publish_error.event_handler_class).to eq(FailingHandler)
      end

      it 'specifies the event that failed' do
        expect(publish_error.event).to eq(event_store.stored_event(my_event))
      end
    end
  end

  describe '#commit_events serialization' do
    it 'dumps each event once to store and publish it' do
      event = MyEvent.new(aggregate_id:, sequence_number: 1, data: 'data')
      stream = Sequent::Core::EventStream.new(aggregate_type: 'MyAggregate', aggregate_id:)

      expect(Sequent::Core::Json).to receive(:dump).with(event).once.and_call_original
      allow(Sequent::Core::Json).to receive(:dump).with(satisfy { |obj| !obj.equal?(event) }).and_call_original

      event_store.commit_events(Sequent::Core::Command.new(aggregate_id:), [[stream, [event]]])

      _, events = event_store.load_events(aggregate_id)
      expect(events.map(&:data)).to eq(['data'])
    end
  end

  describe '#commit_events when an event cannot be built from its JSON' do
    class UnloadableEvent < Sequent::Core::Event
      def self.deserialize_from_json(_) = fail('cannot load')
    end

    it 'stores nothing and publishes nothing' do
      published = []
      Sequent.configuration.event_publisher = Class.new do
        define_method(:publish_events) { |events| published.concat(events) }
      end.new
      stream = Sequent::Core::EventStream.new(aggregate_type: 'MyAggregate', aggregate_id:)
      events = [
        MyEvent.new(aggregate_id:, sequence_number: 1, data: 'data'),
        UnloadableEvent.new(aggregate_id:, sequence_number: 2),
      ]

      expect do
        event_store.commit_events(Sequent::Core::Command.new(aggregate_id:), [[stream, events]])
      end.to raise_error('cannot load')

      expect(event_store.stream_exists?(aggregate_id)).to be false
      expect(published).to be_empty
    end
  end

  describe '#store_events' do
    it 'stores the given events without publishing them' do
      published = []
      Sequent.configuration.event_publisher = Class.new do
        define_method(:publish_events) { |events| published.concat(events) }
      end.new
      stream = Sequent::Core::EventStream.new(aggregate_type: 'MyAggregate', aggregate_id:)
      event = MyEvent.new(aggregate_id:, sequence_number: 1, data: 'data')

      event_store.send(:store_events, Sequent::Core::Command.new(aggregate_id:), [[stream, [event]]])

      _, loaded = event_store.load_events(aggregate_id)
      expect(loaded.map(&:data)).to eq ['data']
      expect(published).to be_empty
    end
  end

  describe '#replay_events_from_cursor' do
    let(:events) do
      5.times.map { |n| Sequent::Core::Event.new(aggregate_id:, sequence_number: n + 1) }
    end

    before do
      ActiveRecord::Base.connection.exec_update('TRUNCATE TABLE aggregates CASCADE')
      event_store.commit_events(
        Sequent::Core::Command.new(aggregate_id:),
        [
          [
            Sequent::Core::EventStream.new(
              aggregate_type: 'Sequent::Core::AggregateRoot',
              aggregate_id:,
              events_partition_key: 'Y24',
            ),
            events,
          ],
        ],
      )
    end

    let(:get_events) do
      -> do
        Sequent.configuration.event_record_class
          .select('event_type, event_json')
          .order(:aggregate_id, :sequence_number)
      end
    end

    it 'publishes all events' do
      replay_counter = ReplayCounter.new
      Sequent.configuration.event_handlers << replay_counter
      event_store.replay_events_from_cursor(
        get_events: get_events,
        block_size: 2,
        on_progress: proc {},
      )
      expect(replay_counter.replay_count).to eq(Sequent::Core::EventRecord.count)
    end

    it 'yields the events of each block instead of publishing them when a block is given' do
      replay_counter = ReplayCounter.new
      Sequent.configuration.event_handlers << replay_counter
      block_sizes = []

      event_store.replay_events_from_cursor(get_events: get_events, block_size: 2, on_progress: proc {}) do |events|
        block_sizes << events.size
      end

      expect(block_sizes.sum).to eq(Sequent::Core::EventRecord.count)
      expect(block_sizes.max).to eq 2
      expect(replay_counter.replay_count).to eq 0
    end

    it 'fails when given both an event publisher and a block' do
      expect do
        event_store.replay_events_from_cursor(
          get_events: get_events,
          event_publisher: Sequent::Core::EventPublisher.new,
          on_progress: proc {},
        ) { |_events| nil }
      end.to raise_error(ArgumentError, /either an event_publisher or a block/)
    end

    it 'reports progress for each block' do
      progress = 0
      progress_reported_count = 0
      on_progress = ->(n, _, _) do
        progress = n
        progress_reported_count += 1
      end
      event_store.replay_events_from_cursor(
        get_events: get_events,
        block_size: 2,
        on_progress: on_progress,
      )
      total_events = Sequent::Core::EventRecord.count
      expect(progress).to eq(total_events)
      expect(progress_reported_count).to eq((total_events / 2.0).ceil)
    end

    it 'reports the aggregate ids of the replayed events, also when the cursor only selects the event' do
      ids = []
      event_store.replay_events_from_cursor(
        get_events: get_events,
        block_size: 2,
        on_progress: ->(_, _, ids_replayed) { ids.concat(ids_replayed) },
      )

      expect(ids).to eq([aggregate_id] * 5)
    end
  end

  class ReplayCounter < Sequent::Core::Projector
    attr_reader :replay_count

    manages_no_tables
    def initialize
      super
      @replay_count = 0
    end

    on Sequent::Core::Event do |_|
      @replay_count += 1
    end
  end

  describe '#permanently_delete_commands_without_events' do
    before do
      event_store.commit_events(
        Sequent::Core::Command.new(aggregate_id:),
        [
          [
            Sequent::Core::EventStream.new(
              aggregate_type: 'MyAggregate',
              aggregate_id:,
            ),
            [MyEvent.new(aggregate_id:, sequence_number: 1)],
          ],
        ],
      )
    end

    it 'does not delete commands with associated events' do
      event_store.permanently_delete_commands_without_events(aggregate_id:)
      expect(Sequent::Core::CommandRecord.exists?(aggregate_id:)).to be_truthy
    end

    it 'deletes commands without associated events' do
      event_store.permanently_delete_event_stream(aggregate_id)
      event_store.permanently_delete_commands_without_events(aggregate_id:)
      expect(Sequent::Core::CommandRecord.exists?(aggregate_id:)).to be_falsy
    end
  end
end
