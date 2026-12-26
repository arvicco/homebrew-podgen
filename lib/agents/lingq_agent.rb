# frozen_string_literal: true

require "httparty"
require "json"
require_relative "../loggable"
require_relative "../retryable"
require_relative "../http_retryable"

class LingQAgent
  include Loggable
  include Retryable
  include HttpRetryable

  BASE_URL = "https://www.lingq.com/api"
  MAX_RETRIES = 3

  # HTTP 400 "A lesson with the same URL already exists": the lesson is on
  # LingQ already (Q-81). Same message as the plain failure; lesson_id is
  # the existing lesson, parsed from the editor URL in the response body;
  # title is that lesson's title from the same body (nil when absent).
  # The URL may belong to another episode (a reused basename), so callers
  # record lesson_id only when same_title? holds.
  class LessonExists < RuntimeError
    attr_reader :lesson_id, :title

    def initialize(message, lesson_id:, title: nil)
      super(message)
      @lesson_id = lesson_id
      @title = title
    end

    # Normalised comparison (strip/downcase); no title in the body is no match.
    def same_title?(other)
      return false if title.nil? || other.nil?

      title.strip.downcase == other.to_s.strip.downcase
    end

    # The refusal for a lesson that is not this episode's, naming both titles.
    def mismatch_message(episode_title)
      held = title ? "\"#{title}\"" : "(no title in the answer)"
      "LingQ already holds lesson #{lesson_id} #{held} for this URL; " \
        "this episode is \"#{episode_title}\", not recorded"
    end
  end

  def initialize(logger: nil, api_key: nil)
    @logger = logger
    @api_key = api_key || ENV.fetch("LINGQ_API_KEY") { raise "LINGQ_API_KEY not set (use ## LingQ token: or LINGQ_API_KEY env var)" }
  end

  # Upload a lesson to LingQ.
  # Required: title, text, audio_path, language (ISO-639-1 code)
  # Optional: collection, level, tags, image_path, accent, status, description, original_url
  def upload(title:, text:, audio_path:, language:, collection: nil, level: nil,
             tags: nil, image_path: nil, accent: nil, status: nil, description: nil, original_url: nil)
    start = Time.now
    log("Uploading lesson: \"#{title}\" (language: #{language})")

    formatted_text = format_text(text)

    body = {
      title: title,
      text: formatted_text,
      status: status || "private"
    }
    body[:collection] = collection if collection
    body[:level] = level.to_s if level
    body[:accent] = accent if accent
    body[:description] = description if description
    body[:originalUrl] = original_url if original_url

    # Build multipart form
    body[:audio] = File.open(audio_path, "rb")
    body[:image] = File.open(image_path, "rb") if image_path && File.exist?(image_path)

    url = "#{BASE_URL}/v3/#{language}/lessons/"
    lesson_id = post_with_retry(url, body)

    elapsed = (Time.now - start).round(2)
    log("Lesson created: ID #{lesson_id} (#{elapsed}s)")

    # Set tags via PATCH (multipart form sends tags[] which LingQ ignores)
    patch_tags(language, lesson_id, tags) if tags&.any?

    # Trigger timestamp generation (non-fatal)
    generate_timestamps(language, lesson_id)

    lesson_id
  ensure
    body[:audio]&.close if body.is_a?(Hash) && body[:audio].respond_to?(:close)
    body[:image]&.close if body.is_a?(Hash) && body[:image].respond_to?(:close)
  end

  private

  def format_text(text)
    text.gsub(/\*\*([^*]+)\*\*/, '\1').split("\n").reject(&:empty?).join("\n")
  end

  def post_with_retry(url, body)
    with_retries(max: MAX_RETRIES, on: HTTP_EXCEPTIONS) do
      response = HTTParty.post(
        url,
        headers: { "Authorization" => "Token #{@api_key}" },
        body: body,
        timeout: 120
      )

      case response.code
      when 201
        parsed = JSON.parse(response.body)
        parsed["id"]
      when *RETRIABLE_CODES
        raise RetriableError, "HTTP #{response.code}: #{parse_error(response)}"
      else
        message = "LingQ upload failed: HTTP #{response.code}: #{parse_error(response)}"
        existing = response.code == 400 && existing_lesson(response.body)
        raise LessonExists.new(message, **existing) if existing
        raise message
      end
    end
  end

  # The lesson LingQ already holds for this originalUrl, from a 400 body
  # like {"originalUrl": ["A lesson with the same URL already exists",
  # "<title>", ".../web/editor/<id>"]}: {lesson_id:, title:} (title nil
  # when the body carries none); nil for any other body.
  def existing_lesson(body)
    parsed = JSON.parse(body.to_s)
    errors = parsed["originalUrl"] if parsed.is_a?(Hash)
    return nil unless errors.is_a?(Array) && errors.any? { |e| e.to_s.include?("already exists") }

    editor = %r{/editor/(\d+)/?\z}
    id = errors.filter_map { |e| e.to_s[editor, 1] }.first or return nil

    title = errors.map(&:to_s).find { |e| !e.include?("already exists") && !e.match?(editor) && !e.strip.empty? }
    {lesson_id: Integer(id), title: title}
  rescue JSON::ParserError
    nil
  end

  def patch_tags(language, lesson_id, tags)
    url = "#{BASE_URL}/v3/#{language}/lessons/#{lesson_id}/"
    with_retries(max: MAX_RETRIES, on: HTTP_EXCEPTIONS) do
      response = HTTParty.patch(
        url,
        headers: {
          "Authorization" => "Token #{@api_key}",
          "Content-Type" => "application/json"
        },
        body: { tags: tags }.to_json,
        timeout: 30
      )

      case response.code
      when 200..299
        log("Tags set: #{tags.join(', ')}")
      when *RETRIABLE_CODES
        raise RetriableError, "HTTP #{response.code}: #{parse_error(response)}"
      else
        log_warning("setting tags returned HTTP #{response.code}: #{parse_error(response)} (non-fatal)")
      end
    end
  rescue => e # skippable: the lesson is already uploaded; tags are enrichment
    log_warning("setting tags failed: #{e.class}: #{e.message} (non-fatal)")
  end

  def generate_timestamps(language, lesson_id)
    url = "#{BASE_URL}/v3/#{language}/lessons/#{lesson_id}/timestamps/"
    log("Requesting timestamp generation for lesson #{lesson_id}")

    with_retries(max: MAX_RETRIES, on: HTTP_EXCEPTIONS) do
      response = HTTParty.post(
        url,
        headers: {
          "Authorization" => "Token #{@api_key}",
          "Content-Type" => "application/json"
        },
        body: "[]",
        timeout: 30
      )

      case response.code
      when 200..299
        log("Timestamp generation triggered")
      when *RETRIABLE_CODES
        raise RetriableError, "HTTP #{response.code}: #{parse_error(response)}"
      else
        log_warning("timestamp generation returned HTTP #{response.code}: #{parse_error(response)} (non-fatal)")
      end
    end
  rescue => e # skippable: the lesson is already uploaded; timestamps are enrichment
    log_warning("timestamp generation failed: #{e.class}: #{e.message} (non-fatal)")
  end

end
