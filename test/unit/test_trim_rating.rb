# frozen_string_literal: true

require_relative "../test_helper"
require "trim_rating"

# P26-1: TrimRating v1, one number 0-100 per edge and for the cut.
class TestTrimRating < Minitest::Test
  # [inputs, expected]
  TABLE = [
    [{confidence: "high"}, 90],
    [{confidence: "medium"}, 60],
    [{confidence: "low"}, 30],
    [{confidence: "high", agree: true}, 100],
    [{confidence: "medium", agree: true}, 70],
    [{confidence: "high", agree: false}, 55],
    [{confidence: "high", agree: nil}, 90],
    [{confidence: "high", moved: 2}, 80],
    [{confidence: "high", moved: 0}, 90],
    [{confidence: "high", fade: true}, 65],
    [{confidence: "low", agree: false, moved: 1, fade: true}, 0],
    [{confidence: "high", agree: true, tale: false}, 40],
    [{confidence: "low", tale: false}, 30],
    [{confidence: "bogus"}, 30],
    [{confidence: "high", feed_anchor: 3.2}, 90],
    # P26-4: the feed's own history and configured anchors
    [{confidence: "medium", in_feed_range: true}, 65],
    [{confidence: "high", in_feed_range: false}, 70],
    [{confidence: "high", in_feed_range: nil}, 90],
    [{confidence: "medium", anchor: true}, 70],
    [{confidence: "high", anchor: false}, 65],
    [{confidence: "high", anchor: nil}, 90],
    [{confidence: "high", agree: true, in_feed_range: true, anchor: true}, 100],
    [{confidence: "low", in_feed_range: false, anchor: false}, 0],
    [{confidence: "high", anchor: true, tale: false}, 40]
  ].freeze

  TABLE.each_with_index do |(inputs, expected), i|
    define_method(:"test_edge_row_#{i}_matches_table") do
      assert_equal expected, TrimRating.edge(**inputs), inputs.inspect
    end
  end

  def test_weights_live_in_named_constants
    assert_equal({"high" => 90, "medium" => 60, "low" => 30}, TrimRating::CONFIDENCE)
    assert_equal [10, 35, 10, 25, 40],
      [TrimRating::AGREE_BONUS, TrimRating::DISAGREE_PENALTY, TrimRating::MOVED_PENALTY,
        TrimRating::FADE_PENALTY, TrimRating::NOT_TALE_CAP]
  end

  def test_rate_cut_is_the_lower_edge
    result = TrimRating.rate(start: {confidence: "high", agree: true}, end: {confidence: "medium", fade: true})

    assert_equal({start: 100, end: 35, cut: 35}, result)
  end

  def test_feed_weights_live_in_named_constants
    assert_equal [5, 20, 10, 25],
      [TrimRating::FEED_RANGE_BONUS, TrimRating::FEED_RANGE_PENALTY, TrimRating::ANCHOR_BONUS,
        TrimRating::ANCHOR_PENALTY]
  end

  # feed_inputs: lines 0..5, the plan keeps 2..4.
  LINES = [
    {index: 0, text: "Welcome, friends!", start: 0.0, end: 2.0},
    {index: 1, text: "Now listen: here is your story.", start: 3.0, end: 5.0},
    {index: 2, text: "Once upon a time a fox lived.", start: 12.0, end: 20.0},
    {index: 3, text: "It ran away.", start: 21.0, end: 80.0},
    {index: 4, text: "And so the story ENDS.", start: 81.0, end: 90.0},
    {index: 5, text: "Good night.", start: 92.0, end: 94.0}
  ].freeze
  PLAN = {skip: 11.7, cut_point: 90.5, kept: {first: 2, last: 4}}.freeze
  # 5 records, starts 10..12, tails 8..10 (duration 100: the plan's tail is 9.5)
  PROFILE = {records: 5, start: {min: 10.0, max: 12.0, median: 11.0}, tail: {min: 8.0, max: 10.0, median: 9.0}}.freeze

  def inputs(plan: PLAN, profile: PROFILE, anchors: nil)
    TrimRating.feed_inputs(lines: LINES, plan: plan, duration: 100.0, profile: profile, anchors: anchors)
  end

  def both(start_range, start_anchor, end_range, end_anchor)
    {start: {in_feed_range: start_range, anchor: start_anchor}, end: {in_feed_range: end_range, anchor: end_anchor}}
  end

  # [overrides, expected [start in_feed_range, start anchor, end in_feed_range, end anchor]]
  FEED_TABLE = [
    [{}, [true, nil, true, nil]],
    [{profile: nil}, [nil, nil, nil, nil]],
    [{profile: PROFILE.merge(records: 4)}, [nil, nil, nil, nil]],
    # widened by 3 s: a skip of 15.0 / a tail of 13.0 is still in range
    [{plan: PLAN.merge(skip: 15.0, cut_point: 87.0)}, [true, nil, true, nil]],
    [{plan: PLAN.merge(skip: 15.1, cut_point: 96.0)}, [false, nil, false, nil]],
    [{plan: PLAN.merge(skip: 6.9)}, [false, nil, true, nil]],
    # the tale begins right after a line holding the phrase (normalised)
    [{anchors: {starts_after: "here is YOUR story"}}, [true, true, true, nil]],
    [{anchors: {"starts_after" => "Welcome friends"}}, [true, false, true, nil]],
    # or the phrase opens the first kept line (a hand-over the plan kept)
    [{anchors: {starts_after: "now listen"}, plan: PLAN.merge(kept: {first: 1, last: 4})}, [true, true, true, nil]],
    [{anchors: {starts_after: "here is your story"}, plan: PLAN.merge(kept: {first: 1, last: 4})}, [true, false, true, nil]],
    [{anchors: {starts_after: "welcome"}, plan: PLAN.merge(kept: {first: 0, last: 4})}, [true, true, true, nil]],
    [{anchors: {starts_after: "welcome", ends_with: "the story ends"}}, [true, false, true, true]],
    [{anchors: {ends_with: "good night"}}, [true, nil, true, false]],
    [{anchors: {starts_after: " ", ends_with: ""}}, [true, nil, true, nil]]
  ].freeze

  FEED_TABLE.each_with_index do |(overrides, expected), i|
    define_method(:"test_feed_inputs_row_#{i}_matches_table") do
      assert_equal both(*expected), inputs(**overrides), overrides.inspect
    end
  end
end
