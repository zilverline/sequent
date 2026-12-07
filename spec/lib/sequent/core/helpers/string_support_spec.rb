# frozen_string_literal: true

require 'spec_helper'

describe Sequent::Core::Helpers::StringSupport do
  let(:command_class) do
    stub_const(
      'StringSupportSpecCreateUser',
      Class.new(Sequent::Command) { attrs email: String, password: Sequent::Secret },
    )
  end

  let(:command) { command_class.new(aggregate_id: 'user-1', email: 'ben@example.com', password: 'hunter2') }

  it 'shows the attributes' do
    expect(command.to_s).to include('@email=[ben@example.com]', '@aggregate_id=[user-1]')
  end

  it 'filters secrets in to_s and inspect' do
    [command.to_s, command.inspect].each do |string|
      expect(string).to include('@password=[[FILTERED]]')
      expect(string).not_to include('hunter2')
    end
  end
end
