# frozen_string_literal: true

require_relative "../test_helper"
require "podcast_config"

class TestPodcastConfig < Minitest::Test
  def setup
    @tmpdir = Dir.mktmpdir("podgen_test")
    @podcasts_dir = File.join(@tmpdir, "podcasts", "myshow")
    @output_dir = File.join(@tmpdir, "output", "myshow")
    FileUtils.mkdir_p(@podcasts_dir)
    FileUtils.mkdir_p(File.join(@output_dir, "episodes"))
    ENV["PODGEN_ROOT"] = @tmpdir
  end

  def teardown
    ENV.delete("PODGEN_ROOT")
    FileUtils.rm_rf(@tmpdir)
  end

  # --- ## Podcast section (new consolidated format) ---

  def test_parses_podcast_section_name
    write_guidelines(<<~MD)
      ## Podcast
      - name: My Great Show
      - author: Jane Doe

      ## Format
      Short episodes.

      ## Tone
      Casual.

      ## Topics
      - Tech
    MD

    config = PodcastConfig.new("myshow")
    assert_equal "My Great Show", config.title
    assert_equal "Jane Doe", config.author
  end

  def test_parses_podcast_section_type
    write_guidelines(<<~MD)
      ## Podcast
      - name: Lang Show
      - type: language

      ## Format
      Source audio.

      ## Tone
      Educational.
    MD

    config = PodcastConfig.new("myshow")
    assert_equal "language", config.type
  end

  def test_parses_base_url_and_image
    write_guidelines(<<~MD)
      ## Podcast
      - name: Show
      - base_url: https://example.com/show
      - image: cover.jpg

      ## Format
      Short.

      ## Tone
      Fun.

      ## Topics
      - News
    MD

    config = PodcastConfig.new("myshow")
    assert_equal "https://example.com/show", config.base_url
    assert_equal "cover.jpg", config.image
  end

  def test_parses_languages_with_voice_ids
    write_guidelines(<<~MD)
      ## Podcast
      - name: Multi Show
      - language:
        - en
        - es: voice_es_123
        - fr: voice_fr_456

      ## Format
      Two segments.

      ## Tone
      Friendly.

      ## Topics
      - News
    MD

    config = PodcastConfig.new("myshow")
    langs = config.languages
    assert_equal 3, langs.length
    assert_equal({ "code" => "en" }, langs[0])
    assert_equal({ "code" => "es", "voice_id" => "voice_es_123" }, langs[1])
    assert_equal({ "code" => "fr", "voice_id" => "voice_fr_456" }, langs[2])
  end

  def test_html_comments_are_stripped
    write_guidelines(<<~MD)
      ## Podcast
      - name: Show
      - language:
        - en
      <!--  - it: voice_it_123
            - jp: voice_jp_456 -->

      ## Format
      Short.

      ## Tone
      Fun.

      ## Topics
      - News
    MD

    config = PodcastConfig.new("myshow")
    langs = config.languages
    assert_equal 1, langs.length
    assert_equal({ "code" => "en" }, langs[0])
  end

  def test_defaults_when_podcast_section_missing
    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.

      ## Topics
      - News
    MD

    config = PodcastConfig.new("myshow")
    assert_equal "myshow", config.title  # falls back to dir name
    assert_equal "Podcast Agent", config.author
    assert_equal "news", config.type
    assert_nil config.base_url
    assert_nil config.image
    assert_equal [{ "code" => "en" }], config.languages
  end

  # --- ## Sources section ---

  def test_parses_flat_sources
    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.

      ## Topics
      - News

      ## Sources
      - exa
      - hackernews
    MD

    config = PodcastConfig.new("myshow")
    assert_equal({ "exa" => true, "hackernews" => true }, config.sources)
  end

  def test_parses_sources_with_nested_urls
    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.

      ## Topics
      - News

      ## Sources
      - rss:
        - https://example.com/feed1.xml
        - https://example.com/feed2.xml
      - hackernews
    MD

    config = PodcastConfig.new("myshow")
    expected = {
      "rss" => ["https://example.com/feed1.xml", "https://example.com/feed2.xml"],
      "hackernews" => true
    }
    assert_equal expected, config.sources
  end

  def test_parses_inline_comma_sources
    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.

      ## Topics
      - News

      ## Sources
      - x: @user1, @user2
    MD

    config = PodcastConfig.new("myshow")
    assert_equal({ "x" => ["@user1", "@user2"] }, config.sources)
  end

  def test_parses_rss_with_skip_and_cut
    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.

      ## Topics
      - News

      ## Sources
      - rss:
        - https://example.com/feed1 skip: 38 cut: 10
        - https://example.com/feed2
    MD

    config = PodcastConfig.new("myshow")
    feeds = config.sources["rss"]
    assert_equal 2, feeds.length
    assert_equal({ url: "https://example.com/feed1", skip: 38.0, cut: 10.0 }, feeds[0])
    assert_equal "https://example.com/feed2", feeds[1]
  end

  def test_parses_rss_with_skip_only
    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.

      ## Topics
      - News

      ## Sources
      - rss:
        - https://example.com/feed skip: 27
    MD

    config = PodcastConfig.new("myshow")
    feeds = config.sources["rss"]
    assert_equal [{ url: "https://example.com/feed", skip: 27.0 }], feeds
  end

  def test_parses_rss_with_cut_only
    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.

      ## Topics
      - News

      ## Sources
      - rss:
        - https://example.com/feed cut: 15
    MD

    config = PodcastConfig.new("myshow")
    feeds = config.sources["rss"]
    assert_equal [{ url: "https://example.com/feed", cut: 15.0 }], feeds
  end

  def test_parses_rss_with_autotrim
    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.

      ## Topics
      - News

      ## Sources
      - rss:
        - https://example.com/feed skip: 30 autotrim: true
    MD

    config = PodcastConfig.new("myshow")
    feeds = config.sources["rss"]
    assert_equal [{ url: "https://example.com/feed", skip: 30.0, autotrim: true }], feeds
  end

  def test_parses_rss_with_bare_autotrim
    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.

      ## Topics
      - News

      ## Sources
      - rss:
        - https://example.com/feed skip: 38 autotrim
    MD

    config = PodcastConfig.new("myshow")
    feeds = config.sources["rss"]
    assert_equal [{ url: "https://example.com/feed", skip: 38.0, autotrim: true }], feeds
  end

  def test_parses_rss_with_minsec_skip_and_cut
    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.

      ## Topics
      - News

      ## Sources
      - rss:
        - https://example.com/feed skip: 1:20 cut: 11:20
    MD

    config = PodcastConfig.new("myshow")
    feeds = config.sources["rss"]
    assert_equal 1, feeds.length
    feed = feeds[0]
    assert_equal "https://example.com/feed", feed[:url]
    assert_in_delta 80.0, feed[:skip]
    assert feed[:skip].absolute?
    assert_in_delta 680.0, feed[:cut]
    assert feed[:cut].absolute?
  end

  def test_parses_audio_bare_autotrim
    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.

      ## Audio
      - engine:
        - open
        - groq
      - language: sl
      - autotrim
    MD

    config = PodcastConfig.new("myshow")
    assert_equal true, config.autotrim
  end

  def test_defaults_to_exa_when_sources_missing
    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.

      ## Topics
      - News
    MD

    config = PodcastConfig.new("myshow")
    assert_equal({ "exa" => true }, config.sources)
  end

  # --- ## Audio section ---

  def test_parses_audio_engines
    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.

      ## Audio
      - engine:
        - open
        - groq
      - language: sl
      - target_language: Slovenian
      - skip: 30.5
    MD

    config = PodcastConfig.new("myshow")
    assert_equal ["open", "groq"], config.transcription_engines
    assert_equal "sl", config.transcription_language
    assert_equal "Slovenian", config.target_language
    assert_in_delta 30.5, config.skip
  end

  def test_parses_audio_autotrim
    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.

      ## Audio
      - engine:
        - open
        - groq
      - language: sl
      - autotrim: true
    MD

    config = PodcastConfig.new("myshow")
    assert_equal true, config.autotrim
  end

  def test_parses_audio_skip_minsec
    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.

      ## Audio
      - engine:
        - open
      - language: sl
      - skip: 1:20
    MD

    config = PodcastConfig.new("myshow")
    assert_in_delta 80.0, config.skip
    assert config.skip.absolute?
  end

  def test_parses_audio_cut_minsec
    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.

      ## Audio
      - engine:
        - open
      - language: sl
      - cut: 11:20
    MD

    config = PodcastConfig.new("myshow")
    assert_in_delta 680.0, config.cut
    assert config.cut.absolute?
  end

  def test_audio_defaults
    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.

      ## Topics
      - News
    MD

    config = PodcastConfig.new("myshow")
    assert_equal ["open"], config.transcription_engines
    assert_nil config.transcription_language
    assert_nil config.target_language
    assert_nil config.skip
    assert_nil config.autotrim
  end

  # --- Legacy format fallback ---

  def test_legacy_name_and_type_sections
    write_guidelines(<<~MD)
      ## Name
      Legacy Show

      ## Type
      language

      ## Format
      Source audio.

      ## Tone
      Clear.
    MD

    config = PodcastConfig.new("myshow")
    assert_equal "Legacy Show", config.title
    assert_equal "language", config.type
  end

  def test_legacy_language_section
    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.

      ## Topics
      - News

      ## Language
      - en
      - it: voice_it_789
    MD

    config = PodcastConfig.new("myshow")
    langs = config.languages
    assert_equal 2, langs.length
    assert_equal({ "code" => "en" }, langs[0])
    assert_equal({ "code" => "it", "voice_id" => "voice_it_789" }, langs[1])
  end

  def test_legacy_transcription_engine_section
    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.

      ## Transcription Engine
      - open
      - elab
    MD

    config = PodcastConfig.new("myshow")
    assert_equal ["open", "elab"], config.transcription_engines
  end

  # --- episode_basename ---

  def test_episode_basename_first_run
    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.

      ## Topics
      - News
    MD

    config = PodcastConfig.new("myshow")
    assert_equal "myshow-2026-03-01", config.episode_basename(Date.new(2026, 3, 1))
  end

  def test_episode_basename_suffix_generation
    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.

      ## Topics
      - News
    MD

    # Create a fake first episode MP3
    eps_dir = File.join(@output_dir, "episodes")
    File.write(File.join(eps_dir, "myshow-2026-03-01.mp3"), "x")

    config = PodcastConfig.new("myshow")
    assert_equal "myshow-2026-03-01a", config.episode_basename(Date.new(2026, 3, 1))
  end

  def test_episode_basename_ignores_language_suffixed_files
    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.

      ## Topics
      - News
    MD

    eps_dir = File.join(@output_dir, "episodes")
    File.write(File.join(eps_dir, "myshow-2026-03-01.mp3"), "x")
    File.write(File.join(eps_dir, "myshow-2026-03-01-es.mp3"), "x")
    File.write(File.join(eps_dir, "myshow-2026-03-01-fr.mp3"), "x")

    config = PodcastConfig.new("myshow")
    # Only the base mp3 counts, not the language-suffixed ones
    assert_equal "myshow-2026-03-01a", config.episode_basename(Date.new(2026, 3, 1))
  end

  # Regression for the gap-handling bug: after `podgen move` (or any other
  # operation that frees the bare slot while leaving a suffixed variant),
  # episode_basename used to return the suffix that was already taken
  # because it assumed existing.length-1 was the next free slot.
  def test_episode_basename_returns_bare_when_only_suffix_exists
    write_guidelines("## Format\nShort.\n\n## Tone\nFun.\n\n## Topics\n- News\n")
    eps_dir = File.join(@output_dir, "episodes")
    File.write(File.join(eps_dir, "myshow-2026-03-01a.mp3"), "x")
    # Bare is free; "a" is taken. Next free slot is the bare.
    config = PodcastConfig.new("myshow")
    assert_equal "myshow-2026-03-01", config.episode_basename(Date.new(2026, 3, 1))
  end

  def test_episode_basename_returns_b_when_bare_and_b_exist_but_a_free
    write_guidelines("## Format\nShort.\n\n## Tone\nFun.\n\n## Topics\n- News\n")
    eps_dir = File.join(@output_dir, "episodes")
    File.write(File.join(eps_dir, "myshow-2026-03-01.mp3"), "x")
    File.write(File.join(eps_dir, "myshow-2026-03-01b.mp3"), "x")
    # "a" is the lowest free slot — pick it.
    config = PodcastConfig.new("myshow")
    assert_equal "myshow-2026-03-01a", config.episode_basename(Date.new(2026, 3, 1))
  end

  def test_episode_basename_handles_all_slots_taken
    write_guidelines("## Format\nShort.\n\n## Tone\nFun.\n\n## Topics\n- News\n")
    eps_dir = File.join(@output_dir, "episodes")
    File.write(File.join(eps_dir, "myshow-2026-03-01.mp3"), "x")
    ("a".."z").each { |s| File.write(File.join(eps_dir, "myshow-2026-03-01#{s}.mp3"), "x") }
    config = PodcastConfig.new("myshow")
    err = assert_raises(RuntimeError) { config.episode_basename(Date.new(2026, 3, 1)) }
    assert_match(/slot/i, err.message)
  end

  # P17-1 (Q-153): a slot whose guid is in the served feed is never reused.
  def write_feed(name, guids)
    items = guids.map { |g| "<item><guid isPermaLink=\"false\">#{g}</guid></item>" }.join
    File.write(File.join(@output_dir, name), "<rss><channel>#{items}</channel></rss>")
  end

  def test_episode_basename_scrapped_slot_in_feed_takes_next_suffix
    write_guidelines("## Format\nShort.\n\n## Tone\nFun.\n\n## Topics\n- News\n")
    # Published then scrapped: the mp3 is gone, the served feed still lists it.
    write_feed("feed.xml", ["myshow-2026-03-01.mp3"])
    config = PodcastConfig.new("myshow")
    assert_equal "myshow-2026-03-01a", config.episode_basename(Date.new(2026, 3, 1))
  end

  def test_episode_basename_legacy_bare_guid_in_feed_takes_next_suffix
    write_guidelines("## Format\nShort.\n\n## Tone\nFun.\n\n## Topics\n- News\n")
    File.write(File.join(@output_dir, "feed.xml"),
      "<rss><channel><item><guid>myshow-2026-03-01.mp3</guid></item>" \
      "<item><guid>myshow-2026-03-01a.mp3</guid></item></channel></rss>")
    config = PodcastConfig.new("myshow")
    assert_equal "myshow-2026-03-01b", config.episode_basename(Date.new(2026, 3, 1))
  end

  # P18-8 (9): the feed scan is an episode_basename helper, not config API.
  def test_served_feed_guids_is_private
    refute PodcastConfig.public_method_defined?(:served_feed_guids)
    assert PodcastConfig.private_method_defined?(:served_feed_guids)
  end

  def test_episode_basename_no_feed_keeps_lowest_free_slot
    write_guidelines("## Format\nShort.\n\n## Tone\nFun.\n\n## Topics\n- News\n")
    refute File.exist?(File.join(@output_dir, "feed.xml"))
    config = PodcastConfig.new("myshow")
    assert_equal "myshow-2026-03-01", config.episode_basename(Date.new(2026, 3, 1))
  end

  def test_episode_basename_feed_of_other_days_does_not_block_slot
    write_guidelines("## Format\nShort.\n\n## Tone\nFun.\n\n## Topics\n- News\n")
    write_feed("feed.xml", ["myshow-2026-02-28.mp3", "myshow-2026-03-01a.mp3", "myshow-2026-03-011.mp3"])
    config = PodcastConfig.new("myshow")
    assert_equal "myshow-2026-03-01", config.episode_basename(Date.new(2026, 3, 1))
  end

  def test_episode_basename_language_feed_variant_guid_blocks_slot
    write_guidelines(<<~MD)
      ## Podcast
      - language:
        - en
        - es

      ## Format
      Short.

      ## Tone
      Fun.

      ## Topics
      - News
    MD
    # Only the Spanish variant of the scrapped slot is still served.
    write_feed("feed-es.xml", ["myshow-2026-03-01-es.mp3"])
    config = PodcastConfig.new("myshow")
    assert_equal "myshow-2026-03-01a", config.episode_basename(Date.new(2026, 3, 1))
  end

  # --- ## Image section ---

  def test_cover_reads_from_image_section
    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.

      ## Image
      - cover: artwork.jpg
    MD

    config = PodcastConfig.new("myshow")
    assert_equal "artwork.jpg", config.cover
  end

  def test_cover_falls_back_to_podcast_image
    write_guidelines(<<~MD)
      ## Podcast
      - name: Show
      - image: cover.jpg

      ## Format
      Short.

      ## Tone
      Fun.
    MD

    config = PodcastConfig.new("myshow")
    assert_equal "cover.jpg", config.cover
  end

  def test_image_delegates_to_cover
    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.

      ## Image
      - cover: new_cover.jpg
    MD

    config = PodcastConfig.new("myshow")
    assert_equal "new_cover.jpg", config.image
  end

  def test_image_section_overrides_podcast_image
    write_guidelines(<<~MD)
      ## Podcast
      - name: Show
      - image: old.jpg

      ## Format
      Short.

      ## Tone
      Fun.

      ## Image
      - cover: new.jpg
    MD

    config = PodcastConfig.new("myshow")
    assert_equal "new.jpg", config.cover
    assert_equal "new.jpg", config.image
  end

  def test_cover_base_image_from_image_section
    # Create a base image file so the path resolves
    File.write(File.join(@podcasts_dir, "base.jpg"), "x")

    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.

      ## Image
      - base_image: base.jpg
    MD

    config = PodcastConfig.new("myshow")
    assert_equal File.join(@podcasts_dir, "base.jpg"), config.cover_base_image
  end

  def test_cover_base_image_falls_back_to_lingq
    File.write(File.join(@podcasts_dir, "lingq_base.jpg"), "x")

    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.

      ## LingQ
      - collection: 123
      - base_image: lingq_base.jpg
    MD

    config = PodcastConfig.new("myshow")
    assert_equal File.join(@podcasts_dir, "lingq_base.jpg"), config.cover_base_image
  end

  def test_cover_options_from_image_section
    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.

      ## Image
      - font: Noto Sans
      - font_color: white
      - font_size: 72
      - text_width: 900
      - text_gravity: south
      - text_x_offset: 10
      - text_y_offset: 50
    MD

    config = PodcastConfig.new("myshow")
    opts = config.cover_options
    assert_equal "Noto Sans", opts[:font]
    assert_equal "white", opts[:font_color]
    assert_equal 72, opts[:font_size]
    # ## Image uses text_* aliases, but cover_options stores canonical short keys
    assert_equal 900, opts[:width]
    assert_equal "south", opts[:gravity]
    assert_equal 10, opts[:x_offset]
    assert_equal 50, opts[:y_offset]
  end

  def test_tts_model_id_reads_from_audio_section
    write_guidelines(<<~MD)
      ## Format
      x.

      ## Tone
      x.

      ## Audio
      - tts_model: eleven_v3
    MD

    config = PodcastConfig.new("myshow")
    assert_equal "eleven_v3", config.tts_model_id
  end

  def test_tts_model_id_returns_nil_when_unset
    write_guidelines(<<~MD)
      ## Format
      x.

      ## Tone
      x.
    MD
    config = PodcastConfig.new("myshow")
    assert_nil config.tts_model_id
  end

  def test_min_length_seconds_parses_mm_ss
    write_guidelines(<<~MD)
      ## Format
      x.

      ## Tone
      x.

      ## Sources
      - rss:
        - https://example.com/feed
      - min_length: 2:00
      - max_length: 9:30
    MD
    config = PodcastConfig.new("myshow")
    assert_equal 120.0, config.min_length_seconds
    assert_equal 570.0, config.max_length_seconds
  end

  def test_length_seconds_returns_nil_when_unset
    write_guidelines(<<~MD)
      ## Format
      x.

      ## Tone
      x.
    MD
    config = PodcastConfig.new("myshow")
    assert_nil config.min_length_seconds
    assert_nil config.max_length_seconds
  end

  def test_auto_cover_config_returns_user_overrides
    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.

      ## Image
      - auto_cover_min_bytes: 30000
      - auto_cover_min_score: 12
      - auto_cover_candidates: 8
      - auto_cover_model: claude-haiku-4-5-20251001
    MD

    config = PodcastConfig.new("myshow")
    cfg = config.auto_cover_config
    assert_equal 30_000, cfg[:auto_cover_min_bytes]
    assert_equal 12, cfg[:auto_cover_min_score]
    assert_equal 8, cfg[:auto_cover_candidates]
    assert_equal "claude-haiku-4-5-20251001", cfg[:auto_cover_model]
  end

  def test_auto_cover_config_returns_empty_when_unset
    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.
    MD

    config = PodcastConfig.new("myshow")
    assert_equal({}, config.auto_cover_config)
  end

  def test_cover_options_falls_back_to_lingq
    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.

      ## LingQ
      - collection: 123
      - font: Patrick Hand
      - font_color: #2B3A67
      - font_size: 126
    MD

    config = PodcastConfig.new("myshow")
    opts = config.cover_options
    assert_equal "Patrick Hand", opts[:font]
    assert_equal "#2B3A67", opts[:font_color]
    assert_equal 126, opts[:font_size]
  end

  def test_cover_generation_enabled_from_image_section
    File.write(File.join(@podcasts_dir, "base.jpg"), "x")

    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.

      ## Image
      - base_image: base.jpg
    MD

    config = PodcastConfig.new("myshow")
    assert config.cover_generation_enabled?
  end

  def test_cover_generation_disabled_when_no_base_image
    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.

      ## Image
      - cover: artwork.jpg
    MD

    config = PodcastConfig.new("myshow")
    refute config.cover_generation_enabled?
  end

  def test_parses_rss_with_per_feed_image_options
    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.

      ## Sources
      - rss:
        - https://example.com/feed base_image: cover.jpg
        - https://example.com/feed2 image: none
    MD

    config = PodcastConfig.new("myshow")
    feeds = config.sources["rss"]
    assert_equal 2, feeds.length
    assert_equal "https://example.com/feed", feeds[0][:url]
    assert_equal File.join(@podcasts_dir, "cover.jpg"), feeds[0][:base_image]
    assert_equal "https://example.com/feed2", feeds[1][:url]
    assert_equal "none", feeds[1][:image]
  end

  # --- ## Site section ---

  def test_parses_site_section
    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.

      ## Site
      - accent: #e11d48
      - accent_dark: #fb7185
      - bg: #fefce8
      - bg_dark: #1c1917
      - radius: 10px
      - max_width: 800px
      - footer: Built with love
      - show_duration: false
      - show_transcript: false
    MD

    config = PodcastConfig.new("myshow")
    sc = config.site_config
    assert_equal "#e11d48", sc[:accent]
    assert_equal "#fb7185", sc[:accent_dark]
    assert_equal "#fefce8", sc[:bg]
    assert_equal "#1c1917", sc[:bg_dark]
    assert_equal "10px", sc[:radius]
    assert_equal "800px", sc[:max_width]
    assert_equal "Built with love", sc[:footer]
    assert_equal false, sc[:show_duration]
    assert_equal false, sc[:show_transcript]
  end

  def test_freshness_enabled_defaults_true
    write_guidelines("## Podcast\n- name: X\n")
    assert PodcastConfig.new("myshow").freshness_enabled?
  end

  def test_freshness_enabled_false_when_flag_off
    write_guidelines("## Podcast\n- name: X\n- freshness: off\n")
    refute PodcastConfig.new("myshow").freshness_enabled?
  end

  def test_freshness_lead_days_defaults_to_three
    write_guidelines("## Podcast\n- name: X\n")
    assert_equal 3, PodcastConfig.new("myshow").freshness_lead_days
  end

  def test_freshness_lead_days_reads_podcast_section
    write_guidelines("## Podcast\n- name: X\n- freshness_lead_days: 0\n")
    assert_equal 0, PodcastConfig.new("myshow").freshness_lead_days
  end

  def test_freshness_lead_days_invalid_value_falls_back_to_default
    write_guidelines("## Podcast\n- name: X\n- freshness_lead_days: soon\n")
    assert_equal 3, PodcastConfig.new("myshow").freshness_lead_days
  end

  # P26-4: story-trim keys.
  def test_min_pause_defaults_and_reads_audio_section
    write_guidelines("## Podcast\n- name: X\n")
    assert_equal 0.6, PodcastConfig.new("myshow").min_pause

    write_guidelines("## Podcast\n- name: X\n\n## Audio\n- min_pause: 1.2\n")
    assert_equal 1.2, PodcastConfig.new("myshow").min_pause

    write_guidelines("## Podcast\n- name: X\n\n## Audio\n- min_pause: none\n")
    assert_equal 0.6, PodcastConfig.new("myshow").min_pause
  end

  def test_trim_review_defaults_to_nil_and_reads_audio_section
    write_guidelines("## Podcast\n- name: X\n")
    assert_nil PodcastConfig.new("myshow").trim_review

    write_guidelines("## Podcast\n- name: X\n\n## Audio\n- trim_review: 0\n")
    assert_equal 0, PodcastConfig.new("myshow").trim_review
  end

  def test_trim_anchors_lists_feeds_with_an_anchor
    write_guidelines(<<~MD)
      ## Podcast
      - name: X

      ## Sources
      - rss:
        - https://a.example/feed starts_after: "here is your story" skip: 3
        - https://b.example/feed
        - https://c.example/feed ends_with: "good night"
    MD

    assert_equal [{url: "https://a.example/feed", starts_after: "here is your story"},
      {url: "https://c.example/feed", ends_with: "good night"}], PodcastConfig.new("myshow").trim_anchors
  end

  def test_trim_anchors_empty_without_rss
    write_guidelines("## Podcast\n- name: X\n")
    assert_equal [], PodcastConfig.new("myshow").trim_anchors
  end

  def test_cadence_days_defaults_to_nil
    write_guidelines("## Podcast\n- name: X\n")
    assert_nil PodcastConfig.new("myshow").cadence_days
  end

  def test_cadence_days_reads_podcast_section
    write_guidelines("## Podcast\n- name: X\n- cadence_days: 7\n")
    assert_equal 7, PodcastConfig.new("myshow").cadence_days
  end

  def test_cadence_days_invalid_value_is_ignored
    %w[weekly 0 -3 2.5].each do |value|
      write_guidelines("## Podcast\n- name: X\n- cadence_days: #{value}\n")
      assert_nil PodcastConfig.new("myshow").cadence_days, value
    end
  end

  # Q-133 (P19-6): a present-but-invalid value is a counted warning naming
  # the key and the fallback (today: silent).
  def test_parser_warnings_invalid_freshness_lead_days_names_key_and_default
    write_guidelines("## Podcast\n- name: X\n- freshness_lead_days: soon\n")
    assert_equal ["Podcast: freshness_lead_days 'soon' is not a whole number of days (0 or more); using the default 3"],
      PodcastConfig.new("myshow").parser_warnings
  end

  def test_parser_warnings_invalid_cadence_days_names_key_and_fallback
    %w[two 0 -3 2.5].each do |value|
      write_guidelines("## Podcast\n- name: X\n- cadence_days: #{value}\n")
      assert_equal ["Podcast: cadence_days '#{value}' is not a positive whole number of days; ignored, cadence is inferred from history"],
        PodcastConfig.new("myshow").parser_warnings, value
    end
  end

  def test_parser_warnings_valid_or_absent_freshness_and_cadence_are_silent
    ["", "- freshness_lead_days: 0\n- cadence_days: 7\n"].each do |lines|
      write_guidelines("## Podcast\n- name: X\n#{lines}")
      assert_empty PodcastConfig.new("myshow").parser_warnings, lines
    end
  end

  def test_site_config_defaults_when_section_missing
    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.
    MD

    config = PodcastConfig.new("myshow")
    assert_equal({}, config.site_config)
  end

  def test_site_config_sanitizes_css_values
    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.

      ## Site
      - accent: #e11d48; background: red}
    MD

    config = PodcastConfig.new("myshow")
    assert_equal "#e11d48 background: red", config.site_config[:accent]
  end

  def test_site_css_path_returns_path_when_exists
    File.write(File.join(@podcasts_dir, "site.css"), "body { color: red; }")

    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.
    MD

    config = PodcastConfig.new("myshow")
    assert_equal File.join(@podcasts_dir, "site.css"), config.site_css_path
  end

  def test_favicon_path_returns_ico
    File.write(File.join(@podcasts_dir, "favicon.ico"), "x")
    write_guidelines("## Format\nShort.\n\n## Tone\nFun.\n")

    config = PodcastConfig.new("myshow")
    assert_equal File.join(@podcasts_dir, "favicon.ico"), config.favicon_path
  end

  def test_favicon_path_returns_png_when_no_ico
    File.write(File.join(@podcasts_dir, "favicon.png"), "x")
    write_guidelines("## Format\nShort.\n\n## Tone\nFun.\n")

    config = PodcastConfig.new("myshow")
    assert_equal File.join(@podcasts_dir, "favicon.png"), config.favicon_path
  end

  def test_favicon_path_returns_nil_when_missing
    write_guidelines("## Format\nShort.\n\n## Tone\nFun.\n")

    config = PodcastConfig.new("myshow")
    assert_nil config.favicon_path
  end

  def test_site_css_path_returns_nil_when_missing
    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.
    MD

    config = PodcastConfig.new("myshow")
    assert_nil config.site_css_path
  end

  # --- LingQ section ---

  def test_parses_lingq_section
    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.

      ## LingQ
      - collection: 12345
      - level: 3
      - tags: podcast, slovenian
      - accent: sl-SI
      - status: new
    MD

    config = PodcastConfig.new("myshow")
    lc = config.lingq_config
    refute_nil lc
    assert_equal 12345, lc[:collection]
    assert_equal 3, lc[:level]
    assert_equal ["podcast", "slovenian"], lc[:tags]
    assert_equal "sl-SI", lc[:accent]
    assert_equal "new", lc[:status]
  end

  def test_lingq_enabled_with_config_token
    write_guidelines(<<~MD)
      ## Podcast
      - name: My Show

      ## Format
      Short.

      ## Tone
      Fun.

      ## Topics
      - News

      ## LingQ
      - collection: 12345
      - token: sk-test-key
    MD

    config = PodcastConfig.new("myshow")
    assert config.lingq_enabled?
  end

  def test_lingq_enabled_with_env_key
    write_guidelines(<<~MD)
      ## Podcast
      - name: My Show

      ## Format
      Short.

      ## Tone
      Fun.

      ## Topics
      - News

      ## LingQ
      - collection: 12345
    MD

    original_key = ENV["LINGQ_API_KEY"]
    ENV["LINGQ_API_KEY"] = "test-key"
    config = PodcastConfig.new("myshow")
    assert config.lingq_enabled?
  ensure
    original_key ? ENV["LINGQ_API_KEY"] = original_key : ENV.delete("LINGQ_API_KEY")
  end

  def test_lingq_not_enabled_without_token_or_env
    write_guidelines(<<~MD)
      ## Podcast
      - name: My Show

      ## Format
      Short.

      ## Tone
      Fun.

      ## Topics
      - News

      ## LingQ
      - collection: 12345
    MD

    original_key = ENV.delete("LINGQ_API_KEY")
    config = PodcastConfig.new("myshow")
    refute config.lingq_enabled?
  ensure
    ENV["LINGQ_API_KEY"] = original_key if original_key
  end

  # --- youtube_config / youtube_enabled? ---

  def test_youtube_config_parses_section
    write_guidelines(<<~MD)
      ## YouTube
      - playlist: PLxxxxxxxxx
      - privacy: unlisted
      - category: 27
      - tags: podcast, slovenian
    MD

    config = PodcastConfig.new("myshow")
    assert_equal "PLxxxxxxxxx", config.youtube_config[:playlist]
    assert_equal "unlisted", config.youtube_config[:privacy]
  end

  def test_youtube_enabled_with_env_vars
    write_guidelines("## YouTube\n- playlist: PLxxxxxxxxx")

    original_id = ENV["YOUTUBE_CLIENT_ID"]
    original_secret = ENV["YOUTUBE_CLIENT_SECRET"]
    ENV["YOUTUBE_CLIENT_ID"] = "test-id"
    ENV["YOUTUBE_CLIENT_SECRET"] = "test-secret"

    config = PodcastConfig.new("myshow")
    assert config.youtube_enabled?
  ensure
    ENV["YOUTUBE_CLIENT_ID"] = original_id
    ENV["YOUTUBE_CLIENT_SECRET"] = original_secret
  end

  def test_youtube_not_enabled_without_env_vars
    write_guidelines("## YouTube\n- playlist: PLxxxxxxxxx")

    original_id = ENV.delete("YOUTUBE_CLIENT_ID")
    original_secret = ENV.delete("YOUTUBE_CLIENT_SECRET")

    config = PodcastConfig.new("myshow")
    refute config.youtube_enabled?
  ensure
    ENV["YOUTUBE_CLIENT_ID"] = original_id if original_id
    ENV["YOUTUBE_CLIENT_SECRET"] = original_secret if original_secret
  end

  def test_youtube_nil_when_section_missing
    write_guidelines("## Podcast\n- name: Test")

    config = PodcastConfig.new("myshow")
    assert_nil config.youtube_config
    refute config.youtube_enabled?
  end

  def test_lingq_nil_when_section_missing
    write_guidelines(<<~MD)
      ## Format
      Short.

      ## Tone
      Fun.

      ## Topics
      - News
    MD

    config = PodcastConfig.new("myshow")
    assert_nil config.lingq_config
  end

  # --- twitter_config / twitter_enabled? ---

  def test_twitter_config_parses_section
    write_guidelines(<<~MD)
      ## Twitter
      - template: New ep: {title} {url}
      - since: 3
    MD

    config = PodcastConfig.new("myshow")
    assert_equal "New ep: {title} {url}", config.twitter_config[:template]
    assert_equal 3, config.twitter_config[:since]
  end

  def test_twitter_enabled_with_env_vars
    write_guidelines("## Twitter\n- template: {title}")

    saved = %w[TWITTER_CONSUMER_KEY TWITTER_CONSUMER_SECRET TWITTER_ACCESS_TOKEN TWITTER_ACCESS_SECRET].map { |k| [k, ENV[k]] }
    saved.each { |k, _| ENV[k] = "test-value" }

    config = PodcastConfig.new("myshow")
    assert config.twitter_enabled?
  ensure
    saved&.each { |k, v| v ? ENV[k] = v : ENV.delete(k) }
  end

  def test_twitter_not_enabled_without_env_vars
    write_guidelines("## Twitter\n- template: {title}")

    saved = %w[TWITTER_CONSUMER_KEY TWITTER_CONSUMER_SECRET TWITTER_ACCESS_TOKEN TWITTER_ACCESS_SECRET].map { |k| [k, ENV.delete(k)] }

    config = PodcastConfig.new("myshow")
    refute config.twitter_enabled?
  ensure
    saved&.each { |k, v| ENV[k] = v if v }
  end

  def test_twitter_nil_when_section_missing
    write_guidelines("## Podcast\n- name: Test")

    config = PodcastConfig.new("myshow")
    assert_nil config.twitter_config
    refute config.twitter_enabled?
  end

  # --- language_for_episode + site_episode_url ---

  def test_language_for_episode_detects_lang_suffix
    write_guidelines(<<~MD)
      ## Podcast
      - name: Test
      - language:
        - en
        - jp
        - it
    MD

    config = PodcastConfig.new("myshow")
    assert_equal "jp", config.language_for_episode("myshow-2026-04-26-jp")
    assert_equal "it", config.language_for_episode("myshow-2026-04-26-it")
    # No suffix → primary
    assert_equal "en", config.language_for_episode("myshow-2026-04-26")
  end

  def test_language_for_episode_unknown_two_letter_suffix_falls_back_to_primary
    write_guidelines(<<~MD)
      ## Podcast
      - name: Test
      - language:
        - en
        - jp
    MD

    config = PodcastConfig.new("myshow")
    # `xx` isn't configured, so it's not actually a language suffix —
    # treat as primary so we don't generate broken URLs.
    assert_equal "en", config.language_for_episode("myshow-2026-04-26-xx")
  end

  def test_site_episode_url_inserts_lang_for_non_primary
    write_guidelines(<<~MD)
      ## Podcast
      - name: Test
      - base_url: https://media.example.com/test
      - language:
        - en
        - it
    MD

    config = PodcastConfig.new("myshow")
    assert_equal "https://media.example.com/test/site/episodes/myshow-2026-04-26.html",
                 config.site_episode_url("myshow-2026-04-26")
    assert_equal "https://media.example.com/test/site/it/episodes/myshow-2026-04-26-it.html",
                 config.site_episode_url("myshow-2026-04-26-it")
  end

  def test_site_episode_url_nil_when_base_url_missing
    write_guidelines("## Podcast\n- name: Test")
    config = PodcastConfig.new("myshow")
    assert_nil config.site_episode_url("myshow-2026-04-26")
  end

  # --- feed_file_name (P7-6, ruling R6-01 (a)) ---

  def test_feed_file_name_primary_es_is_feed_xml
    write_guidelines("## Podcast\n- name: Test\n- language:\n  - es\n")
    config = PodcastConfig.new("myshow")
    assert_equal "feed.xml", config.feed_file_name("es")
  end

  def test_feed_file_name_en_es_primary_feed_xml_translated_suffixed
    write_guidelines("## Podcast\n- name: Test\n- language:\n  - en\n  - es\n")
    config = PodcastConfig.new("myshow")
    assert_equal "feed.xml", config.feed_file_name("en")
    assert_equal "feed-es.xml", config.feed_file_name("es")
  end

  def test_feed_file_name_sl_en_en_is_translated
    write_guidelines("## Podcast\n- name: Test\n- language:\n  - sl\n  - en\n")
    config = PodcastConfig.new("myshow")
    assert_equal "feed.xml", config.feed_file_name("sl")
    assert_equal "feed-en.xml", config.feed_file_name("en")
  end

  def test_feed_file_name_unconfigured_language_defaults_primary_en
    write_guidelines("## Podcast\n- name: Test\n")
    config = PodcastConfig.new("myshow")
    assert_equal "feed.xml", config.feed_file_name("en")
  end

  # P18-10 pin: the plain GuidelinesParser delegates return the parser's
  # own object (same identity), for a populated and an empty guidelines.
  PARSER_DELEGATES = {
    guidelines: :text, parser_warnings: :warnings, sources: :sources,
    languages: :languages, site_config: :site_config,
    transcription_engines: :transcription_engines, lingq_config: :lingq_config,
    links_config: :links_config, youtube_config: :youtube_config,
    twitter_config: :twitter_config
  }.freeze

  def test_parser_delegates_return_parser_objects_pinned
    full = "## Podcast\n- name: T\n## Sources\n- rss:\n  - https://ex.com/f\n## Site\n- accent: #fff\n" \
           "## LingQ\n- collection: 5\n## Links\n- show: true\n## YouTube\n- playlist: p\n" \
           "## Twitter\n- template: x\n## Audio\n- engine:\n  - open\n  - elab\n## Image\n- font\n"
    [full, ""].each do |text|
      write_guidelines(text)
      config = PodcastConfig.new("myshow")
      parser = config.send(:parser)
      PARSER_DELEGATES.each do |name, target|
        assert_same parser.public_send(target), config.public_send(name), "#{name} (#{text.empty? ? "empty" : "full"})"
      end
    end
  end

  private

  def write_guidelines(content)
    File.write(File.join(@podcasts_dir, "guidelines.md"), content)
  end
end
