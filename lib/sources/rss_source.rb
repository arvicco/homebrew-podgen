# frozen_string_literal: true

require "net/http"
require "rss"
require "uri"
require "set"
require "time"
require_relative "../loggable"
require_relative "../retryable"
require_relative "../cover_resolver"
require_relative "../url_cleaner"

class RSSSource
  include Loggable
  include Retryable
  MAX_RETRIES = 2
  MAX_REDIRECTS = 3
  LOOKBACK_HOURS = 48
  # Statuses that will not change on a retry (Q-105, P12-0): one attempt.
  PERMANENT_STATUSES = [404, 410].freeze

  # The feed is gone for good (404/410); +status+ is the HTTP code.
  class FeedGone < StandardError
    attr_reader :status, :url

    def initialize(status, url)
      @status = status
      @url = url
      super("HTTP #{status} from #{url} — the feed is gone; not retried")
    end
  end

  def initialize(feeds: [], logger: nil, **_options)
    @feeds = feeds
    @logger = logger
  end

  # Returns: [{ topic: String, findings: [{ title:, url:, summary: }] }]
  # RSS items are matched to user topics by keyword overlap;
  # unmatched items go under a fallback topic.
  def research(topics, exclude_urls: Set.new)
    findings = []

    @feeds.each do |feed_entry|
      feed_url = feed_entry.is_a?(Hash) ? feed_entry[:url] : feed_entry
      tag = feed_entry.is_a?(Hash) ? feed_entry[:tag] : nil
      items = fetch_feed(feed_url, tag: tag)
      items.each do |item|
        next if exclude_urls.include?(item[:url])
        findings << item
      end
    end

    # Deduplicate by URL within RSS results
    seen = Set.new
    findings.select! do |f|
      next false if seen.include?(f[:url])
      seen.add(f[:url])
      true
    end

    log("RSS total: #{findings.length} items from #{@feeds.length} feed(s)")

    return [] if findings.empty?

    distribute_by_topic(topics, findings)
  end

  # Fetches episode metadata with audio enclosures from configured feeds.
  # Returns: [{ title:, description:, audio_url:, pub_date:, link:, feed_url: }]
  # (feed_url: the configured entry's URL). Sorted newest-first. Excludes URLs in exclude_urls set.
  def fetch_episodes(exclude_urls: Set.new)
    episodes = []
    # Compared cleaned on both sides: tracking parameters on an enclosure
    # never defeat an exclusion (Q-119); the episode keeps its raw URL.
    excluded = exclude_urls.map { |u| UrlCleaner.clean(u) }.to_set

    @feeds.each do |feed_entry|
      # Support both plain URL strings and hashes with options
      feed_url, feed_opts = if feed_entry.is_a?(Hash)
        [feed_entry[:url], feed_entry]
      else
        [feed_entry, {}]
      end

      items = fetch_feed_episodes(feed_url, tag: feed_opts[:tag])
      items.each do |item|
        next if excluded.include?(UrlCleaner.clean(item[:audio_url]))
        item[:feed_url] = feed_url # the entry the episode came from (story-trim anchors, P26-4)
        item[:skip] = feed_opts[:skip] if feed_opts[:skip]
        item[:cut] = feed_opts[:cut] if feed_opts[:cut]
        item[:autotrim] = feed_opts[:autotrim] if feed_opts[:autotrim]
        item[:base_image] = feed_opts[:base_image] if feed_opts[:base_image]
        item[:image] = feed_opts[:image] if feed_opts[:image]
        CoverResolver::OVERLAY_KEYS.each do |k|
          item[k] = feed_opts[k] if feed_opts.key?(k)
        end
        episodes << item
      end
    end

    # Deduplicate by audio URL
    seen = Set.new
    episodes.select! do |ep|
      next false if seen.include?(ep[:audio_url])
      seen.add(ep[:audio_url])
      true
    end

    # Sort newest-first
    episodes.sort_by { |ep| ep[:pub_date] || Time.at(0) }.reverse
  end

  private

  # Distribute RSS items across user topics by keyword matching.
  # Items that don't match any topic go under a fallback bucket.
  def distribute_by_topic(topics, findings)
    keyword_map = topics.map { |t| [t, topic_keywords(t)] }
    buckets = {}

    findings.each do |item|
      text = "#{item[:title]} #{item[:summary]}".downcase
      matched_topic = keyword_map.find { |_topic, keywords|
        keywords.any? { |kw| keyword_in?(text, kw) }
      }&.first

      bucket_name = matched_topic || "Other recent headlines (RSS)"
      buckets[bucket_name] ||= []
      buckets[bucket_name] << item
    end

    buckets.map { |topic, items| { topic: topic, findings: items } }
  end

  # Tokenize a topic string into significant lowercase keywords: words of
  # 3+ chars (any script) plus all-caps two-letter acronyms ("AI", "EU").
  def topic_keywords(topic)
    topic.scan(/[[:alnum:]]+/)
      .select { |w| w.length >= 3 || w.match?(/\A[[:upper:]]{2}\z/) }
      .map(&:downcase)
  end

  # Substring match for 3+ char keywords; whole-word match for the short
  # acronyms, so "ai" never matches inside "rain".
  def keyword_in?(text, keyword)
    return text.include?(keyword) if keyword.length >= 3

    text.match?(/(?<![[:alnum:]])#{Regexp.escape(keyword)}(?![[:alnum:]])/)
  end

  def fetch_feed(feed_url, tag: nil)
    fetch_parsed(feed_url, tag: tag) { |body| parse_feed(body) }
  end

  # Shared by fetch_feed (research) and fetch_feed_episodes: logs the fetch,
  # retries transient failures, and turns any failure into a counted
  # warning and [].
  def fetch_parsed(feed_url, tag:, what: "")
    log("Fetching RSS#{tag ? " '#{tag}'" : ""}#{what}: #{feed_url}")
    gone = nil
    items = with_retries(max: MAX_RETRIES, label: "RSS") do
      yield http_get_with_redirects(feed_url)
    rescue FeedGone => e
      gone = e # permanent: leave the retry loop after one attempt
    end
    raise gone if gone

    items
  rescue => e # skippable: one feed down; the other feeds still serve research/episodes
    log_warning("Failed to fetch#{tag ? " '#{tag}'" : ""} #{feed_url}: #{e.class}: #{e.message}")
    []
  end

  def http_get_with_redirects(url, redirects_left = MAX_REDIRECTS)
    uri = URI.parse(url)
    response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https", open_timeout: 10, read_timeout: 15) do |http|
      http.get(uri.request_uri, { "User-Agent" => "PodcastAgent/1.0" })
    end

    case response
    when Net::HTTPSuccess
      response.body
    when Net::HTTPRedirection
      raise "Too many redirects for #{url}" if redirects_left <= 0
      location = response["location"]
      # Handle relative redirects
      location = URI.join(url, location).to_s unless location.start_with?("http")
      log("Following redirect → #{location}")
      http_get_with_redirects(location, redirects_left - 1)
    else
      raise FeedGone.new(response.code.to_i, url) if PERMANENT_STATUSES.include?(response.code.to_i)
      raise "HTTP #{response.code} from #{url}"
    end
  end

  def parse_feed(xml)
    cutoff = Time.now - (LOOKBACK_HOURS * 3600)
    feed = RSS::Parser.parse(xml, false)
    return [] unless feed
    return parse_atom_entries(feed, cutoff) if feed.is_a?(RSS::Atom::Feed)

    feed.items.filter_map do |item|
      pub_date = item.respond_to?(:pubDate) ? item.pubDate : nil
      pub_date ||= item.respond_to?(:dc_date) ? item.dc_date : nil

      # Skip items older than lookback window (allow items without dates)
      if pub_date
        pub_time = pub_date.is_a?(Time) ? pub_date : Time.parse(pub_date.to_s)
        next if pub_time < cutoff
      end

      title = item.title.to_s.strip
      link = item.link.to_s.strip
      next if title.empty? || link.empty?

      summary = strip_html(item.description.to_s).strip
      summary = summary[0, 500] if summary.length > 500

      { title: title, url: link, summary: summary }
    end
  rescue RSS::Error, RSS::NotWellFormedError => e
    log_warning("RSS parse error: #{e.message}")
    []
  end

  # Atom entries (Q-134): element objects stringify as markup, so read
  # title.content, the alternate link's href, summary or content, updated.
  def parse_atom_entries(feed, cutoff)
    feed.entries.filter_map do |entry|
      updated = entry.updated&.content || entry.published&.content
      next if updated && updated < cutoff

      title = entry.title&.content.to_s.strip
      alternate = entry.links.find { |l| l.rel.nil? || l.rel == "alternate" }
      link = alternate&.href.to_s.strip
      next if title.empty? || link.empty?

      body = entry.summary&.content || entry.content&.content
      summary = strip_html(body.to_s).strip
      summary = summary[0, 500] if summary.length > 500

      { title: title, url: link, summary: summary }
    end
  end

  # Atom episodes (Q-159 (3)): the audio is a rel="enclosure" link; the
  # same element reading as parse_atom_entries, no lookback cutoff.
  def parse_atom_episodes(feed)
    feed.entries.filter_map do |entry|
      enclosure = entry.links.find { |l| l.rel == "enclosure" && l.type.to_s.start_with?("audio") && l.href }
      next unless enclosure

      title = entry.title&.content.to_s.strip
      next if title.empty?

      alternate = entry.links.find { |l| l.rel.nil? || l.rel == "alternate" }
      body = entry.summary&.content || entry.content&.content
      file_size = enclosure.length.to_i

      ep = {
        title: title,
        description: strip_html(body.to_s).strip,
        audio_url: enclosure.href.to_s.strip,
        pub_date: entry.published&.content || entry.updated&.content,
        link: alternate&.href.to_s.strip
      }
      ep[:content_type] = enclosure.type.to_s.strip
      ep[:file_size] = file_size if file_size > 0
      ep
    end
  end

  def strip_html(html)
    html.gsub(/<[^>]+>/, " ").gsub(/\s+/, " ").strip
  end

  def fetch_feed_episodes(feed_url, tag: nil)
    fetch_parsed(feed_url, tag: tag, what: " episodes") { |body| parse_feed_episodes(body) }
  end

  def parse_feed_episodes(xml)
    feed = RSS::Parser.parse(xml, false)
    return [] unless feed
    return parse_atom_episodes(feed) if feed.is_a?(RSS::Atom::Feed)

    feed.items.filter_map do |item|
      # Only include items with audio enclosures
      enclosure = item.respond_to?(:enclosure) ? item.enclosure : nil
      next unless enclosure
      next unless enclosure.respond_to?(:url) && enclosure.url
      next unless enclosure.respond_to?(:type) && enclosure.type.to_s.start_with?("audio")

      pub_date = item.respond_to?(:pubDate) ? item.pubDate : nil
      pub_date ||= item.respond_to?(:dc_date) ? item.dc_date : nil
      pub_time = if pub_date
        pub_date.is_a?(Time) ? pub_date : Time.parse(pub_date.to_s)
      end

      title = item.title.to_s.strip
      next if title.empty?

      description = strip_html(item.description.to_s).strip
      link = item.link.to_s.strip

      image_url = item.respond_to?(:itunes_image) && item.itunes_image ? item.itunes_image.href.to_s.strip : nil

      duration = item.respond_to?(:itunes_duration) ? item.itunes_duration&.content.to_s.strip : nil
      file_size = enclosure.respond_to?(:length) ? enclosure.length.to_i : nil

      ep = {
        title: title,
        description: description,
        audio_url: enclosure.url.to_s.strip,
        pub_date: pub_time,
        link: link
      }
      content_type = enclosure.type.to_s.strip
      ep[:content_type] = content_type unless content_type.empty?
      ep[:duration] = duration if duration && !duration.empty?
      ep[:file_size] = file_size if file_size && file_size > 0
      ep[:image_url] = image_url if image_url && !image_url.empty?

      # Podcasting 2.0 transcript tag
      if item.respond_to?(:podcast_transcript) && item.podcast_transcript
        ep[:transcript_url] = item.podcast_transcript.url.to_s.strip rescue nil # skippable: silent fallback — nil for a malformed tag
        ep[:transcript_type] = item.podcast_transcript.type.to_s.strip rescue nil # skippable: silent fallback — nil for a malformed tag
      end

      # content:encoded (may contain full transcript text)
      if item.respond_to?(:content_encoded) && item.content_encoded
        ep[:content_encoded] = item.content_encoded.to_s
      end

      ep
    end
  rescue RSS::Error, RSS::NotWellFormedError => e
    log_warning("RSS parse error: #{e.message}")
    []
  end
end
