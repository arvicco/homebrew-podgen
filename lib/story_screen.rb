# frozen_string_literal: true

# Screens a story-show source before any cut is planned on it (P28-1).
# Pure: no IO. Three questions, each answered from the pre-pass transcript
# and the boundary markings:
#
#   story     is there one narrated tale? No when any marking says tale: false.
#   language  is the tale in the show's language? No when any marking says
#             in_language: false; too little transcribed speech (below) is
#             the other sign of a foreign-language source, since the
#             pre-pass transcribes in the show's language.
#   bulk      does the extracted part hold the bulk of the audio? No when
#             the transcribed speech is under MIN_SPEECH_SHARE of the
#             source, the planned kept span is under MIN_KEPT_SHARE of it,
#             or under the show's minimum length.
#
# check => [] when the source passes, else one reason string per failed
# question, in the order above. Rejected carries them.
module StoryScreen
  # The lowest shares measured over 61 produced episodes of two shows were
  # 0.50 (speech) and 0.57 (kept); a source of ad plus untranscribed audio
  # measured 0.09 and 0.01.
  MIN_SPEECH_SHARE = 0.3
  MIN_KEPT_SHARE = 0.3

  class Rejected < StandardError
    attr_reader :reasons

    def initialize(reasons)
      @reasons = reasons
      super(reasons.join("; "))
    end
  end

  module_function

  # lines:    [{ start:, end:, ... }] spoken lines of the pre-pass
  # markings: StoryBoundaryAgent#mark answers ({ tale:, in_language:,
  #           start_note:, end_note:, ... })
  # plan:     TrimPlanner.plan's { skip:, cut_point: } (nil: no plan made)
  # language: the show's language name, for the message
  def check(lines:, markings:, duration:, plan: nil, language: nil, min_length: nil)
    duration = duration.to_f
    reasons = []
    no_tale = markings.find { it[:tale] == false }
    reasons << "not a story (#{note(no_tale)})" if no_tale
    if markings.any? { it[:in_language] == false }
      reasons << "not in #{language || "the show's language"} (the tale's lines are in another language)"
    end
    bulk = bulk_reason(lines, plan, duration, min_length)
    reasons << bulk if bulk
    reasons
  end

  def check!(**)
    reasons = check(**)
    raise Rejected, reasons unless reasons.empty?
  end

  def bulk_reason(lines, plan, duration, min_length)
    return "the source has no duration" unless duration.positive?

    speech = lines.sum { [it[:end].to_f - it[:start].to_f, 0.0].max }
    if speech < MIN_SPEECH_SHARE * duration
      return "only #{clock(speech)} of the #{clock(duration)} source was transcribed as speech " \
        "(#{percent(speech, duration)}, under #{(MIN_SPEECH_SHARE * 100).round} %)"
    end
    return nil unless plan

    kept = plan[:cut_point].to_f - plan[:skip].to_f
    if kept < MIN_KEPT_SHARE * duration
      return "the extracted part is #{clock([kept, 0.0].max)} of the #{clock(duration)} source " \
        "(#{percent([kept, 0.0].max, duration)}, under #{(MIN_KEPT_SHARE * 100).round} %)"
    end
    return nil unless min_length && kept < min_length

    "the extracted part is #{clock(kept)}, under the show's minimum length #{clock(min_length)}"
  end

  def note(marking)
    text = [marking[:start_note], marking[:end_note]].map { it.to_s.strip }.reject(&:empty?).first
    text || "no note"
  end

  def clock(seconds)
    total = seconds.to_f.round
    format("%d:%02d", total / 60, total % 60)
  end

  def percent(part, whole) = "#{(100.0 * part / whole).round} %"
  private_class_method :bulk_reason, :note, :clock, :percent
end
