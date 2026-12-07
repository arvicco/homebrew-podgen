# frozen_string_literal: true

# TrimRating v1 (P26-1): how far an automatic story-boundary cut can be
# trusted, 0-100 per edge; the cut's rating is the lower edge. Pure.
#
# Edge inputs are a keyword hash; keys a later version adds (feed anchors,
# feed range) are accepted and ignored here:
#   confidence: "high" | "medium" | "low" (anything else counts as low)
#   agree:      true/false when a second independent marking named the
#               same/another tale line; nil when none was run
#   moved:      lines the planner moved the edge outward
#   fade:       true when no adequate pause existed at the edge
#   tale:       false caps the rating at NOT_TALE_CAP
module TrimRating
  CONFIDENCE = {"high" => 90, "medium" => 60, "low" => 30}.freeze
  AGREE_BONUS = 10
  DISAGREE_PENALTY = 35
  MOVED_PENALTY = 10
  FADE_PENALTY = 25
  NOT_TALE_CAP = 40

  module_function

  def edge(confidence: nil, agree: nil, moved: 0, fade: false, tale: true, **_later_inputs)
    score = CONFIDENCE.fetch(confidence.to_s, CONFIDENCE["low"])
    score += AGREE_BONUS if agree == true
    score -= DISAGREE_PENALTY if agree == false
    score -= MOVED_PENALTY if moved.to_i.positive?
    score -= FADE_PENALTY if fade
    score = [score, NOT_TALE_CAP].min if tale == false
    score.clamp(0, 100)
  end

  # rate(start: {...}, end: {...}) => { start:, end:, cut: }
  def rate(**edges)
    s = edge(**edges.fetch(:start))
    e = edge(**edges.fetch(:end))
    {start: s, end: e, cut: [s, e].min}
  end
end
