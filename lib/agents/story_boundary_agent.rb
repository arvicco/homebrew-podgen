# frozen_string_literal: true

require "json"
require_relative "../anthropic_client"
require_relative "../loggable"
require_relative "../retryable"
require_relative "../usage_logger"

# Marks where the tale sits inside an untrimmed story-show source (P26-1).
# Input is the sentence lines of a word-timestamped transcript
# (Transcription::SpokenLines) plus its non-speech spans; the answer names
# the tale's first and last line and labels every line outside it soft
# (the piece's own framing) or hard (packaging). TrimPlanner turns the
# answer into a cut.
#
#   mark(language:, title:, duration:, lines:, events: [], examples: [], anchors: nil)
#   => { first:, last:, labels: { index => "soft" | "hard" },
#        start_confidence:, end_confidence:, start_note:, end_note:, tale:,
#        in_language: }
#
# in_language (P28-1) is true/false, or nil when the answer did not say.
# labels covers EVERY line outside first..last: a line the model left
# unlabelled, or labelled with anything but soft/hard, is hard. A malformed
# answer is re-asked once, then raises MalformedAnswerError.
class StoryBoundaryAgent
  include AnthropicClient
  include Loggable
  include Retryable
  include UsageLogger

  class Error < StandardError; end
  class RefusalError < Error; end
  class TruncatedError < Error; end
  class MalformedAnswerError < Error; end

  MAX_RETRIES = 3
  MAX_TOKENS = 8192
  CONFIDENCES = %w[high medium low].freeze
  LABELS = %w[soft hard].freeze
  # A silence between spoken lines at least this long is shown to the model.
  SHOWN_SILENCE = 1.0

  def initialize(logger: nil)
    @logger = logger
    init_anthropic_client(role: :story_boundary)
  end

  def mark(language:, title:, duration:, lines:, events: [], examples: [], anchors: nil)
    messages = [{role: "user", content: user_prompt(language, title, duration, lines, events, examples, anchors)}]
    text = ask(messages)
    begin
      return parse(text, lines.length)
    rescue MalformedAnswerError => e
      log("Story boundary answer malformed (#{e.message}); asking again")
      messages += [{role: "assistant", content: text},
        {role: "user", content: "That answer is not valid: #{e.message}. Reply again with the JSON object only."}]
    end
    parse(ask(messages), lines.length)
  end

  private

  def ask(messages)
    with_retries(max: MAX_RETRIES, on: ANTHROPIC_RETRIABLE, reraise: true) do
      message, elapsed = measure_time do
        @client.messages.create(model: @model, max_tokens: MAX_TOKENS, system: system_prompt,
          messages: messages, **AnthropicClient.effort_params(:story_boundary))
      end
      log_api_usage("Story boundary", message, elapsed)
      case message.stop_reason.to_s
      when "refusal" then raise RefusalError, "the model refused to mark this episode"
      when "max_tokens" then raise TruncatedError, "answer truncated at max_tokens (#{MAX_TOKENS})"
      end
      AnthropicClient.text_of(message)
    end
  end

  def parse(text, count)
    json = text.to_s.strip.sub(/\A```(?:json)?\s*/, "").sub(/\s*```\z/, "")
    data = begin
      JSON.parse(json)
    rescue JSON::ParserError
      raise MalformedAnswerError, "not a JSON object"
    end
    raise MalformedAnswerError, "not a JSON object" unless data.is_a?(Hash)

    first = data["first"]
    last = data["last"]
    unless first.is_a?(Integer) && last.is_a?(Integer) && first.between?(0, last) && last < count
      raise MalformedAnswerError, "first/last must be line indices with 0 <= first <= last < #{count} " \
        "(got #{first.inspect}, #{last.inspect})"
    end
    %w[start_confidence end_confidence].each do |key|
      raise MalformedAnswerError, "#{key} must be one of #{CONFIDENCES.join("/")}" unless CONFIDENCES.include?(data[key])
    end
    raise MalformedAnswerError, "tale must be true or false" unless [true, false].include?(data["tale"])

    {first: first, last: last, labels: labels(data["labels"], first, last, count),
     start_confidence: data["start_confidence"], end_confidence: data["end_confidence"],
     start_note: data["start_note"].to_s, end_note: data["end_note"].to_s, tale: data["tale"],
     in_language: [true, false].include?(data["in_language"]) ? data["in_language"] : nil}
  end

  # Every line outside the tale gets a label; anything but soft is hard.
  def labels(raw, first, last, count)
    given = raw.is_a?(Hash) ? raw.to_h { |k, v| [Integer(k.to_s, exception: false), v] } : {}
    (0...count).reject { it.between?(first, last) }.to_h { [it, LABELS.include?(given[it]) ? given[it] : "hard"] }
  end

  def user_prompt(language, title, duration, lines, events, examples, anchors)
    parts = ["Language: #{language}", "Title: #{title}", "Duration: #{duration.to_f.round(1)}s", "",
      "Transcript lines ([index] start-end text; non-speech in parentheses):", *transcript(lines, events)]
    if examples&.any?
      parts += ["", "Examples of earlier decisions:", *examples]
    end
    if anchors && !anchors.empty?
      parts += ["", "Anchors (hints about this show's packaging):", *anchors.map { |k, v| "- #{k}: #{v}" }]
    end
    parts.join("\n")
  end

  # Lines and non-speech spans in time order; a silence of SHOWN_SILENCE or
  # more between spoken lines is shown when no event covers it.
  def transcript(lines, events)
    rows = lines.map { [it[:start], "[#{it[:index]}] #{it[:start].round(1)}-#{it[:end].round(1)} #{it[:text]}"] }
    rows += events.map { [it[:start], "(#{it[:text].to_s.delete("()[]").strip} #{(it[:end] - it[:start]).round(1)}s)"] }
    lines.each_cons(2) do |a, b|
      gap = b[:start] - a[:end]
      next if gap < SHOWN_SILENCE || events.any? { it[:start] < b[:start] && it[:end] > a[:end] }

      rows << [a[:end], "(silence #{gap.round(1)}s)"]
    end
    rows.sort_by.with_index { |(t, _), i| [t, i] }.map(&:last)
  end

  def system_prompt
    <<~PROMPT
      You mark where a narrated tale sits inside one episode of a story podcast.
      The episode's audio was transcribed; you receive its sentence lines with
      times and the non-speech stretches (music, laughter) between them.

      THE TALE is the narrated story from its first to its last sentence,
      including traditional opening and closing formulas and a closing
      "The end". The tale begins where the narrator starts TELLING: a
      scene-setting or lead-in passage in the narrator's storytelling voice
      that flows into the plot is part of the tale, even before the plot
      starts ("Days went by and nothing happened... and now, something new",
      "This did not happen today or yesterday; let us go back many days").
      Still outside the tale at the start: greetings ("good evening,
      children"), the spoken title, author or source lines, hand-over
      formulas ("it begins like this", "here is your story"), dedications.

      THE TALE'S END. The tale's own conclusion is part of the tale, however
      much it sounds like a lesson: a last sentence about the tale's
      characters or events, a character's closing words or motive, the
      narrator's concluding remark or moral in the storytelling voice, a
      proverb or the author's moral that closes the text. Outside the tale
      at the end is only what steps OUT of the story: words addressed to the
      listeners or children, talk about the story as a story or about the
      episode or the podcast, wishes of good night, invitations to sleep,
      quizzes, a host or announcer speaking outside the story. When you
      cannot tell whether a closing line belongs to the story, it does: keep
      it inside the tale and lower end_confidence.

      Also outside the tale anywhere: ads, promos, idents, requests, teasers.

      Label EVERY line outside the tale:
      - "soft": the piece's own framing in the narrator's voice: a spoken
        title directly before the tale, a hand-over phrase, a host's moral
        or reflection addressed to the listeners, a farewell, a quiz that
        belongs to the episode.
      - "hard": advertisements, promos, podcast or station idents and series
        intros, jingles, greetings to the audience, dedications and
        shout-outs, subscribe/follow/write-to-us requests, credits, teasers,
        anything in another voice or another language. When unsure, "hard".

      Confidence per edge: "high", "medium" or "low", with a short note.
      "tale" is false when the episode holds no narrated tale, or several, or
      when the lines hold only packaging and none of the tale's text; then
      still give your best span.
      "in_language" is false when the tale's lines are in a language other
      than the Language named in the request; true otherwise.

      Reply with ONE JSON object and nothing else:
      {"first": <index of the tale's first line>, "last": <index of its last line>,
       "labels": {"<index>": "soft" | "hard", ...one entry per line outside the tale},
       "start_confidence": "high" | "medium" | "low", "start_note": "<short>",
       "end_confidence": "high" | "medium" | "low", "end_note": "<short>",
       "tale": true | false, "in_language": true | false}
    PROMPT
  end
end
