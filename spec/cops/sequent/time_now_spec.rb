# frozen_string_literal: true

require 'rubocop'
require 'rubocop/rspec/support'
require_relative '../../../cops/sequent/time_now'

RSpec.describe RuboCop::Cop::Sequent::TimeNow, :config do
  def message(call)
    format(described_class::MSG, call)
  end

  %w[
    Time.now
    ::Time.now
    Time.current
    Time.zone.now
    Time.zone.today
    DateTime.now
    ::DateTime.current
    Date.today
    Date.current
  ].each do |call|
    it "flags #{call}" do
      expect_offense(<<~RUBY, call:)
        at = #{call}
             ^{call} #{message(call)}
      RUBY
    end
  end

  it 'flags a call used as a default argument' do
    expect_offense(<<~RUBY)
      def mark(at: Time.now); end
                   ^^^^^^^^ #{message('Time.now')}
    RUBY
  end

  it 'accepts Sequent.now and the monotonic clock' do
    expect_no_offenses(<<~RUBY)
      at = Sequent.now
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    RUBY
  end

  it 'accepts other methods of Time and Date, and now on other receivers' do
    expect_no_offenses(<<~RUBY)
      Time.at(0)
      Time.iso8601('2026-01-02T03:04:05Z')
      Date.new(2026, 1, 2)
      clock.now
      Foo::Time.now
    RUBY
  end

  it 'flags a time relative to the wall clock' do
    expect_offense(<<~RUBY)
      deadline = timeout.from_now
                 ^^^^^^^^^^^^^^^^ #{format(described_class::MSG_RELATIVE, 'timeout.from_now')}
      cutoff = 1.hour.ago
               ^^^^^^^^^^ #{format(described_class::MSG_RELATIVE, '1.hour.ago')}
    RUBY
  end

  it 'accepts a deadline on the monotonic clock and a time relative to a given time' do
    expect_no_offenses(<<~RUBY)
      deadline = Sequent::Util::Deadline.in(timeout)
      cutoff = 1.hour.ago(Sequent.now)
    RUBY
  end
end
