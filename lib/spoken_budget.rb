# frozen_string_literal: true

# The spoken-character budget a news script is written to, derived from the
# guidelines' "Target length: N–M minutes" line. The voices read about 14.4
# characters per second; about 20 s of each episode is jingles and pauses.
# Only a whole-minute range on its own line is read, outside HTML comments
# and fenced code blocks (the first such line wins): anything else gives no
# budget, and the prompt and review run as they do without one.
module SpokenBudget
  CHARS_PER_SECOND = 14.4
  NON_SPEECH_SECONDS = 20
  TARGET_LENGTH = /^[ \t]*(?:[-*][ \t]+)?Target length:[ \t]*(\d+)[ \t]*(?:[–—-]|to)[ \t]*(\d+)[ \t]*min(?:ute)?s?\b/i

  Budget = Data.define(:min_minutes, :max_minutes, :min_chars, :max_chars) do
    def cover?(chars) = chars.between?(min_chars, max_chars)

    def describe
      "#{SpokenBudget.delimit(min_chars)}–#{SpokenBudget.delimit(max_chars)} characters " \
        "(#{min_minutes}–#{max_minutes} minutes)"
    end
  end

  # The Budget the guidelines text states, or nil.
  def self.from_guidelines(text)
    m = text.to_s.gsub(/<!--.*?(?:-->|\z)/m, "").gsub(/^[ \t]*```.*?(?:^[ \t]*```[ \t]*$|\z)/m, "").match(TARGET_LENGTH)
    return nil unless m

    lo = m[1].to_i
    hi = m[2].to_i
    return nil unless lo.positive? && hi >= lo && lo * 60 > NON_SPEECH_SECONDS

    Budget.new(min_minutes: lo, max_minutes: hi, min_chars: chars_for(lo), max_chars: chars_for(hi))
  end

  # Spoken characters for `minutes` of episode, to the nearest 100.
  def self.chars_for(minutes)
    ((minutes * 60 - NON_SPEECH_SECONDS) * CHARS_PER_SECOND / 100).round * 100
  end

  # Total characters the voices read: every segment's text.
  def self.spoken_chars(script)
    Array(script[:segments]).sum { |seg| seg[:text].to_s.length }
  end

  def self.delimit(number)
    number.to_s.reverse.scan(/\d{1,3}/).join(",").reverse
  end
end
