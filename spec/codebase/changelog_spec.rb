# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'CHANGELOG.md' do
  let(:lines) { File.readlines(File.expand_path('../../CHANGELOG.md', __dir__), chomp: true) }
  # The sections of released versions before 9.x predate the labels.
  let(:current_section) { lines.each_with_index.drop(1).take_while { |line, _| !line.start_with?('# ') } }
  let(:labels) do
    current_section.map(&:first).take_while { |line| !line.start_with?('- ') }.join(' ').scan(/`(\w+:)`/).flatten
  end

  it 'starts every entry of the current version with one of its labels' do
    expect(labels).not_to be_empty, 'The header of the current version names no labels like `Feature:`'

    in_code_block = false
    unlabelled = current_section.filter_map do |line, index|
      in_code_block = !in_code_block if line.match?(/\A\s*```/)
      next if in_code_block || !line.match?(/\A[-*+] /)

      "CHANGELOG.md:#{index + 1}: #{line}" unless labels.any? { |label| line.start_with?("- #{label} ") }
    end

    expect(unlabelled).to be_empty, <<~MESSAGE
      These entries start with none of the labels #{labels.join(' ')}
      #{unlabelled.join("\n")}
    MESSAGE
  end
end
