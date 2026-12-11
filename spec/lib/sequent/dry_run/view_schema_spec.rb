# frozen_string_literal: true

require 'spec_helper'

describe Sequent::DryRun::ViewSchema do
  class DryRunEvent < Sequent::Core::Event
    attrs name: String
  end

  class DryRunRecord < Sequent::ApplicationRecord
  end

  class DryRunProjector < Sequent::Core::Projector
    manages_tables DryRunRecord

    on DryRunEvent do |event|
      create_record(DryRunRecord, {aggregate_id: event.aggregate_id, name: event.name})
    end
  end

  before do
    exec_sql(<<~SQL)
      CREATE TABLE IF NOT EXISTS #{Sequent.configuration.view_schema_name}.dry_run_records (
        aggregate_id uuid NOT NULL PRIMARY KEY,
        name text NOT NULL
      )
    SQL
    DryRunRecord.reset_column_information

    insert_events(
      'DryRunAggregate',
      Array.new(3) { DryRunEvent.new(aggregate_id: Sequent.new_uuid, sequence_number: 1, name: 'name') },
    )
    # Registered after the events are committed, so committing them does not write the records already.
    Sequent.configuration.event_handlers = [DryRunProjector.new]
  end

  after { exec_sql("DROP TABLE IF EXISTS #{Sequent.configuration.view_schema_name}.dry_run_records") }

  it 'replays the events to the matching projectors without writing their records' do
    expect { Sequent::DryRun::ViewSchema.new.migrate_dryrun(regex: /DryRunProjector/) }
      .not_to(change { DryRunRecord.count }.from(0))
  end
end
