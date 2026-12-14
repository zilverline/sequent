# frozen_string_literal: true

require 'spec_helper'

module AggregateEntitySpec
  class InvoiceCreated < Sequent::Event; end

  class LineAdded < Sequent::Event
    attrs line_id: String, amount: Integer
  end

  class LineImported < Sequent::Event
    attrs line_id: String, amount: Integer
  end

  class LineAmountChanged < Sequent::Event
    attrs line_id: String, amount: Integer
  end

  class LineRemoved < Sequent::Event
    attrs line_id: String
  end

  class LineArchived < Sequent::Event
    attrs line_id: String
  end

  class LineDescriptionSet < Sequent::Event
    attrs line_id: String, description: String
  end

  class LineNoted < Sequent::Event
    attrs line_id: String, note: String
  end

  class DiscountAdded < Sequent::Event
    attrs discount_id: String, line_id: String, percentage: Integer
  end

  class LineValue < Sequent::ValueObject
    attrs line_id: String, amount: Integer
  end

  class LinesSet < Sequent::Event
    attrs lines: array(LineValue)
  end

  class LinesCleared < Sequent::Event; end

  class LineDiscountsSet < Sequent::Event
    attrs line_id: String, discount_ids: array(String), percentage: Integer
  end

  class DiscountMoved < Sequent::Event
    attrs discount_id: String, line_id: String
  end

  class DiscountRemoved < Sequent::Event
    attrs discount_id: String
  end

  class DeliveryAddressAdded < Sequent::Event
    attrs address_id: String, line_id: String, street: String
  end

  class GroupAdded < Sequent::Event
    attrs group_id: String, parent_group_id: String
  end

  class GroupMoved < Sequent::Event
    attrs group_id: String, parent_group_id: String
  end

  class EventWithoutLineId < Sequent::Event
    attrs amount: Integer
  end

  class Invoice < Sequent::AggregateRoot
    attr_reader :total

    enable_snapshots default_threshold: 100

    children :lines, 'Line'
    children :unassigned_discounts, 'Discount'

    def initialize(id)
      super
      apply InvoiceCreated
    end

    def add_line(line_id, amount)
      Line.new(self, line_id, amount)
    end

    def import_line(line_id, amount)
      Line.new(self, line_id, amount, imported: true)
    end

    def add_discount(discount_id, line, percentage)
      Discount.new(self, discount_id, line, percentage)
    end

    def set_lines(lines)
      apply LinesSet, lines: lines.map { |line_id, amount| LineValue.new(line_id:, amount:) }
    end

    def clear_lines
      apply LinesCleared
    end

    def copy_lines
      lines.each { |line| add_line("#{line.id}-copy", line.amount) }
    end

    def remove_lines
      lines.each(&:remove)
    end

    def invariants!
      fail 'total exceeds 1000' if total > 1000
    end

    on InvoiceCreated do
      @total = 0
    end

    on LineAdded, LineImported, LineAmountChanged, LineRemoved, LineArchived do
      @total = lines.sum(&:amount)
    end

    on LinesSet do |event|
      event.lines.each do |value|
        add_entity(Line, value.line_id) { @amount = value.amount }
      end
      @total = lines.sum(&:amount)
    end

    on LinesCleared do
      lines.ids.each { remove_entity(it) }
      @total = 0
    end
  end

  class StrictInvoice < Sequent::AggregateRoot
    children :lines, 'Line'
  end

  class Line < Sequent::AggregateEntity
    attr_reader :amount, :description

    entity_id :line_id, created_by: [LineAdded, LineImported], removed_by: [LineRemoved, LineArchived]
    children :discounts, 'Discount'
    child :delivery_address, 'DeliveryAddress'

    def initialize(invoice, line_id, amount, imported: false)
      super(invoice, line_id)
      apply imported ? LineImported : LineAdded, amount:
    end

    def change_amount(amount)
      apply LineAmountChanged, amount:
    end

    def describe(description)
      apply_if_changed LineDescriptionSet, description:
    end

    def remove
      apply LineRemoved
    end

    def archive
      apply LineArchived
    end

    def set_discounts(discount_ids, percentage)
      apply LineDiscountsSet, discount_ids:, percentage:
    end

    def apply_unhandled_event
      apply LineNoted, note: 'unhandled'
    end

    def apply_event_without_line_id
      apply InvoiceCreated
    end

    def invariants!
      fail 'amount must not be negative' if amount.negative?
    end

    on LineAdded, LineImported, LineAmountChanged do |event|
      @amount = event.amount
    end

    on LineDescriptionSet do |event|
      @description = event.description
    end

    on LineDiscountsSet do |event|
      discounts.ids.each { remove_entity(it) }
      line_id = id
      event.discount_ids.each do |discount_id|
        add_entity(Discount, discount_id) do
          @line_id = line_id
          @percentage = event.percentage
        end
      end
    end
  end

  class Discount < Sequent::AggregateEntity
    attr_reader :percentage

    entity_id :discount_id, created_by: DiscountAdded, removed_by: DiscountRemoved
    parent :line, id: :line_id

    def initialize(invoice, discount_id, line, percentage)
      super(invoice, discount_id)
      apply DiscountAdded, line_id: line.id, percentage:
    end

    def move_to(parent)
      apply DiscountMoved, line_id: parent&.id
    end

    def remove
      apply DiscountRemoved
    end

    on DiscountAdded do |event|
      @line_id = event.line_id
      @percentage = event.percentage
    end

    on DiscountMoved do |event|
      @line_id = event.line_id
    end
  end

  class DeliveryAddress < Sequent::AggregateEntity
    entity_id :address_id, created_by: DeliveryAddressAdded
    parent :line, id: :line_id

    def initialize(invoice, address_id, line)
      super(invoice, address_id)
      apply DeliveryAddressAdded, line_id: line.id, street: 'Main street'
    end

    on DeliveryAddressAdded do |event|
      @line_id = event.line_id
    end
  end

  class Folder < Sequent::AggregateRoot
    child :root_group, 'Group'
  end

  class Group < Sequent::AggregateEntity
    entity_id :group_id, created_by: GroupAdded
    parent :parent_group, id: :parent_group_id
    children :groups, 'Group'

    def initialize(folder, group_id, parent_group)
      super(folder, group_id)
      apply GroupAdded, parent_group_id: parent_group&.id
    end

    def move_to(parent_group)
      apply GroupMoved, parent_group_id: parent_group.id
    end

    on GroupAdded, GroupMoved do |event|
      @parent_group_id = event.parent_group_id
    end
  end

  class Counted < Sequent::Event; end

  class Counter < Sequent::AggregateRoot
    enable_snapshots default_threshold: 100

    def initialize(id)
      super
      apply Counted
    end

    def count
      apply Counted
    end

    on Counted do
      @count = (@count || 0) + 1
    end
  end

  class NodeAdded < Sequent::Event
    attrs node_id: String, parent_node_id: String
  end

  class NodeInvalidated < Sequent::Event
    attrs node_id: String
  end

  class Tree < Sequent::AggregateRoot
    children :nodes, 'Node'

    def checked
      @checked ||= []
    end

    def invariants!
      checked << :tree
    end
  end

  class Node < Sequent::AggregateEntity
    attr_reader :invalid

    entity_id :node_id, created_by: NodeAdded
    parent :parent_node, id: :parent_node_id
    children :nodes, 'Node'

    def initialize(tree, node_id, parent_node)
      super(tree, node_id)
      apply NodeAdded, parent_node_id: parent_node&.id
    end

    def invalidate
      apply NodeInvalidated
    end

    def invariants!
      aggregate_root.checked << id
      fail "#{id} is invalid" if invalid
      fail "#{id} has an invalid child" if nodes.any?(&:invalid)
    end

    on NodeAdded do |event|
      @parent_node_id = event.parent_node_id
    end

    on NodeInvalidated do
      @invalid = true
    end
  end

  class InvoiceWithOtherLines < Sequent::AggregateRoot
    children :lines_not_applying_their_creation, 'LineNotApplyingItsCreation'
    children :lines_applying_another_event_first, 'LineApplyingAnotherEventFirst'
  end

  class LineNotApplyingItsCreation < Sequent::AggregateEntity
    entity_id :line_id, created_by: LineAdded
  end

  class LineApplyingAnotherEventFirst < Sequent::AggregateEntity
    entity_id :line_id, created_by: [LineRemoved, LineDescriptionSet]

    def initialize(invoice, line_id)
      super
      apply LineAmountChanged, amount: 1
    end

    on LineAmountChanged do
    end
  end

  class SpecialLine < Line; end

  class NoteAdded < Sequent::Event
    attrs note_id: String, text: String
  end

  class NoteTextSet < Sequent::Event
    attrs note_id: String, text: String
  end

  class TagAdded < Sequent::Event
    attrs id: String, name: String
  end

  class TagRenamed < Sequent::Event
    attrs id: String, name: String
  end

  class Notebook < Sequent::AggregateRoot
    children :notes, 'Note'
    children :tags, 'Tag'
  end

  class Note < Sequent::AggregateEntity
    entity_id :note_id, created_by: NoteAdded
    autoset_attributes_for_events NoteAdded, NoteTextSet

    def initialize(notebook, note_id, text)
      super(notebook, note_id)
      apply NoteAdded, text:
    end

    def write(text)
      apply_if_changed NoteTextSet, text:
    end
  end

  class Tag < Sequent::AggregateEntity
    entity_id :id, created_by: TagAdded

    def initialize(notebook, id, name)
      super(notebook, id)
      apply TagAdded, name:
    end

    def rename(name)
      apply_if_changed TagRenamed, name:
    end

    on TagAdded, TagRenamed do |event|
      @name = event.name
    end
  end

  module Orders
    class LineAdded < Sequent::Event
      attrs line_id: String, amount: Integer
    end

    class DiscountAdded < Sequent::Event
      attrs discount_id: String, line_id: String, percentage: Integer
    end

    class Order < Sequent::AggregateRoot
      enable_snapshots default_threshold: 100

      children :lines, 'Line'

      def add_line(line_id, amount)
        Line.new(self, line_id, amount)
      end
    end

    class Line < Sequent::AggregateEntity
      attr_reader :amount

      entity_id :line_id, created_by: LineAdded
      children :discounts, 'Discount'

      def initialize(order, line_id, amount)
        super(order, line_id)
        apply LineAdded, amount:
      end

      def add_discount(discount_id, percentage)
        Discount.new(aggregate_root, discount_id, self, percentage)
      end

      on LineAdded do |event|
        @amount = event.amount
      end
    end
    private_constant :Line

    class Discount < Sequent::AggregateEntity
      attr_reader :percentage

      entity_id :discount_id, created_by: DiscountAdded
      parent :line, id: :line_id

      def initialize(order, discount_id, line, percentage)
        super(order, discount_id)
        apply DiscountAdded, line_id: line.id, percentage:
      end

      on DiscountAdded do |event|
        @line_id = event.line_id
        @percentage = event.percentage
      end
    end
    private_constant :Discount
  end

  module Baskets
    class ItemAdded < Sequent::Event
      attrs item_id: String
    end

    class Item < Sequent::AggregateEntity
      entity_id :item_id, created_by: ItemAdded

      def initialize(basket, item_id)
        super
        apply ItemAdded
      end
    end
    private_constant :Item

    class Basket < Sequent::AggregateRoot
      children :items, Item

      def add_item(item_id)
        Item.new(self, item_id)
      end
    end
  end

  module Nested
    class Root < Sequent::AggregateRoot
      children :lines, 'Line'
      children :outer_discounts, '::AggregateEntitySpec::Discount'
    end

    class Line < Sequent::AggregateEntity
      entity_id :line_id, created_by: LineAdded
    end
  end
end

describe Sequent::Core::AggregateEntity do
  let(:invoice_id) { Sequent.new_uuid }
  let(:invoice) { AggregateEntitySpec::Invoice.new(invoice_id) }

  def reload(aggregate)
    AggregateEntitySpec::Invoice.load_from_history(:stream, aggregate.uncommitted_events)
  end

  context 'creating an entity' do
    it 'returns the entity, added to the aggregate root' do
      line = invoice.add_line('line-1', 10)

      expect(line.id).to eq('line-1')
      expect(line.amount).to eq(10)
      expect(line.aggregate_root).to be(invoice)
      expect(line.parent).to be(invoice)
      expect(invoice.entity('line-1')).to be(line)
      expect(invoice.lines.fetch('line-1')).to be(line)
    end

    it 'applies the created_by event to the aggregate root' do
      invoice.add_line('line-1', 10)

      event = invoice.uncommitted_events.last
      expect(event).to be_a(AggregateEntitySpec::LineAdded)
      expect(event.attributes).to include(aggregate_id: invoice_id, sequence_number: 2, line_id: 'line-1', amount: 10)
      expect(invoice.sequence_number).to eq(3)
    end

    it 'routes the event to the entity before the handlers of the aggregate root' do
      invoice.add_line('line-1', 10)
      invoice.add_line('line-2', 5)

      expect(invoice.total).to eq(15)
    end

    it 'notifies the aggregate observers' do
      observer = double('observer', handle_message: nil)
      allow(Sequent.configuration).to receive(:aggregate_observers).and_return([observer])

      invoice.add_line('line-1', 10)

      expect(observer).to have_received(:handle_message).with(an_instance_of(AggregateEntitySpec::LineAdded))
    end

    it 'fails for an id the aggregate already has, also for another entity class' do
      line = invoice.add_line('line-1', 10)

      expect { invoice.add_line('line-1', 5) }.to raise_error(/already has an entity line-1/)
      expect { invoice.add_discount('line-1', line, 10) }.to raise_error(/already has an entity line-1/)
      expect(invoice.uncommitted_events.size).to eq(2)
    end

    it 'fails without an id, which would collide with the aggregate root as parent' do
      expect { invoice.add_line(nil, 10) }.to raise_error(/AggregateEntitySpec::Line needs an id/)
      expect(invoice.uncommitted_events.size).to eq(1)
      expect(invoice.lines).to be_empty
    end

    it 'fails without the aggregate root' do
      line = invoice.add_line('line-1', 10)

      expect do
        AggregateEntitySpec::Line.new(line, 'line-2', 5)
      end.to raise_error(ArgumentError, /must be created with its aggregate root/)
    end

    it 'fails when initialize does not apply the created_by event' do
      invoice = AggregateEntitySpec::InvoiceWithOtherLines.new(invoice_id)

      expect do
        AggregateEntitySpec::LineNotApplyingItsCreation.new(invoice, 'line-1')
      end.to raise_error(/must apply its created_by event/)
    end

    it 'fails when initialize applies another event before the created_by event' do
      invoice = AggregateEntitySpec::InvoiceWithOtherLines.new(invoice_id)

      expect do
        AggregateEntitySpec::LineApplyingAnotherEventFirst.new(invoice, 'line-1')
      end.to raise_error(
        'AggregateEntitySpec::LineApplyingAnotherEventFirst must apply its created_by event ' \
        'AggregateEntitySpec::LineRemoved or AggregateEntitySpec::LineDescriptionSet before ' \
        'AggregateEntitySpec::LineAmountChanged',
      )
      expect(invoice.uncommitted_events).to be_empty
    end

    it 'creates the entity with any of its created_by events' do
      line = invoice.import_line('line-1', 10)

      expect(invoice.uncommitted_events.last).to be_a(AggregateEntitySpec::LineImported)
      expect(invoice.lines.to_a).to eq([line])
      expect(invoice.total).to eq(10)

      restored = reload(invoice)
      expect(restored.lines.ids).to eq(%w[line-1])
      expect(restored.fetch_entity('line-1').amount).to eq(10)
    end

    it 'fails for a subclass of the entity class, which loading would not restore' do
      expect do
        AggregateEntitySpec::SpecialLine.new(invoice, 'line-1', 10)
      end.to raise_error(/Invoice does not contain AggregateEntitySpec::SpecialLine/)
    end
  end

  context 'applying an event from an entity' do
    let!(:line) { invoice.add_line('line-1', 10) }

    it 'adds the id of the entity to the event' do
      line.change_amount(20)

      expect(invoice.uncommitted_events.last.attributes).to include(sequence_number: 3, line_id: 'line-1', amount: 20)
      expect(line.amount).to eq(20)
      expect(invoice.total).to eq(20)
    end

    it 'fails for an event the entity does not handle' do
      expect { line.apply_unhandled_event }.to raise_error(/Line does not handle AggregateEntitySpec::LineNoted/)
      expect(invoice.uncommitted_events.size).to eq(2)
    end

    it 'fails for an event without the id attribute' do
      expect { line.apply_event_without_line_id }
        .to raise_error(
          Sequent::Core::Helpers::AttributeSupport::UnknownAttributeError,
          /InvoiceCreated does not specify attrs: line_id/,
        )
    end

    it 'supports apply_if_changed' do
      line.describe('Consultancy')
      line.describe('Consultancy')

      expect(invoice.uncommitted_events.grep(AggregateEntitySpec::LineDescriptionSet).size).to eq(1)
    end

    context 'apply_if_changed' do
      let(:notebook) { AggregateEntitySpec::Notebook.new(Sequent.new_uuid) }

      it 'applies only a changed event when the entity_id attribute is autoset' do
        note = AggregateEntitySpec::Note.new(notebook, 'note-1', 'draft')
        note.write('draft')
        note.write('final')
        note.write('final')

        expect(notebook.uncommitted_events.grep(AggregateEntitySpec::NoteTextSet).map(&:text)).to eq(%w[final])
      end

      it 'applies only a changed event when the entity_id attribute is id' do
        tag = AggregateEntitySpec::Tag.new(notebook, 'tag-1', 'urgent')
        tag.rename('urgent')
        tag.rename('later')
        tag.rename('later')

        expect(notebook.uncommitted_events.grep(AggregateEntitySpec::TagRenamed).map(&:name)).to eq(%w[later])
      end
    end

    it 'removes the entity with the removed_by event' do
      line.remove

      expect(invoice.entity('line-1')).to be_nil
      expect(invoice.lines).to be_empty
      expect(invoice.total).to eq(0)
      expect { line.change_amount(5) }.to raise_error(/is removed/)
    end

    it 'removes the entity with any of its removed_by events' do
      invoice.add_line('line-2', 5).archive
      line.remove

      expect(invoice.lines).to be_empty
      expect(reload(invoice).lines).to be_empty
    end
  end

  context 'children' do
    let!(:line1) { invoice.add_line('line-1', 10) }
    let!(:line2) { invoice.add_line('line-2', 20) }
    let!(:discount) { invoice.add_discount('discount-1', line1, 15) }

    it 'adds an entity to the children of its parent' do
      expect(discount.parent).to be(line1)
      expect(discount.line).to be(line1)
      expect(discount.line_id).to eq('line-1')
      expect(line1.discounts.to_a).to eq([discount])
      expect(line2.discounts).to be_empty
      expect(invoice.lines.ids).to eq(%w[line-1 line-2])
    end

    it 'moves an entity to another parent' do
      discount.move_to(line2)

      expect(invoice.uncommitted_events.last.attributes).to include(discount_id: 'discount-1', line_id: 'line-2')
      expect(discount.line).to be(line2)
      expect(line1.discounts).to be_empty
      expect(line2.discounts.to_a).to eq([discount])
    end

    it 'moves an entity to the aggregate root that declares it as children' do
      discount.move_to(nil)

      expect(discount.parent).to be(invoice)
      expect(discount.line).to be_nil
      expect(line1.discounts).to be_empty
      expect(invoice.unassigned_discounts.to_a).to eq([discount])
    end

    it 'fails to move an entity to an aggregate root that does not declare it as children' do
      strict = AggregateEntitySpec::StrictInvoice.new(Sequent.new_uuid)
      line = AggregateEntitySpec::Line.new(strict, 'line-1', 10)
      discount = AggregateEntitySpec::Discount.new(strict, 'discount-1', line, 15)

      expect { discount.move_to(nil) }.to raise_error(/cannot be a child of AggregateEntitySpec::StrictInvoice/)
    end

    it 'fails to move an entity to a parent of a class that does not declare it as children' do
      other = invoice.add_discount('discount-2', line1, 5)

      expect { discount.move_to(other) }
        .to raise_error(/Discount: discount-1 cannot be a child of .*Discount: discount-2/)
    end

    it 'fails to move an entity to a parent the aggregate does not have' do
      line2.remove

      expect { discount.move_to(line2) }.to raise_error(/has no entity line-2 as parent of/)
    end

    it 'fails to remove an entity that has children' do
      expect { line1.remove }.to raise_error(/still has children/)

      discount.remove
      line1.remove
      expect(invoice.lines.ids).to eq(%w[line-2])
    end

    it 'returns a view of the children that shows children added after it was taken' do
      discounts = line2.discounts
      added = invoice.add_discount('discount-2', line2, 5)

      expect(discounts.ids).to eq(%w[discount-2])
      expect(discounts.to_a).to eq([added])
      expect(discounts.fetch('discount-2')).to be(added)
    end

    it 'returns a view of the children that keeps showing them after the last child is removed' do
      discounts = line1.discounts
      discount.remove

      expect(discounts).to be_empty
      expect(discounts['discount-1']).to be_nil

      added = invoice.add_discount('discount-2', line1, 5)

      expect(discounts.size).to eq(1)
      expect(discounts.key?('discount-2')).to be(true)
      expect(discounts.to_a).to eq([added])
    end

    it 'lets a command add children while it iterates them' do
      invoice.copy_lines

      expect(invoice.lines.ids).to eq(%w[line-1 line-2 line-1-copy line-2-copy])
      expect(invoice.total).to eq(60)
    end

    it 'lets a command remove children while it iterates them' do
      discount.remove
      invoice.remove_lines

      expect(invoice.lines).to be_empty
      expect(invoice.total).to eq(0)
    end

    it 'returns the single child declared with child' do
      expect(line1.delivery_address).to be_nil

      address = AggregateEntitySpec::DeliveryAddress.new(invoice, 'address-1', line1)

      expect(line1.delivery_address).to be(address)
      expect do
        AggregateEntitySpec::DeliveryAddress.new(invoice, 'address-2', line1)
      end.to raise_error(/already has its delivery_address/)
    end

    it 'fails to make an entity a descendant of itself' do
      folder = AggregateEntitySpec::Folder.new(Sequent.new_uuid)
      top = AggregateEntitySpec::Group.new(folder, 'top', nil)
      middle = AggregateEntitySpec::Group.new(folder, 'middle', top)
      AggregateEntitySpec::Group.new(folder, 'bottom', middle)

      expect(folder.root_group).to be(top)
      expect(top.groups.to_a).to eq([middle])
      expect { top.move_to(folder.fetch_entity('bottom')) }.to raise_error(/cannot be a descendant of itself/)
    end
  end

  context 'loading the aggregate' do
    before do
      invoice.add_line('line-1', 10).change_amount(20)
      line = invoice.add_line('line-2', 5)
      invoice.add_discount('discount-1', line, 15)
      invoice.add_discount('discount-2', line, 5).move_to(invoice.fetch_entity('line-1'))
      invoice.add_line('line-3', 1).remove
    end

    def expect_restored(restored)
      expect(restored.total).to eq(25)
      expect(restored.lines.ids).to eq(%w[line-1 line-2])
      expect(restored.lines.map(&:amount)).to eq([20, 5])
      expect(restored.lines.map(&:aggregate_root)).to all(be(restored))
      expect(restored.entity('line-3')).to be_nil

      line1 = restored.fetch_entity('line-1')
      line2 = restored.fetch_entity('line-2')
      expect(line2.discounts.ids).to eq(%w[discount-1])
      expect(line1.discounts.ids).to eq(%w[discount-2])
      expect(line2.discounts.fetch('discount-1').percentage).to eq(15)
      expect(line2.discounts.fetch('discount-1').line).to be(line2)
    end

    it 'restores the entities from the events' do
      expect_restored(reload(invoice))
    end

    it 'restores the entities when streaming the events' do
      restored = AggregateEntitySpec::Invoice.stream_from_history(:stream)
      invoice.uncommitted_events.each { |event| restored.stream_from_history([:stream, event]) }

      expect_restored(restored)
    end

    it 'routes the events of entities applied after loading' do
      restored = reload(invoice)
      restored.fetch_entity('line-1').change_amount(30)
      restored.add_line('line-4', 1)

      expect(restored.total).to eq(36)
      expect(restored.uncommitted_events.map(&:sequence_number))
        .to eq([invoice.sequence_number, invoice.sequence_number + 1])
    end

    it 'fails for an event of an entity the aggregate does not have' do
      event = AggregateEntitySpec::LineAmountChanged.new(
        aggregate_id: invoice_id, sequence_number: invoice.sequence_number, line_id: 'line-3', amount: 1,
      )

      expect { reload(invoice).apply_event(event) }.to raise_error(/has no entity line-3/)
    end

    it 'fails for an event of an entity of another class' do
      event = AggregateEntitySpec::LineAmountChanged.new(
        aggregate_id: invoice_id, sequence_number: invoice.sequence_number, line_id: 'discount-1', amount: 1,
      )

      expect { reload(invoice).apply_event(event) }.to raise_error(/has no AggregateEntitySpec::Line discount-1/)
    end

    context 'from a snapshot' do
      let(:snapshot) { invoice.take_snapshot }

      it 'restores the entities' do
        expect_restored(AggregateEntitySpec::Invoice.load_from_history(:stream, [snapshot]))
      end

      it 'routes the events after the snapshot' do
        later = AggregateEntitySpec::DiscountMoved.new(
          aggregate_id: invoice_id,
          sequence_number: snapshot.sequence_number,
          discount_id: 'discount-1',
          line_id: 'line-1',
        )
        restored = AggregateEntitySpec::Invoice.load_from_history(:stream, [snapshot, later])

        expect(restored.fetch_entity('line-1').discounts.ids).to eq(%w[discount-2 discount-1])
        expect(restored.fetch_entity('line-2').discounts).to be_empty
      end
    end

    context 'through the aggregate repository' do
      let(:repository) { Sequent.aggregate_repository }
      let(:command) { Sequent::Core::Command.new(aggregate_id: invoice_id) }

      before do
        repository.add_aggregate(invoice)
        repository.commit(command)
        repository.clear
      end

      it 'restores the entities from the event store' do
        expect_restored(repository.load_aggregate(invoice_id, AggregateEntitySpec::Invoice))
      end

      it 'restores the entities from a stored snapshot' do
        snapshot = repository.load_aggregate(invoice_id, AggregateEntitySpec::Invoice).take_snapshot
        Sequent.configuration.event_store.store_snapshots([snapshot])
        repository.clear

        expect_restored(repository.load_aggregate(invoice_id, AggregateEntitySpec::Invoice))
      end
    end
  end

  context 'adding and removing entities while an event is handled' do
    def while_handling_event(aggregate, &)
      aggregate.__send__(:sequent_handling_event, &)
    end

    def expect_lines_set(restored)
      expect(restored.lines.ids).to eq(%w[line-1 line-2])
      expect(restored.lines.map(&:amount)).to eq([10, 20])
      expect(restored.lines.map(&:aggregate_root)).to all(be(restored))
      expect(restored.total).to eq(30)
      expect(restored.fetch_entity('line-1').discounts.ids).to eq(%w[discount-1 discount-2])
      expect(restored.fetch_entity('discount-1').percentage).to eq(5)
      expect(restored.fetch_entity('discount-1').line).to be(restored.fetch_entity('line-1'))
    end

    before do
      invoice.set_lines([['line-1', 10], ['line-2', 20]])
      invoice.fetch_entity('line-1').set_discounts(%w[discount-1 discount-2], 5)
    end

    it 'adds the entities from a handler of the aggregate root and of an entity' do
      expect_lines_set(invoice)
    end

    it 'adds the same entities when the aggregate is loaded' do
      expect_lines_set(reload(invoice))
    end

    it 'adds the same entities when loading after a snapshot' do
      expect_lines_set(AggregateEntitySpec::Invoice.load_from_history(:stream, [invoice.take_snapshot]))

      later = AggregateEntitySpec::LinesSet.new(
        aggregate_id: invoice_id,
        sequence_number: invoice.sequence_number,
        lines: [AggregateEntitySpec::LineValue.new(line_id: 'line-3', amount: 1)],
      )
      restored = AggregateEntitySpec::Invoice.load_from_history(:stream, [invoice.take_snapshot, later])
      expect(restored.lines.ids).to eq(%w[line-1 line-2 line-3])
    end

    it 'lets an added entity apply its own events and be removed by its removed_by event' do
      line = invoice.fetch_entity('line-2')
      line.change_amount(30)
      line.remove

      expect(invoice.lines.ids).to eq(%w[line-1])
      expect(reload(invoice).lines.ids).to eq(%w[line-1])
    end

    it 'removes entities from a handler' do
      invoice.fetch_entity('line-1').set_discounts(%w[discount-3], 10)

      expect(invoice.fetch_entity('line-1').discounts.ids).to eq(%w[discount-3])
      expect(invoice.entity('discount-1')).to be_nil
      expect(reload(invoice).fetch_entity('line-1').discounts.ids).to eq(%w[discount-3])
    end

    it 'checks the invariants of an added entity' do
      invoice.set_lines([['line-3', -1]])

      expect { invoice.check_invariants! }.to raise_error('amount must not be negative')
    end

    it 'fails outside the handling of an event, also after loading from a snapshot' do
      restored = AggregateEntitySpec::Invoice.load_from_history(:stream, [invoice.take_snapshot])

      [invoice, restored].each do |aggregate|
        expect { aggregate.__send__(:add_entity, AggregateEntitySpec::Line, 'line-3') }
          .to raise_error(/can only add an entity while it handles an event/)
        expect { aggregate.__send__(:remove_entity, 'line-2') }
          .to raise_error(/can only remove an entity while it handles an event/)
        expect { aggregate.fetch_entity('line-1').__send__(:remove_entity, 'discount-1') }
          .to raise_error(/can only remove an entity while it handles an event/)
      end
    end

    it 'fails for an entity class the aggregate does not contain' do
      while_handling_event(invoice) do
        expect { invoice.__send__(:add_entity, AggregateEntitySpec::Group, 'group-1') }
          .to raise_error(/Invoice does not contain AggregateEntitySpec::Group/)
      end
    end

    it 'fails for an id the aggregate already has' do
      expect { invoice.set_lines([['discount-1', 1]]) }.to raise_error(/already has an entity discount-1/)
    end

    it 'fails without an id' do
      expect { invoice.set_lines([[nil, 1]]) }.to raise_error(/AggregateEntitySpec::Line needs an id/)
      expect(invoice.entity(nil)).to be_nil
    end

    it 'fails for a parent that does not declare the entity as its children' do
      while_handling_event(invoice) do
        expect do
          invoice.__send__(:add_entity, AggregateEntitySpec::DeliveryAddress, 'address-1') { @line_id = nil }
        end.to raise_error(/cannot be a child of AggregateEntitySpec::Invoice/)
        expect(invoice.entity('address-1')).to be_nil
      end
    end

    it 'fails to remove an entity with children' do
      expect { invoice.clear_lines }.to raise_error(/Line: line-1 still has children and cannot be removed/)
    end

    it 'fails to remove an entity whose removed_by handler adds a child to it' do
      line_class = Class.new(Sequent::AggregateEntity) do
        entity_id :line_id, created_by: AggregateEntitySpec::LineAdded, removed_by: AggregateEntitySpec::LineRemoved
        children :discounts, AggregateEntitySpec::Discount

        def initialize(root, line_id)
          super
          apply AggregateEntitySpec::LineAdded, amount: 1
        end

        def remove
          apply AggregateEntitySpec::LineRemoved
        end

        on AggregateEntitySpec::LineRemoved do
          line_id = id
          add_entity(AggregateEntitySpec::Discount, 'discount-1') { @line_id = line_id }
        end
      end
      root = Class.new(Sequent::AggregateRoot) { children :lines, line_class }.new(Sequent.new_uuid)
      line = line_class.new(root, 'line-1')

      expect { line.remove }.to raise_error(/line-1 still has children and cannot be removed by .*LineRemoved/)
    end

    it 'removes an entity from the handler of its own created_by event' do
      line_class = Class.new(Sequent::AggregateEntity) do
        entity_id :line_id, created_by: AggregateEntitySpec::LineAdded

        def initialize(root, line_id)
          super
          apply AggregateEntitySpec::LineAdded, amount: 1
        end

        on AggregateEntitySpec::LineAdded do
          remove_entity(id)
        end
      end
      root_class = Class.new(Sequent::AggregateRoot) { children :lines, line_class }
      root = root_class.new(Sequent.new_uuid)
      line_class.new(root, 'line-1')

      [root, root_class.load_from_history(:stream, root.uncommitted_events)].each do |aggregate|
        expect(aggregate.entity('line-1')).to be_nil
        expect(aggregate.lines).to be_empty
      end
    end

    it 'fails to remove an entity the aggregate does not have' do
      while_handling_event(invoice) do
        expect { invoice.__send__(:remove_entity, 'line-3') }.to raise_error(/has no entity line-3 to remove/)
      end
    end
  end

  context 'invariants' do
    let!(:line) { invoice.add_line('line-1', 10) }

    it 'checks the invariants of the entities, then those of the aggregate root' do
      line.change_amount(-1)
      invoice.add_line('line-2', 2000)

      expect { invoice.check_invariants! }.to raise_error('amount must not be negative')

      line.change_amount(1)
      expect { invoice.check_invariants! }.to raise_error('total exceeds 1000')
    end

    context 'of a tree of entities' do
      let(:tree) { AggregateEntitySpec::Tree.new(Sequent.new_uuid) }

      def add_node(node_id, parent_node = nil)
        AggregateEntitySpec::Node.new(tree, node_id, parent_node)
      end

      it 'checks children before their parent, siblings in the order they were added, the aggregate root last' do
        a = add_node('a')
        b = add_node('b', a)
        add_node('c', a)
        add_node('d', b)
        add_node('e')

        tree.check_invariants!

        expect(tree.checked).to eq(['d', 'b', 'c', 'a', 'e', :tree])
      end

      it 'reports the failure of a child, not that of its parent' do
        add_node('b', add_node('a')).invalidate

        expect { tree.check_invariants! }.to raise_error('b is invalid')
      end
    end

    it 'does not check removed entities' do
      line.change_amount(-1)
      line.remove

      expect { invoice.check_invariants! }.not_to raise_error
    end

    it 'fails the commit of an aggregate with an invalid entity' do
      line.change_amount(-1)
      repository = Sequent.aggregate_repository
      repository.add_aggregate(invoice)

      expect { repository.commit(Sequent::Core::Command.new(aggregate_id: invoice_id)) }
        .to raise_error(Sequent::Core::AggregateInvariantViolationError) do |error|
          expect(error.cause.message).to eq('amount must not be negative')
        end
    ensure
      Sequent.aggregate_repository.clear!
    end
  end

  context 'an aggregate grouped in a module' do
    let(:order_id) { Sequent.new_uuid }
    let(:order) { AggregateEntitySpec::Orders::Order.new(order_id) }
    let!(:line) { order.add_line('line-1', 10) }

    before { line.add_discount('discount-1', 15) }

    it 'resolves the names of the children in the module' do
      expect(AggregateEntitySpec::Orders::Order.entity_configuration.entity_classes)
        .to eq([AggregateEntitySpec::Orders.const_get(:Line), AggregateEntitySpec::Orders.const_get(:Discount)])
    end

    it 'keeps the entity classes out of reach of code outside the aggregate' do
      expect { AggregateEntitySpec::Orders::Line }.to raise_error(NameError, /private constant/)
    end

    it 'returns entities that code outside the aggregate can use' do
      expect(order.lines.map(&:amount)).to eq([10])
      expect(line.discounts.fetch('discount-1').percentage).to eq(15)
      expect(line.discounts.fetch('discount-1').line).to be(line)
    end

    it 'checks the class of the parent' do
      event = AggregateEntitySpec::Orders::DiscountAdded.new(
        aggregate_id: order_id,
        sequence_number: order.sequence_number,
        discount_id: 'discount-2',
        line_id: 'discount-1',
        percentage: 5,
      )

      expect { order.apply_event(event) }
        .to raise_error(/cannot be a child of AggregateEntitySpec::Orders::Discount: discount-1/)
    end

    it 'restores the entities from a snapshot' do
      restored = AggregateEntitySpec::Orders::Order.load_from_history(:stream, [order.take_snapshot])

      expect(restored.fetch_entity('line-1')).to be_an_instance_of(AggregateEntitySpec::Orders.const_get(:Line))
      expect(restored.fetch_entity('discount-1').line).to be(restored.fetch_entity('line-1'))
    end

    it 'stores the aggregate and its events under their full names and loads them again' do
      repository = Sequent.aggregate_repository
      repository.add_aggregate(order)
      repository.commit(Sequent::Core::Command.new(aggregate_id: order_id))
      repository.clear

      stream, events = Sequent.configuration.event_store.load_events(order_id)
      expect(stream.aggregate_type).to eq('AggregateEntitySpec::Orders::Order')
      expect(events.map(&:class))
        .to eq([AggregateEntitySpec::Orders::LineAdded, AggregateEntitySpec::Orders::DiscountAdded])

      restored = repository.load_aggregate(order_id, AggregateEntitySpec::Orders::Order)
      expect(restored.lines.map(&:amount)).to eq([10])
      expect(restored.fetch_entity('discount-1').line).to be(restored.fetch_entity('line-1'))
    end

    it 'accepts the entity class itself once it is defined' do
      basket = AggregateEntitySpec::Baskets::Basket.new(Sequent.new_uuid)
      item = basket.add_item('item-1')

      expect(AggregateEntitySpec::Baskets::Basket.entity_configuration.entity_classes)
        .to eq([AggregateEntitySpec::Baskets.const_get(:Item)])
      expect(basket.items.to_a).to eq([item])
    end
  end

  context 'an aggregate root without entities' do
    let(:counter) { AggregateEntitySpec::Counter.new(Sequent.new_uuid) }

    it 'has no registry, so its snapshot does not contain one' do
      counter.count
      counter.__send__(:sequent_handling_event) do
        expect { counter.__send__(:add_entity, AggregateEntitySpec::Line, 'line-1') }
          .to raise_error('AggregateEntitySpec::Counter does not contain AggregateEntitySpec::Line')
        expect { counter.__send__(:remove_entity, 'line-1') }.to raise_error(/has no entity line-1 to remove/)
      end
      expect { counter.__send__(:add_entity, AggregateEntitySpec::Line, 'line-1') }
        .to raise_error(/can only add an entity while it handles an event/)
      expect { counter.__send__(:remove_entity, 'line-1') }
        .to raise_error(/can only remove an entity while it handles an event/)
      counter.check_invariants!
      expect(counter.entity('line-1')).to be_nil
      expect { counter.fetch_entity('line-1') }.to raise_error(/has no entity line-1/)
      snapshot = counter.take_snapshot

      expect(counter.instance_variable_defined?(:@sequent_entity_registry)).to be(false)
      expect(Marshal.dump(counter)).not_to include('AggregateEntity::Registry')
      expect(Base64.decode64(snapshot.data)).not_to include('AggregateEntity::Registry')
    end

    it 'cannot take a snapshot while it handles an event' do
      counter.__send__(:sequent_handling_event) do
        expect { counter.take_snapshot }.to raise_error(/cannot take a snapshot while it handles an event/)
      end
    end
  end

  context 'declaring children' do
    it 'collects the entity classes from the declarations of the root and its entities' do
      expect(AggregateEntitySpec::Invoice.entity_configuration.entity_classes).to eq(
        [AggregateEntitySpec::Line, AggregateEntitySpec::Discount, AggregateEntitySpec::DeliveryAddress],
      )
    end

    it 'resolves a name in the namespace of the declaring class before the namespaces around it' do
      expect(AggregateEntitySpec::Nested::Root.entity_configuration.entity_classes)
        .to eq([AggregateEntitySpec::Nested::Line, AggregateEntitySpec::Discount])
    end

    it 'checks the declarations on first use' do
      root = Class.new(Sequent::AggregateRoot) { children :lines, 'UndefinedLine' }
      event = AggregateEntitySpec::InvoiceCreated.new(aggregate_id: invoice_id, sequence_number: 1)

      expect { root.load_from_history(:stream, [event]) }
        .to raise_error(/declares lines as UndefinedLine, which is not defined/)
    end

    it 'fails for a class that is not an AggregateEntity' do
      root = Class.new(Sequent::AggregateRoot) { children :lines, 'String' }

      expect { root.check_entities! }.to raise_error(/declares lines as String, which is not a Sequent::Core::AggregateEntity/)
    end

    it 'fails for an entity class without an entity_id' do
      entity_class = Class.new(Sequent::AggregateEntity)
      root = Class.new(Sequent::AggregateRoot) { children :lines, entity_class }

      expect { root.check_entities! }.to raise_error(/has no entity_id/)
    end

    it 'fails for children of a class without a parent' do
      orphan = Class.new(Sequent::AggregateEntity) { entity_id :discount_id, created_by: AggregateEntitySpec::DiscountAdded }
      line = Class.new(Sequent::AggregateEntity) do
        entity_id :line_id, created_by: AggregateEntitySpec::LineAdded
        children :discounts, orphan
      end
      root = Class.new(Sequent::AggregateRoot) { children :lines, line }

      expect { root.check_entities! }.to raise_error(/is declared as children of .* but declares no parent/)
    end

    it 'fails for a created_by event that creates two entity classes' do
      root = Class.new(Sequent::AggregateRoot) do
        children :lines, AggregateEntitySpec::Line
        children :others, AggregateEntitySpec::LineNotApplyingItsCreation
      end

      expect { root.check_entities! }.to raise_error(/LineAdded creates both/)
    end

    it 'fails for an event class in the created_by lists of two entity classes' do
      other = Class.new(Sequent::AggregateEntity) do
        entity_id :line_id, created_by: [AggregateEntitySpec::LineAmountChanged, AggregateEntitySpec::LineImported]
      end
      root = Class.new(Sequent::AggregateRoot) do
        children :lines, AggregateEntitySpec::Line
        children :others, other
      end

      expect { root.check_entities! }.to raise_error(/LineImported creates both/)
    end

    it 'fails for an event class that creates one entity class and removes another' do
      root = Class.new(Sequent::AggregateRoot) do
        children :lines, AggregateEntitySpec::Line
        children :others, AggregateEntitySpec::LineApplyingAnotherEventFirst
      end

      expect { root.check_entities! }.to raise_error(
        /LineRemoved both creates AggregateEntitySpec::LineApplyingAnotherEventFirst and removes AggregateEntitySpec::Line/,
      )
    end

    it 'fails for a class declared as children twice by the same parent' do
      root = Class.new(Sequent::AggregateRoot) do
        children :lines, AggregateEntitySpec::Line
        child :first_line, AggregateEntitySpec::Line
      end

      expect { root.check_entities! }.to raise_error(/declares AggregateEntitySpec::Line as children more than once/)
    end

    it 'fails for children with a name that is already defined' do
      expect do
        Class.new(Sequent::AggregateRoot) { children :id, 'Line' }
      end.to raise_error(ArgumentError, /already defines id/)
    end

    it 'fails for an entity_id event without the id attribute' do
      expect do
        Class.new(Sequent::AggregateEntity) do
          entity_id :line_id, created_by: AggregateEntitySpec::EventWithoutLineId
        end
      end.to raise_error(ArgumentError, /EventWithoutLineId is not an event with the attribute line_id/)
    end

    it 'fails for an attribute that Sequent sets on every event' do
      %i[aggregate_id sequence_number created_at].each do |attribute|
        expect do
          Class.new(Sequent::AggregateEntity) { entity_id attribute, created_by: AggregateEntitySpec::LineAdded }
        end.to raise_error(ArgumentError, /#{attribute} is set by Sequent on every event and cannot be an entity_id/)
      end
    end

    it 'fails for an empty list of events' do
      expect do
        Class.new(Sequent::AggregateEntity) { entity_id :line_id, created_by: [] }
      end.to raise_error(ArgumentError, /created_by needs at least one event class/)
      expect do
        Class.new(Sequent::AggregateEntity) do
          entity_id :line_id, created_by: AggregateEntitySpec::LineAdded, removed_by: []
        end
      end.to raise_error(ArgumentError, /removed_by needs at least one event class/)
    end

    it 'fails for a list with something else than an event class' do
      expect do
        Class.new(Sequent::AggregateEntity) { entity_id :line_id, created_by: [AggregateEntitySpec::LineAdded, String] }
      end.to raise_error(ArgumentError, /String is not an event with the attribute line_id/)
    end

    it 'fails for a list with an event class twice' do
      expect do
        Class.new(Sequent::AggregateEntity) do
          entity_id :line_id, created_by: [AggregateEntitySpec::LineAdded, AggregateEntitySpec::LineAdded]
        end
      end.to raise_error(ArgumentError, /created_by lists an event class more than once/)
    end

    it 'fails for a second parent' do
      expect do
        Class.new(Sequent::AggregateEntity) do
          parent :line, id: :line_id
          parent :group, id: :group_id
        end
      end.to raise_error(ArgumentError, /already declares a parent/)
    end
  end
end
