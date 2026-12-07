# frozen_string_literal: true

require 'spec_helper'

describe Sequent::Core::AggregateRoots do
  describe '.snapshot_version_by_type' do
    it 'leaves out anonymous aggregate classes, whose type has no name' do
      named = stub_const('SnapshotVersionNamedAggregate', Class.new(Sequent::AggregateRoot) { enable_snapshots })
      anonymous = Class.new(named)

      expect(described_class.snapshot_version_by_type(named).keys).to eq([named])
      expect(described_class.snapshot_version_by_type(named)).not_to have_key(anonymous)
    end
  end
end
