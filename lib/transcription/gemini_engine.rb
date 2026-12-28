# frozen_string_literal: true

require "base64"
require "httparty"
require "json"
require_relative "base_engine"

module Transcription
  # Google's Gemini Transcribe (P35-1) through the Interactions API: one
  # request with the audio inline as base64, or, above INLINE_MAX_BYTES,
  # the audio uploaded through the Files API first and passed by uri (the
  # upload is deleted afterwards). Plain text only: no segments, no words.
  class GeminiEngine < BaseEngine
    API_BASE = "https://generativelanguage.googleapis.com"
    ENDPOINT = "#{API_BASE}/v1beta/interactions"
    UPLOAD_ENDPOINT = "#{API_BASE}/upload/v1beta/files"
    # An inline request is capped at 20 MB including the base64 growth
    # (4/3): 14 MB of audio is 18.7 MB encoded, leaving room for the JSON.
    INLINE_MAX_BYTES = 14_000_000
    # The vendor's language list has es-419, not es-ES; any language not
    # listed here is sent without language_codes (auto-detect).
    LANGUAGE_CODES = {"sl" => "sl-SI", "pl" => "pl-PL", "it" => "it-IT", "es" => "es-419"}.freeze
    MIME_TYPES = {".mp3" => "audio/mp3", ".wav" => "audio/wav", ".m4a" => "audio/mp4", ".aac" => "audio/aac",
                  ".ogg" => "audio/ogg", ".flac" => "audio/flac", ".aiff" => "audio/aiff"}.freeze

    def initialize(**)
      super
      @api_key = ENV.fetch("GEMINI_API_KEY") { raise "GEMINI_API_KEY not set" }
      @model = ENV.fetch("GEMINI_TRANSCRIBE_MODEL", "gemini-transcribe-1")
    end

    def engine_name
      "gemi"
    end

    def transcribe(audio_path)
      validate_audio!(audio_path)
      log_transcription_start(audio_path)

      uploaded = upload(audio_path) if File.size(audio_path) > inline_max_bytes
      with_engine_retries do
        start = Time.now
        body = request_transcription(audio_path, uploaded: uploaded)
        transcript = text_of(body)
        elapsed = (Time.now - start).round(2)
        raise ApiError.new("Gemini transcription returned no text", status: 200) if transcript.empty?

        log("Transcription complete in #{elapsed}s (#{transcript.length} chars#{", uploaded" if uploaded})")
        {text: transcript, speech_start: 0.0, speech_end: 0.0, segments: []}
      end
    ensure
      delete_upload(uploaded) if uploaded
    end

    private

    def inline_max_bytes = INLINE_MAX_BYTES

    # One transcription request: the parsed response body. Also the fixture
    # recorder's path to the exact body this engine parses.
    # uploaded: a Files API file ({ "uri", "mimeType" }) or nil for inline audio.
    def request_transcription(audio_path, uploaded: nil)
      response = HTTParty.post(
        ENDPOINT,
        headers: headers.merge("Content-Type" => "application/json"),
        body: JSON.generate(request_body(audio_path, uploaded)),
        timeout: TIMEOUT
      )
      raise api_error("Gemini API error", response) unless response.success?

      JSON.parse(response.body)
    end

    def request_body(audio_path, uploaded)
      audio = if uploaded
        {type: "audio", uri: uploaded["uri"], mime_type: mime_type(audio_path)}
      else
        {type: "audio", data: Base64.strict_encode64(File.binread(audio_path)), mime_type: mime_type(audio_path)}
      end
      codes = LANGUAGE_CODES[@language.to_s]
      # Key terms (@key_terms) are not sent: with a multi-word name in
      # custom_vocabulary the model left spoken sentences out of a story
      # and corrected no name (measured on a stored episode, P35-3).
      config = codes ? {language_codes: [codes]} : {}
      {model: @model, input: [audio], generation_config: {transcription_config: config}}
    end

    # The text parts of the model output steps, joined.
    def text_of(body)
      return body["output_text"].to_s.strip if body["output_text"].is_a?(String)

      Array(body["steps"]).flat_map { |s| Array(s["content"]) }
        .filter_map { |c| c["text"] if c.is_a?(Hash) && c["text"].is_a?(String) }
        .join(" ").strip
    end

    # Files API resumable upload, both legs in one go: a start request
    # (metadata) answered with an upload URL, then the bytes with
    # "upload, finalize". Returns the file resource ({ "name", "uri", ... }).
    def upload(audio_path)
      size = File.size(audio_path)
      log("File over the inline limit (#{(size / 1_000_000.0).round(1)} MB > #{inline_max_bytes / 1_000_000} MB), uploading")
      with_engine_retries do
        start = HTTParty.post(
          UPLOAD_ENDPOINT,
          headers: headers.merge(
            "X-Goog-Upload-Protocol" => "resumable",
            "X-Goog-Upload-Command" => "start",
            "X-Goog-Upload-Header-Content-Length" => size.to_s,
            "X-Goog-Upload-Header-Content-Type" => mime_type(audio_path),
            "Content-Type" => "application/json"
          ),
          body: JSON.generate({file: {display_name: File.basename(audio_path)}}),
          timeout: TIMEOUT
        )
        raise api_error("Gemini Files API error", start) unless start.success?

        upload_url = start.headers && start.headers["x-goog-upload-url"]
        raise ApiError.new("Gemini Files API error: no upload URL", status: start.code) if upload_url.to_s.empty?

        done = HTTParty.post(
          upload_url,
          headers: headers.merge("Content-Length" => size.to_s, "X-Goog-Upload-Offset" => "0",
            "X-Goog-Upload-Command" => "upload, finalize"),
          body: File.binread(audio_path),
          timeout: TIMEOUT
        )
        raise api_error("Gemini Files API error", done) unless done.success?

        file = JSON.parse(done.body)["file"]
        raise ApiError.new("Gemini Files API error: no file uri", status: done.code) unless file.is_a?(Hash) && file["uri"]

        log("Uploaded #{file["name"]} (state: #{file["state"] || "unknown"})")
        file
      end
    end

    # The upload expires on its own after 48 h; deleting it at once is
    # housekeeping, so a failure is only a warning.
    def delete_upload(file)
      response = HTTParty.delete("#{API_BASE}/v1beta/#{file["name"]}", headers: headers, timeout: 60)
      log_warning("Gemini upload not deleted (HTTP #{response.code})") unless response.success?
    rescue => e # skippable: the transcript stands; the file expires after 48 h
      log_warning("Gemini upload not deleted: #{e.class}")
    end

    def headers
      {"x-goog-api-key" => @api_key}
    end

    def mime_type(audio_path)
      MIME_TYPES.fetch(File.extname(audio_path).downcase, "audio/mp3")
    end
  end
end
