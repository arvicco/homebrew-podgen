# frozen_string_literal: true

require "x"
require_relative "../loggable"
require_relative "../retryable"

class TwitterAgent
  include Loggable
  include Retryable

  DEFAULT_TEMPLATE = "\u{1f399} {title}\n\n{site_url}"
  MAX_RETRIES = 2

  # HTTP 402 (pay-per-use balance at zero) is deterministic: retrying only
  # burns calls, so it is raised after exactly one attempt (P3-2).
  class CreditsDepleted < StandardError; end
  CREDITS_DEPLETED = "X API credits depleted — top up in the developer console"

  # P37-5: the post may have reached X (a read timeout, a dropped
  # connection, an unreadable answer, any 5xx: X can answer 502/503/504
  # after its backend created the post). Repeating it could post twice, so
  # it is raised after one call. Only failures where X surely did not take
  # the post are retried: a 429, a refused connection, an open timeout.
  class OutcomeUnknown < StandardError; end
  RETRIED = [X::TooManyRequests, X::NetworkError].freeze
  NOT_SENT = [Errno::ECONNREFUSED, Net::OpenTimeout].freeze

  def initialize(logger: nil, skip_auth: false)
    @logger = logger
    return if skip_auth

    @client = X::Client.new(
      api_key: ENV.fetch("TWITTER_CONSUMER_KEY") { raise "TWITTER_CONSUMER_KEY not set" },
      api_key_secret: ENV.fetch("TWITTER_CONSUMER_SECRET") { raise "TWITTER_CONSUMER_SECRET not set" },
      access_token: ENV.fetch("TWITTER_ACCESS_TOKEN") { raise "TWITTER_ACCESS_TOKEN not set" },
      access_token_secret: ENV.fetch("TWITTER_ACCESS_SECRET") { raise "TWITTER_ACCESS_SECRET not set" }
    )
  end

  def post_episode(title:, description: "", site_url: "", mp3_url: "", template: nil)
    text = expand_template(template || DEFAULT_TEMPLATE, title: title, description: description, site_url: site_url, mp3_url: mp3_url)
    log("Posting tweet (#{text.length} chars): #{text.lines.first&.strip}")

    payment_required = nil
    response = with_retries(max: MAX_RETRIES, label: "Twitter post", on: RETRIED) do
      @client.post("tweets", "{\"text\":#{text.to_json}}", headers: { "Content-Type" => "application/json" })
    rescue X::HTTPError => e
      if e.code.to_s.start_with?("5")
        raise OutcomeUnknown, "Twitter post outcome unknown (HTTP #{e.code}: #{e.message}); it may be live, not retried"
      end
      raise unless e.code.to_s == "402" # a 429 is retried; another answer is a refusal, raised as is
      payment_required = e # leave the retry loop after one call
      nil
    rescue X::NetworkError => e
      raise if NOT_SENT.any? { |klass| e.cause.is_a?(klass) }

      raise OutcomeUnknown, "Twitter post outcome unknown (#{e.message}); it may be live, not retried"
    rescue => e # fatal: the post may be live; raised typed, never repeated
      raise OutcomeUnknown, "Twitter post outcome unknown (#{e.class}: #{e.message}); it may be live, not retried"
    end
    raise CreditsDepleted, "#{CREDITS_DEPLETED} (HTTP 402: #{payment_required.message})" if payment_required

    tweet_id = response["data"]&.[]("id")
    log("Tweet posted: #{tweet_id}")
    tweet_id
  end

  def expand_template(template, title:, description:, site_url:, mp3_url:)
    text = template
      .gsub("{title}", title)
      .gsub("{description}", description.to_s)
      .gsub("{site_url}", site_url.to_s)
      .gsub("{mp3_url}", mp3_url.to_s)
      .gsub("\\n", "\n")
    # Pick whichever URL is present in the text for truncation
    url_in_text = [site_url, mp3_url].find { |u| u.to_s.length > 0 && text.include?(u.to_s) }
    truncate(text, url: url_in_text.to_s)
  end

  private

  def truncate(text, url: "")
    return text if text.length <= 280

    # URLs count as 23 chars in X's t.co wrapping
    url_display_len = url.to_s.empty? ? 0 : 23
    url_actual_len = url.to_s.length
    effective_len = text.length - url_actual_len + url_display_len
    return text if effective_len <= 280

    # Truncate non-URL portion
    max_text = 280 - url_display_len - 4 # "... " + url
    text_without_url = text.sub(url.to_s, "").strip
    truncated = "#{text_without_url[0...max_text].strip}..."
    url.to_s.empty? ? truncated : "#{truncated}\n#{url}"
  end
end
