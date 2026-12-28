# frozen_string_literal: true

require "httparty"
require "json"
require_relative "base_engine"

module Transcription
  class OpenaiEngine < BaseEngine
    # Models that support verbose_json with segments/timestamps.
    # gpt-4o-transcribe family only supports json/text — no segments.
    VERBOSE_MODELS = %w[whisper-1].freeze
    # gpt-transcribe takes the language as an array (`languages[]`) and
    # rejects `language`; the older models take `language` (P34-2).
    LANGUAGES_ARRAY_MODEL = "gpt-transcribe"

    def initialize(language: "sl", logger: nil, key_terms: [])
      super
      @api_key = ENV.fetch("OPENAI_API_KEY") { raise "OPENAI_API_KEY not set" }
      @model = ENV.fetch("WHISPER_MODEL", "gpt-transcribe")
    end

    def engine_name
      "open"
    end

    def transcribe(audio_path)
      validate_audio!(audio_path)
      log_transcription_start(audio_path)

      with_engine_retries do
        start = Time.now

        verbose = VERBOSE_MODELS.include?(@model)
        result = request_transcription(audio_path, verbose)
        elapsed = (Time.now - start).round(2)
        transcript = result["text"]

        if verbose
          parse_verbose_result(result, transcript, elapsed)
        else
          log("Transcription complete in #{elapsed}s (#{transcript.length} chars)")
          { text: transcript, speech_start: 0.0, speech_end: 0.0, segments: [] }
        end
      end
    end

    private

    # One transcription request: the parsed response body. Also the fixture
    # recorder's path to the exact body this engine parses (P34-2).
    def request_transcription(audio_path, verbose)
      audio_file = File.open(audio_path, "rb")
      body = {
        file: audio_file,
        model: @model,
        response_format: verbose ? "verbose_json" : "json"
      }.merge(language_field, keywords_field)

      response = begin
        HTTParty.post(
          "https://api.openai.com/v1/audio/transcriptions",
          headers: { "Authorization" => "Bearer #{@api_key}" },
          multipart: true,
          body: body,
          timeout: TIMEOUT
        )
      ensure
        audio_file.close
      end

      unless response.success?
        raise api_error("Transcription API error", response)
      end

      JSON.parse(response.body)
    end

    def language_field
      # Any other model name (a whisper-1 or gpt-4o-*-transcribe override) keeps the `language` field.
      @model.start_with?(LANGUAGES_ARRAY_MODEL) ? { "languages[]" => @language } : { language: @language }
    end

    # The key terms as `keywords` (an array, sent as repeated `keywords[]`
    # parts) for gpt-transcribe, the one model that takes the field; the
    # older models answer 400 invalid_parameter to it. No terms, no field.
    def keywords_field
      return {} if @key_terms.empty? || !@model.start_with?(LANGUAGES_ARRAY_MODEL)

      { keywords: @key_terms }
    end

    def parse_verbose_result(result, transcript, elapsed)
      duration = result["duration"]&.round(1)
      parsed_segments = parse_segments(result["segments"])
      speech_start, speech_end = speech_boundaries(parsed_segments, duration: duration)

      log("Transcription complete in #{elapsed}s (audio duration: #{duration}s, #{transcript.length} chars, #{parsed_segments.length} segments)")
      log("Speech boundaries: #{speech_start.round(1)}s → #{speech_end.round(1)}s")

      { text: transcript, speech_start: speech_start, speech_end: speech_end, segments: parsed_segments }
    end
  end
end
