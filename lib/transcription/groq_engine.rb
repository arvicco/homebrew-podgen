# frozen_string_literal: true

require "httparty"
require "json"
require "open3"
require "securerandom"
require "tmpdir"
require_relative "base_engine"
require_relative "../audio_assembler"

module Transcription
  class GroqEngine < BaseEngine
    ENDPOINT = "https://api.groq.com/openai/v1/audio/transcriptions"
    MAX_FILE_SIZE = 25 * 1024 * 1024 # 25 MB
    TARGET_SIZE_MB = 24.0 # leave 1 MB headroom

    # key_terms are accepted and not sent: Groq's Whisper has no key-term
    # field (P35-3).
    def initialize(language: "sl", logger: nil, key_terms: [])
      super
      @api_key = ENV.fetch("GROQ_API_KEY") { raise "GROQ_API_KEY not set" }
      @model = ENV.fetch("GROQ_WHISPER_MODEL", "whisper-large-v3")
      @downsampled_path = nil
    end

    def engine_name
      "groq"
    end

    def transcribe(audio_path)
      validate_audio!(audio_path)

      file_size = File.size(audio_path)
      if file_size > MAX_FILE_SIZE
        size_mb = (file_size / (1024.0 * 1024)).round(2)
        audio_path = downsample(audio_path, size_mb)
      end

      log_transcription_start(audio_path)

      with_engine_retries do
        start = Time.now

        audio_file = File.open(audio_path, "rb")
        body = {
          file: audio_file,
          model: @model,
          language: @language,
          response_format: "verbose_json",
          "timestamp_granularities[]" => "word"
        }

        response = begin
          HTTParty.post(
            ENDPOINT,
            headers: { "Authorization" => "Bearer #{@api_key}" },
            multipart: true,
            body: body,
            timeout: TIMEOUT
          )
        ensure
          audio_file.close
        end

        elapsed = (Time.now - start).round(2)

        unless response.success?
          raise api_error("Groq API error", response)
        end

        result = JSON.parse(response.body)
        transcript = result["text"] || ""
        duration = result["duration"]&.round(1)
        parsed_segments = parse_segments(result["segments"])

        words = (result["words"] || []).map do |w|
          { word: w["word"].to_s, start: w["start"].to_f, end: w["end"].to_f }
        end

        speech_start, speech_end = speech_boundaries(parsed_segments, duration: duration)

        # Only word granularity is requested, so the API normally sends no segments.
        segment_note = parsed_segments.empty? ? "no segments (word timestamps only)" : "#{parsed_segments.length} segments"
        log("Transcription complete in #{elapsed}s (audio duration: #{duration}s, #{transcript.length} chars, #{words.length} words, #{segment_note})")
        log("Speech boundaries: #{speech_start.round(1)}s → #{speech_end.round(1)}s")

        { text: transcript, speech_start: speech_start, speech_end: speech_end, segments: parsed_segments, words: words }
      end
    ensure
      cleanup_downsample
    end

    private

    def downsample(audio_path, original_mb)
      @downsampled_path = File.join(Dir.tmpdir, "podgen_groq_ds_#{Process.pid}_#{SecureRandom.hex(4)}.mp3")

      duration = probe_duration(audio_path)
      bitrate = compute_target_bitrate(duration)
      log("File too large (#{original_mb} MB > 25 MB), downsampling to #{bitrate}k for #{duration.round(0)}s audio...")

      cmd = [
        "ffmpeg", "-y", "-i", audio_path,
        "-ac", "1", "-ar", "16000", "-b:a", "#{bitrate}k",
        @downsampled_path
      ]
      _out, err, status = Open3.capture3(*cmd)

      unless status.success?
        raise "ffmpeg downsample failed: #{err}"
      end

      ds_mb = (File.size(@downsampled_path) / (1024.0 * 1024)).round(2)
      log("Downsampled: #{original_mb} MB → #{ds_mb} MB (#{bitrate} kbps)")

      if File.size(@downsampled_path) > MAX_FILE_SIZE
        raise "Downsampled file still too large for Groq (#{ds_mb} MB > 25 MB)"
      end

      @downsampled_path
    end

    def probe_duration(audio_path)
      AudioAssembler.probe_duration(audio_path) || raise("ffprobe failed for #{audio_path}")
    end

    # Compute the highest bitrate (in kbps) that fits under TARGET_SIZE_MB.
    # Caps at 128k — higher is pointless for speech transcription.
    # Floors at 32k — below that quality degrades too much.
    def compute_target_bitrate(duration_seconds)
      target_bits = TARGET_SIZE_MB * 1024 * 1024 * 8
      bitrate = (target_bits / duration_seconds / 1000).floor
      bitrate.clamp(32, 128)
    end

    def cleanup_downsample
      return unless @downsampled_path

      File.delete(@downsampled_path) if File.exist?(@downsampled_path)
    rescue => e # skippable: a leftover temp file; the transcript is already produced
      log_warning("failed to cleanup downsample: #{e.class}: #{e.message}")
    end
  end
end
