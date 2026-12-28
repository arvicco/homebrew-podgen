# frozen_string_literal: true

require_relative "../test_helper"
require "json"
require "tempfile"
require "transcription/spoken_lines"
require "transcription/elevenlabs_engine"

# P26-1: sentence lines for story-boundary marking, timed by spoken words only.
class TestSpokenLines < Minitest::Test
  FIXTURE = File.expand_path("../fixtures/transcription/elevenlabs_scribe_audio_event.json", __dir__)

  def words = JSON.parse(File.read(FIXTURE))["words"]

  def test_build_line_after_audio_event_starts_at_first_spoken_word
    lines = Transcription::SpokenLines.build(words, language: "en")[:lines]

    assert_equal 2, lines.length
    assert_equal({index: 0, text: "Once upon a time.", start: 4.5, end: 5.7}, lines[0])
    assert_equal({index: 1, text: "The end.", start: 7.6, end: 8.3}, lines[1])
  end

  def test_build_audio_events_become_non_speech_spans
    events = Transcription::SpokenLines.build(words, language: "en")[:events]

    assert_equal [
      {text: "(music)", start: 0.0, end: 4.2},
      {text: "(laughter)", start: 6.0, end: 7.5},
      {text: "(music)", start: 8.4, end: 12.0}
    ], events
  end

  def test_build_untyped_bracketed_token_counts_as_event
    words = [
      {"text" => "[music]", "start" => 0.0, "end" => 2.0},
      {"text" => "Hello", "start" => 2.5, "end" => 2.8},
      {"text" => "there.", "start" => 2.9, "end" => 3.2}
    ]

    result = Transcription::SpokenLines.build(words)

    assert_equal [{index: 0, text: "Hello there.", start: 2.5, end: 3.2}], result[:lines]
    assert_equal [{text: "[music]", start: 0.0, end: 2.0}], result[:events]
  end

  def test_build_event_mid_sentence_does_not_extend_line_end
    words = [
      {"text" => "Good", "start" => 1.0, "end" => 1.2, "type" => "word"},
      {"text" => "night", "start" => 1.3, "end" => 1.6, "type" => "word"},
      {"text" => "(music)", "start" => 1.7, "end" => 9.0, "type" => "audio_event"}
    ]

    lines = Transcription::SpokenLines.build(words)[:lines]

    assert_equal [{index: 0, text: "Good night", start: 1.0, end: 1.6}], lines
  end

  def test_build_unspaced_language_joins_without_spaces
    words = [
      {"text" => "むかし", "start" => 0.0, "end" => 0.5, "type" => "word"},
      {"text" => "むかし。", "start" => 0.5, "end" => 1.0, "type" => "word"}
    ]

    assert_equal "むかしむかし。", Transcription::SpokenLines.build(words, language: "ja")[:lines][0][:text]
  end

  # P28-2: a pause inside a sentence ends the line, so a hand-over phrase
  # and the tale's first words are separate lines the marker can tell apart.
  def w(text, start, stop) = {"text" => text, "start" => start, "end" => stop, "type" => "word"}

  def test_build_pause_after_a_colon_ends_the_line
    handover = [w("And", 70.2, 70.3), w("it", 70.4, 70.8), w("goes:", 70.9, 71.3),
      w("It", 74.5, 74.8), w("all", 74.9, 75.8), w("began.", 76.3, 76.6)]

    lines = Transcription::SpokenLines.build(handover, language: "en")[:lines]

    assert_equal [{index: 0, text: "And it goes:", start: 70.2, end: 71.3},
      {index: 1, text: "It all began.", start: 74.5, end: 76.6}], lines
  end

  def test_build_colon_without_a_pause_stays_in_the_line
    quick = [w("He", 1.0, 1.2), w("said:", 1.3, 1.6), w("go", 1.9, 2.1), w("home.", 2.2, 2.6)]

    lines = Transcription::SpokenLines.build(quick, language: "en")[:lines]

    assert_equal ["He said: go home."], lines.map { it[:text] }
  end

  def test_build_long_pause_without_punctuation_ends_the_line
    slow = [w("And", 1.0, 1.2), w("so", 1.3, 1.6), w("it", 3.1, 3.3), w("began.", 3.4, 3.9)]

    lines = Transcription::SpokenLines.build(slow, language: "en")[:lines]

    assert_equal ["And so", "it began."], lines.map { it[:text] }
  end

  def test_build_comma_pause_under_the_long_pause_stays_in_the_line
    list = [w("A", 1.0, 1.2), w("truck,", 1.3, 1.6), w("a", 3.0, 3.1), w("duck.", 3.2, 3.6)]

    lines = Transcription::SpokenLines.build(list, language: "en")[:lines]

    assert_equal ["A truck, a duck."], lines.map { it[:text] }
  end

  def test_build_audio_event_inside_a_pause_does_not_hide_it
    tokens = [w("And", 1.0, 1.2), w("so:", 1.3, 1.6),
      {"text" => "(music)", "start" => 1.7, "end" => 2.9, "type" => "audio_event"},
      w("it", 3.0, 3.3), w("began.", 3.4, 3.9)]

    lines = Transcription::SpokenLines.build(tokens, language: "en")[:lines]

    assert_equal ["And so:", "it began."], lines.map { it[:text] }
  end

  def test_build_empty_words_returns_empty
    assert_equal({lines: [], events: []}, Transcription::SpokenLines.build([]))
  end

  # P28-6: the pre-pass keeps its words, and the transcript of a kept part
  # is built from them, so that part is not sent to the engine again.
  def test_result_from_words_is_the_transcribe_result_of_the_kept_part
    result = Transcription::ElevenlabsEngine.result_from_words(words, from: 4.4, to: 6.0, language: "en")

    assert_equal "Once upon a time.", result[:text]
    assert_equal 1, result[:segments].length
    segment = result[:segments].first
    assert_equal "Once upon a time.", segment[:text]
    assert_in_delta 0.1, segment[:start]
    assert_in_delta 1.3, segment[:end]
    assert_in_delta 0.0, segment[:no_speech_prob]
    assert_in_delta 0.1, result[:speech_start]
    assert_in_delta 1.3, result[:speech_end]
  end

  def test_result_from_words_whole_file_matches_the_engine_segments
    saved = ENV["ELEVENLABS_API_KEY"]
    ENV["ELEVENLABS_API_KEY"] = "test-key"
    engine = Transcription::ElevenlabsEngine.new(language: "en")
    body = JSON.parse(File.read(FIXTURE))
    engine.define_singleton_method(:request_words) { |_path| body }
    audio = Tempfile.new(["src", ".mp3"])
    audio.write("x")
    audio.flush

    direct = engine.transcribe(audio.path)
    rebuilt = Transcription::ElevenlabsEngine.result_from_words(body["words"], from: 0.0, to: 12.0, language: "en")

    assert_equal direct.except(:text), rebuilt.except(:text)
    assert_equal body["words"].map { it["text"] }.join, rebuilt[:text]
  ensure
    audio&.close!
    saved ? ENV["ELEVENLABS_API_KEY"] = saved : ENV.delete("ELEVENLABS_API_KEY")
  end

  # P35-2: the part's spoken words, timed from its start, in the shape the
  # outro trim matches against ({word:, start:, end:}); spacing and audio
  # events are not words.
  def test_result_from_words_carries_the_spoken_words_of_the_part
    result = Transcription::ElevenlabsEngine.result_from_words(words, from: 4.4, to: 6.0, language: "en")

    assert_equal %w[Once upon a time.], result[:words].map { it[:word] }
    assert_in_delta 0.1, result[:words].first[:start]
    assert_in_delta 1.3, result[:words].last[:end]
  end

  def test_transcribe_returns_the_spoken_words_of_the_response
    saved = ENV["ELEVENLABS_API_KEY"]
    ENV["ELEVENLABS_API_KEY"] = "test-key"
    engine = Transcription::ElevenlabsEngine.new(language: "en")
    body = JSON.parse(File.read(FIXTURE))
    engine.define_singleton_method(:request_words) { |_path| body }
    audio = Tempfile.new(["src", ".mp3"])
    audio.write("x")
    audio.flush

    result = engine.transcribe(audio.path)

    assert_equal [{word: "Once", start: 4.5, end: 4.8}, {word: "upon", start: 4.85, end: 5.1},
      {word: "a", start: 5.15, end: 5.2}, {word: "time.", start: 5.25, end: 5.7},
      {word: "The", start: 7.6, end: 7.8}, {word: "end.", start: 7.85, end: 8.3}], result[:words]
  ensure
    audio&.close!
    saved ? ENV["ELEVENLABS_API_KEY"] = saved : ENV.delete("ELEVENLABS_API_KEY")
  end

  def test_result_from_words_no_token_in_the_part_is_nil
    assert_nil Transcription::ElevenlabsEngine.result_from_words(words, from: 100.0, to: 110.0, language: "en")
  end

  def test_transcribe_lines_returns_lines_events_and_text
    saved = ENV["ELEVENLABS_API_KEY"]
    ENV["ELEVENLABS_API_KEY"] = "test-key"
    engine = Transcription::ElevenlabsEngine.new(language: "en")
    body = JSON.parse(File.read(FIXTURE))
    engine.define_singleton_method(:request_words) { |_path| body }
    audio = Tempfile.new(["src", ".mp3"])
    audio.write("x")
    audio.flush

    result = engine.transcribe_lines(audio.path)

    assert_equal 2, result[:lines].length
    assert_equal 3, result[:events].length
    assert_equal body["text"], result[:text]
    assert_equal body["words"], result[:words]
  ensure
    audio&.close!
    saved ? ENV["ELEVENLABS_API_KEY"] = saved : ENV.delete("ELEVENLABS_API_KEY")
  end
end
