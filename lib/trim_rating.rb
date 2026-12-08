# frozen_string_literal: true

# TrimRating (P26-1, feed inputs P26-4): how far an automatic
# story-boundary cut can be trusted, 0-100 per edge; the cut's rating is
# the lower edge. Pure.
#
# Edge inputs are a keyword hash; unknown keys are accepted and ignored:
#   confidence:    "high" | "medium" | "low" (anything else counts as low)
#   agree:         true/false when a second independent marking named the
#                  same/another tale line; nil when none was run
#   moved:         lines the planner moved the edge outward
#   fade:          true when no adequate pause existed at the edge
#   tale:          false caps the rating at NOT_TALE_CAP
#   in_feed_range: true/false when the planned cut lies inside/outside the
#                  feed's observed range widened by FEED_RANGE_SLACK; nil
#                  with too little history (see feed_inputs)
#   anchor:        true/false when the feed's configured phrase is/is not
#                  where it belongs; nil when none is configured
#   cuts:          false when the edge removes no audio (the kept span
#                  reaches the file's start/end); anything else caps the
#                  rating at CUT_CAP
module TrimRating
  # Calibrated on replays against human-made cuts (P28-4): an edge marked
  # with high confidence by two agreeing markings matched the human edge
  # in 86 % of 350 edges, one marked medium in 64 % of 108 — so those
  # combinations rate 85 and 65, not 100 and 70.
  CONFIDENCE = {"high" => 75, "medium" => 55, "low" => 30}.freeze
  # An edge that removes audio can be wrong however sure the marking is:
  # it never rates above this.
  CUT_CAP = 95
  AGREE_BONUS = 10
  DISAGREE_PENALTY = 35
  MOVED_PENALTY = 10
  FADE_PENALTY = 25
  NOT_TALE_CAP = 40
  FEED_RANGE_BONUS = 5
  FEED_RANGE_PENALTY = 20
  ANCHOR_BONUS = 10
  ANCHOR_PENALTY = 25
  # Records a feed needs before its range counts (TrimFeedProfile::MIN_RECORDS).
  FEED_RANGE_MIN_RECORDS = 5
  FEED_RANGE_SLACK = 3.0

  module_function

  def edge(confidence: nil, agree: nil, moved: 0, fade: false, tale: true, in_feed_range: nil, anchor: nil,
    cuts: true, **_later_inputs)
    score = CONFIDENCE.fetch(confidence.to_s, CONFIDENCE["low"])
    score += AGREE_BONUS if agree == true
    score -= DISAGREE_PENALTY if agree == false
    score -= MOVED_PENALTY if moved.to_i.positive?
    score -= FADE_PENALTY if fade
    score += FEED_RANGE_BONUS if in_feed_range == true
    score -= FEED_RANGE_PENALTY if in_feed_range == false
    score += ANCHOR_BONUS if anchor == true
    score -= ANCHOR_PENALTY if anchor == false
    score = [score, NOT_TALE_CAP].min if tale == false
    score = [score, CUT_CAP].min unless cuts == false
    score.clamp(0, 100)
  end

  # Whether the planned edge removes audio: the start when the skip is
  # past the file's start, the end when the cut point is before its end
  # (CUT_SLACK seconds of rounding either way).
  CUT_SLACK = 0.05

  def cuts?(plan, side, duration)
    (side.to_sym == :start) ? plan[:skip].to_f > CUT_SLACK : plan[:cut_point].to_f < duration.to_f - CUT_SLACK
  end

  # rate(start: {...}, end: {...}) => { start:, end:, cut: }
  def rate(**edges)
    s = edge(**edges.fetch(:start))
    e = edge(**edges.fetch(:end))
    {start: s, end: e, cut: [s, e].min}
  end

  # The feed inputs for both edges of a planned cut:
  #   => { start: { in_feed_range:, anchor: }, end: { in_feed_range:, anchor: } }
  # lines:    the transcript lines the plan indexes ({ text: } each)
  # plan:     TrimPlanner.plan's { skip:, cut_point:, kept: { first:, last: } }
  # profile:  TrimFeedProfile#profile (nil or fewer than
  #           FEED_RANGE_MIN_RECORDS records: in_feed_range nil). The start
  #           compares the skip with the kept starts, the end compares the
  #           tail (duration - cut_point) with the kept tails.
  # anchors:  { starts_after:, ends_with: } (symbol or string keys; nil or
  #           a blank phrase: anchor nil). starts_after holds when the line
  #           before the first kept line contains the phrase, or the first
  #           kept line opens with it (a hand-over kept in the cut);
  #           ends_with holds when the last kept line contains it. Text is
  #           compared normalised (case, punctuation and spacing ignored).
  def feed_inputs(lines:, plan:, duration:, profile: nil, anchors: nil)
    first = plan[:kept][:first]
    last = plan[:kept][:last]
    start_phrase = phrase(anchors, :starts_after)
    end_phrase = phrase(anchors, :ends_with)
    start_anchor = if start_phrase
      before = (first > 0) ? normalize(lines[first - 1][:text]) : ""
      before.include?(start_phrase) || normalize(lines[first][:text]).start_with?(start_phrase)
    end
    {start: {in_feed_range: in_range(profile, :start, plan[:skip]), anchor: start_anchor},
     end: {in_feed_range: in_range(profile, :tail, duration - plan[:cut_point]),
           anchor: end_phrase && normalize(lines[last][:text]).include?(end_phrase)}}
  end

  def in_range(profile, key, value)
    return nil unless profile && profile[:records].to_i >= FEED_RANGE_MIN_RECORDS && profile[key]

    value.between?(profile[key][:min] - FEED_RANGE_SLACK, profile[key][:max] + FEED_RANGE_SLACK)
  end

  def phrase(anchors, key)
    return nil unless anchors

    text = normalize(anchors[key] || anchors[key.to_s])
    text unless text.empty?
  end

  # Case, punctuation and spacing ignored: words joined by single spaces.
  def normalize(text)
    text.to_s.unicode_normalize(:nfkc).downcase.gsub(/[^\p{L}\p{N}]+/, " ").strip
  end
end
