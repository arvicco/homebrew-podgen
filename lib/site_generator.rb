# frozen_string_literal: true

require "erb"
require "date"
require "time"
require "yaml"
require "fileutils"
require "open3"
require "digest"
require "securerandom"
require_relative "loggable"
require_relative "format_helper"
require_relative "language_names"
require_relative "audio_assembler"
require_relative "episode_duration"
require_relative "episode_filtering"
require_relative "episode_naming"
require_relative "cover_resolver"
require_relative "transcript_parser"
require_relative "transcript_renderer"
require_relative "segment_timing"
require_relative "history_maps"
require_relative "podcast_config"
require_relative "atomic_writer"
require_relative "taught_words"
require_relative "deadline_command"

class SiteGenerator
  include Loggable
  include TranscriptRenderer

  TEMPLATES_DIR = File.join(__dir__, "templates")
  # Episodes the index renders with a player; later ones load on "Show more".
  DEFAULT_INDEX_EPISODES = 12

  def initialize(config:, base_url: nil, clean: false, logger: nil)
    @logger = logger
    @config = config
    @base_url = (base_url || config.base_url)&.chomp("/")
    @clean = clean

    @output_dir = File.join(File.dirname(config.episodes_dir), "site")
    @episodes_dir = config.episodes_dir
    @podcast_name = File.basename(File.dirname(config.episodes_dir))
    @languages = config.languages
    @site_config = config.respond_to?(:site_config) ? config.site_config : {}
    @site_css_path = config.respond_to?(:site_css_path) ? config.site_css_path : nil
    @favicon_path = config.respond_to?(:favicon_path) ? config.favicon_path : nil
    @title_map, @timestamp_map, @duration_map = HistoryMaps.build(
      history_path: config.history_path,
      podcast_name: @podcast_name,
      episodes_dir: @episodes_dir,
      languages: @languages.map { |l| l["code"] },
      primary: primary_language
    )
  end

  # clean: builds into a sibling temp dir and swaps it in only on success,
  # so a failed regeneration leaves the live site (and the R2 sync) intact.
  def generate
    live = @output_dir
    @output_dir = tmp = "#{live}.tmp.#{SecureRandom.hex(4)}" if @clean

    FileUtils.mkdir_p(@output_dir)
    install_css

    @languages.each do |lang_entry|
      code = lang_entry["code"]
      generate_for_language(code)
    end

    if tmp
      old = "#{live}.old.#{SecureRandom.hex(4)}"
      File.rename(live, old) if Dir.exist?(live)
      begin
        File.rename(tmp, live)
      rescue StandardError # fatal: put the live site back, then re-raise
        File.rename(old, live) if Dir.exist?(old) && !Dir.exist?(live)
        raise
      end
      FileUtils.rm_rf(old)
    end

    log("Site generated at #{live}")
    live
  ensure
    if tmp
      @output_dir = live
      FileUtils.rm_rf(tmp)
    end
  end

  private

  def install_css
    src = File.join(TEMPLATES_DIR, "style.css")
    dst = File.join(@output_dir, "style.css")
    FileUtils.cp(src, dst)
    @css_hash = Digest::MD5.file(dst).hexdigest[0, 8]

    if @site_css_path
      custom_dst = File.join(@output_dir, "custom.css")
      FileUtils.cp(@site_css_path, custom_dst)
      @custom_css_hash = Digest::MD5.file(custom_dst).hexdigest[0, 8]
    end

    if @favicon_path
      @favicon_filename = File.basename(@favicon_path)
      FileUtils.cp(@favicon_path, File.join(@output_dir, @favicon_filename))
    end
  end

  def generate_for_language(lang_code)
    episodes = scan_episodes(lang_code)
    lang_dir = lang_code == primary_language ? @output_dir : File.join(@output_dir, lang_code)
    episodes_html_dir = File.join(lang_dir, "episodes")
    FileUtils.mkdir_p(episodes_html_dir)

    # Depth for CSS/audio path resolution
    is_primary = lang_code == primary_language
    css_path = is_primary ? "style.css" : "../style.css"

    lang_nav = build_lang_nav(lang_code)

    # Build episode list data
    episode_list = episodes.map do |ep|
      page_name = "#{ep[:basename]}.html"
      thumb_url = ep[:cover_file] ? "episodes/#{index_thumbnail(ep[:cover_file], episodes_html_dir)}" : nil
      {
        title: ep[:title],
        date: ep[:date].strftime("%B %d, %Y"),
        duration: ep[:duration] ? format_duration(ep[:duration]) : nil,
        audio_url: audio_url(ep[:filename], is_primary),
        page_path: "episodes/#{page_name}",
        thumb_url: thumb_url
      }
    end

    # Render index
    index_html = render_layout(
      lang: lang_code,
      page_title: @config.title,
      css_path: css_path,
      languages: lang_nav,
      feed_url: feed_url(lang_code),
      content: render_template("index.erb",
        lang: lang_code,
        languages: lang_nav,
        podcast_title: @config.title,
        podcast_description: @config.description ? linkify_markdown(@config.description) : nil,
        cover_url: cover_url(is_primary),
        episodes: episode_list,
        index_episodes: @site_config.fetch(:index_episodes, DEFAULT_INDEX_EPISODES),
        site_config: @site_config,
        feed_url: feed_url(lang_code)
      )
    )
    AtomicWriter.write(File.join(lang_dir, "index.html"), index_html)

    # Render episode pages
    episodes.each do |ep|
      page_name = "#{ep[:basename]}.html"

      # Copy episode cover to site if present
      ep_cover_url = nil
      ep_cover_wide = false
      if ep[:cover_file]
        cover_name = File.basename(ep[:cover_file])
        FileUtils.cp(ep[:cover_file], File.join(episodes_html_dir, cover_name))
        ep_cover_url = cover_name
        ep_cover_wide = wide_image?(ep[:cover_file])
      end

      ep_html = render_layout(
        lang: lang_code,
        page_title: "#{ep[:title]} — #{@config.title}",
        css_path: is_primary ? "../style.css" : "../../style.css",
        languages: build_lang_nav_episode(lang_code, ep),
        feed_url: feed_url(lang_code),
        content: render_template("episode.erb",
          lang: lang_code,
          languages: build_lang_nav_episode(lang_code, ep),
          episode_title: ep[:title],
          episode_date: ep[:date].strftime("%B %d, %Y"),
          episode_duration: ep[:duration] ? format_duration(ep[:duration]) : nil,
          audio_url: audio_url_from_episode_page(ep[:filename], is_primary),
          transcript_html: ep[:transcript_html],
          index_path: is_primary ? "../index.html" : "../../#{lang_code}/index.html",
          site_config: @site_config,
          episode_cover_url: ep_cover_url,
          episode_cover_wide: ep_cover_wide,
          has_vocabulary: ep[:has_vocabulary],
          vocab_languages: ep[:vocab_languages],
          timed: ep[:timed]
        )
      )
      AtomicWriter.write(File.join(episodes_html_dir, page_name), ep_html)
    end

    log("  #{lang_code}: #{episodes.length} episodes")
  end

  # --- Episode scanning ---

  def scan_episodes(lang_code)
    EpisodeFiltering.episodes_for_language(@episodes_dir, lang_code, languages: @languages.map { |l| l["code"] })
      .sort
      .reverse
      .filter_map { |path| build_episode(path, lang_code) }
  end

  def build_episode(mp3_path, lang_code)
    filename = File.basename(mp3_path)
    basename = File.basename(mp3_path, ".mp3")

    date = EpisodeFiltering.parse_date(filename)
    return nil unless date

    # Find transcript or script
    transcript_path = find_transcript(basename)

    title = extract_title_from_file(transcript_path) || @title_map[filename] || "#{@config.title} — #{date.strftime('%B %d, %Y')}"

    transcript_html, vocab_languages = parse_transcript_html(transcript_path, segments: segment_timing(basename))
    transcript_html = taught_words(lang_code).mark(transcript_html, basename)

    {
      filename: filename,
      basename: basename,
      date: date,
      title: title,
      duration: shown_duration(mp3_path, filename),
      transcript_path: transcript_path,
      transcript_html: transcript_html,
      cover_file: find_episode_cover(basename),
      has_vocabulary: transcript_has_vocabulary?(transcript_path),
      vocab_languages: vocab_languages,
      timed: transcript_html.to_s.include?(' data-t="')
    }
  end

  # Words explained in earlier episodes of this language (P36-3), read once
  # per language from the transcripts.
  def taught_words(lang_code)
    @taught_words ||= {}
    @taught_words[lang_code] ||= TaughtWords.build(@episodes_dir, lang_code: lang_code,
      languages: @languages.map { |l| l["code"] },
      language: @config.respond_to?(:transcription_language) ? @config.transcription_language : nil)
  end

  def find_transcript(basename)
    %w[_transcript.md _script.md].each do |suffix|
      path = File.join(@episodes_dir, "#{basename}#{suffix}")
      return path if File.exist?(path)
    end
    nil
  end

  def find_episode_cover(basename)
    CoverResolver.find_episode_cover(@episodes_dir, basename)
  end

  def wide_image?(path)
    out, _, status = Open3.capture3("magick", "identify", "-format", "%wx%h", path)
    return false unless status.success?

    w, h = out.strip.split("x").map(&:to_f)
    return false if h == 0

    w / h > 1.15
  rescue StandardError # skippable: layout hint only; unknown means not wide
    false
  end

  # Side of the square the index thumbnail covers: 92 CSS px on 2x screens.
  THUMB_SIZE = 184
  # Seconds one thumbnail may take; a cover is resized in well under one.
  THUMB_TIMEOUT = 30

  # The file name the index shows for an episode cover (P36-2): the
  # <base>_thumb.jpg derivative in dir, made only when the live site has
  # none as new as the cover (a clean build copies the live one), else the
  # cover itself when no thumbnail can be made.
  def index_thumbnail(cover, dir)
    name = File.basename(cover).sub(/_cover\.[^.]+\z/, "") + "_thumb.jpg"
    dst = File.join(dir, name)
    live = File.join(File.dirname(@episodes_dir), "site", dst.delete_prefix(@output_dir))
    if File.exist?(live) && File.mtime(live) >= File.mtime(cover)
      FileUtils.cp(live, dst, preserve: true) unless live == dst
      return name
    end
    make_thumbnail(cover, dst) ? name : File.basename(cover)
  end

  def make_thumbnail(cover, dst)
    return false if @thumbnails_unavailable

    tmp = "#{dst}.tmp"
    size = "#{THUMB_SIZE}x#{THUMB_SIZE}^"
    # nil: still running at the deadline, killed (P37-9).
    _, _, status = DeadlineCommand.capture3("magick", cover, "-resize", size, "-strip", "-quality", "85", "jpg:#{tmp}",
      timeout: THUMB_TIMEOUT)
    if status&.success? && File.exist?(tmp)
      File.rename(tmp, dst)
      return true
    end
    log_warning("Thumbnail not made for #{File.basename(cover)}; the index shows the cover")
    FileUtils.rm_f(tmp)
    false
  rescue SystemCallError => e # skippable: the index shows the full cover, as before thumbnails
    @thumbnails_unavailable = true
    log_warning("Thumbnails skipped: #{e.class}")
    FileUtils.rm_f(tmp) if tmp
    false
  end

  def transcript_has_vocabulary?(path)
    return false unless path && File.exist?(path)

    TranscriptParser.file_has_vocabulary?(path)
  end

  def extract_title_from_file(path)
    return nil unless path && File.exist?(path)

    TranscriptParser.extract_title_from_file(path)
  end

  # --- Transcript parsing ---

  # Returns [html, vocab_languages] where vocab_languages is nil or Array.
  def parse_transcript_html(path, segments: nil)
    return [nil, nil] unless path && File.exist?(path)

    text = File.read(path)

    body = if text.include?("## Transcript")
      text.split("## Transcript", 2).last
    else
      # Script: strip title line
      text.sub(/\A#[^\n]*\n+/, "")
    end

    html = render_body_html(body)
    html = timed_body_html(body, segments, html) || html if segments

    # Extract vocab languages for the episode header switcher
    _transcript, vocab_body = split_vocabulary_section(body)
    languages, _ = extract_vocab_languages(vocab_body) if vocab_body

    [html, languages]
  end

  # The episode's reconciled sentence timing (P36-1), or nil.
  def segment_timing(basename)
    SegmentTiming.load(File.join(@episodes_dir, "#{basename}_timestamps.json"))
  rescue TimestampPersister::CorruptSidecarError => e # skippable: the page renders untimed
    log_warning("Timing skipped for #{basename}: #{e.class}")
    nil
  end

  # The transcript HTML with each sentence the timing matches wrapped in
  # <span data-t="START">, or nil when nothing matched or the wrapping would
  # change anything in the HTML besides the spans themselves.
  def timed_body_html(body, segments, untimed_html)
    marked, starts = SegmentTiming.mark(body, segments)
    return nil if starts.empty?

    html = render_body_html(marked)
    return nil unless SegmentTiming.strip(html) == untimed_html

    SegmentTiming.expand(html, starts)
  end

  # Override: site links open in new tab
  def linkify_markdown(text)
    parts = text.split(MARKDOWN_LINK_SPLIT)
    parts.map do |part|
      if part =~ MARKDOWN_LINK_EXACT
        title = escape_html(Regexp.last_match(1))
        url = escape_attr(Regexp.last_match(2))
        "<a href=\"#{url}\" target=\"_blank\" rel=\"noopener\">#{title}</a>"
      else
        escape_html(part)
      end
    end.join
  end

  # --- URL helpers ---

  def primary_language
    @languages.first["code"]
  end

  def audio_url(filename, is_primary)
    if @base_url
      "#{@base_url}/episodes/#{filename}"
    elsif is_primary
      "../episodes/#{filename}"
    else
      "../../episodes/#{filename}"
    end
  end

  def audio_url_from_episode_page(filename, is_primary)
    if @base_url
      "#{@base_url}/episodes/#{filename}"
    elsif is_primary
      "../../episodes/#{filename}"
    else
      "../../../episodes/#{filename}"
    end
  end

  def cover_url(is_primary)
    return nil unless @config.image

    if @base_url
      "#{@base_url}/#{@config.image}"
    elsif is_primary
      "../#{@config.image}"
    else
      "../../#{@config.image}"
    end
  end

  def feed_url(lang_code)
    return nil unless @base_url

    "#{@base_url}/#{PodcastConfig.feed_file_name(lang_code, primary_language)}"
  end

  # --- Language navigation ---

  def build_lang_nav(current_code)
    @languages.map do |lang_entry|
      code = lang_entry["code"]
      is_primary = code == primary_language
      is_current_primary = current_code == primary_language

      index_path = if code == current_code
        nil
      elsif is_primary && !is_current_primary
        "../index.html"
      elsif !is_primary && is_current_primary
        "#{code}/index.html"
      else
        "../#{code}/index.html"
      end

      { code: code, name: LANGUAGE_NATIVE_NAMES[code] || LANGUAGE_NAMES[code] || code.upcase, index_path: index_path }
    end
  end

  def build_lang_nav_episode(current_code, episode)
    @languages.map do |lang_entry|
      code = lang_entry["code"]
      is_primary = code == primary_language
      is_current_primary = current_code == primary_language

      # Derive the episode basename for the target language
      base = episode[:basename]
      if current_code != primary_language
        # Strip current language suffix to get the primary base
        base = base.delete_suffix("-#{current_code}")
      end
      target_basename = (code == primary_language) ? base : EpisodeNaming.with_language(base, code)

      # The episode is "available" in this language when its MP3 exists on
      # disk. The current language itself is always considered available
      # (it's the page we're rendering).
      available = code == current_code ||
                  File.exist?(File.join(@episodes_dir, "#{target_basename}.mp3"))

      # Episode pages live at:
      #   primary:    <root>/episodes/<base>.html
      #   non-primary: <root>/<code>/episodes/<base>-<code>.html
      # So crossing language boundaries requires two `..` (out of episodes/ and out of <code>/)
      # whenever we're starting from a non-primary page.
      index_path = if code == current_code || !available
        nil
      elsif is_primary && !is_current_primary
        # non-primary → primary: <root>/<current>/episodes/X → <root>/episodes/Y
        "../../episodes/#{target_basename}.html"
      elsif !is_primary && is_current_primary
        # primary → non-primary: <root>/episodes/X → <root>/<code>/episodes/Y
        "../#{code}/episodes/#{target_basename}.html"
      else
        # non-primary → non-primary: <root>/<current>/episodes/X → <root>/<code>/episodes/Y
        "../../#{code}/episodes/#{target_basename}.html"
      end

      { code: code, name: LANGUAGE_NATIVE_NAMES[code] || LANGUAGE_NAMES[code] || code.upcase, index_path: index_path, available: available }
    end
  end

  # --- Duration formatting ---

  # The length the pages show: none when durations are switched off (so no
  # probe is spent on it) or when the fallback finds less than a second.
  def shown_duration(mp3_path, filename)
    return nil unless @site_config.fetch(:show_duration, true)

    seconds = EpisodeDuration.seconds(mp3_path, recorded: @duration_map[filename])
    seconds if seconds && seconds >= 1
  end

  def format_duration(seconds)
    FormatHelper.format_duration_mmss(seconds)
  end

  # --- ERB rendering ---

  def render_template(template_name, **locals)
    path = File.join(TEMPLATES_DIR, template_name)
    template = ERB.new(File.read(path), trim_mode: "<>")
    b = binding
    locals.each { |k, v| b.local_variable_set(k, v) }
    template.result(b)
  end

  def versioned(path, hash)
    hash ? "#{path}?v=#{hash}" : path
  end

  def render_layout(lang:, page_title:, css_path:, languages:, feed_url:, content:)
    custom_css_rel = @site_css_path ? versioned(css_path.sub("style.css", "custom.css"), @custom_css_hash) : nil
    favicon_rel = @favicon_filename ? css_path.sub("style.css", @favicon_filename) : nil
    css_path = versioned(css_path, @css_hash)
    footer_text = linkify_markdown(@site_config.fetch(:footer, "Generated by podgen"))

    render_template("layout.erb",
      lang: lang,
      page_title: page_title,
      css_path: css_path,
      custom_css_path: custom_css_rel,
      favicon_path: favicon_rel,
      languages: languages,
      feed_url: feed_url,
      content: content,
      site_config: @site_config,
      footer_text: footer_text
    )
  end
end
