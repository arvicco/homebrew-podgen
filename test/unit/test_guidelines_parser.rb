# frozen_string_literal: true

require_relative "../test_helper"
require "guidelines_parser"
require "cover_resolver"

class TestGuidelinesParser < Minitest::Test
  def setup
    @podcast_dir = Dir.mktmpdir("podgen_gp_test")
  end

  def teardown
    FileUtils.rm_rf(@podcast_dir)
  end

  # --- extract_section via extract_heading ---

  def test_extract_heading_returns_first_line
    parser = build_parser("## Name\nMy Show\n\n## Format\nShort.")
    assert_equal "My Show", parser.extract_heading("Name")
  end

  def test_extract_heading_returns_nil_for_missing
    parser = build_parser("## Podcast\n- name: Test")
    assert_nil parser.extract_heading("Missing")
  end

  # --- HTML comment stripping ---

  def test_strips_html_comments
    parser = build_parser("## Podcast\n<!-- hidden -->\n- name: Visible\n")
    assert_equal "Visible", parser.podcast_section[:name]
  end

  # --- podcast_section ---

  def test_parses_podcast_name_and_author
    parser = build_parser(<<~MD)
      ## Podcast
      - name: My Show
      - author: Jane Doe
      - type: news
    MD

    assert_equal "My Show", parser.podcast_section[:name]
    assert_equal "Jane Doe", parser.podcast_section[:author]
    assert_equal "news", parser.podcast_section[:type]
  end

  def test_parses_freshness_flag_in_podcast_section
    parser = build_parser("## Podcast\n- name: Test\n- freshness: off\n")

    assert_equal "off", parser.podcast_section[:freshness]
  end

  def test_parses_languages_with_voice_ids
    parser = build_parser(<<~MD)
      ## Podcast
      - name: Test
      - language:
        - en: voice_en
        - es: voice_es
    MD

    langs = parser.podcast_section[:languages]
    assert_equal 2, langs.length
    assert_equal "en", langs[0]["code"]
    assert_equal "voice_en", langs[0]["voice_id"]
    assert_equal "es", langs[1]["code"]
  end

  def test_parses_languages_without_voice_ids
    parser = build_parser(<<~MD)
      ## Podcast
      - name: Test
      - language:
        - en
        - fr
    MD

    langs = parser.podcast_section[:languages]
    assert_equal 2, langs.length
    assert_equal "en", langs[0]["code"]
    assert_nil langs[0]["voice_id"]
  end

  def test_parses_language_inline_translator
    parser = build_parser(<<~MD)
      ## Podcast
      - name: Test
      - language:
        - en
        - jp: voice_jp translator: openai
    MD

    langs = parser.podcast_section[:languages]
    assert_equal "jp", langs[1]["code"]
    assert_equal "voice_jp", langs[1]["voice_id"]
    assert_equal "openai", langs[1]["translator"]
  end

  def test_parses_language_inline_translator_and_model
    parser = build_parser(<<~MD)
      ## Podcast
      - name: Test
      - language:
        - jp: voice_jp translator: openai translation_model: gpt-5
    MD

    lang = parser.podcast_section[:languages].first
    assert_equal "jp", lang["code"]
    assert_equal "voice_jp", lang["voice_id"]
    assert_equal "openai", lang["translator"]
    assert_equal "gpt-5", lang["translation_model"]
  end

  def test_parses_language_inline_options_in_legacy_section
    parser = build_parser(<<~MD)
      ## Language
      - en
      - jp: voice_jp translator: openai translation_model: gpt-5
    MD

    lang = parser.languages[1]
    assert_equal "openai", lang["translator"]
    assert_equal "gpt-5", lang["translation_model"]
  end

  def test_language_entry_without_voice_id_but_with_options
    parser = build_parser(<<~MD)
      ## Language
      - jp: translator: openai
    MD

    # When no voice_id is present, only options
    lang = parser.languages.first
    assert_equal "jp", lang["code"]
    assert_equal "openai", lang["translator"]
    assert_nil lang["voice_id"]
  end

  def test_language_entry_ignores_unknown_inline_keys
    parser = build_parser(<<~MD)
      ## Language
      - jp: voice_jp foo: bar translator: openai
    MD

    lang = parser.languages.first
    assert_equal "openai", lang["translator"]
    refute lang.key?("foo")
  end

  def test_podcast_section_empty_when_missing
    parser = build_parser("## Format\nShort.\n")
    assert_equal({}, parser.podcast_section)
  end

  # --- audio_section ---

  def test_parses_audio_skip_and_cut
    parser = build_parser(<<~MD)
      ## Audio
      - skip: 30
      - cut: 1:20
    MD

    assert_equal 30.0, parser.audio_section[:skip]
    assert parser.audio_section[:cut].absolute?
  end

  def test_parses_audio_engines
    parser = build_parser(<<~MD)
      ## Audio
      - engine:
        - open
        - groq
    MD

    assert_equal %w[open groq], parser.audio_section[:engines]
  end

  def test_parses_audio_autotrim_bare
    parser = build_parser("## Audio\n- autotrim\n")
    assert_equal true, parser.audio_section[:autotrim]
  end

  def test_parses_audio_autotrim_with_colon
    parser = build_parser("## Audio\n- autotrim: true\n")
    assert_equal true, parser.audio_section[:autotrim]
  end

  def test_audio_section_empty_when_missing
    parser = build_parser("## Podcast\n- name: Test\n")
    assert_equal({}, parser.audio_section)
  end

  # --- image_section ---

  def test_parses_image_section
    parser = build_parser(<<~MD)
      ## Image
      - cover: artwork.png
      - base_image: bg.png
      - font: Helvetica
      - font_size: 48
    MD

    assert_equal "artwork.png", parser.image_section[:cover]
    assert_equal File.join(@podcast_dir, "bg.png"), parser.image_section[:base_image]
    assert_equal "Helvetica", parser.image_section[:font]
    assert_equal 48, parser.image_section[:font_size]
  end

  def test_image_base_image_resolves_relative_path
    parser = build_parser("## Image\n- base_image: images/bg.png\n")
    assert_equal File.join(@podcast_dir, "images/bg.png"), parser.image_section[:base_image]
  end

  def test_image_base_image_keeps_absolute_path
    parser = build_parser("## Image\n- base_image: /absolute/bg.png\n")
    assert_equal "/absolute/bg.png", parser.image_section[:base_image]
  end

  def test_image_section_parses_all_fields
    parser = build_parser(<<~MD)
      ## Image
      - cover: artwork.png
      - image: ep.png
      - base_image: bg.png
      - font: Arial
      - font_color: #fff
      - font_size: 36
      - width: 400
      - gravity: north
      - x_offset: 10
      - y_offset: 20
    MD

    s = parser.image_section
    assert_equal "artwork.png", s[:cover]
    assert_equal "ep.png", s[:image]
    assert_equal File.join(@podcast_dir, "bg.png"), s[:base_image]
    assert_equal "Arial", s[:font]
    assert_equal "#fff", s[:font_color]
    assert_equal 36, s[:font_size]
    assert_equal 400, s[:width]
    assert_equal "north", s[:gravity]
    assert_equal 10, s[:x_offset]
    assert_equal 20, s[:y_offset]
  end

  def test_image_section_accepts_text_prefix_as_alias
    parser = build_parser(<<~MD)
      ## Image
      - text_width: 500
      - text_gravity: south
      - text_x_offset: 12
      - text_y_offset: 24
    MD

    s = parser.image_section
    assert_equal 500, s[:width],   "text_width: alias should map to :width"
    assert_equal "south", s[:gravity]
    assert_equal 12, s[:x_offset]
    assert_equal 24, s[:y_offset]
    refute s.key?(:text_width)
    refute s.key?(:text_gravity)
  end

  def test_audio_section_warns_on_misindented_lines
    # An indented line nested under a valued key is ignored with a warning;
    # a section whose items are all indented is accepted as-is (P4-7).
    parser = build_parser(<<~MD)
      ## Audio
      - language: sl
        - tts_model: eleven_v3
    MD
    parser.audio_section
    refute_empty parser.warnings, "expected a warning for the misindented line"
    assert(parser.warnings.any? { |w| w.include?("tts_model: eleven_v3") })
  end

  def test_audio_section_no_warning_for_engine_subitems
    parser = build_parser(<<~MD)
      ## Audio
      - engine:
        - elab
        - groq
    MD
    parser.audio_section
    assert_empty parser.warnings
  end

  def test_image_section_parses_auto_cover_keys
    parser = build_parser(<<~MD)
      ## Image
      - auto_cover_min_bytes: 30000
      - auto_cover_min_score: 12
      - auto_cover_candidates: 8
      - auto_cover_model: claude-haiku-4-5-20251001
    MD

    s = parser.image_section
    assert_equal 30_000, s[:auto_cover_min_bytes]
    assert_equal 12, s[:auto_cover_min_score]
    assert_equal 8, s[:auto_cover_candidates]
    assert_equal "claude-haiku-4-5-20251001", s[:auto_cover_model]
  end

  def test_image_section_empty_when_missing
    parser = build_parser("## Podcast\n- name: Test\n")
    assert_equal({}, parser.image_section)
  end

  # --- site_config ---

  def test_parses_site_section
    parser = build_parser(<<~MD)
      ## Site
      - accent: #ff6600
      - radius: 8px
      - footer: My Footer
      - show_duration: false
    MD

    assert_equal "#ff6600", parser.site_config[:accent]
    assert_equal "8px", parser.site_config[:radius]
    assert_equal "My Footer", parser.site_config[:footer]
    assert_equal false, parser.site_config[:show_duration]
  end

  def test_site_hex_color_with_inline_comment
    parser = build_parser("## Site\n- accent: #e11d48  # rose red\n")
    assert_equal "#e11d48", parser.site_config[:accent]
  end

  def test_site_sanitizes_css
    parser = build_parser("## Site\n- accent: red;}\n")
    assert_equal "red", parser.site_config[:accent]
  end

  def test_site_section_parses_all_fields
    parser = build_parser(<<~MD)
      ## Site
      - accent: #ff0000
      - accent_dark: #cc0000
      - bg: #ffffff
      - bg_dark: #000000
      - radius: 4px
      - max_width: 800px
      - footer: Copyright 2025
      - show_duration: true
      - show_transcript: false
    MD

    s = parser.site_config
    assert_equal "#ff0000", s[:accent]
    assert_equal "#cc0000", s[:accent_dark]
    assert_equal "#ffffff", s[:bg]
    assert_equal "#000000", s[:bg_dark]
    assert_equal "4px", s[:radius]
    assert_equal "800px", s[:max_width]
    assert_equal "Copyright 2025", s[:footer]
    assert_equal true, s[:show_duration]
    assert_equal false, s[:show_transcript]
  end

  def test_site_config_empty_when_missing
    parser = build_parser("## Podcast\n- name: Test\n")
    assert_equal({}, parser.site_config)
  end

  def test_site_index_episodes_parses_positive_integer
    parser = build_parser("## Site\n- index_episodes: 5\n")
    assert_equal({index_episodes: 5}, parser.site_config)
  end

  def test_site_index_episodes_ignores_non_positive_value
    parser = build_parser("## Site\n- index_episodes: 0\n- footer: Hi\n")
    assert_equal({footer: "Hi"}, parser.site_config)
    parser = build_parser("## Site\n- index_episodes: many\n")
    assert_equal({}, parser.site_config)
  end

  # --- sources ---

  def test_parses_sources_simple
    parser = build_parser(<<~MD)
      ## Sources
      - exa
      - hackernews
    MD

    assert_equal true, parser.sources["exa"]
    assert_equal true, parser.sources["hackernews"]
  end

  def test_parses_sources_with_rss_list
    parser = build_parser(<<~MD)
      ## Sources
      - rss:
        - https://example.com/feed
        - https://other.com/feed
    MD

    assert_equal 2, parser.sources["rss"].length
    assert_equal "https://example.com/feed", parser.sources["rss"][0]
  end

  def test_parses_rss_with_inline_options
    parser = build_parser(<<~MD)
      ## Sources
      - rss:
        - https://example.com/feed skip: 30 cut: 10
    MD

    entry = parser.sources["rss"][0]
    assert_equal "https://example.com/feed", entry[:url]
    assert_equal 30.0, entry[:skip]
    assert_equal 10.0, entry[:cut]
  end

  def test_parses_rss_with_autotrim_flag
    parser = build_parser(<<~MD)
      ## Sources
      - rss:
        - https://example.com/feed autotrim
    MD

    entry = parser.sources["rss"][0]
    assert_equal true, entry[:autotrim]
  end

  def test_parses_rss_with_tag
    parser = build_parser(<<~MD)
      ## Sources
      - rss:
        - https://anchor.fm/s/7ad18ac4/podcast/rss tag: babi skip: 30
    MD

    entry = parser.sources["rss"][0]
    assert_equal "https://anchor.fm/s/7ad18ac4/podcast/rss", entry[:url]
    assert_equal "babi", entry[:tag]
    assert_equal 30.0, entry[:skip]
  end

  def test_parses_rss_with_overlay_overrides
    parser = build_parser(<<~MD)
      ## Sources
      - rss:
        - https://example.com/feed font: Arial font_color: white font_size: 42 width: 500 gravity: south x_offset: 12 y_offset: 24
    MD

    entry = parser.sources["rss"][0]
    assert_equal "https://example.com/feed", entry[:url]
    assert_equal "Arial", entry[:font]
    assert_equal "white", entry[:font_color]
    assert_equal 42, entry[:font_size]
    assert_equal 500, entry[:width]
    assert_equal "south", entry[:gravity]
    assert_equal 12, entry[:x_offset]
    assert_equal 24, entry[:y_offset]
  end

  def test_parses_rss_with_partial_overlay_overrides
    parser = build_parser(<<~MD)
      ## Sources
      - rss:
        - https://example.com/feed font_size: 36 gravity: north
    MD

    entry = parser.sources["rss"][0]
    assert_equal 36, entry[:font_size]
    assert_equal "north", entry[:gravity]
    refute entry.key?(:font)
    refute entry.key?(:font_color)
  end

  def test_parses_rss_with_text_prefix_aliases
    parser = build_parser(<<~MD)
      ## Sources
      - rss:
        - https://example.com/feed text_width: 500 text_gravity: south text_x_offset: 12 text_y_offset: 24
    MD

    entry = parser.sources["rss"][0]
    assert_equal 500, entry[:width],   "text_width: alias should map to :width"
    assert_equal "south", entry[:gravity]
    assert_equal 12, entry[:x_offset]
    assert_equal 24, entry[:y_offset]
    refute entry.key?(:text_width)
    refute entry.key?(:text_gravity)
  end

  def test_parses_rss_with_weight
    parser = build_parser(<<~MD)
      ## Sources
      - rss:
        - https://example.com/feed1 tag: alpha weight: 40
        - https://example.com/feed2 tag: beta weight: 20
    MD

    entries = parser.sources["rss"]
    assert_equal 40, entries[0][:weight]
    assert_equal 20, entries[1][:weight]
  end

  def test_parses_select_mode
    parser = build_parser(<<~MD)
      ## Sources
      - select: weights
      - rss:
        - https://example.com/feed
    MD

    assert_equal ["weights"], parser.sources["select"]
  end

  def test_parses_select_mode_strips_inline_comment
    parser = build_parser(<<~MD)
      ## Sources
      - select: weights # latest (default) | cycle | weights
      - rss:
        - https://example.com/feed
    MD

    assert_equal ["weights"], parser.sources["select"]
  end

  def test_inline_comment_does_not_strip_url_fragments
    parser = build_parser(<<~MD)
      ## Sources
      - rss:
        - https://example.com/feed#section
    MD

    assert_equal "https://example.com/feed#section", parser.sources["rss"][0]
  end

  def test_sources_defaults_to_exa
    parser = build_parser("## Podcast\n- name: Test\n")
    assert_equal({ "exa" => true }, parser.sources)
  end

  def test_parses_max_length
    parser = build_parser(<<~MD)
      ## Sources
      - max_length: 20:00
      - rss:
        - https://example.com/feed
    MD

    assert_equal ["20:00"], parser.sources["max_length"]
  end

  def test_parses_min_length
    parser = build_parser(<<~MD)
      ## Sources
      - min_length: 5:00
      - max_length: 30:00
      - rss:
        - https://example.com/feed
    MD

    assert_equal ["5:00"], parser.sources["min_length"]
    assert_equal ["30:00"], parser.sources["max_length"]
  end

  # --- lingq_config ---

  def test_parses_lingq_section
    parser = build_parser(<<~MD)
      ## LingQ
      - collection: 12345
      - level: 3
      - tags: podcast, ruby
    MD

    assert_equal 12345, parser.lingq_config[:collection]
    assert_equal 3, parser.lingq_config[:level]
    assert_equal %w[podcast ruby], parser.lingq_config[:tags]
  end

  def test_parses_lingq_token
    parser = build_parser(<<~MD)
      ## LingQ
      - collection: 12345
      - token: sk-test-key-123
    MD

    assert_equal "sk-test-key-123", parser.lingq_config[:token]
    assert_equal 12345, parser.lingq_config[:collection]
  end

  def test_lingq_config_nil_when_missing
    parser = build_parser("## Podcast\n- name: Test\n")
    assert_nil parser.lingq_config
  end

  def test_lingq_config_parses_image_and_style_fields
    parser = build_parser(<<~MD)
      ## LingQ
      - collection: 999
      - image: cover.png
      - base_image: bg.png
      - font: Arial
      - font_color: white
      - font_size: 24
      - width: 300
      - gravity: center
      - x_offset: 5
      - y_offset: 10
      - accent: blue
      - status: private
    MD

    c = parser.lingq_config
    assert_equal 999, c[:collection]
    assert_equal File.join(@podcast_dir, "cover.png"), c[:image]
    assert_equal File.join(@podcast_dir, "bg.png"), c[:base_image]
    assert_equal "Arial", c[:font]
    assert_equal "white", c[:font_color]
    assert_equal 24, c[:font_size]
    assert_equal 300, c[:width]
    assert_equal "center", c[:gravity]
    assert_equal 5, c[:x_offset]
    assert_equal 10, c[:y_offset]
    assert_equal "blue", c[:accent]
    assert_equal "private", c[:status]
  end

  # Q-50 (P5-2a): a URL image is not prefixed with the podcast dir
  def test_lingq_config_image_url_is_unchanged
    parser = build_parser("## LingQ\n- image: https://x/y.png\n")
    assert_equal "https://x/y.png", parser.lingq_config[:image]
  end

  def test_lingq_config_image_relative_path_still_resolves
    parser = build_parser("## LingQ\n- image: covers/a.png\n")
    assert_equal File.join(@podcast_dir, "covers/a.png"), parser.lingq_config[:image]
  end

  # --- youtube_config ---

  def test_parses_youtube_section
    parser = build_parser(<<~MD)
      ## YouTube
      - playlist: PLxxxxxxxxx
      - privacy: unlisted
      - category: 27
      - tags: podcast, slovenian, language learning
    MD
    assert_equal "PLxxxxxxxxx", parser.youtube_config[:playlist]
    assert_equal "unlisted", parser.youtube_config[:privacy]
    assert_equal "27", parser.youtube_config[:category]
    assert_equal ["podcast", "slovenian", "language learning"], parser.youtube_config[:tags]
  end

  def test_youtube_config_nil_when_missing
    parser = build_parser("## Podcast\n- name: Test")
    assert_nil parser.youtube_config
  end

  def test_youtube_config_rejects_invalid_privacy
    parser = build_parser("## YouTube\n- privacy: secret\n- playlist: PLabc")
    assert_equal "PLabc", parser.youtube_config[:playlist]
    refute parser.youtube_config.key?(:privacy)
  end

  # --- languages ---

  def test_languages_from_podcast_section
    parser = build_parser(<<~MD)
      ## Podcast
      - name: Test
      - language:
        - en
        - es
    MD

    assert_equal 2, parser.languages.length
    assert_equal "en", parser.languages[0]["code"]
  end

  def test_languages_from_legacy_section
    parser = build_parser(<<~MD)
      ## Podcast
      - name: Test

      ## Language
      - en
      - fr
    MD

    assert_equal 2, parser.languages.length
    assert_equal "fr", parser.languages[1]["code"]
  end

  def test_languages_inline_single_podcast_language_is_the_primary
    # P7-6: `- language: es` under ## Podcast declares a one-language
    # podcast (primary es) — before, the inline form was silently dropped
    # and the podcast fell back to en.
    parser = build_parser("## Podcast\n- name: Test\n- language: es\n")
    assert_equal [{ "code" => "es" }], parser.languages
  end

  def test_languages_defaults_to_english
    parser = build_parser("## Podcast\n- name: Test\n")
    assert_equal [{ "code" => "en" }], parser.languages
  end

  # --- transcription_engines ---

  def test_engines_from_audio_section
    parser = build_parser(<<~MD)
      ## Audio
      - engine:
        - open
        - elab
        - groq
    MD

    assert_equal %w[open elab groq], parser.transcription_engines
  end

  def test_engines_from_legacy_section
    parser = build_parser(<<~MD)
      ## Transcription Engine
      - groq
      - open
    MD

    assert_equal %w[groq open], parser.transcription_engines
  end

  def test_engines_defaults_to_open
    parser = build_parser("## Podcast\n- name: Test\n")
    assert_equal ["open"], parser.transcription_engines
  end

  def test_warnings_reports_unparseable_section_instead_of_raising
    parser = build_parser(<<~MD)
      ## Audio
      - skip: abc
    MD

    # Priming must not let one malformed section crash the warnings read —
    # `podgen validate` exists precisely for broken configs. The exception
    # still surfaces at real section access (memoization doesn't cache it).
    warns = parser.warnings
    assert(warns.any? { |w| w.include?("audio_section") && w.include?("ArgumentError") },
      "malformed section must become a warning, got: #{warns.inspect}")
    assert_raises(ArgumentError) { parser.audio_section }
  end

  def test_warnings_are_primed_without_prior_section_access
    parser = build_parser(<<~MD)
      ## Transcription Engine
      - whisper
    MD

    # Regression: warnings are appended during lazy section parsing, so a
    # consumer reading #warnings before touching any section saw [] and
    # surfaced nothing. #warnings must prime all sections first.
    assert(parser.warnings.any? { |w| w.include?("whisper") },
      "warnings must be populated without the caller touching transcription_engines first")
  end

  def test_known_engine_codes_match_engine_manager_registry
    require "transcription/engine_manager"

    assert_equal Transcription::EngineManager::REGISTRY.keys.sort,
      GuidelinesParser::KNOWN_ENGINE_CODES.sort,
      "KNOWN_ENGINE_CODES mirrors EngineManager::REGISTRY — update both together"
  end

  def test_unknown_engine_code_warns_but_is_kept
    parser = build_parser(<<~MD)
      ## Transcription Engine
      - whisper
      - open
    MD

    # Warn only — never a hard error; the code is kept so EngineManager
    # remains the single authority on what actually runs.
    assert_equal %w[whisper open], parser.transcription_engines
    assert(parser.warnings.any? { |w| w.include?("whisper") && w.include?("unknown") },
      "unknown engine code must produce a warning, got: #{parser.warnings.inspect}")
  end

  def test_known_engine_codes_do_not_warn
    parser = build_parser(<<~MD)
      ## Transcription Engine
      - open
      - elab
      - groq
      - gemi
    MD

    parser.transcription_engines
    assert_empty parser.warnings
  end

  # --- links_config ---

  def test_parses_links_section
    parser = build_parser(<<~MD)
      ## Links
      - show: true
    MD

    assert_equal({ show: true }, parser.links_config)
  end

  def test_links_config_nil_when_show_false
    parser = build_parser(<<~MD)
      ## Links
      - show: false
    MD

    assert_nil parser.links_config
  end

  def test_parses_links_position_bottom
    parser = build_parser("## Links\n- show: true\n- position: bottom\n")
    assert_equal "bottom", parser.links_config[:position]
  end

  def test_parses_links_position_inline
    parser = build_parser("## Links\n- show: true\n- position: inline\n")
    assert_equal "inline", parser.links_config[:position]
  end

  def test_parses_links_position_inline_with_comment
    parser = build_parser("## Links\n- show: true\n- position: inline    # bottom or inline\n")
    assert_equal "inline", parser.links_config[:position]
  end

  def test_parses_links_invalid_position_ignored
    parser = build_parser("## Links\n- show: true\n- position: scattered\n")
    refute parser.links_config.key?(:position)
  end

  def test_parses_links_title
    parser = build_parser("## Links\n- show: true\n- title: Read more\n")
    assert_equal "Read more", parser.links_config[:title]
  end

  def test_parses_links_max
    parser = build_parser("## Links\n- show: true\n- max: 5\n")
    assert_equal 5, parser.links_config[:max]
  end

  def test_parses_links_max_zero_ignored
    parser = build_parser("## Links\n- show: true\n- max: 0\n")
    refute parser.links_config.key?(:max)
  end

  def test_parses_links_full_config
    parser = build_parser(<<~MD)
      ## Links
      - show: true
      - position: inline
      - title: Sources
      - max: 3
    MD

    c = parser.links_config
    assert_equal true, c[:show]
    assert_equal "inline", c[:position]
    assert_equal "Sources", c[:title]
    assert_equal 3, c[:max]
  end

  def test_links_config_nil_when_missing
    parser = build_parser("## Podcast\n- name: Test\n")
    assert_nil parser.links_config
  end

  # --- vocabulary_config ---

  def test_parses_vocabulary_level
    parser = build_parser(<<~MD)
      ## Vocabulary
      - level: B1
    MD

    assert_equal({ level: "B1" }, parser.vocabulary_config)
  end

  def test_parses_vocabulary_level_case_insensitive
    parser = build_parser(<<~MD)
      ## Vocabulary
      - level: b2
    MD

    assert_equal({ level: "B2" }, parser.vocabulary_config)
  end

  def test_vocabulary_config_nil_when_missing
    parser = build_parser("## Podcast\n- name: Test\n")
    assert_nil parser.vocabulary_config
  end

  def test_vocabulary_config_nil_when_empty
    parser = build_parser("## Vocabulary\n\n## Podcast\n- name: Test\n")
    assert_nil parser.vocabulary_config
  end

  def test_vocabulary_rejects_invalid_level
    parser = build_parser(<<~MD)
      ## Vocabulary
      - level: X1
    MD

    assert_nil parser.vocabulary_config
  end

  def test_parses_vocabulary_full_config
    parser = build_parser(<<~MD)
      ## Vocabulary
      - level: B2
      - max: 15
      - frequency: rare
      - similar: Russian
      - filter: Skip animal names
    MD

    config = parser.vocabulary_config
    assert_equal "B2", config[:level]
    assert_equal 15, config[:max]
    assert_equal "rare", config[:frequency]
    assert_equal "Russian", config[:similar]
    assert_equal "Skip animal names", config[:filter]
  end

  def test_vocabulary_max_rejects_zero
    parser = build_parser(<<~MD)
      ## Vocabulary
      - level: B2
      - max: 0
    MD

    refute parser.vocabulary_config.key?(:max)
  end

  def test_vocabulary_frequency_rejects_invalid
    parser = build_parser(<<~MD)
      ## Vocabulary
      - level: B2
      - frequency: sometimes
    MD

    refute parser.vocabulary_config.key?(:frequency)
  end

  def test_parses_vocabulary_target_language
    parser = build_parser(<<~MD)
      ## Vocabulary
      - level: B2
      - target: Polish
    MD

    assert_equal "Polish", parser.vocabulary_config[:target]
  end

  def test_parses_vocabulary_multi_target
    parser = build_parser(<<~MD)
      ## Vocabulary
      - level: B2
      - target: English, Russian
    MD

    assert_equal "English, Russian", parser.vocabulary_config[:target]
  end

  def test_parses_vocabulary_priority
    parser = build_parser(<<~MD)
      ## Vocabulary
      - level: B2
      - priority: frequent
    MD

    assert_equal "frequent", parser.vocabulary_config[:priority]
  end

  def test_vocabulary_priority_rejects_invalid
    parser = build_parser(<<~MD)
      ## Vocabulary
      - level: B2
      - priority: random
    MD

    refute parser.vocabulary_config.key?(:priority)
  end

  def test_vocabulary_target_defaults_to_nil_when_missing
    parser = build_parser(<<~MD)
      ## Vocabulary
      - level: B2
    MD

    assert_nil parser.vocabulary_config[:target]
  end

  # --- twitter ---

  def test_twitter_section_parses_template_and_since
    parser = build_parser(<<~MD)
      ## Twitter
      - template: "New episode: {title}"
      - since: 14
    MD

    assert_equal "\"New episode: {title}\"", parser.twitter_config[:template]
    assert_equal 14, parser.twitter_config[:since]
    refute parser.twitter_config.key?(:languages)
  end

  def test_twitter_languages_parsed_as_normalized_list
    parser = build_parser(<<~MD)
      ## Twitter
      - languages: EN, IT
    MD

    assert_equal %w[en it], parser.twitter_config[:languages]
  end

  def test_twitter_languages_all_yields_special_token
    parser = build_parser(<<~MD)
      ## Twitter
      - languages: all
    MD

    assert_equal :all, parser.twitter_config[:languages]
  end

  # Q-133 (P19-6): a heading at EOF without a trailing newline is the
  # heading of an empty section, as it is with the newline (today: nil).
  def test_extract_section_heading_at_eof_without_newline_is_empty_section
    ["## Podcast\n- name: T\n## Twitter", "## Podcast\n- name: T\n## Twitter  ", "## Podcast\n- name: T\n## Twitter\n"].each do |text|
      assert_equal "", build_parser(text).send(:extract_section, "Twitter"), text.inspect
    end
    assert_nil build_parser("## Podcast\n- name: T\n## TwitterX").send(:extract_section, "Twitter")
  end

  def test_twitter_section_returns_nil_when_absent
    parser = build_parser("## Podcast\n- name: Test\n")
    assert_nil parser.twitter_config
  end

  # --- translation glossary ---

  def test_translation_glossary_parses_per_language_pairs
    parser = build_parser(<<~MD)
      ## Translation Glossary
      - jp:
        - Bitcoin: ビットコイン
        - GitHub: GitHub
        - mining: マイニング
      - es:
        - mining: minería
        - covered call: covered call
    MD

    glossary = parser.translation_glossary
    assert_equal "ビットコイン", glossary["jp"]["Bitcoin"]
    assert_equal "GitHub", glossary["jp"]["GitHub"]
    assert_equal "minería", glossary["es"]["mining"]
    assert_equal "covered call", glossary["es"]["covered call"]
  end

  def test_translation_glossary_normalizes_lang_codes_to_lowercase
    parser = build_parser(<<~MD)
      ## Translation Glossary
      - JP:
        - Bitcoin: ビットコイン
    MD

    assert_equal "ビットコイン", parser.translation_glossary["jp"]["Bitcoin"]
  end

  def test_translation_glossary_returns_empty_when_section_missing
    parser = build_parser("## Podcast\n- name: Test")
    assert_equal({}, parser.translation_glossary)
  end

  def test_translation_glossary_warns_on_partial_flat_under_valid_language
    # The most common typo: one entry correctly nested, another accidentally
    # unindented. The all-flat warning would silently miss this.
    parser = build_parser(<<~MD)
      ## Translation Glossary
      - jp:
        - Bitcoin: ビットコイン
      - mining: マイニング
    MD

    # The nested entry is parsed.
    assert_equal "ビットコイン", parser.translation_glossary["jp"]["Bitcoin"]
    # But the dropped flat entry must be reported.
    assert(parser.warnings.any? { |w| w.match?(/glossary/i) && w.include?("1 top-level") },
      "expected warning naming the dropped count, got: #{parser.warnings.inspect}")
  end

  def test_translation_glossary_warns_when_entries_lack_language_wrapper
    # User forgets the per-language wrapper and writes entries flat at the
    # top level. Parser silently dropped them — should warn so the user
    # finds out their glossary isn't in effect.
    parser = build_parser(<<~MD)
      ## Translation Glossary
      - Bitcoin: ビットコイン
      - mining: マイニング
    MD

    assert_equal({}, parser.translation_glossary)
    assert(parser.warnings.any? { |w| w.match?(/glossary/i) && w.match?(/language/i) },
      "expected warning naming 'glossary' and 'language', got: #{parser.warnings.inspect}")
  end

  def test_translation_glossary_skips_malformed_entries
    parser = build_parser(<<~MD)
      ## Translation Glossary
      - jp:
        - Bitcoin: ビットコイン
        - just_a_word_no_colon
        - : empty_term
        - empty_translation:
    MD

    pairs = parser.translation_glossary["jp"]
    assert_equal 1, pairs.length
    assert_equal "ビットコイン", pairs["Bitcoin"]
  end

  # --- text accessor ---

  def test_text_returns_comment_stripped_guidelines
    parser = build_parser("## Podcast\n<!-- comment -->\n- name: Test\n")
    refute_includes parser.text, "<!-- comment -->"
    assert_includes parser.text, "- name: Test"
  end

  # --- extract_section (characterization, private) ---

  def test_extract_section_body_up_to_next_heading
    parser = build_parser("## A\nline1\nline2\n\n## B\nother\n")
    assert_equal "line1\nline2\n\n", parser.send(:extract_section, "A")
  end

  def test_extract_section_body_to_eof
    parser = build_parser("## A\nline1\nline2\n")
    assert_equal "line1\nline2\n", parser.send(:extract_section, "A")
  end

  def test_extract_section_missing_heading_returns_nil
    parser = build_parser("## A\nline1\n")
    assert_nil parser.send(:extract_section, "Missing")
  end

  def test_extract_section_heading_at_eof_with_newline_returns_empty
    parser = build_parser("## A\nx\n\n## B\n")
    assert_equal "", parser.send(:extract_section, "B")
  end

  # Q-133 (P19-6) changed the characterization: a bare "## B" as the final
  # line is an empty body, as with the trailing newline (was nil).
  def test_extract_section_heading_at_eof_without_newline_returns_empty
    parser = build_parser("## A\nx\n\n## B")
    assert_equal "", parser.send(:extract_section, "B")
  end

  # --- parse_language_entry (characterization, private) ---

  def test_parse_language_entry_plain_code
    parser = build_parser("")
    assert_equal({ "code" => "en" }, parser.send(:parse_language_entry, "en"))
  end

  def test_parse_language_entry_code_with_voice_id
    parser = build_parser("")
    assert_equal({ "code" => "es", "voice_id" => "VOICE_ES" },
      parser.send(:parse_language_entry, "es: VOICE_ES"))
  end

  def test_parse_language_entry_inline_translator_and_model
    parser = build_parser("")
    expected = {
      "code" => "jp",
      "voice_id" => "VOICE_JP",
      "translator" => "openai",
      "translation_model" => "gpt-5"
    }
    assert_equal expected,
      parser.send(:parse_language_entry, "jp: VOICE_JP translator: openai translation_model: gpt-5")
  end

  def test_parse_language_entry_inline_key_without_voice_id
    parser = build_parser("")
    assert_equal({ "code" => "jp", "translator" => "openai" },
      parser.send(:parse_language_entry, "jp: translator: openai"))
  end

  def test_parse_language_entry_unknown_inline_key_dropped
    parser = build_parser("")
    assert_equal({ "code" => "jp", "voice_id" => "V1" },
      parser.send(:parse_language_entry, "jp: V1 bogus: nope"))
  end

  # --- parse_source_item (characterization, private) ---

  def test_parse_source_item_non_rss_returned_as_is
    parser = build_parser("")
    assert_equal "whatever skip: 3", parser.send(:parse_source_item, "hn", "whatever skip: 3")
  end

  def test_parse_source_item_plain_url_returned_as_string
    parser = build_parser("")
    assert_equal "https://example.com/feed",
      parser.send(:parse_source_item, "rss", "https://example.com/feed")
  end

  def test_parse_source_item_inline_skip_and_cut
    parser = build_parser("")
    result = parser.send(:parse_source_item, "rss", "https://example.com/feed skip: 38 cut: 10")
    assert_equal "https://example.com/feed", result[:url]
    assert_in_delta 38.0, result[:skip]
    assert_in_delta 10.0, result[:cut]
    assert_equal %i[url skip cut], result.keys
  end

  def test_parse_source_item_bare_autotrim_flag
    parser = build_parser("")
    assert_equal({ url: "https://example.com/feed", autotrim: true },
      parser.send(:parse_source_item, "rss", "https://example.com/feed autotrim"))
  end

  def test_parse_source_item_tag_and_weight
    parser = build_parser("")
    result = parser.send(:parse_source_item, "rss", "https://example.com/feed tag: cortes weight: 3")
    assert_equal({ url: "https://example.com/feed", tag: "cortes", weight: 3 }, result)
  end

  # --- story-trim anchors and audio keys (P26-4) ---

  def test_parse_source_item_quoted_anchor_phrases_keep_spaces_and_colons
    parser = build_parser("")
    result = parser.send(:parse_source_item, "rss",
      'https://example.com/feed skip: 3 starts_after: "listen: here is your story" ends_with: "the end" tag: t')

    assert_equal({url: "https://example.com/feed", skip: 3.0, starts_after: "listen: here is your story",
                  ends_with: "the end", tag: "t"}, result)
    assert_empty parser.warnings
  end

  def test_parse_source_item_unquoted_anchor_phrase_runs_to_the_next_option
    parser = build_parser("")
    result = parser.send(:parse_source_item, "rss", "https://example.com/feed starts_after: once upon a time cut: 4")

    assert_equal({url: "https://example.com/feed", starts_after: "once upon a time", cut: 4.0}, result)
  end

  def test_parse_source_item_quoted_phrase_hides_option_words
    parser = build_parser("")
    result = parser.send(:parse_source_item, "rss", 'https://example.com/feed ends_with: "sleep autotrim tag: no"')

    assert_equal({url: "https://example.com/feed", ends_with: "sleep autotrim tag: no"}, result)
  end

  def test_parse_source_item_empty_anchor_phrase_warns_and_is_ignored
    parser = build_parser("")
    result = parser.send(:parse_source_item, "rss", 'https://example.com/feed starts_after: "" skip: 2')

    assert_equal({url: "https://example.com/feed", skip: 2.0}, result)
    assert_equal ["Sources: rss option starts_after needs a phrase (starts_after: \"<phrase>\"); ignored"],
      parser.instance_variable_get(:@warnings)
  end

  def test_parse_source_item_unbalanced_quote_warns_and_splits_as_before
    parser = build_parser("")
    result = parser.send(:parse_source_item, "rss", 'https://example.com/feed starts_after: "here is skip: 2')

    assert_equal "https://example.com/feed", result[:url]
    assert_equal 2.0, result[:skip]
    refute result.key?(:starts_after)
    assert_equal 1, parser.instance_variable_get(:@warnings).count { it.include?("unbalanced quote") }
  end

  def test_parses_rss_anchor_options_in_sources_section
    parser = build_parser(<<~MD)
      ## Sources
      - rss:
        - https://example.com/feed starts_after: "here is your story" ends_with: "good night, children"
    MD

    entry = parser.sources["rss"][0]
    assert_equal "here is your story", entry[:starts_after]
    assert_equal "good night, children", entry[:ends_with]
  end

  def test_parses_audio_min_pause_and_trim_review
    parser = build_parser("## Audio\n- min_pause: 0.8\n- trim_review: 70\n")

    assert_equal({min_pause: 0.8, trim_review: 70}, parser.audio_section)
    assert_empty parser.warnings
  end

  def test_audio_min_pause_and_trim_review_malformed_warn_and_are_dropped
    ["0", "-1", "soon"].each do |value|
      parser = build_parser("## Audio\n- min_pause: #{value}\n")
      assert_equal({}, parser.audio_section, value)
      assert_equal ["Audio: min_pause '#{value}' is not a positive number of seconds; using the default 0.6"],
        parser.warnings, value
    end
    ["101", "-1", "7.5", "high"].each do |value|
      parser = build_parser("## Audio\n- trim_review: #{value}\n")
      assert_equal({}, parser.audio_section, value)
      assert_equal ["Audio: trim_review '#{value}' is not a whole number from 0 to 100; ignored"],
        parser.warnings, value
    end
  end

  def test_default_min_pause_matches_the_planner
    require "trim_planner"
    assert_equal TrimPlanner::MIN_PAUSE, GuidelinesParser::DEFAULT_MIN_PAUSE
  end

  # --- sanitize_css (characterization, private) ---

  def test_sanitize_css_strips_semicolons_and_braces
    parser = build_parser("")
    assert_equal "red  body ", parser.send(:sanitize_css, "red; } body {")
  end

  def test_sanitize_css_leaves_clean_value_unchanged
    parser = build_parser("")
    assert_equal "#aabbcc", parser.send(:sanitize_css, "#aabbcc")
  end

  # --- unified list-walker rules (P4-7, Q-47) ---

  def test_inline_comment_stripped_in_every_section
    parser = build_parser(<<~MD)
      ## Podcast
      - name: Show # note
      ## Audio
      - language: it # note
      - autotrim # flag
      ## Language
      - en # note
      ## Transcription Engine
      - groq # note
      ## Translation Glossary
      - jp: # wrapper
        - Bitcoin: BTC # note
      ## Sources
      - exa # note
    MD

    assert_equal "Show", parser.podcast_section[:name]
    assert_equal({language: "it", autotrim: true}, parser.audio_section)
    assert_equal [{"code" => "en"}], parser.languages
    assert_equal ["groq"], parser.transcription_engines
    assert_equal({"jp" => {"Bitcoin" => "BTC"}}, parser.translation_glossary)
    assert_equal({"exa" => true}, parser.sources)
  end

  def test_inline_comment_requires_space_after_hash
    parser = build_parser("## Twitter\n- template: New {title} #ruby\n## Site\n- accent: #ff0000 # red\n")

    assert_equal "New {title} #ruby", parser.twitter_config[:template]
    assert_equal "#ff0000", parser.site_config[:accent]
  end

  def test_indented_and_double_space_items_accepted_in_every_section
    parser = build_parser(<<~MD)
      ## Podcast
        - name: Show
      ## Audio
      -  language: it
      ## Image
        - font: Arial
      ## Sources
      -  hn
      ## Links
        - show: true
    MD

    assert_equal({name: "Show"}, parser.podcast_section)
    assert_equal({language: "it"}, parser.audio_section)
    assert_equal({font: "Arial"}, parser.image_section)
    assert_equal({"hn" => true}, parser.sources)
    assert_equal({show: true}, parser.links_config)
    assert_empty parser.warnings
  end

  def test_unexpected_sub_bullets_warned_and_ignored_in_every_section
    parser = build_parser(<<~MD)
      ## Podcast
      - name: Show
        - stray: one
      ## Image
      - font: Arial
        - stray: two
      ## Language
      - en
        - fr: VOICE_FR
      ## Transcription Engine
      - open
        - groq
    MD

    assert_equal({name: "Show"}, parser.podcast_section)
    assert_equal({font: "Arial"}, parser.image_section)
    assert_equal [{"code" => "en"}], parser.languages
    assert_equal ["open"], parser.transcription_engines
    %w[stray:\ one stray:\ two fr:\ VOICE_FR groq].each do |sub|
      assert(parser.warnings.any? { |w| w.include?("'- #{sub}'") && w.include?("ignored") },
        "expected an ignored-sub-item warning for #{sub}, got #{parser.warnings.inspect}")
    end
  end

  def test_expected_sub_bullets_do_not_warn
    parser = build_parser(<<~MD)
      ## Podcast
      - language:
        - en
      ## Audio
      - engine:
        - open
      ## Sources
      - rss:
        - https://ex.com/feed
      ## Translation Glossary
      - jp:
        - Bitcoin: BTC
    MD

    assert_equal [{"code" => "en"}], parser.languages
    assert_equal ["open"], parser.transcription_engines
    assert_equal({"rss" => ["https://ex.com/feed"]}, parser.sources)
    assert_empty parser.warnings
  end

  def test_bare_recognised_key_warns_missing_value_never_raises
    %w[YouTube:tags LingQ:tags LingQ:image Image:base_image Twitter:languages Site:accent
      Vocabulary:level Site:playback_speed Image:font_size Podcast:name Audio:skip].each do |pair|
      heading, key = pair.split(":")
      parser = build_parser("## #{heading}\n- #{key}\n")

      warnings = parser.warnings
      assert_equal 1, warnings.size, "#{pair}: #{warnings.inspect}"
      assert_includes warnings.first, "'- #{key}' is missing a value"
    end
  end

  def test_nil_section_memoized_so_warnings_not_duplicated
    parser = build_parser("## Links\n- show\n")

    2.times { assert_nil parser.links_config }
    assert_equal 1, parser.warnings.size
  end

  def test_bare_recognised_key_is_skipped_not_coerced
    parser = build_parser("## Site\n- show_duration\n- footer: Hi\n## Image\n- font_size\n")

    assert_equal({footer: "Hi"}, parser.site_config)
    assert_equal({}, parser.image_section)
  end

  def test_duplicate_keys_last_wins_except_ordered_lists
    parser = build_parser(<<~MD)
      ## Podcast
      - name: One
      - name: Two
      ## Sources
      - hn: a
      - hn: b
      ## Language
      - en
      - en: VOICE_EN
      ## Transcription Engine
      - open
      - open
    MD

    assert_equal "Two", parser.podcast_section[:name]
    assert_equal({"hn" => ["b"]}, parser.sources)
    assert_equal [{"code" => "en"}, {"code" => "en", "voice_id" => "VOICE_EN"}], parser.languages
    assert_equal ["open", "open"], parser.transcription_engines
  end

  def test_autolinked_urls_unwrapped_everywhere
    parser = build_parser(<<~MD)
      ## Podcast
      - base_url: [https://ex.com/pod](https://ex.com/pod)
      ## Site
      - footer: See [https://ex.com](https://ex.com) # note
      ## Sources
      - rss:
        - [https://ex.com/feed](https://ex.com/feed) skip: 30
      ## YouTube
      - playlist: [https://youtube.com/p](https://youtube.com/p)
    MD

    assert_equal "https://ex.com/pod", parser.podcast_section[:base_url]
    assert_equal "See https://ex.com", parser.site_config[:footer]
    assert_equal [{url: "https://ex.com/feed", skip: 30.0}], parser.sources["rss"]
    assert_equal "https://youtube.com/p", parser.youtube_config[:playlist]
  end

  def test_autolink_with_different_halves_left_alone
    parser = build_parser("## Site\n- footer: [ex.com](https://ex.com)\n")

    assert_equal "[ex.com](https://ex.com)", parser.site_config[:footer]
  end

  def test_language_autolinked_voice_id_kept_after_unwrapping
    parser = build_parser("## Language\n- fr: [https://x](https://x)\n")

    assert_equal [{"code" => "fr", "voice_id" => "https://x"}], parser.languages
  end

  def test_return_types_unchanged_for_missing_sections
    # Callers depend on these exact shapes (nil vs {} vs a default).
    parser = build_parser("## Format\nShort.\n")

    assert_equal({}, parser.podcast_section)
    assert_equal({}, parser.audio_section)
    assert_equal({}, parser.image_section)
    assert_equal({}, parser.site_config)
    assert_equal({}, parser.translation_glossary)
    assert_equal({"exa" => true}, parser.sources)
    assert_equal [{"code" => "en"}], parser.languages
    assert_equal ["open"], parser.transcription_engines
    assert_nil parser.lingq_config
    assert_nil parser.youtube_config
    assert_nil parser.twitter_config
    assert_nil parser.vocabulary_config
    assert_nil parser.links_config
    assert_nil parser.send(:parse_kv_section, "Generic") { |k, v| {k => v} }
    assert_empty parser.warnings
  end

  def test_lingq_image_uppercase_scheme_url_is_left_unchanged
    parser = build_parser("## LingQ\n- image: HTTPS://x/y.png\n")

    assert_equal "HTTPS://x/y.png", parser.lingq_config[:image]
  end

  # P18-10 pin: the three overlay-option sites (## Image, ## LingQ, per-feed
  # RSS options) parse every overlay key and text_ alias identically,
  # including key order, last-wins and to_i coercion of junk values.
  OVERLAY_PIN_PAIRS = [
    %w[font Arial], %w[font_color #fff], %w[font_size 42x], %w[width 500],
    %w[text_width abc], %w[gravity south], %w[text_gravity north],
    %w[x_offset 12], %w[text_x_offset -3], %w[y_offset 24], %w[text_y_offset 7],
    %w[text_font Nope]
  ].freeze
  OVERLAY_PIN_EXPECTED = {
    font: "Arial", font_color: "#fff", font_size: 42, width: 0,
    gravity: "north", x_offset: -3, y_offset: 7
  }.freeze

  def test_overlay_options_three_sites_pinned_identical
    kv = OVERLAY_PIN_PAIRS.map { |k, v| "- #{k}: #{v}\n" }.join
    inline = OVERLAY_PIN_PAIRS.map { |k, v| "#{k}: #{v}" }.join(" ")
    parser = build_parser("## Image\n#{kv}\n## LingQ\n#{kv}\n## Sources\n- rss:\n  - https://ex.com/feed #{inline}\n")

    image = parser.image_section
    lingq = parser.lingq_config
    rss = parser.sources["rss"][0]

    assert_equal OVERLAY_PIN_EXPECTED, image
    assert_equal OVERLAY_PIN_EXPECTED.keys, image.keys
    assert_equal OVERLAY_PIN_EXPECTED, lingq
    assert_equal OVERLAY_PIN_EXPECTED.keys, lingq.keys
    assert_equal({url: "https://ex.com/feed"}.merge(OVERLAY_PIN_EXPECTED), rss)
    assert_equal [:url] + OVERLAY_PIN_EXPECTED.keys, rss.keys
  end

  # Q-159 (9): the parse table is one method; a key added to
  # CoverResolver::OVERLAY_KEYS must join it or no section can set it.
  def test_overlay_option_parses_every_overlay_key
    parser = build_parser("")
    CoverResolver::OVERLAY_KEYS.each do |key|
      assert_equal [key], parser.send(:overlay_option, key.to_s, "1")&.keys, key.to_s
    end
  end

  # --- P35-5: typos are reported, never dropped silently ---

  def test_youtube_privacy_invalid_value_warns
    parser = build_parser("## YouTube\n- playlist: PL1\n- privacy: Public\n")

    assert_equal({playlist: "PL1"}, parser.youtube_config)
    assert_equal ["YouTube: privacy 'Public' is not one of public, unlisted, private; ignored"], parser.warnings
  end

  # One line in a section => the exact single warning it must produce. The
  # parsed value is pinned separately below: warnings only, no new behaviour.
  TYPO_WARNINGS = {
    "## Vocabulary\n- level: B3\n" => "Vocabulary: level 'B3' is not one of A1, A2, B1, B2, C1, C2; ignored",
    "## Vocabulary\n- frequency: often\n" => "Vocabulary: frequency 'often' is not one of common, uncommon, rare, literary, archaic; ignored",
    "## Vocabulary\n- priority: easy\n" => "Vocabulary: priority 'easy' is not one of hardest, frequent, balanced; ignored",
    "## Vocabulary\n- max: none\n" => "Vocabulary: max 'none' is not a positive whole number; ignored",
    "## Vocabulary\n- levle: B1\n" => "Vocabulary: unknown key 'levle'; ignored",
    "## Links\n- show: yes\n" => "Links: show 'yes' is not true or false; read as false",
    "## Links\n- show: true\n- position: top\n" => "Links: position 'top' is not one of bottom, inline; ignored",
    "## Links\n- show: true\n- max: 0\n" => "Links: max '0' is not a positive whole number; ignored",
    "## Links\n- show: true\n- tilte: More\n" => "Links: unknown key 'tilte'; ignored",
    "## Site\n- show_transcript: no\n" => "Site: show_transcript 'no' is not true or false; read as true",
    "## Site\n- show_duration: False\n" => "Site: show_duration 'False' is not true or false; read as true",
    "## Site\n- index_episodes: all\n" => "Site: index_episodes 'all' is not a positive whole number; ignored",
    "## Site\n- playback_speed: fast\n" => "Site: playback_speed 'fast' is not a positive number; read as 0.0",
    "## Site\n- acent: red\n" => "Site: unknown key 'acent'; ignored",
    "## YouTube\n- playlist: PL1\n- categroy: 27\n" => "YouTube: unknown key 'categroy'; ignored",
    "## Twitter\n- template: Hi\n- sinse: 3\n" => "Twitter: unknown key 'sinse'; ignored",
    "## LingQ\n- token: t\n- colection: 5\n" => "LingQ: unknown key 'colection'; ignored",
    "## Image\n- fnt: Arial\n" => "Image: unknown key 'fnt'; ignored",
    "## Podcast\n- name: Show\n- autor: Jane\n" => "Podcast: unknown key 'autor'; ignored",
    "## Podcast\n- freshness: false\n" => "Podcast: freshness 'false' is not one of on, off; read as on",
    "## Podcast\n- youtube_app_published: yes\n" => "Podcast: youtube_app_published 'yes' is not true or false; read as false",
    "## Audio\n- tts_modle: eleven_v3\n" => "Audio: unknown key 'tts_modle'; ignored",
    "## Podcast\n- language:\n  - jp: VOICE_JP translater: openai\n" =>
      "Language: entry 'jp' has an unknown option 'translater'; ignored",
    "## Sources\n- rss:\n  - https://ex.com/feed skp: 30\n" => "Sources: rss option 'skp' is unknown; ignored"
  }.freeze

  def test_typo_lines_each_warn_once_with_the_value_and_the_allowed_ones
    TYPO_WARNINGS.each do |text, warning|
      assert_equal [warning], build_parser(text).warnings, text
    end
  end

  # The warnings add nothing to and remove nothing from the parsed result.
  def test_typo_lines_parse_exactly_as_before
    assert_nil build_parser("## Vocabulary\n- level: B3\n").vocabulary_config
    assert_equal({show_transcript: true}, build_parser("## Site\n- show_transcript: no\n").site_config)
    assert_equal({playback_speed: 0.0}, build_parser("## Site\n- playback_speed: fast\n").site_config)
    assert_nil build_parser("## Links\n- show: yes\n").links_config
    assert_equal({name: "Show", autor: "Jane"}, build_parser("## Podcast\n- name: Show\n- autor: Jane\n").podcast_section)
    assert_equal({tts_modle: "eleven_v3"}, build_parser("## Audio\n- tts_modle: eleven_v3\n").audio_section)
    assert_equal [{"code" => "jp", "voice_id" => "VOICE_JP"}],
      build_parser("## Podcast\n- language:\n  - jp: VOICE_JP translater: openai\n").languages
    assert_equal [{url: "https://ex.com/feed"}.merge(skip: 30.0)],
      build_parser("## Sources\n- rss:\n  - https://ex.com/feed skip: 30 skp: 30\n").sources["rss"]
  end

  def test_valid_values_of_every_checked_key_do_not_warn
    parser = build_parser(<<~MD)
      ## Podcast
      - name: Show
      - author: Jane
      - type: news
      - description: About
      - base_url: https://ex.com
      - image: cover.jpg
      - freshness: OFF
      - freshness_lead_days: 2
      - cadence_days: 7
      - youtube_app_published: True
      - language:
        - jp: VOICE_JP translator: openai translation_model: gpt-5

      ## Audio
      - tts_model: eleven_v3
      - target_language: Italian
      - language: it
      - skip: 30
      - cut: 10
      - autotrim
      - min_pause: 0.8
      - trim_review: 50
      - engine:
        - open

      ## Site
      - show_transcript: false
      - show_duration: true
      - index_episodes: 5
      - playback_speed: 1.5

      ## YouTube
      - privacy: private

      ## Vocabulary
      - level: c1
      - frequency: rare
      - priority: hardest
      - max: 4

      ## Links
      - show: false

      ## Sources
      - rss:
        - https://ex.com/feed skip: 1:30 cut: 5 autotrim tag: t weight: 2 image: i.png base_image: b.png font: Arial text_gravity: north starts_after: "Once"
    MD

    assert_empty parser.warnings
  end

  def test_near_miss_heading_warns_that_its_section_is_not_read
    {
      "## Vocabluary\n- level: B1\n" => "heading '## Vocabluary' looks like '## Vocabulary'; it is not read (headings must match exactly)",
      "## Youtube\n- privacy: public\n" => "heading '## Youtube' looks like '## YouTube'; it is not read (headings must match exactly)",
      "## Stie\n- accent: red\n" => "heading '## Stie' looks like '## Site'; it is not read (headings must match exactly)",
      "##Audio\n- skip: 3\n" => "heading '##Audio' looks like '## Audio'; it is not read (headings must match exactly)",
      "## Sources:\n- exa\n" => "heading '## Sources:' looks like '## Sources'; it is not read (headings must match exactly)",
      "## Sorces\n- exa\n" => "heading '## Sorces' looks like '## Sources'; it is not read (headings must match exactly)",
      "## Vocabulry\n- level: B1\n" => "heading '## Vocabulry' looks like '## Vocabulary'; it is not read (headings must match exactly)",
      "## Audio:\n- skip: 3\n" => "heading '## Audio:' looks like '## Audio'; it is not read (headings must match exactly)",
      "## audio\n- skip: 3\n" => "heading '## audio' looks like '## Audio'; it is not read (headings must match exactly)",
      "##  Site \n- accent: red\n" => "heading '##  Site' looks like '## Site'; it is not read (headings must match exactly)",
      "## Twiter\n- enabled: true\n" => "heading '## Twiter' looks like '## Twitter'; it is not read (headings must match exactly)",
      "## Podcastt\n- name: X\n" => "heading '## Podcastt' looks like '## Podcast'; it is not read (headings must match exactly)",
      "## Imgae\n- font: Arial\n" => "heading '## Imgae' looks like '## Image'; it is not read (headings must match exactly)",
      "## Translation  glossary\n- a: b\n" =>
        "heading '## Translation  glossary' looks like '## Translation Glossary'; it is not read (headings must match exactly)"
    }.each do |text, warning|
      assert_equal [warning], build_parser(text).warnings, text
    end
  end

  # Ordinary words one letter away from a known heading (by substitution,
  # insertion of a different letter or a plural "s") are free-form
  # headings, not typos; nor are the prompt-only headings, which no section
  # reader matches.
  def test_ordinary_heading_near_a_known_one_does_not_warn
    [
      "Resources", "Courses", "Done", "Audit", "Size", "Game", "Names", "Lines",
      "Tropics", "Images", "Languages", "Podcasts", "Formats", "Transcription Engines",
      "Source", "Autor", "Fromat", "Tone:", "topics", "Format"
    ].each do |heading|
      assert_empty build_parser("## #{heading}\nSome text.\n").warnings, heading
    end
  end

  def test_inline_engine_under_audio_warns_that_engines_are_a_sub_list
    parser = build_parser("## Audio\n- engine: groq\n")

    assert_equal ["Audio: engine 'groq' is not read; engines are given as a sub-list " \
      "('- engine:' followed by indented '- <code>' items)"], parser.warnings
    assert_equal "groq", parser.audio_section[:engine]
  end

  def test_free_form_and_exact_headings_do_not_warn
    parser = build_parser(<<~MD)
      # Podcast Guidelines
      ## Format
      Short.
      ## Tone
      Calm.
      ## Topics (default rotation — override with queue.yml)
      - one
      ## Do not include
      - gossip
      ## Ignore news that are mostly about
      - prices
      ## Audio
      - skip: 3
      ### Notes
    MD

    assert_empty parser.warnings
  end

  private

  def build_parser(text)
    GuidelinesParser.new(text, podcast_dir: @podcast_dir)
  end
end
