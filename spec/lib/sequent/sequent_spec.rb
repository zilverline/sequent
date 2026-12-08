# frozen_string_literal: true

require 'spec_helper'

describe Sequent do
  describe '.now' do
    let(:time) { Time.at(Rational(1_700_000_000_123_456_789, 1_000_000_000)) }

    it 'cuts the current time off at the time precision, as it is stored' do
      Timecop.freeze(time) do
        Sequent.configuration.time_precision = 3
        expect(Sequent.now).to eq(Time.at(Rational(1_700_000_000_123, 1_000)))

        Sequent.configuration.time_precision = 6
        expect(Sequent.now).to eq(Time.at(Rational(1_700_000_000_123_456, 1_000_000)))
      end
    end
  end
end
