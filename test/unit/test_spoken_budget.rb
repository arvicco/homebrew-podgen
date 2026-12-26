# frozen_string_literal: true

require_relative "../test_helper"
require "spoken_budget"

class TestSpokenBudget < Minitest::Test
  GUIDELINES = <<~MD
    ## Format
    - Target length: 11–13 minutes
    - Title: a short headline
  MD

  def test_from_guidelines_range_with_en_dash_derives_char_budget
    budget = SpokenBudget.from_guidelines(GUIDELINES)

    assert_equal 11, budget.min_minutes
    assert_equal 13, budget.max_minutes
    assert_equal 9_200, budget.min_chars
    assert_equal 10_900, budget.max_chars
  end

  # Review fix: a disabled line must not win over the live one.
  def test_from_guidelines_ignores_lines_inside_comments_and_code_fences
    commented = "<!--\n- Target length: 3-4 minutes\n-->\n- Target length: 11–13 minutes\n"
    fenced = "```\nTarget length: 1-2 minutes\n```\n- Target length: 11–13 minutes\n"

    assert_equal [11, 13], SpokenBudget.from_guidelines(commented).then { |b| [b.min_minutes, b.max_minutes] }
    assert_equal [11, 13], SpokenBudget.from_guidelines(fenced).then { |b| [b.min_minutes, b.max_minutes] }
    assert_nil SpokenBudget.from_guidelines("<!-- Target length: 3-4 minutes -->\n")
    assert_nil SpokenBudget.from_guidelines("<!--\n- Target length: 3-4 minutes\n"), "an unclosed comment runs to the end"
    assert_nil SpokenBudget.from_guidelines("```\nTarget length: 1-2 minutes\n"), "an unclosed fence runs to the end"
  end

  def test_from_guidelines_accepts_hyphen_and_to
    assert_equal [8, 10], SpokenBudget.from_guidelines("- Target length: 8-10 minutes").then { |b| [b.min_minutes, b.max_minutes] }
    assert_equal [8, 10], SpokenBudget.from_guidelines("Target length: 8 to 10 min").then { |b| [b.min_minutes, b.max_minutes] }
  end

  def test_from_guidelines_without_target_length_returns_nil
    assert_nil SpokenBudget.from_guidelines("## Format\n- Title: short\n")
    assert_nil SpokenBudget.from_guidelines(nil)
  end

  def test_from_guidelines_unreadable_target_returns_nil
    assert_nil SpokenBudget.from_guidelines("- Target length: about ten minutes")
    assert_nil SpokenBudget.from_guidelines("- Target length: 12 minutes") # a single value is no range
    assert_nil SpokenBudget.from_guidelines("- Target length: 13–11 minutes")
    assert_nil SpokenBudget.from_guidelines("- Target length: 0–0 minutes")
  end

  def test_from_guidelines_ignores_target_length_in_prose
    assert_nil SpokenBudget.from_guidelines("Keep the target length: 11–13 minutes in mind.")
  end

  def test_spoken_chars_sums_segment_texts
    script = {segments: [{name: "A", text: "abc"}, {name: "B", text: "de"}, {name: "C"}]}

    assert_equal 5, SpokenBudget.spoken_chars(script)
  end

  def test_budget_describe_names_minutes_and_chars
    budget = SpokenBudget.from_guidelines(GUIDELINES)

    assert_equal "9,200–10,900 characters (11–13 minutes)", budget.describe
    assert budget.cover?(9_200)
    assert budget.cover?(10_900)
    refute budget.cover?(10_901)
    refute budget.cover?(9_199)
  end
end
