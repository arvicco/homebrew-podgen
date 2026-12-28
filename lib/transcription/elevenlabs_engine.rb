# frozen_string_literal: true

require "httparty"
require "json"
require_relative "base_engine"
require_relative "../timestamp_persister"
require_relative "spoken_lines"

module Transcription
  class ElevenlabsEngine < BaseEngine
    ENDPOINT = "https://api.elevenlabs.io/v1/speech-to-text"

    # Scribe's documented `keyterms` limits (P35-3): at most 1000 terms, 50
    # characters and 5 words each, none of < > { } [ ] \. A term outside
    # them is dropped, never sent (the API refuses the whole request).
    KEYTERMS_MAX = 1000
    KEYTERM_MAX_CHARS = 50
    KEYTERM_MAX_WORDS = 5
    KEYTERM_FORBIDDEN = /[<>{}\[\]\\]/

    def initialize(language: "sl", logger: nil, key_terms: [])
      super
      @api_key = ENV.fetch("ELEVENLABS_API_KEY") { raise "ELEVENLABS_API_KEY not set" }
      @model = ENV.fetch("ELEVENLABS_SCRIBE_MODEL", "scribe_v3")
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

        { text: transcript, speech_start: speech_start, speech_end: speech_end, segments: segments,
          words: spoken_words(result["words"] || []) }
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
        segments: segments, words: spoken_words(part) }
    end

    # The spoken-word tokens as { word:, start:, end: }, the shape of the
    # groq result's words that the outro trim matches against (P35-2);
    # spacing and audio-event tokens, and a word without timings, are left out.
    def self.spoken_words(tokens)
      tokens.filter_map do |token|
        start = Float(token["start"], exception: false)
        stop = Float(token["end"], exception: false)
        next unless token["type"].to_s == "word" && start && stop

        { word: token["text"].to_s, start: start, end: stop }
      end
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
      add_keyterms(body)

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

    # Scribe reads a list as the same field name repeated (`keyterms`, no
    # brackets: it ignores `keyterms[]`), and HTTParty brackets an Array
    # value. So each term gets its own key, an unfrozen "keyterms" in a
    # hash compared by identity. No term within the limits: body unchanged.
    def add_keyterms(body)
      terms = @key_terms.select { valid_keyterm?(it) }.first(KEYTERMS_MAX)
      return body if terms.empty?

      body.compare_by_identity
      terms.each { body[+"keyterms"] = it }
      body
    end

    def valid_keyterm?(term)
      words = term.to_s.split
      !words.empty? && words.size <= KEYTERM_MAX_WORDS && term.length <= KEYTERM_MAX_CHARS &&
        !term.match?(KEYTERM_FORBIDDEN)
    end

    def spoken_words(tokens) = self.class.spoken_words(tokens)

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
