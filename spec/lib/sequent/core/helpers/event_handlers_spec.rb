# frozen_string_literal: true

require 'spec_helper'

describe Sequent::Core::Helpers::EventHandlers do
  def projector_class(&block)
    Class.new(Sequent::Projector) do
      self.skip_autoregister = true
      manages_no_tables
      class_eval(&block) if block
    end
  end

  let(:inline_projector) { projector_class }
  let(:bulk_projector) { projector_class { self.phase = :bulk } }
  let(:command_projector) { projector_class { self.lifetime = :command } }
  let(:workflow) { Class.new(Sequent::Workflow) { self.skip_autoregister = true } }

  def workflow_class(phase:, lifetime:)
    Class.new(Sequent::Workflow) do
      self.skip_autoregister = true
      self.phase = phase
      self.lifetime = lifetime
    end
  end

  describe '.lifetime' do
    it 'is singleton by default' do
      expect(described_class.lifetime(inline_projector)).to eq :singleton
      expect(described_class.lifetime(workflow)).to eq :singleton
    end

    it 'is command by default in the bulk phase' do
      expect(described_class.lifetime(bulk_projector)).to eq :command
    end

    it 'is the lifetime of the event handler class' do
      expect(described_class.lifetime(command_projector)).to eq :command
      expect(described_class.lifetime(workflow_class(phase: :before_commit, lifetime: :transaction)))
        .to eq :transaction
      singleton_bulk_projector = projector_class do
        self.phase = :bulk
        self.lifetime = :singleton
      end
      expect(described_class.lifetime(singleton_bulk_projector)).to eq :singleton
    end

    it 'fails for an unknown lifetime' do
      command_projector.lifetime = :batch

      expect { described_class.lifetime(command_projector) }
        .to raise_error(ArgumentError, /lifetime :batch of .* is not one of :singleton, :command, :transaction/)
    end

    it 'allows the command lifetime only in the inline and bulk phases' do
      expect(described_class.lifetime(workflow_class(phase: :inline, lifetime: :command))).to eq :command
      expect(described_class.lifetime(workflow_class(phase: :bulk, lifetime: :command))).to eq :command
      expect { described_class.lifetime(workflow_class(phase: :before_commit, lifetime: :command)) }
        .to raise_error(
          ArgumentError,
          /lifetime :command of .* is only allowed in the phases :inline, :bulk, not in its phase :before_commit/,
        )
    end

    it 'allows the transaction lifetime in every phase' do
      %i[inline bulk before_commit].each do |phase|
        expect(described_class.lifetime(workflow_class(phase:, lifetime: :transaction))).to eq :transaction
      end
      projector = projector_class { self.lifetime = :transaction }
      expect(described_class.registration(projector)).to eq projector
    end
  end

  describe '.registration' do
    it 'is an instance for the singleton lifetime and the class for the command and transaction lifetimes' do
      transaction_workflow = workflow_class(phase: :before_commit, lifetime: :transaction)

      expect(described_class.registration(inline_projector)).to be_a inline_projector
      expect(described_class.registration(bulk_projector)).to eq bulk_projector
      expect(described_class.registration(command_projector)).to eq command_projector
      expect(described_class.registration(transaction_workflow)).to eq transaction_workflow
    end
  end

  describe '.ensure_valid!' do
    it 'accepts singleton instances and command classes' do
      expect { described_class.ensure_valid!([inline_projector.new, workflow.new, bulk_projector, command_projector]) }
        .not_to raise_error
    end

    it 'fails for a registered singleton class' do
      expect { described_class.ensure_valid!([inline_projector]) }
        .to raise_error(ArgumentError, /registered as a class, so it must have the command or transaction lifetime/)
    end

    it 'fails for a registered instance of a command class' do
      expect { described_class.ensure_valid!([bulk_projector.new]) }
        .to raise_error(ArgumentError, /has the command lifetime, so register the class/)
    end

    it 'fails for a registered projector instance with a BufferedPersistor' do
      projector = inline_projector.new(Sequent::Core::Persistors::BufferedPersistor.new)

      expect { described_class.ensure_valid!([projector]) }
        .to raise_error(ArgumentError, /registered as an instance that uses a BufferedPersistor/)
    end
  end

  describe 'autoregistration' do
    let!(:autoregistered_inline_projector) do
      stub_const('AutoregisteredInlineProjector', Class.new(Sequent::Projector) { manages_no_tables })
    end
    let!(:autoregistered_bulk_projector) do
      stub_const(
        'AutoregisteredBulkProjector',
        Class.new(Sequent::Projector) do
          self.phase = :bulk
          manages_no_tables
        end,
      )
    end

    it 'registers an instance or the class depending on the lifetime' do
      Sequent.configure do |config|
        config.event_handlers = []
        config.enable_autoregistration = true
      end

      expect(Sequent.configuration.event_handlers.map(&:class)).to include(autoregistered_inline_projector)
      expect(Sequent.configuration.event_handlers).to include(autoregistered_bulk_projector)
    end
  end
end
