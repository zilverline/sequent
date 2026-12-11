# frozen_string_literal: true

require 'spec_helper'
require 'rake'
require_relative '../../../../lib/sequent/rake/migration_tasks'

describe 'rake sequent:projectors:replay:all' do
  around do |example|
    original_application = Rake.application
    Rake.application = Rake::Application.new
    example.run
  ensure
    Rake.application = original_application
  end

  it 'catches up again after optimizing, before going live' do
    Sequent::Rake::MigrationTasks.new.register_tasks!
    steps = []
    %w[prepare replay catchup optimize golive].each do |name|
      task = Rake::Task["sequent:projectors:replay:#{name}"]
      task.clear
      task.enhance { steps << name }
    end

    Rake::Task['sequent:projectors:replay:all'].invoke

    expect(steps).to eq(%w[prepare replay catchup optimize catchup golive])
  end
end

describe 'rake sequent:migrate:unique_keys' do
  around do |example|
    original_application = Rake.application
    Rake.application = Rake::Application.new
    example.run
  ensure
    Rake.application = original_application
  end

  it 'fails on a group size that is not a number' do
    Sequent::Rake::MigrationTasks.new.register_tasks!
    task = Rake::Task['sequent:migrate:unique_keys']
    task.clear_prerequisites

    expect { task.invoke('Author', 'abc') }
      .to raise_error(ArgumentError, /group_size must be a number, got "abc"/)
  end
end

describe 'rake sequent:migrate:dryrun' do
  around do |example|
    original_application = Rake.application
    Rake.application = Rake::Application.new
    example.run
  ensure
    Rake.application = original_application
  end

  let(:view_schema) { instance_double(Sequent::DryRun::ViewSchema, migrate_dryrun: nil) }
  let(:task) do
    Sequent::Rake::MigrationTasks.new.register_tasks!
    Rake::Task['sequent:migrate:dryrun'].tap(&:clear_prerequisites)
  end

  before { allow(Sequent::DryRun::ViewSchema).to receive(:new).and_return(view_schema) }

  it 'replays in groups of the given size' do
    task.invoke('Projector', '1000')

    expect(Sequent.configuration.replay_group_target_size).to eq 1000
    expect(view_schema).to have_received(:migrate_dryrun).with(regex: 'Projector')
  end

  it 'keeps the configured group size when none is given' do
    Sequent.configuration.replay_group_target_size = 5000

    task.invoke('Projector')

    expect(Sequent.configuration.replay_group_target_size).to eq 5000
  end

  it 'fails on a group size that is not a number' do
    expect { task.invoke('Projector', '10k') }
      .to raise_error(ArgumentError, /group_target_size must be a number, got "10k"/)
    expect(view_schema).not_to have_received(:migrate_dryrun)
  end
end
