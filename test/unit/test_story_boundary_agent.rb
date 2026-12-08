# frozen_string_literal: true

require_relative "../test_helper"
require "json"
require "claude_models"
require "agents/story_boundary_agent"

# P26-1: the agent that marks a tale's first and last line.
class TestStoryBoundaryAgent < Minitest::Test
  Block = Struct.new(:type, :text)
  Usage = Struct.new(:input_tokens, :output_tokens, :cache_creation_input_tokens, :cache_read_input_tokens)
  Message = Struct.new(:content, :stop_reason, :usage)

  # Replies in order: a String (JSON text, end_turn), [text, stop_reason],
  # or an Exception to raise.
  class FakeClient
    attr_reader :calls

    def initialize(replies) = (@replies = replies
                               @calls = [])

    def messages = self

    def create(**kw)
      @calls << kw
      reply = @replies.shift
      raise reply if reply.is_a?(Exception)

      text, stop = Array(reply)
      Message.new([Block.new("text", text)], stop || "end_turn", Usage.new(10, 5, 0, 0))
    end
  end

  LINES = [
    {index: 0, text: "Welcome to the show.", start: 4.0, end: 5.5},
    {index: 1, text: "The little fox.", start: 6.0, end: 7.0},
    {index: 2, text: "Once upon a time there was a fox.", start: 7.2, end: 10.0},
    {index: 3, text: "The end.", start: 10.5, end: 11.0},
    {index: 4, text: "Subscribe for more.", start: 11.2, end: 13.0}
  ].freeze
  EVENTS = [{text: "(music)", start: 0.0, end: 3.9}].freeze

  GOOD = {
    "first" => 2, "last" => 3,
    "labels" => {"0" => "hard", "1" => "soft", "4" => "hard"},
    "start_confidence" => "high", "end_confidence" => "medium",
    "start_note" => "title before", "end_note" => "closing formula", "tale" => true
  }.freeze

  def setup
    @saved_key = ENV["ANTHROPIC_API_KEY"]
    ENV["ANTHROPIC_API_KEY"] = "test-key"
  end

  def teardown
    @saved_key ? ENV["ANTHROPIC_API_KEY"] = @saved_key : ENV.delete("ANTHROPIC_API_KEY")
  end

  def build(replies)
    agent = StoryBoundaryAgent.new
    agent.define_singleton_method(:sleep) { |_| }
    client = FakeClient.new(replies)
    agent.instance_variable_set(:@client, client)
    [agent, client]
  end

  def mark(agent, **opts)
    agent.mark(language: "English", title: "The little fox", duration: 14.0, lines: LINES, events: EVENTS, **opts)
  end

  def test_mark_good_answer_returns_normalized_marking
    agent, client = build([GOOD.to_json])

    result = mark(agent)

    assert_equal({first: 2, last: 3, labels: {0 => "hard", 1 => "soft", 4 => "hard"},
                  start_confidence: "high", end_confidence: "medium",
                  start_note: "title before", end_note: "closing formula", tale: true, in_language: nil}, result)
    assert_equal 1, client.calls.length
    assert_equal ClaudeModels.for(:story_boundary), client.calls.first[:model]
  end

  def test_mark_missing_or_unknown_label_counts_as_hard
    answer = GOOD.merge("labels" => {"1" => "soft", "4" => "maybe"})
    agent, = build([answer.to_json])

    assert_equal({0 => "hard", 1 => "soft", 4 => "hard"}, mark(agent)[:labels])
  end

  def test_mark_labels_inside_tale_are_dropped
    agent, = build([GOOD.merge("labels" => GOOD["labels"].merge("2" => "soft")).to_json])

    refute mark(agent)[:labels].key?(2)
  end

  def test_mark_fenced_json_is_accepted
    agent, = build(["```json\n#{GOOD.to_json}\n```"])

    assert_equal 2, mark(agent)[:first]
  end

  def test_mark_malformed_then_good_reasks_once
    agent, client = build(["not json", GOOD.to_json])

    assert_equal 3, mark(agent)[:last]
    assert_equal 2, client.calls.length
    reask = client.calls.last[:messages]
    assert_equal %w[user assistant user], reask.map { it[:role] }
    assert_equal "not json", reask[1][:content]
    assert_match(/not valid/, reask[2][:content])
  end

  def test_mark_malformed_twice_raises_named_error
    agent, client = build([GOOD.merge("first" => 4, "last" => 1).to_json, GOOD.merge("first" => 9).to_json])

    err = assert_raises(StoryBoundaryAgent::MalformedAnswerError) { mark(agent) }
    assert_match(/first/, err.message)
    assert_equal 2, client.calls.length
  end

  def test_mark_bad_confidence_is_malformed
    agent, = build([GOOD.merge("start_confidence" => "sure").to_json, GOOD.merge("tale" => "yes").to_json])

    assert_raises(StoryBoundaryAgent::MalformedAnswerError) { mark(agent) }
  end

  def test_mark_refusal_raises_named_error
    agent, client = build([["", "refusal"]])

    assert_raises(StoryBoundaryAgent::RefusalError) { mark(agent) }
    assert_equal 1, client.calls.length
  end

  def test_mark_max_tokens_raises_named_error
    agent, = build([['{"first": 2, "la', "max_tokens"]])

    assert_raises(StoryBoundaryAgent::TruncatedError) { mark(agent) }
  end

  def test_mark_retriable_api_error_is_retried
    error = Anthropic::Errors::APIConnectionError.new(url: URI("https://api.anthropic.com/v1/messages"))
    agent, client = build([error, GOOD.to_json])

    assert_equal 2, mark(agent)[:first]
    assert_equal 2, client.calls.length
  end

  def test_mark_named_errors_share_a_base
    [StoryBoundaryAgent::RefusalError, StoryBoundaryAgent::TruncatedError,
      StoryBoundaryAgent::MalformedAnswerError].each { assert_operator it, :<, StoryBoundaryAgent::Error }
  end

  def test_mark_prompt_carries_lines_events_and_header
    agent, client = build([GOOD.to_json])

    mark(agent)
    prompt = client.calls.first[:messages].first[:content]

    assert_includes prompt, "Language: English"
    assert_includes prompt, "Title: The little fox"
    assert_includes prompt, "[2] 7.2-10.0 Once upon a time there was a fox."
    assert_includes prompt, "(music 3.9s)"
    refute_includes prompt, "Examples"
    refute_includes prompt, "Anchors"
    assert_match(/soft/i, client.calls.first[:system])
  end

  # P26-4: a narrative lead-in in the storytelling voice is tale; the
  # framing outside it at the start is listed by kind.
  def test_mark_system_prompt_pins_the_tale_definition
    agent, client = build([GOOD.to_json])

    mark(agent)
    system = client.calls.first[:system].gsub(/\s+/, " ")

    assert_includes system, "The tale begins where the narrator starts TELLING"
    assert_includes system, "a scene-setting or lead-in passage in the narrator's storytelling voice " \
      "that flows into the plot is part of the tale"
    assert_includes system, "greetings (\"good evening, children\"), the spoken title, author or source lines, " \
      "hand-over formulas (\"it begins like this\", \"here is your story\"), dedications"
  end

  # P27-1: the tale's own conclusion (a moral in the storytelling voice, a
  # character's motive) is tale; only what steps out of the story is
  # outside, and a doubt at the end keeps the line.
  def test_mark_system_prompt_keeps_the_tales_own_conclusion
    agent, client = build([GOOD.to_json])

    mark(agent)
    system = client.calls.first[:system].gsub(/\s+/, " ")

    assert_includes system, "The tale's own conclusion is part of the tale, however much it sounds like a lesson"
    assert_includes system, "a character's closing words or motive, the narrator's concluding remark or moral " \
      "in the storytelling voice, a proverb or the author's moral that closes the text"
    assert_includes system, "Outside the tale at the end is only what steps OUT of the story: words addressed " \
      "to the listeners or children, talk about the story as a story or about the episode or the podcast, " \
      "wishes of good night, invitations to sleep, quizzes, a host or announcer speaking outside the story"
    assert_includes system, "When you cannot tell whether a closing line belongs to the story, it does: " \
      "keep it inside the tale and lower end_confidence"
    refute_includes system, "a moral, a closing reflection"
    assert_includes system, "a host's moral or reflection addressed to the listeners"
  end

  # P28-1: the marker also says whether the tale is in the show's language.
  def test_mark_in_language_verdict_is_carried
    agent, = build([GOOD.merge("in_language" => false).to_json, GOOD.merge("in_language" => true).to_json])

    assert_equal false, mark(agent)[:in_language]
    assert_equal true, mark(agent)[:in_language]
  end

  def test_mark_in_language_missing_or_unreadable_is_unknown
    agent, = build([GOOD.merge("in_language" => "yes").to_json])

    assert_nil mark(agent)[:in_language]
  end

  def test_mark_system_prompt_asks_the_screening_questions
    agent, client = build([GOOD.to_json])

    mark(agent)
    system = client.calls.first[:system].gsub(/\s+/, " ")

    assert_includes system, "\"tale\" is false when the episode holds no narrated tale, or several, or when the " \
      "lines hold only packaging and none of the tale's text"
    assert_includes system, "\"in_language\" is false when the tale's lines are in a language other than the " \
      "Language named in the request"
    assert_includes system, "\"tale\": true | false, \"in_language\": true | false}"
  end

  def test_mark_prompt_includes_examples_and_anchors_when_given
    agent, client = build([GOOD.to_json])

    mark(agent, examples: ["example one"], anchors: {opening: "Once upon a time"})
    prompt = client.calls.first[:messages].first[:content]

    assert_includes prompt, "example one"
    assert_includes prompt, "Once upon a time"
    assert_includes prompt, "Anchors"
  end
end
