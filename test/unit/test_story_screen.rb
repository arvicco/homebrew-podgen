# frozen_string_literal: true

require_relative "../test_helper"
require "story_screen"

# P28-1: a source is screened before any cut is planned on it.
class TestStoryScreen < Minitest::Test
  # A 300 s source with a tale spoken from 20 s to 280 s.
  def tale_lines
    (0...26).map { {index: it, text: "line #{it}", start: 20.0 + it * 10, end: 29.0 + it * 10} }
  end

  # Seven lines of an ad in the first 30 s of a 328 s source.
  def ad_lines
    (0...7).map { {index: it, text: "ad #{it}", start: it * 4.2, end: it * 4.2 + 3.9} }
  end

  def good_marking(**over)
    {first: 0, last: 25, tale: true, in_language: true, start_note: "opens", end_note: "closes"}.merge(over)
  end

  def test_check_story_in_language_holding_the_bulk_passes
    reasons = StoryScreen.check(lines: tale_lines, markings: [good_marking, good_marking],
      plan: {skip: 19.7, cut_point: 279.5}, duration: 300.0, language: "Spanish", min_length: 120)

    assert_empty reasons
  end

  def test_check_any_marking_without_a_tale_is_not_a_story
    reasons = StoryScreen.check(lines: tale_lines, plan: {skip: 19.7, cut_point: 279.5}, duration: 300.0,
      markings: [good_marking, good_marking(tale: false, start_note: "only an ad was transcribed")])

    assert_equal ["not a story (only an ad was transcribed)"], reasons
  end

  def test_check_any_marking_naming_another_language_fails_the_language_question
    reasons = StoryScreen.check(lines: tale_lines, plan: {skip: 19.7, cut_point: 279.5}, duration: 300.0,
      language: "Spanish", markings: [good_marking(in_language: false, start_note: "the tale is told in English")])

    assert_equal ["not in Spanish (the tale is told in English)"], reasons
  end

  def test_check_unknown_language_verdict_does_not_fail
    reasons = StoryScreen.check(lines: tale_lines, plan: {skip: 19.7, cut_point: 279.5}, duration: 300.0,
      markings: [good_marking(in_language: nil)])

    assert_empty reasons
  end

  def test_check_little_transcribed_speech_fails_the_bulk_question
    reasons = StoryScreen.check(lines: ad_lines, markings: [good_marking(first: 6, last: 6)],
      plan: {skip: 27.8, cut_point: 30.4}, duration: 327.8)

    assert_equal 1, reasons.length
    assert_match(/only 0:27 of the 5:28 source was transcribed as speech \(8 %, under 30 %\)/, reasons.first)
  end

  def test_check_small_kept_span_fails_the_bulk_question
    reasons = StoryScreen.check(lines: tale_lines, markings: [good_marking(first: 0, last: 5)],
      plan: {skip: 19.7, cut_point: 79.5}, duration: 300.0)

    assert_equal ["the extracted part is 1:00 of the 5:00 source (20 %, under 30 %)"], reasons
  end

  def test_check_kept_span_under_the_show_minimum_fails_the_bulk_question
    reasons = StoryScreen.check(lines: tale_lines, markings: [good_marking],
      plan: {skip: 19.7, cut_point: 119.7}, duration: 300.0, min_length: 120)

    assert_equal ["the extracted part is 1:40, under the show's minimum length 2:00"], reasons
  end

  def test_check_cut_not_after_the_skip_fails_the_bulk_question
    reasons = StoryScreen.check(lines: tale_lines, markings: [good_marking],
      plan: {skip: 50.0, cut_point: 50.0}, duration: 300.0)

    assert_match(/the extracted part is 0:00 of the 5:00 source/, reasons.first)
  end

  def test_check_reports_every_failed_question_in_order
    marking = good_marking(first: 6, last: 6, tale: false, in_language: false, start_note: "an ad, then English")
    reasons = StoryScreen.check(lines: ad_lines, markings: [marking], plan: {skip: 27.8, cut_point: 30.4},
      duration: 327.8, language: "Spanish")

    assert_equal 3, reasons.length
    assert_match(/\Anot a story/, reasons[0])
    assert_match(/\Anot in Spanish/, reasons[1])
    assert_match(/transcribed as speech/, reasons[2])
  end

  def test_check_bang_raises_rejected_with_the_reasons
    err = assert_raises(StoryScreen::Rejected) do
      StoryScreen.check!(lines: ad_lines, markings: [good_marking(tale: false)], duration: 327.8)
    end

    assert_equal 2, err.reasons.length
    assert_includes err.message, "not a story (opens); only 0:27"
  end

  def test_check_bang_passing_source_returns_quietly
    assert_nil StoryScreen.check!(lines: tale_lines, markings: [good_marking], duration: 300.0)
  end
end
