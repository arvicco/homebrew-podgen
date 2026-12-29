# frozen_string_literal: true

require_relative "openai_engine"
require_relative "elevenlabs_engine"
require_relative "groq_engine"
require_relative "gemini_engine"
require_relative "transcript_merger"
require_relative "engine_transcripts"
require_relative "key_terms"
require_relative "../loggable"

module Transcription
  class EngineManager
    include Loggable
    REGISTRY = {
      "open" => OpenaiEngine,
      "elab" => ElevenlabsEngine,
      "groq" => GroqEngine,
      "gemi" => GeminiEngine
    }.freeze

    # precomputed: { code => a #transcribe result the caller already holds };
    # that engine is not asked again (P28-6). log_key_terms: false when the
    # caller already logged the run's terms (P37-9).
    def initialize(engine_codes:, language: "sl", target_language: nil, logger: nil, precomputed: {}, log_key_terms: true)
      @engine_codes = engine_codes
      @language = language
      @target_language = target_language
      @logger = logger
      @precomputed = precomputed
      @key_terms = []
      @log_key_terms = log_key_terms
      @models = {}
      @models_lock = Mutex.new
    end

    # Single engine: returns { text:, segments:, speech_start:, speech_end:, cleaned:, models: }
    # Comparison mode (2+ engines): returns { primary:, all: { "open" => {...}, ... }, errors: {}, reconciled:, models: }
    # models: { code => the engine's model id } for every engine asked (P34-1)
    # Optional captions: plain text from YouTube auto-captions (used as reference)
    # Optional context: { title:, description: } of the episode, for the merge (P34-4)
    # and, as KeyTerms, for every engine built here (P35-3)
    def transcribe(audio_path, captions: nil, context: nil)
      @key_terms = KeyTerms.from(context)
      log("Key terms (#{@key_terms.size}): #{@key_terms.join(", ")}") if @log_key_terms
      if @engine_codes.length == 1
        result = run_engine(@engine_codes.first, audio_path)
        result[:cleaned] = run_cleanup(result[:text], captions: captions, context: context)
        result[:models] = @models.dup
        result
      else
        transcribe_comparison(audio_path, captions: captions, context: context)
      end
    end

    private

    def transcribe_comparison(audio_path, captions: nil, context: nil)
      results = {}
      errors = {}
      lock = Mutex.new

      threads = @engine_codes.map do |code|
        Thread.new(code) do |c|
          Thread.current[:engine] = c
          log("Starting engine: #{c}")
          start = Time.now
          result = run_engine(c, audio_path)
          lock.synchronize { results[c] = result }
          elapsed = (Time.now - start).round(2)
          log("Engine '#{c}' completed in #{elapsed}s")
        rescue => e
          # skippable: one engine down in comparison mode; the others carry the run.
          lock.synchronize { errors[c] = "#{e.class}: #{e.message}" }
          log_warning("Engine '#{c}' failed: #{e.class}: #{e.message}")
        end
      end

      threads.each(&:join)

      # Use configured primary, fall back to first successful engine
      primary_code = @engine_codes.first
      primary_result = results[primary_code]

      unless primary_result
        fallback_code = @engine_codes.find { |c| results[c] }
        raise "All engines failed: #{errors}" unless fallback_code
        log("Primary engine '#{primary_code}' failed, falling back to '#{fallback_code}'")
        primary_code = fallback_code
        primary_result = results[fallback_code]
      end

      comparison = {
        primary: primary_result,
        all: results,
        errors: errors,
        reconciled: nil,
        models: @models.dup
      }

      # Reconcile if 2+ sources available (engines + optional captions)
      texts = results.transform_values { |r| r[:text] }
      texts["captions"] = captions if captions

      if texts.size >= 2
        begin
          comparison[:reconciled] = build_reconciler.reconcile(texts, context: context)
        rescue => e
          # skippable: the caller raises when no reconciled text results.
          log_warning("Reconciliation failed (non-fatal): #{e.class}: #{e.message}")
        end
      end

      comparison
    end

    def run_engine(code, audio_path)
      held = @precomputed[code]
      unless held
        engine = build_engine(code)
        note_model(code, engine.model)
        return engine.transcribe(audio_path)
      end

      log("Engine '#{code}': using the transcript already held, no second request")
      note_model(code, held_model(code))
      held
    end

    def note_model(code, model)
      @models_lock.synchronize { @models[code] = model }
    end

    # A held result needs no request; its engine is built only to name the
    # model, and a build that fails (no key) leaves the model unnamed.
    def held_model(code)
      build_engine(code).model
    rescue => e # skippable: the held text stands; the record names no model
      log("Engine '#{code}': model id unknown (#{e.class})")
      nil
    end

    def run_cleanup(text, captions: nil, context: nil)
      build_reconciler.cleanup(text, captions: captions, context: context)
    rescue => e
      # skippable: the raw engine transcript stands in for the cleaned one.
      log_warning("Cleanup failed (non-fatal): #{e.class}: #{e.message}")
      nil
    end

    def build_reconciler
      TranscriptMerger.new(language: @target_language || @language, logger: @logger)
    end

    def build_engine(code)
      klass = REGISTRY[code]
      raise "Unknown transcription engine: #{code}" unless klass

      klass.new(language: @language, logger: @logger, key_terms: @key_terms)
    end
  end
end
