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
    [{confidence: "high", feed_anchor: 3.2}, 90]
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
end
