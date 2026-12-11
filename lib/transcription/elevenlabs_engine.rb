# frozen_string_literal: true

require "httparty"
require "json"
require_relative "base_engine"
require_relative "../timestamp_persister"
require_relative "spoken_lines"

module Transcription
  class ElevenlabsEngine < BaseEngine
    ENDPOINT = "https://api.elevenlabs.io/v1/speech-to-text"

    def initialize(language: "sl", logger: nil)
      super
      @api_key = ENV.fetch("ELEVENLABS_API_KEY") { raise "ELEVENLABS_API_KEY not set" }
      @model = ENV.fetch("ELEVENLABS_SCRIBE_MODEL", "scribe_v2")
    end

    def engine_name
      "elab"
    end

    def transcribe(audio_path)
      validate_audio!(audio_path)
      log_transcription_start(audio_path)

      with_engine_retries do
        start = Time.now
        result = request_words(audio_path)
        elapsed = (Time.now - start).round(2)

        transcript = result["text"] || ""
        segments = build_segments_from_words(result["words"] || [])
        speech_start, speech_end = speech_boundaries(segments)

        log("Transcription complete in #{elapsed}s (#{transcript.length} chars, #{segments.length} segments)")

        { text: transcript, speech_start: speech_start, speech_end: speech_end, segments: segments }
      end
    end

    # Lines for story-boundary marking (P26-1): one request, the word
    # timestamps turned into sentence lines timed by spoken words only,
    # plus the audio events as non-speech spans (see SpokenLines).
    # Returns { text:, lines: [{ index:, text:, start:, end: }],
    # events: [{ text:, start:, end: }], words: the response's own tokens
    # (for .result_from_words) }. #transcribe is unchanged.
    def transcribe_lines(audio_path)
      validate_audio!(audio_path)
      log_transcription_start(audio_path)

      with_engine_retries do
        result = request_words(audio_path)
        built = SpokenLines.build(result["words"] || [], language: @language)
        log("Lines built: #{built[:lines].length} lines, #{built[:events].length} audio events")
        {text: result["text"] || "", words: result["words"] || [], **built}
      end
    end

    # The #transcribe result for the part from..to (seconds) of an audio
    # whose word tokens are already known (P28-6): the tokens lying in that
    # part, timed from its start. A cut of the audio made at from..to is
    # then not sent to the API a second time. nil when no token lies there.
    def self.result_from_words(words, from:, to:, language:)
      part = words.filter_map do |token|
        start = Float(token["start"])
        stop = Float(token["end"])
        next unless ((start + stop) / 2).between?(from, to)

        token.merge("start" => [start - from, 0.0].max.round(3), "end" => [stop, to].min.-(from).round(3))
      end
      return nil if part.none? { it["type"] != "spacing" }

      segments = TimestampPersister.build_segments_from_words(part, language: language).map { it.merge(QUALITY_DEFAULTS) }
      { text: part.map { it["text"] }.join.strip, speech_start: segments.first[:start], speech_end: segments.last[:end],
        segments: segments }
    end

    private

    # One Scribe request: the parsed response body (word timestamps). Also
    # the fixture recorder's path to the exact body this engine parses (P18-6).
    def request_words(audio_path)
      audio_file = File.open(audio_path, "rb")
      body = {
        file: audio_file,
        model_id: @model,
        language_code: @language,
        timestamps_granularity: "word"
      }

      response = begin
        HTTParty.post(
          ENDPOINT,
          headers: { "xi-api-key" => @api_key },
          multipart: true,
          body: body,
          timeout: TIMEOUT
        )
      ensure
        audio_file.close
      end

      unless response.success?
        raise api_error("ElevenLabs Scribe API error", response)
      end

      JSON.parse(response.body)
    end

    # Engine segment contract: start/end/text plus the whisper-style quality
    # fields every engine returns (see BaseEngine#parse_segments). Scribe has
    # no such scores, so they default to 0.0.
    QUALITY_DEFAULTS = { no_speech_prob: 0.0, compression_ratio: 0.0, avg_logprob: 0.0 }.freeze

    # Aggregates word-level timestamps into sentence-level segments via the
    # shared TimestampPersister builder (P4-3), then adds QUALITY_DEFAULTS.
    def build_segments_from_words(words)
      TimestampPersister.build_segments_from_words(words, language: @language).map { |seg| seg.merge(QUALITY_DEFAULTS) }
    end
  end
end
