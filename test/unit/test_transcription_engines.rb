# frozen_string_literal: true

require_relative "../test_helper"
require "transcription/base_engine"
require "transcription/openai_engine"
require "transcription/groq_engine"
require "transcription/elevenlabs_engine"
require "transcription/gemini_engine"

# Ensure required API keys are set for constructor
ENV["OPENAI_API_KEY"] ||= "test-key"
ENV["GROQ_API_KEY"] ||= "test-key"
ENV["ELEVENLABS_API_KEY"] ||= "test-key"

# Lightweight struct that quacks like an HTTParty::Response
MockHTTPResponse = Struct.new(:code, :body, :success?, keyword_init: true)

# ── BaseEngine ──────────────────────────────────────────────────────────────

class TestBaseEngine < Minitest::Test
  def setup
    @engine = Transcription::BaseEngine.new(language: "en")
  end

  # transcribe / engine_name raise NotImplementedError

  def test_transcribe_raises_not_implemented
    err = assert_raises(NotImplementedError) { @engine.transcribe("/tmp/audio.mp3") }
    assert_match(/transcribe must be implemented/, err.message)
  end

  def test_engine_name_raises_not_implemented
    err = assert_raises(NotImplementedError) { @engine.engine_name }
    assert_match(/engine_name must be implemented/, err.message)
  end

  # validate_audio! (private, tested via send)

  def test_validate_audio_raises_for_missing_file
    err = assert_raises(RuntimeError) { @engine.send(:validate_audio!, "/nonexistent/audio.mp3") }
    assert_match(/Audio file not found/, err.message)
  end

  def test_validate_audio_accepts_existing_file
    Tempfile.create(["audio", ".mp3"]) do |f|
      assert_nil @engine.send(:validate_audio!, f.path) # should not raise
    end
  end

  # P8-3 (Q-65): retry is decided by error class; 429/503 by the status
  # code an ApiError carries, never by digits in message text.

  def test_api_error_for_429_and_503_is_retriable
    [429, 503].each do |code|
      err = Transcription::ApiError.for(code, "busy")
      assert_kind_of Transcription::RetriableApiError, err
      assert_equal code, err.status
    end
  end

  def test_api_error_for_transient_5xx_is_retriable
    [500, 502, 504].each do |code|
      assert_kind_of Transcription::RetriableApiError, Transcription::ApiError.for(code, "bad gateway")
    end
  end

  def test_api_error_for_401_is_not_retriable
    err = Transcription::ApiError.for(401, "Unauthorized")
    assert_instance_of Transcription::ApiError, err
    assert_equal 401, err.status
  end

  def test_retryable_errors_are_retriable_api_error_and_connection_errors
    assert_equal [Transcription::RetriableApiError, Net::OpenTimeout, Net::ReadTimeout,
      Errno::ECONNRESET, Errno::EPIPE, Errno::ECONNREFUSED, SocketError,
      OpenSSL::SSL::SSLError, EOFError, Net::WriteTimeout, Errno::ETIMEDOUT,
      Errno::EHOSTUNREACH, Errno::ENETUNREACH],
      Transcription::BaseEngine::RETRYABLE_ERRORS
  end

  # Constants

  def test_max_retries
    assert_equal 3, Transcription::BaseEngine::MAX_RETRIES
  end

  def test_timeout
    assert_equal 300, Transcription::BaseEngine::TIMEOUT
  end

  # Default language

  def test_default_language
    engine = Transcription::BaseEngine.new
    assert_equal "sl", engine.instance_variable_get(:@language)
  end

  # parse_segments

  def test_parse_segments_maps_fields
    raw = [
      { "start" => 0.5, "end" => 2.3, "text" => "Hello.",
        "no_speech_prob" => 0.01, "compression_ratio" => 1.2, "avg_logprob" => -0.3 }
    ]
    result = @engine.send(:parse_segments, raw)
    assert_equal 1, result.length
    assert_equal 0.5, result[0][:start]
    assert_equal 2.3, result[0][:end]
    assert_equal "Hello.", result[0][:text]
    assert_in_delta 0.01, result[0][:no_speech_prob]
    assert_in_delta 1.2, result[0][:compression_ratio]
    assert_in_delta(-0.3, result[0][:avg_logprob])
  end

  def test_parse_segments_empty_array
    assert_empty @engine.send(:parse_segments, [])
  end

  def test_parse_segments_nil_input
    assert_empty @engine.send(:parse_segments, nil)
  end

  def test_parse_segments_coerces_nil_values
    raw = [{ "start" => nil, "end" => nil, "text" => nil,
             "no_speech_prob" => nil, "compression_ratio" => nil, "avg_logprob" => nil }]
    result = @engine.send(:parse_segments, raw)
    assert_equal 0.0, result[0][:start]
    assert_equal 0.0, result[0][:end]
    assert_equal "", result[0][:text]
    assert_equal 0.0, result[0][:no_speech_prob]
  end

  # speech_boundaries

  def test_speech_boundaries_from_segments
    segments = [{ start: 1.0 }, { end: 9.0 }]
    s, e = @engine.send(:speech_boundaries, segments, duration: 10.0)
    assert_equal 1.0, s
    assert_equal 9.0, e
  end

  def test_speech_boundaries_empty_with_duration
    s, e = @engine.send(:speech_boundaries, [], duration: 5.0)
    assert_equal 0.0, s
    assert_equal 5.0, e
  end

  def test_speech_boundaries_empty_nil_duration
    s, e = @engine.send(:speech_boundaries, [], duration: nil)
    assert_equal 0.0, s
    assert_equal 0.0, e
  end

  # with_engine_retries

  def test_with_engine_retries_yields_block
    result = @engine.send(:with_engine_retries) { 42 }
    assert_equal 42, result
  end

  def test_with_engine_retries_raises_original_error_after_max_retries
    call_count = 0
    @engine.stub(:sleep, nil) do
      err = assert_raises(Transcription::RetriableApiError) do
        @engine.send(:with_engine_retries) do
          call_count += 1
          raise Transcription::ApiError.for(429, "HTTP 429 Too Many Requests")
        end
      end
      assert_equal 429, err.status
      assert_equal 4, call_count # 1 initial + 3 retries
    end
  end

  def test_with_engine_retries_succeeds_on_last_allowed_attempt
    call_count = 0
    @engine.stub(:sleep, nil) do
      result = @engine.send(:with_engine_retries) do
        call_count += 1
        raise Transcription::ApiError.for(503, "HTTP 503 Service Unavailable") if call_count < 4
        :ok
      end
      assert_equal :ok, result
    end
    assert_equal 4, call_count # MAX_RETRIES = 3 retries after the first attempt
  end

  def test_with_engine_retries_retries_timeouts
    call_count = 0
    @engine.stub(:sleep, nil) do
      @engine.send(:with_engine_retries) do
        call_count += 1
        raise Net::ReadTimeout if call_count < 2
        :ok
      end
    end
    assert_equal 2, call_count
  end

  def test_with_engine_retries_does_not_retry_non_retryable
    call_count = 0
    err = assert_raises(Transcription::ApiError) do
      @engine.send(:with_engine_retries) do
        call_count += 1
        raise Transcription::ApiError.for(400, "HTTP 400 Bad Request")
      end
    end
    assert_equal 400, err.status
    assert_equal 1, call_count
  end

  def test_with_engine_retries_ignores_status_digits_in_message_text
    call_count = 0
    err = assert_raises(RuntimeError) do
      @engine.send(:with_engine_retries) do
        call_count += 1
        raise "HTTP 429 in body text"
      end
    end
    assert_equal "HTTP 429 in body text", err.message
    assert_equal 1, call_count
  end
end

# ── OpenaiEngine ────────────────────────────────────────────────────────────

class TestOpenaiEngine < Minitest::Test
  def setup
    @engine = Transcription::OpenaiEngine.new(language: "sl")
    @audio = Tempfile.new(["test", ".mp3"])
    @audio.write("fake audio data")
    @audio.flush
  end

  def teardown
    @audio.close!
  end

  def test_engine_name
    assert_equal "open", @engine.engine_name
  end

  def test_verbose_models_constant
    assert_includes Transcription::OpenaiEngine::VERBOSE_MODELS, "whisper-1"
    refute_includes Transcription::OpenaiEngine::VERBOSE_MODELS, "gpt-4o-mini-transcribe"
  end

  # parse_verbose_result (private)

  def test_parse_verbose_result_with_segments
    result = {
      "text" => "Hello world. How are you?",
      "duration" => 12.345,
      "segments" => [
        {
          "start" => 0.5, "end" => 2.3, "text" => " Hello world.",
          "no_speech_prob" => 0.01, "compression_ratio" => 1.2, "avg_logprob" => -0.3
        },
        {
          "start" => 2.5, "end" => 5.0, "text" => " How are you?",
          "no_speech_prob" => 0.02, "compression_ratio" => 1.1, "avg_logprob" => -0.25
        }
      ]
    }

    parsed = @engine.send(:parse_verbose_result, result, result["text"], 1.5)

    assert_equal result["text"], parsed[:text]
    assert_equal 0.5, parsed[:speech_start]
    assert_equal 5.0, parsed[:speech_end]
    assert_equal 2, parsed[:segments].length

    seg = parsed[:segments].first
    assert_equal 0.5, seg[:start]
    assert_equal 2.3, seg[:end]
    assert_equal " Hello world.", seg[:text]
    assert_in_delta 0.01, seg[:no_speech_prob]
    assert_in_delta 1.2, seg[:compression_ratio]
    assert_in_delta(-0.3, seg[:avg_logprob])
  end

  def test_parse_verbose_result_with_no_segments
    result = { "text" => "Hello", "duration" => 3.0, "segments" => [] }

    parsed = @engine.send(:parse_verbose_result, result, "Hello", 0.8)

    assert_equal 0.0, parsed[:speech_start]
    assert_equal 3.0, parsed[:speech_end]
    assert_empty parsed[:segments]
  end

  def test_parse_verbose_result_with_nil_segments
    result = { "text" => "Hello", "duration" => 3.0 }

    parsed = @engine.send(:parse_verbose_result, result, "Hello", 0.8)

    assert_equal 0.0, parsed[:speech_start]
    assert_equal 3.0, parsed[:speech_end]
    assert_empty parsed[:segments]
  end

  def test_parse_verbose_result_nil_duration_no_segments
    result = { "text" => "Hello", "duration" => nil, "segments" => [] }

    parsed = @engine.send(:parse_verbose_result, result, "Hello", 0.5)

    assert_equal 0.0, parsed[:speech_end]
  end

  # transcribe with mocked HTTParty — non-verbose model (default)

  def test_transcribe_non_verbose_model
    response_body = { "text" => "Transcribed text" }.to_json
    mock_response = MockHTTPResponse.new(code: 200, body: response_body, "success?": true)

    HTTParty.stub(:post, mock_response) do
      result = @engine.transcribe(@audio.path)

      assert_equal "Transcribed text", result[:text]
      assert_equal 0.0, result[:speech_start]
      assert_equal 0.0, result[:speech_end]
      assert_empty result[:segments]
    end
  end

  # transcribe with mocked HTTParty — verbose model (whisper-1)

  def test_transcribe_verbose_model
    original_model = ENV["WHISPER_MODEL"]
    ENV["WHISPER_MODEL"] = "whisper-1"
    engine = Transcription::OpenaiEngine.new(language: "sl")

    response_body = {
      "text" => "Hello world.",
      "duration" => 5.0,
      "segments" => [
        { "start" => 0.2, "end" => 4.8, "text" => " Hello world.",
          "no_speech_prob" => 0.01, "compression_ratio" => 1.0, "avg_logprob" => -0.2 }
      ]
    }.to_json
    mock_response = MockHTTPResponse.new(code: 200, body: response_body, "success?": true)

    HTTParty.stub(:post, mock_response) do
      result = engine.transcribe(@audio.path)

      assert_equal "Hello world.", result[:text]
      assert_equal 0.2, result[:speech_start]
      assert_equal 4.8, result[:speech_end]
      assert_equal 1, result[:segments].length
    end
  ensure
    if original_model
      ENV["WHISPER_MODEL"] = original_model
    else
      ENV.delete("WHISPER_MODEL")
    end
  end

  # P34-2: the request field for the language follows the model.

  def with_whisper_model(model)
    original = ENV["WHISPER_MODEL"]
    model ? ENV["WHISPER_MODEL"] = model : ENV.delete("WHISPER_MODEL")
    yield
  ensure
    original ? ENV["WHISPER_MODEL"] = original : ENV.delete("WHISPER_MODEL")
  end

  def sent_body(model)
    body = nil
    post = lambda do |_url, **kw|
      body = kw[:body].except(:file)
      MockHTTPResponse.new(code: 200, body: { "text" => "hi" }.to_json, "success?": true)
    end
    with_whisper_model(model) do
      HTTParty.stub(:post, post) { Transcription::OpenaiEngine.new(language: "sl").transcribe(@audio.path) }
    end
    body
  end

  def test_initialize_default_model_is_gpt_transcribe
    with_whisper_model(nil) do
      assert_equal "gpt-transcribe", Transcription::OpenaiEngine.new(language: "sl").instance_variable_get(:@model)
    end
  end

  def test_openai_engine_sends_languages_array_to_gpt_transcribe
    body = sent_body("gpt-transcribe")

    assert_equal "sl", body["languages[]"]
    refute body.key?(:language)
    assert_equal "gpt-transcribe", body[:model]
  end

  def test_transcribe_recorded_gpt_transcribe_response_returns_its_text
    fixture = File.join(__dir__, "..", "fixtures", "transcription", "openai_transcribe.json")
    body = File.read(fixture)
    response = MockHTTPResponse.new(code: 200, body: body, "success?": true)

    with_whisper_model("gpt-transcribe") do
      HTTParty.stub(:post, response) do
        result = Transcription::OpenaiEngine.new(language: "en").transcribe(@audio.path)

        assert_equal JSON.parse(body)["text"], result[:text]
        assert_empty result[:segments]
      end
    end
  end

  def test_transcribe_older_models_keep_language_field
    %w[gpt-4o-mini-transcribe gpt-4o-transcribe whisper-1].each do |model|
      body = sent_body(model)

      assert_equal "sl", body[:language], model
      refute body.key?("languages[]"), model
    end
  end

  # transcribe raises on API error

  def test_transcribe_raises_on_api_error
    mock_response = MockHTTPResponse.new(code: 500, body: "Internal Server Error", "success?": false)

    HTTParty.stub(:post, mock_response) do
      err = assert_raises(Transcription::ApiError) { @engine.transcribe(@audio.path) }
      assert_equal 500, err.status
      assert_match(/Transcription API error 500/, err.message)
    end
  end

  # P8-3 (Q-65): a revoked key keeps its class and status (today a bare
  # RuntimeError indistinguishable from a timeout).
  def test_transcribe_401_raises_api_error_with_status
    mock_response = MockHTTPResponse.new(code: 401, body: "invalid_api_key", "success?": false)
    calls = 0
    post = lambda do |*_a, **_k|
      calls += 1
      mock_response
    end

    HTTParty.stub(:post, post) do
      err = assert_raises(Transcription::ApiError) { @engine.transcribe(@audio.path) }
      assert_instance_of Transcription::ApiError, err
      assert_equal 401, err.status
    end
    assert_equal 1, calls, "401 is not retried"
  end

  # transcribe raises for missing file

  def test_transcribe_raises_for_missing_file
    err = assert_raises(RuntimeError) { @engine.transcribe("/nonexistent.mp3") }
    assert_match(/Audio file not found/, err.message)
  end
end

# ── GroqEngine ──────────────────────────────────────────────────────────────

class TestGroqEngine < Minitest::Test
  def setup
    @engine = Transcription::GroqEngine.new(language: "sl")
    @audio = Tempfile.new(["test", ".mp3"])
    @audio.write("fake audio data")
    @audio.flush
  end

  def teardown
    @audio.close!
  end

  def test_engine_name
    assert_equal "groq", @engine.engine_name
  end

  # Q-117: a leftover downsample is a counted warning.
  def test_cleanup_downsample_failure_is_one_counted_warning
    warnings = []
    logger = Object.new
    logger.define_singleton_method(:log) { |_m| nil }
    logger.define_singleton_method(:warning) { |m| warnings << m }
    engine = Transcription::GroqEngine.new(language: "sl", logger: logger)
    engine.instance_variable_set(:@downsampled_path, @audio.path)

    File.stub(:delete, ->(_p) { raise Errno::EACCES, "locked" }) { engine.send(:cleanup_downsample) }

    assert_equal 1, warnings.size
    assert_match(/\[GroqEngine\] Warning: failed to cleanup downsample: Errno::EACCES/, warnings.first)
  end

  def test_max_file_size
    assert_equal 25 * 1024 * 1024, Transcription::GroqEngine::MAX_FILE_SIZE
  end

  # compute_target_bitrate (private)

  def test_compute_target_bitrate_normal
    # For 600s audio: target_bits = 24 * 1024 * 1024 * 8 = 201_326_592
    # bitrate = 201_326_592 / 600 / 1000 = 335 → clamp to 128
    bitrate = @engine.send(:compute_target_bitrate, 600)
    assert_equal 128, bitrate
  end

  def test_compute_target_bitrate_very_long_audio
    # For 10000s: 201_326_592 / 10000 / 1000 = 20.1 → clamp to 32
    bitrate = @engine.send(:compute_target_bitrate, 10_000)
    assert_equal 32, bitrate
  end

  def test_compute_target_bitrate_medium_audio
    # For 3000s: 201_326_592 / 3000 / 1000 = 67.1 → floor = 67
    bitrate = @engine.send(:compute_target_bitrate, 3000)
    assert_equal 67, bitrate
  end

  def test_compute_target_bitrate_short_audio
    # For 100s: 201_326_592 / 100 / 1000 = 2013 → clamp to 128
    bitrate = @engine.send(:compute_target_bitrate, 100)
    assert_equal 128, bitrate
  end

  def test_compute_target_bitrate_at_boundary
    # Exactly at the boundary where bitrate would be 32 before floor
    # target_bits / duration / 1000 = 32 => duration = target_bits / 32000
    target_bits = 24.0 * 1024 * 1024 * 8
    boundary_duration = target_bits / 32_000
    bitrate = @engine.send(:compute_target_bitrate, boundary_duration)
    assert_equal 32, bitrate

    # Just past the boundary (longer duration) should still clamp to 32
    bitrate = @engine.send(:compute_target_bitrate, boundary_duration + 100)
    assert_equal 32, bitrate
  end

  # transcribe with mocked HTTParty — normal (under 25MB)

  def test_transcribe_parses_response_with_words
    response_body = {
      "text" => "Dober dan.",
      "duration" => 3.5,
      "segments" => [
        { "start" => 0.0, "end" => 3.0, "text" => " Dober dan.",
          "no_speech_prob" => 0.05, "compression_ratio" => 1.1, "avg_logprob" => -0.4 }
      ],
      "words" => [
        { "word" => "Dober", "start" => 0.2, "end" => 0.8 },
        { "word" => "dan.", "start" => 0.9, "end" => 1.5 }
      ]
    }.to_json
    mock_response = MockHTTPResponse.new(code: 200, body: response_body, "success?": true)

    HTTParty.stub(:post, mock_response) do
      result = @engine.transcribe(@audio.path)

      assert_equal "Dober dan.", result[:text]
      assert_equal 0.0, result[:speech_start]
      assert_equal 3.0, result[:speech_end]
      assert_equal 1, result[:segments].length
      assert_equal 2, result[:words].length
      assert_equal "Dober", result[:words][0][:word]
      assert_in_delta 0.2, result[:words][0][:start]
      assert_in_delta 0.8, result[:words][0][:end]
      assert_equal "dan.", result[:words][1][:word]
    end
  end

  def test_transcribe_handles_empty_words
    response_body = {
      "text" => "Hello.",
      "duration" => 2.0,
      "segments" => [
        { "start" => 0.0, "end" => 2.0, "text" => " Hello.",
          "no_speech_prob" => 0.0, "compression_ratio" => 1.0, "avg_logprob" => -0.1 }
      ]
    }.to_json
    mock_response = MockHTTPResponse.new(code: 200, body: response_body, "success?": true)

    HTTParty.stub(:post, mock_response) do
      result = @engine.transcribe(@audio.path)

      assert_equal "Hello.", result[:text]
      assert_empty result[:words]
    end
  end

  # P35-4: the request asks for word timestamps only, so the API sends no
  # segments; the log says so instead of counting "0 segments".
  def test_transcribe_word_only_response_logs_no_segment_count
    lines = []
    logger = Object.new
    logger.define_singleton_method(:log) { |m| lines << m }
    engine = Transcription::GroqEngine.new(language: "sl", logger: logger)
    body = nil
    response_body = { "text" => "Dober dan.", "duration" => 3.5,
                      "words" => [{ "word" => "Dober", "start" => 0.2, "end" => 0.8 }] }.to_json
    post = lambda do |_url, **opts|
      body = opts[:body]
      MockHTTPResponse.new(code: 200, body: response_body, "success?": true)
    end

    HTTParty.stub(:post, post) do
      result = engine.transcribe(@audio.path)
      assert_empty result[:segments]
    end

    assert_equal "word", body["timestamp_granularities[]"]
    complete = lines.find { |l| l.include?("Transcription complete") }
    refute_match(/\b0 segments/, complete)
    assert_match(/1 words, no segments \(word timestamps only\)/, complete)
  end

  def test_transcribe_empty_text
    response_body = {
      "text" => nil,
      "duration" => 1.0,
      "segments" => [],
      "words" => []
    }.to_json
    mock_response = MockHTTPResponse.new(code: 200, body: response_body, "success?": true)

    HTTParty.stub(:post, mock_response) do
      result = @engine.transcribe(@audio.path)

      assert_equal "", result[:text]
      assert_equal 0.0, result[:speech_start]
      assert_equal 1.0, result[:speech_end]
    end
  end

  def test_transcribe_raises_on_api_error
    mock_response = MockHTTPResponse.new(code: 500, body: "Server Error", "success?": false)

    HTTParty.stub(:post, mock_response) do
      err = assert_raises(Transcription::ApiError) { @engine.transcribe(@audio.path) }
      assert_equal 500, err.status
      assert_match(/Groq API error 500/, err.message)
    end
  end

  def test_transcribe_raises_for_missing_file
    err = assert_raises(RuntimeError) { @engine.transcribe("/nonexistent.mp3") }
    assert_match(/Audio file not found/, err.message)
  end

  # Speech boundaries from segments

  def test_speech_boundaries_from_multiple_segments
    response_body = {
      "text" => "First. Second.",
      "duration" => 10.0,
      "segments" => [
        { "start" => 1.0, "end" => 4.0, "text" => " First.",
          "no_speech_prob" => 0.0, "compression_ratio" => 1.0, "avg_logprob" => -0.1 },
        { "start" => 5.0, "end" => 9.0, "text" => " Second.",
          "no_speech_prob" => 0.0, "compression_ratio" => 1.0, "avg_logprob" => -0.1 }
      ],
      "words" => []
    }.to_json
    mock_response = MockHTTPResponse.new(code: 200, body: response_body, "success?": true)

    HTTParty.stub(:post, mock_response) do
      result = @engine.transcribe(@audio.path)

      assert_equal 1.0, result[:speech_start]
      assert_equal 9.0, result[:speech_end]
    end
  end
end

# ── ElevenlabsEngine ────────────────────────────────────────────────────────

class TestElevenlabsEngine < Minitest::Test
  def setup
    @engine = Transcription::ElevenlabsEngine.new(language: "sl")
    @audio = Tempfile.new(["test", ".mp3"])
    @audio.write("fake audio data")
    @audio.flush
  end

  def teardown
    @audio.close!
  end

  def test_engine_name
    assert_equal "elab", @engine.engine_name
  end

  # P34-3
  def test_initialize_default_model_is_scribe_v3
    original = ENV.delete("ELEVENLABS_SCRIBE_MODEL")
    assert_equal "scribe_v3", Transcription::ElevenlabsEngine.new(language: "sl").instance_variable_get(:@model)
  ensure
    ENV["ELEVENLABS_SCRIBE_MODEL"] = original if original
  end

  # build_segments_from_words (private)

  def test_build_segments_from_words_splits_on_period
    words = [
      { "text" => "Hello", "start" => 0.0, "end" => 0.5 },
      { "text" => "world.", "start" => 0.6, "end" => 1.0 },
      { "text" => "How", "start" => 1.2, "end" => 1.4 },
      { "text" => "are", "start" => 1.5, "end" => 1.7 },
      { "text" => "you?", "start" => 1.8, "end" => 2.2 }
    ]

    segments = @engine.send(:build_segments_from_words, words)

    assert_equal 2, segments.length

    assert_equal 0.0, segments[0][:start]
    assert_equal 1.0, segments[0][:end]
    assert_equal "Hello world.", segments[0][:text]

    assert_equal 1.2, segments[1][:start]
    assert_equal 2.2, segments[1][:end]
    assert_equal "How are you?", segments[1][:text]
  end

  def test_build_segments_from_words_splits_on_exclamation
    words = [
      { "text" => "Wow!", "start" => 0.0, "end" => 0.5 },
      { "text" => "That's", "start" => 0.6, "end" => 0.9 },
      { "text" => "great.", "start" => 1.0, "end" => 1.5 }
    ]

    segments = @engine.send(:build_segments_from_words, words)

    assert_equal 2, segments.length
    assert_equal "Wow!", segments[0][:text]
    assert_equal "That's great.", segments[1][:text]
  end

  def test_build_segments_from_words_splits_on_question_mark
    words = [
      { "text" => "What?", "start" => 0.0, "end" => 0.5 },
      { "text" => "Yes.", "start" => 0.6, "end" => 1.0 }
    ]

    segments = @engine.send(:build_segments_from_words, words)

    assert_equal 2, segments.length
    assert_equal "What?", segments[0][:text]
    assert_equal "Yes.", segments[1][:text]
  end

  def test_build_segments_from_words_flushes_remaining
    words = [
      { "text" => "Hello", "start" => 0.0, "end" => 0.5 },
      { "text" => "world", "start" => 0.6, "end" => 1.0 }
    ]

    segments = @engine.send(:build_segments_from_words, words)

    assert_equal 1, segments.length
    assert_equal "Hello world", segments[0][:text]
    assert_equal 0.0, segments[0][:start]
    assert_equal 1.0, segments[0][:end]
  end

  def test_build_segments_from_words_empty_input
    segments = @engine.send(:build_segments_from_words, [])
    assert_empty segments
  end

  def test_build_segments_from_words_single_sentence
    words = [
      { "text" => "One", "start" => 0.0, "end" => 0.3 },
      { "text" => "sentence.", "start" => 0.4, "end" => 0.8 }
    ]

    segments = @engine.send(:build_segments_from_words, words)

    assert_equal 1, segments.length
    assert_equal "One sentence.", segments[0][:text]
    assert_equal 0.0, segments[0][:start]
    assert_equal 0.8, segments[0][:end]
  end

  def test_build_segments_from_words_default_segment_fields
    words = [
      { "text" => "Hi.", "start" => 0.0, "end" => 0.5 }
    ]

    segments = @engine.send(:build_segments_from_words, words)

    seg = segments.first
    assert_equal 0.0, seg[:no_speech_prob]
    assert_equal 0.0, seg[:compression_ratio]
    assert_equal 0.0, seg[:avg_logprob]
  end

  def test_build_segments_from_words_uses_word_key_fallback
    # ElevenLabs may use "word" instead of "text"
    words = [
      { "word" => "Hello", "start" => 0.0, "end" => 0.5 },
      { "word" => "world.", "start" => 0.6, "end" => 1.0 }
    ]

    segments = @engine.send(:build_segments_from_words, words)

    assert_equal 1, segments.length
    assert_equal "Hello world.", segments[0][:text]
  end

  def test_build_segments_from_words_period_with_trailing_space
    words = [
      { "text" => "End. ", "start" => 0.0, "end" => 0.5 },
      { "text" => "Start.", "start" => 0.6, "end" => 1.0 }
    ]

    segments = @engine.send(:build_segments_from_words, words)

    assert_equal 2, segments.length
    assert_equal "End.", segments[0][:text]
    assert_equal "Start.", segments[1][:text]
  end

  # transcribe with mocked HTTParty

  def test_transcribe_success
    response_body = {
      "text" => "Dober dan. Kako si?",
      "words" => [
        { "text" => "Dober", "start" => 0.0, "end" => 0.5 },
        { "text" => "dan.", "start" => 0.6, "end" => 1.0 },
        { "text" => "Kako", "start" => 1.2, "end" => 1.5 },
        { "text" => "si?", "start" => 1.6, "end" => 2.0 }
      ]
    }.to_json
    mock_response = MockHTTPResponse.new(code: 200, body: response_body, "success?": true)

    HTTParty.stub(:post, mock_response) do
      result = @engine.transcribe(@audio.path)

      assert_equal "Dober dan. Kako si?", result[:text]
      assert_equal 0.0, result[:speech_start]
      assert_equal 2.0, result[:speech_end]
      assert_equal 2, result[:segments].length
      assert_equal "Dober dan.", result[:segments][0][:text]
      assert_equal "Kako si?", result[:segments][1][:text]
    end
  end

  def test_transcribe_no_words
    response_body = { "text" => "Hello", "words" => [] }.to_json
    mock_response = MockHTTPResponse.new(code: 200, body: response_body, "success?": true)

    HTTParty.stub(:post, mock_response) do
      result = @engine.transcribe(@audio.path)

      assert_equal "Hello", result[:text]
      assert_equal 0.0, result[:speech_start]
      assert_equal 0.0, result[:speech_end]
      assert_empty result[:segments]
    end
  end

  def test_transcribe_raises_on_api_error
    mock_response = MockHTTPResponse.new(code: 401, body: "Unauthorized", "success?": false)

    HTTParty.stub(:post, mock_response) do
      err = assert_raises(Transcription::ApiError) { @engine.transcribe(@audio.path) }
      assert_instance_of Transcription::ApiError, err
      assert_equal 401, err.status
      assert_match(/ElevenLabs Scribe API error 401/, err.message)
    end
  end

  def test_transcribe_raises_for_missing_file
    err = assert_raises(RuntimeError) { @engine.transcribe("/nonexistent.mp3") }
    assert_match(/Audio file not found/, err.message)
  end
end

# ── GeminiEngine (P35-1) ────────────────────────────────────────────────────

class TestGeminiEngine < Minitest::Test
  MockUploadResponse = Struct.new(:code, :body, :success?, :headers, keyword_init: true)
  INTERACTION = { "status" => "completed", "object" => "interaction", "model" => "gemini-transcribe-1",
                  "steps" => [{ "type" => "model_output",
                                "content" => [{ "type" => "text", "text" => "Dober dan. Kako si?" }] }] }.freeze
  FILE_URI = "https://generativelanguage.googleapis.com/v1beta/files/abc"
  UPLOAD_URL = "https://generativelanguage.googleapis.com/upload/v1beta/files?upload_id=u1"

  def setup
    @saved_key = ENV["GEMINI_API_KEY"]
    ENV["GEMINI_API_KEY"] = "test-key"
    @audio = Tempfile.new(["test", ".mp3"])
    @audio.write("fake audio data")
    @audio.flush
  end

  def teardown
    @audio.close!
    @saved_key ? ENV["GEMINI_API_KEY"] = @saved_key : ENV.delete("GEMINI_API_KEY")
  end

  def ok(body) = MockHTTPResponse.new(code: 200, body: body.to_json, "success?": true)

  def upload_responses
    [MockUploadResponse.new(code: 200, body: "", "success?": true, headers: { "x-goog-upload-url" => UPLOAD_URL }),
      ok({ "file" => { "name" => "files/abc", "uri" => FILE_URI, "mimeType" => "audio/mp3", "state" => "ACTIVE" } })]
  end

  # Runs #transcribe against stubbed HTTP; every request lands in @calls as
  # [verb, url, kwargs]. posts: the POST responses in order.
  def transcribe(language: "sl", posts: [ok(INTERACTION)], inline_max: nil, key_terms: [])
    @calls = []
    post = lambda do |url, **kw|
      @calls << [:post, url, kw]
      posts.shift
    end
    delete = lambda do |url, **kw|
      @calls << [:delete, url, kw]
      ok({})
    end
    engine = Transcription::GeminiEngine.new(language: language, key_terms: key_terms)
    engine.define_singleton_method(:inline_max_bytes) { inline_max } if inline_max
    HTTParty.stub(:post, post) { HTTParty.stub(:delete, delete) { engine.transcribe(@audio.path) } }
  end

  def sent_config(language)
    transcribe(language: language)
    JSON.parse(@calls.first[2][:body])["generation_config"]["transcription_config"]
  end

  def test_transcribe_key_terms_are_accepted_and_not_sent
    transcribe
    without = @calls.first[2][:body]
    transcribe(key_terms: ["Rozina", "Babbo Natale"])
    assert_equal without, @calls.first[2][:body]
    refute_includes without, "custom_vocabulary"
  end

  def test_engine_name
    assert_equal "gemi", Transcription::GeminiEngine.new(language: "sl").engine_name
  end

  def test_initialize_default_model_is_gemini_transcribe_1
    original = ENV.delete("GEMINI_TRANSCRIBE_MODEL")
    assert_equal "gemini-transcribe-1", Transcription::GeminiEngine.new(language: "sl").model
  ensure
    ENV["GEMINI_TRANSCRIBE_MODEL"] = original if original
  end

  def test_initialize_without_key_raises
    original = ENV.delete("GEMINI_API_KEY")
    err = assert_raises(RuntimeError) { Transcription::GeminiEngine.new(language: "sl") }
    assert_equal "GEMINI_API_KEY not set", err.message
  ensure
    ENV["GEMINI_API_KEY"] = original if original
  end

  def test_transcribe_posts_inline_audio_to_interactions_with_key_header_and_language_code
    result = transcribe

    assert_equal 1, @calls.size
    verb, url, kw = @calls.first
    assert_equal :post, verb
    assert_equal "https://generativelanguage.googleapis.com/v1beta/interactions", url
    assert_equal "test-key", kw[:headers]["x-goog-api-key"]
    body = JSON.parse(kw[:body])
    assert_equal "gemini-transcribe-1", body["model"]
    assert_equal [{ "type" => "audio", "data" => Base64.strict_encode64("fake audio data"), "mime_type" => "audio/mp3" }],
      body["input"]
    assert_equal({ "transcription_config" => { "language_codes" => ["sl-SI"] } }, body["generation_config"])
    assert_equal({ text: "Dober dan. Kako si?", speech_start: 0.0, speech_end: 0.0, segments: [] }, result)
  end

  def test_transcribe_maps_each_story_language_to_its_vendor_code
    { "sl" => "sl-SI", "pl" => "pl-PL", "it" => "it-IT", "es" => "es-419" }.each do |lang, code|
      assert_equal({ "language_codes" => [code] }, sent_config(lang), lang)
    end
  end

  def test_transcribe_other_language_sends_no_language_codes
    assert_equal({}, sent_config("en"))
  end

  def test_transcribe_joins_text_of_every_output_step
    two = INTERACTION.merge("steps" => [{ "content" => [{ "type" => "text", "text" => "Prvi del." }] },
      { "content" => [{ "type" => "text", "text" => "Drugi del." }] }])

    assert_equal "Prvi del. Drugi del.", transcribe(posts: [ok(two)])[:text]
  end

  def test_transcribe_recorded_response_returns_its_text
    fixture = File.join(__dir__, "..", "fixtures", "transcription", "gemini_transcribe.json")
    body = JSON.parse(File.read(fixture))
    expected = body["steps"].flat_map { it["content"] }.map { it["text"] }.join(" ").strip

    result = transcribe(language: "en", posts: [ok(body)])

    refute_empty expected
    assert_equal expected, result[:text]
    assert_empty result[:segments]
  end

  def test_transcribe_empty_text_raises
    err = assert_raises(Transcription::ApiError) { transcribe(posts: [ok(INTERACTION.merge("steps" => []))]) }
    assert_match(/no text/, err.message)
  end

  def test_transcribe_over_inline_limit_uploads_then_passes_uri_and_deletes
    result = transcribe(posts: upload_responses + [ok(INTERACTION)], inline_max: 5)

    assert_equal %i[post post post delete], @calls.map(&:first)
    _, url, kw = @calls[0]
    assert_equal "https://generativelanguage.googleapis.com/upload/v1beta/files", url
    assert_equal({ "x-goog-api-key" => "test-key", "X-Goog-Upload-Protocol" => "resumable",
                   "X-Goog-Upload-Command" => "start", "X-Goog-Upload-Header-Content-Length" => "15",
                   "X-Goog-Upload-Header-Content-Type" => "audio/mp3", "Content-Type" => "application/json" }, kw[:headers])
    _, url, kw = @calls[1]
    assert_equal UPLOAD_URL, url
    assert_equal "upload, finalize", kw[:headers]["X-Goog-Upload-Command"]
    assert_equal "0", kw[:headers]["X-Goog-Upload-Offset"]
    assert_equal "fake audio data", kw[:body]
    _, url, kw = @calls[2]
    assert_equal "https://generativelanguage.googleapis.com/v1beta/interactions", url
    assert_equal [{ "type" => "audio", "uri" => FILE_URI, "mime_type" => "audio/mp3" }], JSON.parse(kw[:body])["input"]
    _, url, kw = @calls[3]
    assert_equal [FILE_URI, "test-key"], [url, kw[:headers]["x-goog-api-key"]]
    assert_equal "Dober dan. Kako si?", result[:text]
  end

  def test_transcribe_failure_after_upload_still_deletes_the_upload
    failed = MockHTTPResponse.new(code: 400, body: "bad", "success?": false)

    assert_raises(Transcription::ApiError) { transcribe(posts: upload_responses + [failed], inline_max: 5) }
    assert_equal [:delete, FILE_URI], @calls.last.first(2)
  end

  def test_transcribe_error_is_redacted_to_status_and_google_error_status
    body = { "error" => { "code" => 403, "message" => "SENTINEL key test-key rejected", "status" => "PERMISSION_DENIED" } }
    response = MockHTTPResponse.new(code: 403, body: body.to_json, "success?": false)

    err = assert_raises(Transcription::ApiError) { transcribe(posts: [response]) }

    assert_equal "Gemini API error 403 (PERMISSION_DENIED)", err.message # P36-5: the status once
    refute_includes err.message, "test-key"
  end

  def test_transcribe_raises_for_missing_file
    err = assert_raises(RuntimeError) { Transcription::GeminiEngine.new(language: "sl").transcribe("/nonexistent.mp3") }
    assert_match(/Audio file not found/, err.message)
  end
end

# ── No response bodies in error messages (CRPR W5) ─────────────────────────

class TestEngineErrorsCarryNoBody < Minitest::Test
  SENTINEL = "SENTINEL-BODY Incorrect API key provided: sk-...abcd"

  def setup
    @saved_gemini_key = ENV["GEMINI_API_KEY"]
    ENV["GEMINI_API_KEY"] = "test-key"
    @audio = Tempfile.new(["test", ".mp3"])
    @audio.write("fake audio data")
    @audio.flush
  end

  def teardown
    @audio.close!
    @saved_gemini_key ? ENV["GEMINI_API_KEY"] = @saved_gemini_key : ENV.delete("GEMINI_API_KEY")
  end

  [Transcription::OpenaiEngine, Transcription::GroqEngine, Transcription::ElevenlabsEngine,
    Transcription::GeminiEngine].each do |klass|
    define_method(:"test_transcribe_#{klass.name.split("::").last.downcase}_error_message_has_status_not_body") do
      response = MockHTTPResponse.new(code: 401, body: SENTINEL, "success?": false)
      HTTParty.stub(:post, response) do
        err = assert_raises(Transcription::ApiError) { klass.new(language: "en").transcribe(@audio.path) }
        assert_includes err.message, "401"
        refute_includes err.message, "SENTINEL"
      end
    end
  end

  # CRPR r2 N6: the actionable JSON error.type / error.code fields are
  # appended; the error's message text (and the raw body) never is.
  def test_transcribe_error_message_appends_json_error_type_and_code
    body = {"error" => {"type" => "invalid_request_error", "code" => "audio_too_long",
                        "message" => "SENTINEL message text"}}.to_json
    response = MockHTTPResponse.new(code: 400, body: body, "success?": false)
    HTTParty.stub(:post, response) do
      err = assert_raises(Transcription::ApiError) { Transcription::OpenaiEngine.new(language: "en").transcribe(@audio.path) }
      assert_equal "Transcription API error 400 (invalid_request_error, audio_too_long)", err.message
    end
  end

  def test_transcribe_error_detail_type_from_elevenlabs_shape
    body = {"detail" => {"status" => "invalid_api_key", "message" => "SENTINEL key sk-...abcd"}}.to_json
    response = MockHTTPResponse.new(code: 401, body: body, "success?": false)
    HTTParty.stub(:post, response) do
      err = assert_raises(Transcription::ApiError) { Transcription::ElevenlabsEngine.new(language: "en").transcribe(@audio.path) }
      assert_equal "ElevenLabs Scribe API error 401 (invalid_api_key)", err.message
    end
  end
end

# ── Engine fd hygiene (Q-04) ────────────────────────────────────────────────

class TestEngineFileHandleClosing < Minitest::Test
  def setup
    @audio = Tempfile.new(["fd", ".mp3"])
    @audio.write("fake audio data")
    @audio.flush
  end

  def teardown
    @audio.close!
  end

  def open_handles
    ObjectSpace.each_object(File).count { |f| !f.closed? && f.path == @audio.path }
  end

  # HTTP stub failing twice (retryable 503) then succeeding.
  def flaky_post(success_body)
    calls = 0
    lambda do |*_args, **_kw|
      calls += 1
      if calls <= 2
        MockHTTPResponse.new(code: 503, body: "busy", "success?": false)
      else
        MockHTTPResponse.new(code: 200, body: success_body, "success?": true)
      end
    end
  end

  def assert_no_leaked_handles(engine, success_body)
    engine.define_singleton_method(:sleep) { |_s| nil }
    before = open_handles
    GC.disable
    HTTParty.stub(:post, flaky_post(success_body)) { engine.transcribe(@audio.path) }
    assert_equal before, open_handles
  ensure
    GC.enable
  end

  def test_openai_closes_audio_file_across_retries
    assert_no_leaked_handles(Transcription::OpenaiEngine.new(language: "en"), { "text" => "hi" }.to_json)
  end

  def test_groq_closes_audio_file_across_retries
    assert_no_leaked_handles(Transcription::GroqEngine.new(language: "en"), { "text" => "hi" }.to_json)
  end

  def test_elevenlabs_closes_audio_file_across_retries
    assert_no_leaked_handles(Transcription::ElevenlabsEngine.new(language: "en"), { "text" => "hi", "words" => [] }.to_json)
  end
end

# ── Connection-level retries (P37-6) ────────────────────────────────────────

class TestEngineConnectionRetries < Minitest::Test
  ENGINES = {
    Transcription::OpenaiEngine => {"text" => "hi"},
    Transcription::GroqEngine => {"text" => "hi"},
    Transcription::ElevenlabsEngine => {"text" => "hi", "words" => []},
    Transcription::GeminiEngine => {"output_text" => "hi"}
  }.freeze

  def setup
    @saved_gemini_key = ENV["GEMINI_API_KEY"]
    ENV["GEMINI_API_KEY"] = "test-key"
    @audio = Tempfile.new(["conn", ".mp3"])
    @audio.write("fake audio data")
    @audio.flush
  end

  def teardown
    @audio.close!
    @saved_gemini_key ? ENV["GEMINI_API_KEY"] = @saved_gemini_key : ENV.delete("GEMINI_API_KEY")
  end

  def test_engine_retries_connection_reset_once_then_succeeds
    ENGINES.each do |klass, body|
      engine = klass.new(language: "en")
      engine.define_singleton_method(:sleep) { |_s| nil }
      calls = 0
      post = lambda do |*_args, **_kw|
        calls += 1
        raise Errno::ECONNRESET if calls == 1

        MockHTTPResponse.new(code: 200, body: body.to_json, "success?": true)
      end
      result = HTTParty.stub(:post, post) { engine.transcribe(@audio.path) }
      assert_equal "hi", result[:text], klass.name
      assert_equal 2, calls, klass.name
    end
  end

  def test_retryable_errors_cover_every_http_exception
    missing = HttpRetryable::HTTP_EXCEPTIONS - [HttpRetryable::RetriableError] - Transcription::BaseEngine::RETRYABLE_ERRORS
    assert_empty missing
  end
end

# ── Key terms (P35-3) ───────────────────────────────────────────────────────

class TestEngineKeyTerms < Minitest::Test
  TERMS = ["Mačka Tilka", "Branko Vidmar"].freeze

  def setup
    @audio = Tempfile.new(["test", ".mp3"])
    @audio.write("fake audio data")
    @audio.flush
    @saved = %w[WHISPER_MODEL ELEVENLABS_SCRIBE_MODEL].to_h { [it, ENV.delete(it)] }
  end

  def teardown
    @audio.close!
    @saved.each { |k, v| v ? ENV[k] = v : ENV.delete(k) }
  end

  # The request body of each call posted.
  def posted(response_body)
    bodies = []
    post = lambda do |_url, **kw|
      bodies << kw[:body]
      MockHTTPResponse.new(code: 200, body: response_body.to_json, "success?": true)
    end
    HTTParty.stub(:post, post) { yield }
    bodies
  end

  # The body's non-file multipart fields as HTTParty puts them on the wire.
  def wire_fields(body)
    HTTParty::Request::Body.new(body, force_multipart: true).prepared_parts
      .reject { |_k, _v, file| file }.map { |k, v, _| [k, v] }
  end

  def test_base_engine_stores_key_terms_defaulting_to_empty
    assert_equal [], Transcription::BaseEngine.new(language: "sl").instance_variable_get(:@key_terms)
    assert_equal TERMS, Transcription::BaseEngine.new(language: "sl", key_terms: TERMS).instance_variable_get(:@key_terms)
  end

  def test_openai_gpt_transcribe_sends_terms_as_keywords_array
    engine = Transcription::OpenaiEngine.new(language: "sl", key_terms: TERMS)
    body = posted({ "text" => "hi" }) { engine.transcribe(@audio.path) }.first

    assert_equal [["model", "gpt-transcribe"], ["response_format", "json"], ["languages[]", "sl"],
      ["keywords[]", "Mačka Tilka"], ["keywords[]", "Branko Vidmar"]], wire_fields(body)
  end

  def test_openai_without_terms_sends_todays_body
    engine = Transcription::OpenaiEngine.new(language: "sl")
    body = posted({ "text" => "hi" }) { engine.transcribe(@audio.path) }.first

    assert_equal [:file, :model, :response_format, "languages[]"], body.keys
    assert_equal [["model", "gpt-transcribe"], ["response_format", "json"], ["languages[]", "sl"]], wire_fields(body)
  end

  def test_openai_other_models_send_no_keywords
    %w[gpt-4o-mini-transcribe gpt-4o-transcribe whisper-1].each do |model|
      ENV["WHISPER_MODEL"] = model
      engine = Transcription::OpenaiEngine.new(language: "sl", key_terms: TERMS)
      response = { "text" => "hi", "segments" => [], "duration" => 1.0 }
      body = posted(response) { engine.transcribe(@audio.path) }.first

      assert_equal [:file, :model, :response_format, :language], body.keys, model
    end
  end

  def test_elevenlabs_sends_each_term_as_a_repeated_keyterms_field
    engine = Transcription::ElevenlabsEngine.new(language: "sl", key_terms: TERMS)
    bodies = posted({ "text" => "hi", "words" => [] }) do
      engine.transcribe(@audio.path)
      engine.transcribe_lines(@audio.path)
    end

    assert_equal 2, bodies.size
    bodies.each do |body|
      assert_equal [["model_id", "scribe_v3"], ["language_code", "sl"], ["timestamps_granularity", "word"],
        ["keyterms", "Mačka Tilka"], ["keyterms", "Branko Vidmar"]], wire_fields(body)
    end
  end

  def test_elevenlabs_without_terms_sends_todays_body
    engine = Transcription::ElevenlabsEngine.new(language: "sl")
    bodies = posted({ "text" => "hi", "words" => [] }) do
      engine.transcribe(@audio.path)
      engine.transcribe_lines(@audio.path)
    end

    bodies.each do |body|
      refute body.compare_by_identity?
      assert_equal [:file, :model_id, :language_code, :timestamps_granularity], body.keys
    end
  end

  def test_elevenlabs_drops_terms_outside_the_vendor_limits
    bad = ["a" * 51, "Ena Dva Tri Štiri Pet Šest", "Ana <b>", "Ana {x}", "Ana [x]", "Ana \\ x", "", "  "]
    engine = Transcription::ElevenlabsEngine.new(language: "sl", key_terms: bad + ["Rozina", "b" * 50])
    body = posted({ "text" => "hi", "words" => [] }) { engine.transcribe(@audio.path) }.first

    assert_equal ["Rozina", "b" * 50], wire_fields(body).filter_map { |k, v| v if k == "keyterms" }
  end

  def test_elevenlabs_all_terms_dropped_sends_todays_body
    engine = Transcription::ElevenlabsEngine.new(language: "sl", key_terms: ["<x>"])
    body = posted({ "text" => "hi", "words" => [] }) { engine.transcribe(@audio.path) }.first

    refute body.compare_by_identity?
    assert_equal [:file, :model_id, :language_code, :timestamps_granularity], body.keys
  end

  def test_groq_sends_nothing_for_terms
    plain, with_terms = [[], TERMS].map do |terms|
      engine = Transcription::GroqEngine.new(language: "sl", key_terms: terms)
      body = posted({ "text" => "hi", "segments" => [] }) { engine.transcribe(@audio.path) }.first
      wire_fields(body)
    end

    assert_equal plain, with_terms
  end
end
