# frozen_string_literal: true

require 'spec_helper'

describe Sequent::Migrations::EventReplayer do
  let(:replayer) { Class.new { include Sequent::Migrations::EventReplayer }.new }
  let(:event_store) { Sequent.configuration.event_store }
  let(:keys) do
    %w[a b c].each_with_index.flat_map do |partition_key, index|
      %w[1 5 9].map { |prefix| [partition_key, "#{prefix * 8}-0000-4000-8000-00000000000#{index}"] }
    end
  end
  let(:event_type_ids) { Sequent::Internal::EventType.where(type: 'Sequent::Core::Event').pluck(:id) }

  def endpoint(key) = key && Sequent::Migrations::Grouper::GroupEndpoint.new(*key)

  def streamed_keys(group)
    replayer
      .event_stream(group, event_type_ids, nil, nil)
      .reselect('events.partition_key, events.aggregate_id')
      .map { |event| [event.partition_key, event.aggregate_id] }
  end

  before do
    keys.each do |events_partition_key, aggregate_id|
      event_store.commit_events(
        Sequent::Core::Command.new(aggregate_id:),
        [
          [
            Sequent::Core::EventStream.new(aggregate_type: 'Aggregate', aggregate_id:, events_partition_key:),
            [Sequent::Core::Event.new(aggregate_id:, sequence_number: 1)],
          ],
        ],
      )
    end
  end

  describe '#sample_percentage' do
    def percentage(events_table_size:, estimated_event_count:, target_group_count: 8)
      replayer.sample_percentage(events_table_size:, estimated_event_count:, target_group_count:)
    end

    it 'scans the whole event store when it is small or few events are replayed' do
      expect(percentage(events_table_size: 10_000_000, estimated_event_count: 1_000_000)).to be_nil
      expect(percentage(events_table_size: 1_000_000_000_000, estimated_event_count: 100_000)).to be_nil
    end

    it 'samples a share that shrinks with the size of the event store' do
      expect(percentage(events_table_size: 100_000_000, estimated_event_count: 50_000_000)).to eq 12.5
      expect(percentage(events_table_size: 1_000_000_000, estimated_event_count: 50_000_000))
        .to be_within(0.001).of(1.5625)
    end

    it 'samples enough to hold about a hundred of the replayed events per group' do
      # 100 events per group * 500 groups / 10 million events = 0.5% of the event store
      expect(
        percentage(events_table_size: 1_000_000_000_000, estimated_event_count: 10_000_000, target_group_count: 500),
      ).to eq 0.5
    end

    it 'scans the whole event store when the sample would have to hold all of it' do
      expect(
        percentage(events_table_size: 1_000_000_000_000, estimated_event_count: 200_000, target_group_count: 2_000),
      ).to be_nil
    end
  end

  describe '#event_stream' do
    it 'streams the events from the begin up to the end of the group, in order' do
      bounds = [nil, *keys]
      bounds.product(bounds, [true, false]).each do |lower, upper, exclude_end|
        group = Range.new(endpoint(lower), endpoint(upper), exclude_end)
        expected = keys.select do |key|
          (lower.nil? || (key <=> lower) >= 0) &&
            (upper.nil? || (exclude_end ? (key <=> upper).negative? : (key <=> upper) <= 0))
        end

        expect(streamed_keys(group))
          .to eq(expected), "group #{lower.inspect} #{exclude_end ? '...' : '..'} #{upper.inspect}"
      end
    end
  end
end
