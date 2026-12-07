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
