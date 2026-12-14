# frozen_string_literal: true

require 'spec_helper'

describe Sequent::Configuration do
  let(:instance) { described_class.instance }

  describe '#time_precision' do
    around do |example|
      precision = ActiveSupport::JSON::Encoding.time_precision
      example.run
    ensure
      ActiveSupport::JSON::Encoding.time_precision = precision
    end

    it 'uses the current time precision of ActiveSupport when not set' do
      ActiveSupport::JSON::Encoding.time_precision = 6

      expect(instance.time_precision).to eq 6
    end

    it 'uses the time precision that is set' do
      instance.time_precision = 0
      ActiveSupport::JSON::Encoding.time_precision = 6

      expect(instance.time_precision).to eq 0
    end

    it 'does not support a time precision beyond microseconds' do
      instance.time_precision = 6

      expect { instance.time_precision = 7 }.to raise_error(ArgumentError, /microsecond/)
      expect(instance.time_precision).to eq 6
    end
  end

  context Sequent::Core::BaseCommandHandler do
    class SpecHandler < Sequent::Core::BaseCommandHandler
      # rubocop:disable-next Lint/UselessMethodDefinition
      def repository
        super
      end
    end
    let(:spec_handler) { SpecHandler.new }

    before :each do
      Sequent.configure do |config|
        config.command_handlers << spec_handler
      end
    end

    it 'adds the default repository to all command handlers' do
      expect(spec_handler.repository).to_not be_nil
      expect(spec_handler.repository).to eq Sequent.configuration.aggregate_repository
    end

    it 'notifies command handlers when event_store changes' do
      new_event_store = double
      Sequent.configuration.event_store = new_event_store
      expect(spec_handler.repository).to eq Sequent.configuration.aggregate_repository
    end
  end

  context 'autoregistering' do
    let!(:command_handler_class) { stub_const('AutoregisteredCommandHandler', Class.new(Sequent::CommandHandler)) }

    it 'registers all command handlers' do
      Sequent.configure do |config|
        config.command_handlers = []
        config.enable_autoregistration = true
      end
      expect(Sequent.configuration.command_handlers.map(&:class)).to include(command_handler_class)
    end

    it 'fails on an event handler with a phase that the event publisher has no stage for' do
      bulk_workflow_class = Class.new(Sequent::Workflow) do
        self.skip_autoregister = true
        self.phase = :later
      end

      expect do
        Sequent.configure do |config|
          config.event_handlers = [bulk_workflow_class]
          config.enable_autoregistration = true
        end
      end.to raise_error(ArgumentError, /phase :later of .* is not one of the phases/)
    end

    context 'it ignores abstract classes' do
      let!(:base_command_handler_class) do
        stub_const(
          'AbstractAutoregisteredCommandHandler',
          Class.new(Sequent::CommandHandler) { self.abstract_class = true },
        )
      end

      it 'does not include the base_command_handler_class' do
        Sequent.configure do |config|
          config.command_handlers = []
          config.enable_autoregistration = true
        end
        expect(Sequent.configuration.command_handlers.map(&:class)).to_not include(base_command_handler_class)
      end
    end

    it 'skips anonymous classes, which have no name to register them with' do
      anonymous_projector_class = Class.new(Sequent::Projector) { manages_no_tables }

      Sequent.configure do |config|
        config.event_handlers = []
        config.enable_autoregistration = true
      end

      expect(Sequent.configuration.event_handlers.map(&:class)).to_not include(anonymous_projector_class)
    end

    context 'it fails when trying to register a command_handler twice' do
      it 'fails' do
        expect do
          Sequent.configure do |config|
            config.enable_autoregistration = true
            config.command_handlers = [command_handler_class.new]
          end
        end.to raise_error(/is registered 2 times. A CommandHandler can only be registered once/)
      end
    end

    context 'it fails when trying to register an event_handler twice' do
      let!(:event_handler_class) do
        stub_const('TwiceRegisteredProjector', Class.new(Sequent::Projector) { manages_no_tables })
      end
      it 'fails' do
        expect do
          Sequent.configure do |config|
            config.enable_autoregistration = true
            config.event_handlers = [event_handler_class.new]
          end
        end.to raise_error(/is registered 2 times. An EventHandler can only be registered once/)
      end
    end
  end

  describe '.restore' do
    it 'restores the versions table name of the restored configuration' do
      instance.versions_table_name = 'custom_versions'

      described_class.reset
      described_class.restore(instance)

      expect(Sequent::Migrations::Versions.table_name).to eq 'custom_versions'
    end
  end

  describe '#migrations_class=' do
    before { described_class.instance_variable_set(:@warned_view_schema_migrations_deprecated, nil) }

    it 'warns once that the view schema migrations are deprecated' do
      migrations_class = Class.new(Sequent::Migrations::Projectors)

      expect { Sequent.configuration.migrations_class = migrations_class }
        .to output(/\[DEPRECATED\] the view schema migrations of Sequent 8/).to_stderr
      expect { Sequent.configuration.migrations_class = migrations_class }.not_to output.to_stderr
    end

    it 'does not warn when the migrations class is cleared' do
      expect { Sequent.configuration.migrations_class = nil }.not_to output.to_stderr
    end
  end
end
