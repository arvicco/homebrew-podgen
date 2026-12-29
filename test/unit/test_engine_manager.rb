# frozen_string_literal: true

require_relative "../test_helper"
require "transcription/engine_manager"

# Mock engine that returns configurable results
class MockTranscriptionEngine
  attr_reader :transcribe_called, :model

  def initialize(result: nil, error: nil, delay: 0, model: nil)
    @model = model
    @result = result
    @error = error
    @delay = delay
    @transcribe_called = false
  end

  def transcribe(_audio_path)
    @transcribe_called = true
    sleep(@delay) if @delay > 0
    raise @error if @error
    @result
  end
end

# Mock reconciler
class MockReconciler
  attr_reader :reconcile_called, :cleanup_called, :last_texts, :last_context

  def initialize(reconcile_result: "reconciled text", cleanup_result: "cleaned text", reconcile_error: nil, cleanup_error: nil)
    @reconcile_result = reconcile_result
    @cleanup_result = cleanup_result
    @reconcile_error = reconcile_error
    @cleanup_error = cleanup_error
    @reconcile_called = false
    @cleanup_called = false
  end

  def reconcile(texts, context: nil)
    @reconcile_called = true
    @last_texts = texts
    @last_context = context
    raise @reconcile_error if @reconcile_error
    @reconcile_result
  end

  def cleanup(text, captions: nil, context: nil)
    @cleanup_called = true
    @last_context = context
    raise @cleanup_error if @cleanup_error
    @cleanup_result
  end
end

class TestEngineManager < Minitest::Test
  def test_registry_has_all_engines
    assert_equal %w[open elab groq gemi], Transcription::EngineManager::REGISTRY.keys
  end

  # P35-1
  def test_registry_resolves_gemi_to_the_gemini_engine
    assert_equal Transcription::GeminiEngine, Transcription::EngineManager::REGISTRY["gemi"]
  end

  def test_single_engine_returns_text_and_cleaned
    result = { text: "hello world", segments: [], speech_start: 0.0, speech_end: 5.0 }
    mock_engine = MockTranscriptionEngine.new(result: result)
    mock_reconciler = MockReconciler.new(cleanup_result: "cleaned hello")

    manager = build_manager(["open"])
    stub_engine(manager, "open", mock_engine)
    stub_reconciler(manager, mock_reconciler)

    output = manager.transcribe("/fake.mp3")
    assert_equal "hello world", output[:text]
    assert_equal "cleaned hello", output[:cleaned]
    assert mock_reconciler.cleanup_called
  end

  def test_single_engine_cleanup_failure_is_non_fatal
    result = { text: "hello", segments: [], speech_start: 0.0, speech_end: 5.0 }
    mock_engine = MockTranscriptionEngine.new(result: result)
    mock_reconciler = MockReconciler.new(cleanup_error: RuntimeError.new("API down"))

    manager = build_manager(["open"])
    stub_engine(manager, "open", mock_engine)
    stub_reconciler(manager, mock_reconciler)

    output = manager.transcribe("/fake.mp3")
    assert_equal "hello", output[:text]
    assert_nil output[:cleaned]
  end

  # Q-117: a failed cleanup ships the raw STT text; one counted warning.
  def test_single_engine_cleanup_failure_is_one_counted_warning
    warnings = []
    logger = Object.new
    logger.define_singleton_method(:log) { |_m| nil }
    logger.define_singleton_method(:warning) { |m| warnings << m }
    mock_engine = MockTranscriptionEngine.new(result: { text: "hello", segments: [], speech_start: 0.0, speech_end: 5.0 })
    manager = Transcription::EngineManager.new(engine_codes: ["open"], language: "sl", logger: logger)
    stub_engine(manager, "open", mock_engine)
    stub_reconciler(manager, MockReconciler.new(cleanup_error: RuntimeError.new("API down")))

    manager.transcribe("/fake.mp3")

    assert_equal ["[EngineManager] Warning: Cleanup failed (non-fatal): RuntimeError: API down"], warnings
  end

  # P37-6: a cleanup cut at max_tokens takes the same path: raw text kept.
  def test_single_engine_truncated_cleanup_keeps_raw_text_with_one_warning
    warnings = []
    logger = Object.new
    logger.define_singleton_method(:log) { |_m| nil }
    logger.define_singleton_method(:warning) { |m| warnings << m }
    mock_engine = MockTranscriptionEngine.new(result: { text: "hello", segments: [], speech_start: 0.0, speech_end: 5.0 })
    manager = Transcription::EngineManager.new(engine_codes: ["open"], language: "sl", logger: logger)
    stub_engine(manager, "open", mock_engine)
    stub_reconciler(manager, MockReconciler.new(cleanup_error: TruncatedOutputError.new("stopped at max_tokens")))

    output = manager.transcribe("/fake.mp3")

    assert_equal "hello", output[:text]
    assert_nil output[:cleaned]
    assert_equal ["[EngineManager] Warning: Cleanup failed (non-fatal): TruncatedOutputError: stopped at max_tokens"], warnings
  end

  def test_comparison_mode_runs_all_engines
    open_result = { text: "open text", segments: [] }
    groq_result = { text: "groq text", segments: [], words: [{ word: "groq", start: 0, end: 1 }] }
    mock_open = MockTranscriptionEngine.new(result: open_result)
    mock_groq = MockTranscriptionEngine.new(result: groq_result)
    mock_reconciler = MockReconciler.new(reconcile_result: "merged text")

    manager = build_manager(%w[open groq])
    stub_engine(manager, "open", mock_open)
    stub_engine(manager, "groq", mock_groq)
    stub_reconciler(manager, mock_reconciler)

    output = manager.transcribe("/fake.mp3")

    assert_equal open_result, output[:primary], "Primary should be first engine"
    assert_equal 2, output[:all].size
    assert_equal "merged text", output[:reconciled]
    assert_empty output[:errors]
    assert mock_reconciler.reconcile_called
  end

  # P28-6: a result the caller already holds stands in for that engine's request.
  def test_comparison_mode_precomputed_result_is_used_without_calling_that_engine
    elab_result = { text: "elab text", segments: [] }
    groq_result = { text: "groq text", segments: [] }
    mock_elab = MockTranscriptionEngine.new(result: { text: "second request", segments: [] })
    mock_groq = MockTranscriptionEngine.new(result: groq_result)

    manager = Transcription::EngineManager.new(engine_codes: %w[elab groq], language: "sl",
      precomputed: { "elab" => elab_result })
    stub_engine(manager, "elab", mock_elab)
    stub_engine(manager, "groq", mock_groq)
    stub_reconciler(manager, MockReconciler.new(reconcile_result: "merged text"))

    output = manager.transcribe("/fake.mp3")

    refute mock_elab.transcribe_called, "the precomputed engine is not asked again"
    assert mock_groq.transcribe_called
    assert_equal elab_result, output[:primary]
    assert_equal({ "elab" => elab_result, "groq" => groq_result }, output[:all])
    assert_equal "merged text", output[:reconciled]
  end

  def test_single_engine_precomputed_result_is_used_without_calling_the_engine
    mock_elab = MockTranscriptionEngine.new(result: { text: "second request", segments: [] })
    manager = Transcription::EngineManager.new(engine_codes: ["elab"], language: "sl",
      precomputed: { "elab" => { text: "elab text", segments: [] } })
    stub_engine(manager, "elab", mock_elab)
    stub_reconciler(manager, MockReconciler.new(cleanup_result: "cleaned"))

    output = manager.transcribe("/fake.mp3")

    refute mock_elab.transcribe_called
    assert_equal "elab text", output[:text]
    assert_equal "cleaned", output[:cleaned]
  end

  # P34-1: the model id of every engine asked comes from the engine itself.
  def test_comparison_mode_result_names_each_engine_model
    manager = build_manager(%w[open elab groq])
    stub_engine(manager, "open", MockTranscriptionEngine.new(result: { text: "o" }, model: "model-o"))
    stub_engine(manager, "elab", MockTranscriptionEngine.new(error: RuntimeError.new("down"), model: "model-e"))
    stub_engine(manager, "groq", MockTranscriptionEngine.new(result: { text: "g" }, model: "model-g"))
    stub_reconciler(manager, MockReconciler.new)

    output = manager.transcribe("/fake.mp3")

    assert_equal({ "open" => "model-o", "elab" => "model-e", "groq" => "model-g" }, output[:models])
  end

  def test_comparison_mode_precomputed_engine_model_is_named_without_a_request
    mock_elab = MockTranscriptionEngine.new(result: { text: "second request" }, model: "model-e")
    manager = Transcription::EngineManager.new(engine_codes: %w[elab groq], language: "sl",
      precomputed: { "elab" => { text: "elab text", segments: [] } })
    stub_engine(manager, "elab", mock_elab)
    stub_engine(manager, "groq", MockTranscriptionEngine.new(result: { text: "g" }, model: "model-g"))
    stub_reconciler(manager, MockReconciler.new)

    output = manager.transcribe("/fake.mp3")

    refute mock_elab.transcribe_called
    assert_equal({ "elab" => "model-e", "groq" => "model-g" }, output[:models])
  end

  # A held result whose engine cannot be built (no key) still stands; the
  # record names no model for it.
  def test_comparison_mode_held_result_with_unbuildable_engine_keeps_text_and_nil_model
    manager = Transcription::EngineManager.new(engine_codes: %w[elab groq], language: "sl",
      precomputed: { "elab" => { text: "elab text", segments: [] } })
    groq = MockTranscriptionEngine.new(result: { text: "g" }, model: "model-g")
    manager.define_singleton_method(:build_engine) do |code|
      raise ArgumentError, "no key for #{code}" if code == "elab"

      groq
    end
    stub_reconciler(manager, MockReconciler.new)

    output = manager.transcribe("/fake.mp3")

    assert_equal "elab text", output[:all]["elab"][:text]
    assert_equal({ "elab" => nil, "groq" => "model-g" }, output[:models])
    assert_empty output[:errors]
  end

  def test_single_engine_result_names_its_model
    manager = build_manager(["groq"])
    stub_engine(manager, "groq", MockTranscriptionEngine.new(result: { text: "g", segments: [] }, model: "model-g"))
    stub_reconciler(manager, MockReconciler.new)

    output = manager.transcribe("/fake.mp3")

    assert_equal({ "groq" => "model-g" }, output[:models])
  end

  # P34-4: the episode's title and description reach the merge.
  def test_comparison_mode_passes_context_to_reconcile
    manager = build_manager(%w[open groq])
    stub_engine(manager, "open", MockTranscriptionEngine.new(result: { text: "o" }))
    stub_engine(manager, "groq", MockTranscriptionEngine.new(result: { text: "g" }))
    reconciler = MockReconciler.new
    stub_reconciler(manager, reconciler)

    manager.transcribe("/fake.mp3", context: { title: "T", description: "D" })

    assert_equal({ title: "T", description: "D" }, reconciler.last_context)
  end

  def test_single_engine_passes_context_to_cleanup
    manager = build_manager(["groq"])
    stub_engine(manager, "groq", MockTranscriptionEngine.new(result: { text: "g", segments: [] }))
    reconciler = MockReconciler.new
    stub_reconciler(manager, reconciler)

    manager.transcribe("/fake.mp3", context: { title: "T", description: "D" })

    assert_equal({ title: "T", description: "D" }, reconciler.last_context)
  end

  # P35-3: every engine built is given the key terms of the episode context.
  def test_transcribe_builds_every_engine_with_key_terms_from_context
    built = {}
    stubbed = Transcription::EngineManager::REGISTRY.to_h do |code, klass|
      [klass, lambda do |**kw|
        built[code] = kw
        MockTranscriptionEngine.new(result: { text: code, segments: [] }, model: "m")
      end]
    end
    manager = build_manager(%w[open elab groq])
    stub_reconciler(manager, MockReconciler.new)
    context = { title: "Mačka Tilka", description: "Pravljico je zapisal Branko Vidmar." }

    stub_all(stubbed.to_a) { manager.transcribe("/fake.mp3", context: context) }

    assert_equal %w[open elab groq].sort, built.keys.sort
    built.each_value do |kw|
      assert_equal ["Mačka Tilka", "Branko Vidmar"], kw[:key_terms]
      assert_equal "sl", kw[:language]
    end
  end

  # P36-5: the terms derived for the run are logged with their count.
  def test_transcribe_logs_the_key_terms_it_derived
    messages = []
    logger = Object.new
    logger.define_singleton_method(:log) { |m| messages << m }
    manager = Transcription::EngineManager.new(engine_codes: ["open"], language: "sl", logger: logger)
    stub_reconciler(manager, MockReconciler.new)
    engine = MockTranscriptionEngine.new(result: { text: "o", segments: [] })
    context = { title: "Mačka Tilka", description: "Pravljico je zapisal Branko Vidmar." }

    Transcription::OpenaiEngine.stub(:new, ->(**) { engine }) { manager.transcribe("/fake.mp3", context: context) }

    assert_includes messages, "[EngineManager] Key terms (2): Mačka Tilka, Branko Vidmar"
  end

  # P37-9: a caller that already logged the run's terms (the story prepass)
  # asks for no second line.
  def test_transcribe_without_key_terms_log_line_when_asked
    messages = []
    logger = Object.new
    logger.define_singleton_method(:log) { |m| messages << m }
    manager = Transcription::EngineManager.new(engine_codes: ["open"], language: "sl", logger: logger, log_key_terms: false)
    stub_reconciler(manager, MockReconciler.new)
    engine = MockTranscriptionEngine.new(result: { text: "o", segments: [] })
    context = { title: "Mačka Tilka", description: "Pravljico je zapisal Branko Vidmar." }

    Transcription::OpenaiEngine.stub(:new, ->(**) { engine }) { manager.transcribe("/fake.mp3", context: context) }

    assert_empty messages.grep(/Key terms/)
  end

  def test_transcribe_without_context_builds_engines_with_no_key_terms
    built = []
    manager = build_manager(["open"])
    stub_reconciler(manager, MockReconciler.new)
    fake = lambda do |**kw|
      built << kw
      MockTranscriptionEngine.new(result: { text: "o", segments: [] })
    end

    Transcription::OpenaiEngine.stub(:new, fake) { manager.transcribe("/fake.mp3") }

    assert_equal [[]], built.map { it[:key_terms] }
  end

  def test_real_engines_expose_their_configured_model
    saved = ENV.to_h.slice("OPENAI_API_KEY", "GROQ_API_KEY", "ELEVENLABS_API_KEY", "GEMINI_API_KEY")
    %w[OPENAI_API_KEY GROQ_API_KEY ELEVENLABS_API_KEY GEMINI_API_KEY].each { ENV[it] ||= "test-key" }

    models = Transcription::EngineManager::REGISTRY.transform_values { it.new(language: "sl").model }

    assert_equal %w[open elab groq gemi], models.keys
    assert(models.values.all? { it.is_a?(String) && !it.empty? }, models.inspect)
  ensure
    %w[OPENAI_API_KEY GROQ_API_KEY ELEVENLABS_API_KEY GEMINI_API_KEY].each { |k| saved.key?(k) ? ENV[k] = saved[k] : ENV.delete(k) }
  end

  def test_comparison_mode_falls_back_when_primary_fails
    groq_result = { text: "groq text", segments: [] }
    mock_open = MockTranscriptionEngine.new(error: RuntimeError.new("API error"))
    mock_groq = MockTranscriptionEngine.new(result: groq_result)
    mock_reconciler = MockReconciler.new

    manager = build_manager(%w[open groq])
    stub_engine(manager, "open", mock_open)
    stub_engine(manager, "groq", mock_groq)
    stub_reconciler(manager, mock_reconciler)

    output = manager.transcribe("/fake.mp3")
    assert_equal groq_result, output[:primary]
    assert_includes output[:errors], "open"
  end

  def test_comparison_mode_engine_and_reconcile_failures_record_run_warnings
    mock_open = MockTranscriptionEngine.new(result: {text: "open text", segments: []})
    mock_groq = MockTranscriptionEngine.new(error: RuntimeError.new("API error"))
    manager = build_manager(%w[open groq])
    stub_engine(manager, "open", mock_open)
    stub_engine(manager, "groq", mock_groq)
    stub_reconciler(manager, MockReconciler.new(reconcile_error: RuntimeError.new("boom")))

    logger = Dir.mktmpdir do |dir|
      PodcastAgent::Logger.new(log_path: File.join(dir, "e.log"), verbosity: :quiet).tap do |l|
        PodcastAgent.with_logger(l) { manager.transcribe("/fake.mp3", captions: "caption text") }
      end
    end

    assert_equal ["[EngineManager] Warning: Engine 'groq' failed: RuntimeError: API error",
      "[EngineManager] Warning: Reconciliation failed (non-fatal): RuntimeError: boom"], logger.logged_warnings
  end

  def test_comparison_mode_raises_when_all_fail
    mock_open = MockTranscriptionEngine.new(error: RuntimeError.new("fail 1"))
    mock_groq = MockTranscriptionEngine.new(error: RuntimeError.new("fail 2"))

    manager = build_manager(%w[open groq])
    stub_engine(manager, "open", mock_open)
    stub_engine(manager, "groq", mock_groq)

    err = assert_raises(RuntimeError) { manager.transcribe("/fake.mp3") }
    assert_match(/All engines failed/, err.message)
    assert_includes err.message, "fail 1"
    assert_includes err.message, "fail 2"
  end

  def test_comparison_mode_keys_results_and_errors_per_engine_under_concurrency
    results = %w[open elab groq].each_with_index.to_h { |c, i| [c, { text: "#{c} text", segments: [], i: i }] }
    manager = build_manager(%w[open elab groq])
    # Finish in reverse of configured order; elab fails.
    stub_engine(manager, "open", MockTranscriptionEngine.new(result: results["open"], delay: 0.06))
    stub_engine(manager, "elab", MockTranscriptionEngine.new(error: RuntimeError.new("elab down"), delay: 0.03))
    stub_engine(manager, "groq", MockTranscriptionEngine.new(result: results["groq"]))
    stub_reconciler(manager, MockReconciler.new)

    output = manager.transcribe("/fake.mp3")

    assert_equal results["open"], output[:primary], "Primary is the first configured engine, not the first to finish"
    assert_equal %w[groq open], output[:all].keys.sort
    assert_equal results["groq"], output[:all]["groq"]
    assert_equal({ "elab" => "RuntimeError: elab down" }, output[:errors])
  end

  def test_comparison_mode_includes_captions_in_reconciliation
    open_result = { text: "open text", segments: [] }
    groq_result = { text: "groq text", segments: [] }
    mock_open = MockTranscriptionEngine.new(result: open_result)
    mock_groq = MockTranscriptionEngine.new(result: groq_result)
    mock_reconciler = MockReconciler.new(reconcile_result: "merged")

    manager = build_manager(%w[open groq])
    stub_engine(manager, "open", mock_open)
    stub_engine(manager, "groq", mock_groq)
    stub_reconciler(manager, mock_reconciler)

    manager.transcribe("/fake.mp3", captions: "caption text")

    assert_equal({ "open" => "open text", "groq" => "groq text", "captions" => "caption text" },
                 mock_reconciler.last_texts)
  end

  def test_comparison_mode_reconciliation_failure_is_non_fatal
    open_result = { text: "open text", segments: [] }
    groq_result = { text: "groq text", segments: [] }
    mock_open = MockTranscriptionEngine.new(result: open_result)
    mock_groq = MockTranscriptionEngine.new(result: groq_result)
    mock_reconciler = MockReconciler.new(reconcile_error: RuntimeError.new("boom"))

    manager = build_manager(%w[open groq])
    stub_engine(manager, "open", mock_open)
    stub_engine(manager, "groq", mock_groq)
    stub_reconciler(manager, mock_reconciler)

    output = manager.transcribe("/fake.mp3")
    assert_nil output[:reconciled]
    assert_equal 2, output[:all].size
  end

  def test_unknown_engine_raises
    manager = build_manager(["unknown"])

    assert_raises(RuntimeError) { manager.transcribe("/fake.mp3") }
  end

  def test_single_engine_passes_captions_to_cleanup
    result = { text: "hello", segments: [] }
    mock_engine = MockTranscriptionEngine.new(result: result)
    cleanup_called_with_captions = nil

    mock_reconciler = Object.new
    mock_reconciler.define_singleton_method(:cleanup) do |text, captions: nil, context: nil|
      cleanup_called_with_captions = captions
      "cleaned"
    end

    manager = build_manager(["open"])
    stub_engine(manager, "open", mock_engine)
    stub_reconciler(manager, mock_reconciler)

    manager.transcribe("/fake.mp3", captions: "some captions")
    assert_equal "some captions", cleanup_called_with_captions
  end

  # CRPR W5: an engine's HTTP error body (OpenAI's 401 echoes a masked
  # key) never reaches the run warning or the comparison errors map.
  def test_comparison_mode_engine_http_error_body_never_logged
    saved_keys = ENV.to_h.slice("OPENAI_API_KEY", "GROQ_API_KEY")
    ENV["OPENAI_API_KEY"] ||= "test-key"
    ENV["GROQ_API_KEY"] ||= "test-key"
    sentinel = "SENTINEL-BODY sk-...abcd"
    post = lambda do |url, **_kw|
      if url.include?("openai.com")
        Struct.new(:code, :body, :success?).new(401, sentinel, false)
      else
        Struct.new(:code, :body, :success?).new(200, {"text" => "hi", "segments" => []}.to_json, true)
      end
    end
    manager = build_manager(%w[open groq])
    stub_engine(manager, "open", Transcription::OpenaiEngine.new(language: "sl"))
    stub_engine(manager, "groq", Transcription::GroqEngine.new(language: "sl"))
    stub_reconciler(manager, MockReconciler.new)

    output = nil
    logger = Dir.mktmpdir do |dir|
      audio = File.join(dir, "a.mp3")
      File.write(audio, "fake audio")
      PodcastAgent::Logger.new(log_path: File.join(dir, "e.log"), verbosity: :quiet).tap do |l|
        HTTParty.stub(:post, post) do
          PodcastAgent.with_logger(l) { output = manager.transcribe(audio) }
        end
      end
    end

    assert_includes output[:errors]["open"], "Transcription::ApiError"
    assert_includes output[:errors]["open"], "401"
    refute_includes output[:errors]["open"], "SENTINEL"
    refute logger.logged_warnings.any? { |w| w.include?("SENTINEL") }, logger.logged_warnings.inspect
  ensure
    %w[OPENAI_API_KEY GROQ_API_KEY].each { |k| saved_keys.key?(k) ? ENV[k] = saved_keys[k] : ENV.delete(k) }
  end

  private

  def build_manager(codes, language: "sl")
    Transcription::EngineManager.new(engine_codes: codes, language: language)
  end

  def stub_engine(manager, code, mock_engine)
    @engine_stubs ||= {}
    @engine_stubs[code] = mock_engine
    stubs = @engine_stubs
    # One singleton build_engine serves every stubbed code (they share the
    # hash); redefining it per code only triggered a redefinition warning.
    return if manager.singleton_methods.include?(:build_engine)

    manager.define_singleton_method(:build_engine) do |c|
      stubs[c] || raise("Unknown engine: #{c}")
    end
  end

  def stub_reconciler(manager, mock_reconciler)
    manager.define_singleton_method(:build_reconciler) { mock_reconciler }
  end

  # Stubs .new on each [klass, fake] pair for the block.
  def stub_all(pairs, &block)
    return yield if pairs.empty?

    klass, fake = pairs.first
    klass.stub(:new, fake) { stub_all(pairs.drop(1), &block) }
  end
end
