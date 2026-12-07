# frozen_string_literal: true

require_relative "../test_helper"
require "trim_planner"

# P26-1: the pause rule that turns a story-boundary marking into a cut.
class TestTrimPlanner < Minitest::Test
  def lines(*spans) = spans.each_with_index.map { |(s, e), i| {index: i, text: "line #{i}", start: s, end: e} }

  def marking(first, last, labels = {}, **extra)
    {first: first, last: last, labels: labels, start_confidence: "high", end_confidence: "high",
     start_note: "", end_note: "", tale: true}.merge(extra)
  end

  def plan(ls, mk, duration, **opts) = TrimPlanner.plan(lines: ls, marking: mk, duration: duration, **opts)

  # An ad line 0.1 s after the tale's last line: cut at the tale's edge,
  # fade, nothing of the ad kept.
  def test_plan_hard_line_after_short_pause_cuts_at_tale_edge_with_fade
    ls = lines([1.0, 5.0], [5.8, 10.0], [10.1, 14.0])
    result = plan(ls, marking(0, 1, {2 => "hard"}), 15.0)

    assert_in_delta 10.05, result[:cut_point]
    assert_equal({line: 1, pause: 0.1, moved: 0, fade: true}, result[:end].slice(:line, :pause, :moved, :fade).transform_values { |v| v.is_a?(Float) ? v.round(3) : v })
    assert_equal({first: 0, last: 1}, result[:kept])
    assert_in_delta 0.7, result[:skip]
    refute result[:start][:fade]
  end

  # A soft title 0.2 s before the tale after 3 s of jingle: the title is
  # kept, the cut goes before it.
  def test_plan_soft_title_before_short_pause_is_kept_and_cut_before_it
    ls = lines([3.0, 4.0], [4.2, 8.0], [8.5, 12.0])
    result = plan(ls, marking(1, 2, {0 => "soft"}), 14.0)

    assert_in_delta 2.7, result[:skip]
    assert_equal 0, result[:start][:line]
    assert_equal 1, result[:start][:moved]
    refute result[:start][:fade]
    assert_equal({first: 0, last: 2}, result[:kept])
    assert_in_delta 12.5, result[:cut_point]
  end

  # Same, but the title is in the station voice (hard): cut at the tale's
  # edge with a fade, in the 0.2 s that exists there.
  def test_plan_hard_title_before_short_pause_cuts_at_tale_edge_with_fade
    ls = lines([3.0, 4.0], [4.2, 8.0], [8.5, 12.0])
    result = plan(ls, marking(1, 2, {0 => "hard"}), 14.0)

    assert_in_delta 4.1, result[:skip]
    assert_equal 1, result[:start][:line]
    assert_equal 0, result[:start][:moved]
    assert result[:start][:fade]
    assert_equal({first: 1, last: 2}, result[:kept])
  end

  # The pause rule as a table: [spans, first, last, labels, edge,
  # expected line, moved, fade, expected cut].
  TABLE = [
    # long pause at the tale edge: cut there, lead 0.3
    [[[0.0, 1.0], [2.0, 5.0]], 1, 1, {0 => "soft"}, :start, 1, 0, false, 1.7],
    # pause exactly min_pause counts as adequate; cut at half the pause
    [[[0.0, 1.0], [1.6, 5.0]], 1, 1, {0 => "hard"}, :start, 1, 0, false, 1.3],
    # soft lines run out without a pause before a hard line: back to the tale edge
    [[[0.0, 1.0], [1.1, 2.0], [2.1, 5.0]], 2, 2, {0 => "hard", 1 => "soft"}, :start, 2, 0, true, 2.05],
    # two soft lines crossed to reach a pause
    [[[0.0, 1.0], [2.0, 3.0], [3.1, 4.0], [4.2, 9.0]], 3, 3, {0 => "hard", 1 => "soft", 2 => "soft"}, :start, 1, 2, false, 1.7],
    # a missing label is hard: no move
    [[[0.0, 1.0], [1.1, 5.0]], 1, 1, {}, :start, 1, 0, true, 1.05],
    # end: soft farewell crossed to a 1 s pause before an ad
    [[[0.0, 10.0], [10.2, 12.0], [13.0, 15.0]], 0, 0, {1 => "soft", 2 => "hard"}, :end, 1, 1, false, 12.5],
    # end: file end counts as an unlimited pause, tail 0.5
    [[[0.0, 9.9]], 0, 0, {}, :end, 0, 0, false, 10.4],
    # overlapping words: a negative gap is no pause at all
    [[[0.0, 5.0], [4.9, 6.0]], 0, 0, {1 => "hard"}, :end, 0, 0, true, 5.0]
  ].freeze

  TABLE.each_with_index do |(spans, first, last, labels, edge, line, moved, fade, cut), i|
    define_method(:"test_plan_pause_rule_row_#{i}_matches_table") do
      result = plan(lines(*spans), marking(first, last, labels), 20.0)

      assert_equal [line, moved, fade], result[edge].values_at(:line, :moved, :fade), "row #{i}"
      assert_in_delta cut, (edge == :start) ? result[:skip] : result[:cut_point], 1e-9, "row #{i}"
      assert_kind_of String, result[edge][:reason]
    end
  end

  def test_plan_never_moves_inward_into_tale
    ls = lines([0.0, 1.0], [1.1, 2.0], [2.1, 3.0])
    result = plan(ls, marking(1, 1, {0 => "hard", 2 => "hard"}), 5.0)

    assert_equal({first: 1, last: 1}, result[:kept])
    assert result[:start][:fade]
    assert result[:end][:fade]
  end

  def test_plan_custom_min_pause_lead_and_tail
    ls = lines([0.0, 1.0], [2.0, 5.0], [6.0, 7.0])
    result = plan(ls, marking(1, 1, {0 => "hard", 2 => "hard"}), 8.0, min_pause: 1.5, lead: 0.1, tail: 0.2)

    assert result[:start][:fade]
    assert_in_delta 1.9, result[:skip]
    assert_in_delta 5.2, result[:cut_point]
  end

  def test_plan_start_cut_never_below_zero
    result = plan(lines([0.1, 2.0]), marking(0, 0), 3.0)

    assert_in_delta 0.0, result[:skip]
  end

  def test_plan_end_cut_never_beyond_duration
    result = plan(lines([0.0, 9.9]), marking(0, 0), 10.0)

    assert_in_delta 10.0, result[:cut_point]
  end

  def test_plan_one_line_input_cuts_at_both_file_edges
    result = plan(lines([2.0, 5.0]), marking(0, 0), 8.0)

    assert_in_delta 1.7, result[:skip]
    assert_in_delta 5.5, result[:cut_point]
    assert_equal({first: 0, last: 0}, result[:kept])
    assert_equal "the file start at the tale's edge", result[:start][:reason]
    assert_equal "the file end at the tale's edge", result[:end][:reason]
    refute result[:start][:fade]
    refute result[:end][:fade]
  end

  def test_plan_tale_spanning_every_line_needs_no_pause
    # The gaps between lines are under min_pause, but the tale's edges are
    # the file's first and last lines: the file edge is the pause.
    ls = lines([0.5, 3.0], [3.1, 6.0], [6.1, 9.0])
    result = plan(ls, marking(0, 2), 12.0)

    assert_in_delta 0.2, result[:skip]
    assert_in_delta 9.5, result[:cut_point]
    assert_equal({first: 0, last: 2}, result[:kept])
    assert_equal [0, 0], [result[:start][:moved], result[:end][:moved]]
    assert_in_delta 3.0, result[:end][:pause]
  end

  def test_plan_duration_shorter_than_the_last_line_end_clamps_the_cut
    ls = lines([1.0, 4.0], [4.5, 10.0])
    result = plan(ls, marking(0, 1), 9.0)

    assert_in_delta 9.0, result[:cut_point]
    assert_in_delta 0.0, result[:end][:pause]
    refute result[:end][:fade]
    assert_in_delta 0.7, result[:skip]
  end

  def test_plan_rejects_out_of_range_marking
    assert_raises(ArgumentError) { plan(lines([0.0, 1.0]), marking(0, 3), 2.0) }
    assert_raises(ArgumentError) { plan([], marking(0, 0), 2.0) }
  end

  # -- reconcile --

  def test_reconcile_single_marking_has_no_agreement
    mk = marking(1, 2, {0 => "soft", 3 => "hard"})
    result = TrimPlanner.reconcile([mk])

    assert_equal mk, result[:marking]
    assert_equal({start: nil, end: nil}, result[:agree])
  end

  def test_reconcile_same_lines_agree
    result = TrimPlanner.reconcile([marking(1, 2), marking(1, 2, start_confidence: "low")])

    assert_equal({start: true, end: true}, result[:agree])
    assert_equal "high", result[:marking][:start_confidence]
  end

  def test_reconcile_outer_second_edge_used_when_lines_between_are_soft
    first = marking(2, 4, {0 => "hard", 1 => "soft", 5 => "hard"})
    result = TrimPlanner.reconcile([first, marking(1, 4, {0 => "hard", 5 => "hard"})])

    assert_equal 1, result[:marking][:first]
    assert_equal({start: false, end: true}, result[:agree])
    refute result[:marking][:labels].key?(1)
  end

  def test_reconcile_first_marking_kept_when_a_line_between_is_hard
    first = marking(2, 4, {0 => "soft", 1 => "hard", 5 => "soft"})
    result = TrimPlanner.reconcile([first, marking(0, 5)])

    assert_equal 2, result[:marking][:first]
    assert_equal 5, result[:marking][:last]
    assert_equal({start: false, end: false}, result[:agree])
  end

  def test_reconcile_second_marking_inside_at_start_outside_at_end
    first = marking(1, 3, {0 => "hard", 4 => "soft"})
    result = TrimPlanner.reconcile([first, marking(2, 4)])

    assert_equal [1, 4], result[:marking].values_at(:first, :last)
    assert_equal({start: false, end: false}, result[:agree])
    assert_equal({0 => "hard"}, result[:marking][:labels])
  end

  def test_reconcile_inner_second_edge_keeps_first
    result = TrimPlanner.reconcile([marking(1, 5), marking(2, 4, {1 => "soft", 5 => "soft"})])

    assert_equal [1, 5], result[:marking].values_at(:first, :last)
    assert_equal({start: false, end: false}, result[:agree])
  end
end
