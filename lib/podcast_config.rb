# frozen_string_literal: true

require "fileutils"
require "date"
require "forwardable"
require_relative "yaml_loader"
require_relative "time_value"
require_relative "episode_filtering"
require_relative "episode_naming"
require_relative "feed_guid_record"
require_relative "guidelines_parser"
require_relative "cover_resolver"

class PodcastConfig
  extend Forwardable

  attr_reader :name, :podcast_dir, :guidelines_path, :queue_path, :links_path, :episodes_dir, :feed_path, :log_dir, :history_path, :excluded_urls_path

  def initialize(name)
    @name = name
    @root = self.class.root
    @podcast_dir = File.join(@root, "podcasts", name)
    podcast_dir = @podcast_dir

    unless Dir.exist?(podcast_dir)
      raise "Unknown podcast: #{name}. Available: #{self.class.available.join(', ')}"
    end

    @guidelines_path = File.join(podcast_dir, "guidelines.md")
    @queue_path      = File.join(podcast_dir, "queue.yml")
    @links_path      = File.join(podcast_dir, "links.yml")
    @env_path        = File.join(podcast_dir, ".env")
    @episodes_dir    = File.join(@root, "output", name, "episodes")
    @feed_path       = File.join(@root, "output", name, "feed.xml")
    @history_path    = File.join(@root, "output", name, "history.yml")
    @excluded_urls_path = File.join(@root, "output", name, "excluded_urls.yml")
    @log_dir         = File.join(@root, "logs", name)
  end

  # Load per-podcast .env overrides on top of root .env.
  # Must be called after Dotenv.load (root .env).
  def load_env!
    return unless File.exist?(@env_path)

    require "dotenv"
    Dotenv.overload(@env_path)
  end

  # Comment-stripped guidelines text (used by ScriptAgent, ValidateCommand, etc.)
  def_delegator :parser, :text, :guidelines

  # Warnings collected during guidelines parsing (e.g. misindented Audio
  # section keys that were silently dropped). Surfaced by the validator.
  def_delegator :parser, :warnings, :parser_warnings

  # --- Delegated to GuidelinesParser ---

  def_delegators :parser, :sources, :languages, :site_config, :transcription_engines,
    :lingq_config, :links_config, :youtube_config, :twitter_config

  def title
    @title ||= parser.podcast_section[:name] || parser.extract_heading("Name") || @name
  end

  def author
    @author ||= parser.podcast_section[:author] || parser.extract_heading("Author") || "Podcast Agent"
  end

  def type
    @type ||= parser.podcast_section[:type] || parser.extract_heading("Type") || "news"
  end

  PIPELINE_TYPES = %w[news language].freeze

  # nil for a known pipeline type; else the message `podgen validate`
  # reports as an error and generate refuses on — an unknown type must
  # never run the (paid) news pipeline (Q-133).
  def self.type_error(type)
    return nil if PIPELINE_TYPES.include?(type)

    "unknown type '#{type}' (known: #{PIPELINE_TYPES.join(", ")})"
  end

  def description
    @description ||= parser.podcast_section[:description]
  end

  def base_url
    @base_url ||= parser.podcast_section[:base_url]
  end

  def cover
    @cover ||= parser.image_section[:cover] || parser.podcast_section[:image]
  end

  def image
    @image ||= cover
  end

  def cover_base_image
    @cover_base_image ||= parser.image_section[:base_image] || lingq_config&.dig(:base_image)
  end

  def cover_static_image
    @cover_static_image ||= begin
      if parser.image_section[:cover]
        resolve_path(parser.image_section[:cover])
      elsif lingq_config&.dig(:image)
        lingq_config[:image] # already resolved by parser
      end
    end
  end

  def cover_options
    @cover_options ||= begin
      src = parser.image_section.any? ? parser.image_section : (lingq_config || {})
      CoverResolver::OVERLAY_KEYS.each_with_object({}) { |k, h| h[k] = src[k] if src[k] }
    end
  end

  # Returns the user-provided overrides for AutoCoverResolver settings.
  # Only keys explicitly set in ## Image are returned; the resolver merges
  # with its own defaults. Keys: auto_cover_min_bytes, auto_cover_min_score,
  # auto_cover_candidates, auto_cover_model.
  # Minimum/maximum episode length in seconds, parsed from ## Sources keys
  # min_length: / max_length: (e.g. "2:00", "9:30", "01:23:45", or "775").
  # Returns nil when not configured. Used by EpisodeSource to filter RSS
  # episodes by their itunes_duration metadata before download.
  def min_length_seconds
    return @min_length_seconds if defined?(@min_length_seconds)
    @min_length_seconds = parse_length(parser.sources["min_length"])
  end

  def max_length_seconds
    return @max_length_seconds if defined?(@max_length_seconds)
    @max_length_seconds = parse_length(parser.sources["max_length"])
  end

  # Per-podcast ElevenLabs TTS model override. Reads `tts_model:` from the
  # ## Audio section. Returns nil when not set (callers fall back to ENV
  # ELEVENLABS_MODEL_ID, then to TTSAgent::DEFAULT_MODEL_ID).
  def tts_model_id
    return @tts_model_id if defined?(@tts_model_id)
    raw = parser.audio_section[:tts_model]
    @tts_model_id = raw.is_a?(String) && !raw.strip.empty? ? raw.strip : nil
  end

  def auto_cover_config
    @auto_cover_config ||= begin
      src = parser.image_section
      %i[auto_cover_min_bytes auto_cover_min_score auto_cover_candidates auto_cover_model]
        .each_with_object({}) { |key, h| h[key] = src[key] if src[key] }
    end
  end

  def pronunciation_pls_path
    path = File.join(@podcast_dir, "pronunciation.pls")
    File.exist?(path) ? path : nil
  end

  # A non-primary language's own pronunciation-<code>.pls beside
  # pronunciation.pls when it exists, else the pronunciation.pls path.
  def pronunciation_pls_path_for(lang_code)
    path = File.join(@podcast_dir, "pronunciation-#{lang_code}.pls")
    (lang_code != primary_language && File.exist?(path)) ? path : pronunciation_pls_path
  end

  def site_css_path
    path = File.join(@podcast_dir, "site.css")
    File.exist?(path) ? path : nil
  end

  def favicon_path
    %w[favicon.ico favicon.png favicon.svg].each do |name|
      path = File.join(@podcast_dir, name)
      return path if File.exist?(path)
    end
    nil
  end

  def target_language
    @target_language ||= parser.audio_section[:target_language] || parser.extract_heading("Target Language")
  end

  def transcription_language
    @transcription_language ||= parser.audio_section[:language] || parser.extract_heading("Transcription Language")
  end

  def skip
    @skip ||= begin
      val = parser.audio_section[:skip]
      return val if val
      val = parser.extract_heading("Skip Intro")
      val ? TimeValue.parse(val) : nil
    end
  end

  def cut
    @cut ||= parser.audio_section[:cut]
  end

  def autotrim
    @autotrim ||= parser.audio_section[:autotrim]
  end

  DEFAULT_MIN_PAUSE = GuidelinesParser::DEFAULT_MIN_PAUSE

  # `- min_pause: S` in ## Audio (P26-4): the shortest silence the story
  # trim planner cuts in (TrimPlanner min_pause); default 0.6 s.
  def min_pause
    parser.audio_section[:min_pause] || DEFAULT_MIN_PAUSE
  end

  # `- trim_review: N` in ## Audio (P26-4): the show's default review
  # threshold (0-100) for automatic story trims; nil when absent.
  def trim_review
    parser.audio_section[:trim_review]
  end

  def vocabulary_level
    parser.vocabulary_config&.dig(:level)
  end

  def vocabulary_max
    parser.vocabulary_config&.dig(:max)
  end

  def vocabulary_target_languages
    raw = parser.vocabulary_config&.dig(:target)
    return ["English"] unless raw
    raw.split(",").map(&:strip)
  end

  def vocabulary_target_language
    vocabulary_target_languages.first
  end

  def vocabulary_filters
    config = parser.vocabulary_config
    return {} unless config
    config.slice(:frequency, :similar, :filter, :priority).compact
  end

  # `- freshness: off` in ## Podcast disables the OLD check (concluded series).
  def freshness_enabled?
    parser.podcast_section[:freshness].to_s.strip.downcase != "off"
  end

  DEFAULT_FRESHNESS_LEAD_DAYS = GuidelinesParser::DEFAULT_FRESHNESS_LEAD_DAYS

  # `- freshness_lead_days: N` in ## Podcast: episodes pre-generated up to N
  # days ahead of today are scheduled, not suspicious (default 3).
  def freshness_lead_days
    days = Integer(parser.podcast_section[:freshness_lead_days].to_s.strip, 10, exception: false)
    (days && days >= 0) ? days : DEFAULT_FRESHNESS_LEAD_DAYS
  end

  # `- cadence_days: N` in ## Podcast: expected days between episodes, used
  # by the freshness check instead of inferring cadence from history (P3-4).
  # nil when absent or not a positive integer.
  def cadence_days
    days = Integer(parser.podcast_section[:cadence_days].to_s.strip, 10, exception: false)
    days if days&.positive?
  end

  def links_enabled?
    !!links_config&.dig(:show)
  end

  # `- youtube_app_published: true` in ## Podcast (owner-set once the OAuth
  # consent screen is published): refresh tokens no longer expire on day 7,
  # so status stops warning about the consent age (Q-102).
  def youtube_app_published?
    parser.podcast_section[:youtube_app_published].to_s.strip.downcase == "true"
  end

  def youtube_enabled?
    config = youtube_config
    has_creds = [ENV["YOUTUBE_CLIENT_ID"], ENV["YOUTUBE_CLIENT_SECRET"]].all? { |v| v && !v.empty? }
    config && has_creds
  end

  def lingq_enabled?
    config = lingq_config
    has_key = config&.[](:token) || (ENV["LINGQ_API_KEY"] && !ENV["LINGQ_API_KEY"].empty?)
    config && config[:collection] && has_key
  end

  # Returns the per-language glossary Hash for a language code, or {} if no
  # glossary is configured for that language.
  def translation_glossary_for(lang_code)
    parser.translation_glossary[lang_code.to_s] || {}
  end

  def twitter_enabled?
    twitter_config && %w[TWITTER_CONSUMER_KEY TWITTER_CONSUMER_SECRET
      TWITTER_ACCESS_TOKEN TWITTER_ACCESS_SECRET].all? { |k| ENV[k] && !ENV[k].empty? }
  end

  # Extracts the language code from an episode basename. Basenames with a
  # trailing configured `-xx` code are non-primary; otherwise the episode
  # is in the primary language (rule: EpisodeNaming).
  def language_for_episode(basename)
    EpisodeNaming.language_of(basename, languages: language_codes)
  end

  def primary_language
    languages.first&.dig("code") || "en"
  end

  # Configured language codes, e.g. ["en", "es", "it"].
  def language_codes
    languages.map { |l| l["code"] }
  end

  # Feed file for a language (ruling R6-01 (a)): the PRIMARY language's
  # feed is always "feed.xml"; every other language is "feed-<code>.xml".
  # The class form serves callers holding only a primary code.
  def self.feed_file_name(lang_code, primary)
    lang_code == primary ? "feed.xml" : "feed-#{lang_code}.xml"
  end

  def feed_file_name(lang_code)
    self.class.feed_file_name(lang_code, primary_language)
  end

  # Builds the public URL of an episode's HTML page on the published site,
  # inserting `/<lang>/` for non-primary languages so the URL points at the
  # actual rendered file (site_generator places non-primary pages under
  # `<root>/<lang>/episodes/`).
  def site_episode_url(basename)
    return nil unless base_url
    lang = language_for_episode(basename)
    prefix = lang == primary_language ? "" : "/#{lang}"
    "#{base_url}/site#{prefix}/episodes/#{basename}.html"
  end

  def cover_generation_enabled?
    bi = cover_base_image
    bi && File.exist?(bi)
  end

  def queue_topics
    self.class.read_queue_topics(@queue_path)
  end

  # The one reading of queue.yml, shared by generate and `podgen validate`
  # (Q-141): no file is no queue (nil); a file that is not a Hash with a
  # `topics:` list raises, and validate prints the same message as an error.
  def self.read_queue_topics(path)
    topics = YamlLoader.load(path, default: {}, raise_on_error: true)["topics"]
    return topics if topics.is_a?(Array) || !File.exist?(path)

    raise "queue.yml has unexpected format: #{path} needs a `topics:` list, got #{topics.class}"
  end

  def ensure_directories!
    FileUtils.mkdir_p(@episodes_dir)
    FileUtils.mkdir_p(@log_dir)
  end

  # Returns the next available episode basename (without extension) for the given date.
  # First run:  ruby_world-2026-02-18
  # Second run: ruby_world-2026-02-18a
  # Third run:  ruby_world-2026-02-18b
  #
  # The slot-walk picks the LOWEST free letter, not the next sequential one
  # after the count — so `move`-ing out the bare slot frees it up cleanly,
  # and a gap from any other operation gets filled before pushing further
  # along the alphabet.
  #
  # A slot whose guid is still in a served feed on disk (feed.xml or a
  # language feed) is taken too, even when its mp3 was scrapped: reusing
  # the guid with new audio makes podcast apps keep the old item (P17-1,
  # Q-153). With no feed on disk the rule is the mp3 walk alone.
  def episode_basename(date = Date.today)
    date_str = date.strftime("%Y-%m-%d")
    prefix = "#{@name}-#{date_str}"
    existing = Dir.glob(File.join(@episodes_dir, "#{prefix}*.mp3"))
      .reject { |f| File.basename(f).include?("_concat") }
      .select { |f| EpisodeFiltering.matches_language?(File.basename(f, ".mp3"), primary_language, languages: language_codes) }
      .map { |f| File.basename(f, ".mp3") }
      .to_set
    served = served_feed_guids

    EpisodeNaming::SUFFIXES.each do |suffix|
      candidate = "#{prefix}#{suffix}"
      next if existing.include?(candidate)
      guid = /\A#{Regexp.escape(candidate)}(?:-[a-z]{2})?\.mp3\z/
      next if served.any? { |g| g.match?(guid) }
      return candidate
    end
    raise "No free episode slot for #{date_str} — all 27 suffixes are taken"
  end

  # Guid texts of every feed on disk for this podcast (primary + language
  # feeds), plus the record of every guid those feeds have carried
  # (FeedGuidRecord, P29-3): a regenerated feed drops a scrapped or moved
  # episode, the record keeps its slot taken.
  private def served_feed_guids
    codes = language_codes.empty? ? [primary_language] : language_codes
    dir = File.dirname(@feed_path)
    codes.map { |c| File.join(dir, feed_file_name(c)) }.uniq
      .flat_map { |path| FeedGuidRecord.guids_in(path) } | FeedGuidRecord.read(dir)
  end

  def script_path(date = Date.today)
    File.join(@episodes_dir, "#{episode_basename(date)}_script.md")
  end

  def transcript_path(date = Date.today)
    File.join(@episodes_dir, "#{episode_basename(date)}_transcript.md")
  end

  def log_path(date = Date.today)
    File.join(@log_dir, "#{episode_basename(date)}.log")
  end

  # Log of a command that works on existing episodes (voice, render,
  # translate): <name>-<date>-<command>.log. Never log_path, which names the
  # NEXT free episode slot, a log a later generate would append to (P37-7).
  def command_log_path(command, date = Date.today)
    File.join(@log_dir, "#{@name}-#{date.strftime("%Y-%m-%d")}-#{command}.log")
  end

  # Project root: resolved via PODGEN_ROOT env var (set by bin/podgen),
  # falling back to the code location (for direct script usage).
  def self.root
    ENV["PODGEN_ROOT"] || File.expand_path("..", __dir__)
  end

  def self.available
    Dir.glob(File.join(root, "podcasts", "*"))
      .select { |f| Dir.exist?(f) }
      .map { |f| File.basename(f) }
      .sort
  end

  private

  def parser
    @parser ||= GuidelinesParser.new(File.read(@guidelines_path), podcast_dir: @podcast_dir)
  end

  def resolve_path(value)
    return value if value.start_with?("/")
    File.join(@podcast_dir, value)
  end

  def parse_length(value)
    return nil unless value
    raw = value.is_a?(Array) ? value.first : value
    TimeValue.parse_duration_seconds(raw)
  end
end
