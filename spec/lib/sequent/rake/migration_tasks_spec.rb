# frozen_string_literal: true

require 'spec_helper'
require 'rake'
require_relative '../../../../lib/sequent/rake/migration_tasks'

describe Sequent::Rake::MigrationTasks do
  subject(:tasks) { described_class.allocate }

  def integer_argument(value)
    tasks.send(:integer_argument, value, 'limit', 'usage rake some:task[limit]')
  end

  it 'returns nil for a missing argument' do
    expect(integer_argument(nil)).to be_nil
  end

  it 'parses digits' do
    expect(integer_argument('007')).to eq 7
  end

  it 'accepts an Integer, as passed by Rake::Task#invoke' do
    expect(integer_argument(7)).to eq 7
  end

  %w[abc 7x -1 1.5].push('', ' 7').each do |value|
    it "rejects #{value.inspect} naming the argument and the usage" do
      expect { integer_argument(value) }.to raise_error(
        ArgumentError,
        /limit must be a number, got #{Regexp.escape(value.inspect)}\. usage rake some:task\[limit\]/,
      )
    end
  end
end
