# frozen_string_literal: true

require_relative "../test_helper"
require "cli/translate_command"

class TestTranslateCommand < Minitest::Test
  def setup
    @tmpdir = Dir.mktmpdir("podgen_translate_test")
    @episodes_dir = File.join(@tmpdir, "episodes")
    FileUtils.mkdir_p(@episodes_dir)
  end

  def teardown
    FileUtils.rm_rf(@tmpdir)
  end

  # --- discover_episodes ---

  def test_discover_episodes_finds_english_scripts_with_mp3
    create_script("mypod-2026-01-15_script.md", "# Title\n\n## Opening\n\nHello.")
    create_mp3("mypod-2026-01-15.mp3")

    cmd = build_command
    episodes = cmd.send(:discover_episodes, @episodes_dir)

    assert_equal 1, episodes.length
    assert_equal "mypod-2026-01-15", episodes.first[:basename]
  end

  def test_discover_episodes_excludes_language_suffixed_scripts
    create_script("mypod-2026-01-15_script.md", "# English")
    create_script("mypod-2026-01-15-es_script.md", "# Spanish")
    create_mp3("mypod-2026-01-15.mp3")

    cmd = build_command
    episodes = cmd.send(:discover_episodes, @episodes_dir)

    assert_equal 1, episodes.length
    assert_equal "mypod-2026-01-15", episodes.first[:basename]
  end

  def test_discover_episodes_excludes_orphaned_scripts
    create_script("mypod-2026-01-15_script.md", "# Title")
    # No matching MP3

    cmd = build_command
    episodes = cmd.send(:discover_episodes, @episodes_dir)

    assert_empty episodes
  end

  def test_discover_episodes_sorted_chronologically
    create_script("mypod-2026-01-15_script.md", "# A")
    create_script("mypod-2026-01-16_script.md", "# B")
    create_mp3("mypod-2026-01-15.mp3")
    create_mp3("mypod-2026-01-16.mp3")

    cmd = build_command
    episodes = cmd.send(:discover_episodes, @episodes_dir)

    assert_equal "mypod-2026-01-15", episodes.first[:basename]
    assert_equal "mypod-2026-01-16", episodes.last[:basename]
  end

  # --- discover_episodes: configured language rule (P5-2a, Q-52) ---
  # The 8-row basename table of test_characterization_filename_scheme.rb.
  # Only rows whose two-letter tail is NOT configured differ from the old
  # any-two-letter rule (no real episode file has one). A tail whose base
  # has a primary file on disk stays a variant (CRPR round 1): all rows
  # share pod-2026-01-15, so only -b-es (no pod-2026-01-15b) moves.
  TABLE = %w[
    pod-2026-01-15 pod-2026-01-15a pod-2026-01-15z pod-2026-01-15-es
    pod-2026-01-15b-es pod-2026-01-15-ai pod-2026-01-15-jp pod-2026-01-15-esp
  ].freeze
  LEGACY_ROWS = %w[pod-2026-01-15-esp pod-2026-01-15 pod-2026-01-15a pod-2026-01-15z].freeze
  NO_SIBLING_ROWS = %w[pod-2026-01-15-esp pod-2026-01-15 pod-2026-01-15a pod-2026-01-15b-es pod-2026-01-15z].freeze
  DISCOVERED = {
    nil => LEGACY_ROWS, # old rule
    %w[en] => NO_SIBLING_ROWS,
    %w[en ja] => NO_SIBLING_ROWS,
    %w[en es it jp] => LEGACY_ROWS
  }.freeze

  def test_discover_episodes_table_follows_configured_rule
    TABLE.each do |b|
      create_script("#{b}_script.md", "# T")
      create_mp3("#{b}.mp3")
    end
    cmd = build_command

    DISCOVERED.each do |codes, expected|
      episodes = cmd.send(:discover_episodes, @episodes_dir, languages: codes)
      assert_equal expected, episodes.map { |e| e[:basename] }, codes.inspect
    end
  end

  def test_discover_episodes_unconfigured_tail_is_its_own_episode
    create_script("mypod-2026-01-15_script.md", "# English")
    create_script("mypod-2026-01-15-es_script.md", "# Spanish")
    create_script("mypod-2026-01-16-ai_script.md", "# AI")
    create_mp3("mypod-2026-01-15.mp3")
    create_mp3("mypod-2026-01-16-ai.mp3")

    episodes = build_command.send(:discover_episodes, @episodes_dir, languages: %w[en es])

    assert_equal %w[mypod-2026-01-15 mypod-2026-01-16-ai], episodes.map { |e| e[:basename] }
  end

  # De-configured language (CRPR round 1): leftover -it files of a
  # language removed from the config must not be queued as an episode.
  def test_discover_episodes_deconfigured_tail_with_primary_sibling_is_a_variant
    create_script("mypod-2026-01-15_script.md", "# English")
    create_mp3("mypod-2026-01-15.mp3")
    create_script("mypod-2026-01-15-it_script.md", "# Italiano")
    create_mp3("mypod-2026-01-15-it.mp3")
    create_script("mypod-2026-01-16-ai_script.md", "# AI")
    create_mp3("mypod-2026-01-16-ai.mp3")

    episodes = build_command.send(:discover_episodes, @episodes_dir, languages: %w[en es])

    assert_equal %w[mypod-2026-01-15 mypod-2026-01-16-ai], episodes.map { |e| e[:basename] }
  end

  # --- pending_translations ---

  def test_pending_translations_finds_missing_mp3s
    episodes = [{ script_path: "/path/a_script.md", basename: "a" }]
    languages = [{ "code" => "es", "voice_id" => "voice1" }]

    cmd = build_command
    pending = cmd.send(:pending_translations, episodes, languages, @episodes_dir)

    assert_equal 1, pending.length
    assert_equal "es", pending.first[:lang_code]
    assert_equal "voice1", pending.first[:voice_id]
  end

  def test_pending_translations_skips_existing_mp3s
    create_mp3("a-es.mp3")
    episodes = [{ script_path: "/path/a_script.md", basename: "a" }]
    languages = [{ "code" => "es", "voice_id" => nil }]

    cmd = build_command
    pending = cmd.send(:pending_translations, episodes, languages, @episodes_dir)

    assert_empty pending
  end

  def test_pending_translations_includes_existing_mp3s_when_forced
    create_mp3("a-es.mp3")
    episodes = [{ script_path: "/path/a_script.md", basename: "a" }]
    languages = [{ "code" => "es", "voice_id" => "v1" }]

    cmd = build_command
    cmd.instance_variable_set(:@force, true)
    pending = cmd.send(:pending_translations, episodes, languages, @episodes_dir)

    assert_equal 1, pending.length
    assert_equal "es", pending.first[:lang_code]
  end

  def test_pending_translations_multiple_languages
    episodes = [{ script_path: "/path/a_script.md", basename: "a" }]
    languages = [
      { "code" => "es", "voice_id" => nil },
      { "code" => "fr", "voice_id" => nil }
    ]

    cmd = build_command
    pending = cmd.send(:pending_translations, episodes, languages, @episodes_dir)

    assert_equal 2, pending.length
    codes = pending.map { |p| p[:lang_code] }
    assert_includes codes, "es"
    assert_includes codes, "fr"
  end

  # --- parse_script / save_script roundtrip ---

  def test_parse_script_extracts_title_and_segments
    path = create_script("test_script.md", <<~MD)
      # My Title

      ## Opening

      Welcome to the show.

      ## Main Topic

      Here is the content.
    MD

    cmd = build_command
    script = cmd.send(:parse_script, path)

    assert_equal "My Title", script[:title]
    assert_equal 2, script[:segments].length
    assert_equal "Opening", script[:segments].first[:name]
    assert_equal "Welcome to the show.", script[:segments].first[:text]
  end

  def test_save_script_writes_markdown
    script = {
      title: "Translated Title",
      segments: [
        { name: "Apertura", text: "Bienvenidos." },
        { name: "Tema", text: "Contenido aquí." }
      ]
    }
    path = File.join(@episodes_dir, "output_script.md")
    ScriptArtifact.save(path, script)

    content = File.read(path)
    assert_includes content, "# Translated Title"
    assert_includes content, "## Apertura"
    assert_includes content, "Bienvenidos."
  end

  def test_save_script_renders_links_when_config_provided
    # Regression: translate command was rendering markdown without links_config,
    # producing markdown inconsistent with generate command. Sources existed in
    # the JSON artifact but never made it into the rendered _script.md.
    script = {
      title: "T",
      segments: [
        { name: "Open", text: "Hello.",
          sources: [{ url: "https://example.com/a", title: "Article A" }] }
      ],
      sources: []
    }
    path = File.join(@episodes_dir, "ep_script.md")
    links_config = { show: true, position: "inline", title: "Links", max: 5 }
    ScriptArtifact.save(path, script, links_config: links_config)

    content = File.read(path)
    assert_includes content, "https://example.com/a", "expected source URL when links_config given"
    assert_includes content, "Article A"
  end

  def test_save_script_omits_links_when_config_nil
    script = {
      title: "T",
      segments: [
        { name: "Open", text: "Hello.",
          sources: [{ url: "https://example.com/a", title: "Article A" }] }
      ],
      sources: []
    }
    path = File.join(@episodes_dir, "ep2_script.md")
    ScriptArtifact.save(path, script, links_config: nil)

    refute_includes File.read(path), "https://example.com/a"
  end

  def test_save_script_creates_parent_directory
    script = {
      title: "Test Title",
      segments: [{ name: "Intro", text: "Hello." }]
    }
    nested = File.join(@tmpdir, "new_subdir", "deep")
    path = File.join(nested, "output_script.md")

    ScriptArtifact.save(path, script)

    assert File.exist?(path)
    assert_includes File.read(path), "# Test Title"
  end

  # P18-10 pin: the saved pair is exactly the renderer's markdown (with the
  # links config) and the artifact's pretty JSON.
  def test_save_script_pair_bytes_pinned
    script = {
      title: "T",
      segments: [{ name: "Open", text: "Hello.", sources: [{ url: "https://example.com/a", title: "A" }] }],
      sources: []
    }
    links = { show: true, position: "inline" }
    path = File.join(@tmpdir, "pin", "ep_script.md")
    ScriptArtifact.save(path, script, links_config: links)

    assert_equal ScriptRenderer.render(script, links_config: links), File.read(path)
    assert_equal JSON.pretty_generate(ScriptArtifact.serialize(script)),
      File.read(ScriptArtifact.json_path_for(path))
  end

  def test_parse_save_roundtrip
    original = {
      title: "Round Trip",
      segments: [
        { name: "Section One", text: "First text." },
        { name: "Section Two", text: "Second text." }
      ]
    }

    path = File.join(@episodes_dir, "roundtrip.md")
    cmd = build_command
    ScriptArtifact.save(path, original)
    parsed = cmd.send(:parse_script, path)

    assert_equal original[:title], parsed[:title]
    assert_equal original[:segments].length, parsed[:segments].length
    assert_equal "Section One", parsed[:segments].first[:name]
    assert_equal "First text.", parsed[:segments].first[:text]
  end

  private

  def create_script(name, content)
    path = File.join(@episodes_dir, name)
    File.write(path, content)
    path
  end

  def create_mp3(name)
    File.write(File.join(@episodes_dir, name), "x" * 1000)
  end

  def build_command
    PodgenCLI::TranslateCommand.allocate
  end

  public

  # --- date selection ---

  def test_command_accepts_date_flag
    cmd = PodgenCLI::TranslateCommand.new(["--date", "2026-01-15", "mypod"], {})
    assert_equal Date.new(2026, 1, 15), cmd.episode_date
  end

  def test_command_accepts_positional_date
    cmd = PodgenCLI::TranslateCommand.new(["mypod", "2026-01-15"], {})
    assert_equal Date.new(2026, 1, 15), cmd.episode_date
  end

  def test_command_accepts_positional_short_date
    cmd = PodgenCLI::TranslateCommand.new(["mypod", "0115"], {})
    today = Date.today
    assert_equal Date.new(today.year, 1, 15), cmd.episode_date
  end

  def test_command_rejects_date_and_last_together
    assert_raises(OptionParser::ParseError) do
      PodgenCLI::TranslateCommand.new(["--date", "2026-01-15", "--last", "3", "mypod"], {})
    end
  end

  def test_filter_by_date_matches_full_date
    cmd = build_command
    episodes = [
      { basename: "mypod-2026-01-15" },
      { basename: "mypod-2026-01-15b" },
      { basename: "mypod-2026-01-16" }
    ]
    result = cmd.send(:filter_by_date, episodes, Date.new(2026, 1, 15), nil)
    assert_equal 2, result.length
    refute(result.any? { |e| e[:basename].include?("01-16") })
  end

  def test_filter_by_date_narrows_to_suffix
    cmd = build_command
    episodes = [
      { basename: "mypod-2026-01-15" },
      { basename: "mypod-2026-01-15a" },
      { basename: "mypod-2026-01-15b" }
    ]
    result = cmd.send(:filter_by_date, episodes, Date.new(2026, 1, 15), "a")
    assert_equal [{ basename: "mypod-2026-01-15a" }], result
  end

  # --- primary language from config (P7-6) ---

  def test_run_dry_run_sl_primary_targets_en_not_sl
    config = setup_podcast("mypod", %w[sl en])
    File.write(File.join(config.episodes_dir, "mypod-2026-01-15_script.md"), "# Naslov\n\nVsebina.")
    File.write(File.join(config.episodes_dir, "mypod-2026-01-15.mp3"), "x" * 100)

    out, = capture_io do
      assert_equal 0, PodgenCLI::TranslateCommand.new(["mypod", "--dry-run"], {verbosity: :normal}).run
    end

    assert_includes out, "mypod-2026-01-15 → en"
    refute_includes out, "→ sl"
  ensure
    ENV.delete("PODGEN_ROOT")
  end

  def test_regenerate_rss_sl_primary_writes_feed_xml_and_feed_en_xml
    config = setup_podcast("mypod", %w[sl en])
    logger = Object.new
    def logger.log(_) = nil

    build_command.send(:regenerate_rss, config, logger)

    out_dir = File.dirname(config.feed_path)
    assert_equal %w[feed-en.xml feed.xml], Dir.glob(File.join(out_dir, "feed*.xml")).map { |f| File.basename(f) }.sort
    assert_includes File.read(File.join(out_dir, "feed.xml")), "<language>sl</language>"
  ensure
    ENV.delete("PODGEN_ROOT")
  end

  # --- voicing parity with generate (Q-123, P18-2) ---

  def test_run_passes_configured_tts_model_and_records_language_duration
    config = setup_podcast("mypod", %w[en it], extra: "\n## Audio\n- tts_model: eleven_v3\n")
    base = "mypod-2026-01-15"
    File.write(File.join(config.episodes_dir, "#{base}_script.md"), "# Title\n\n## Intro\n\nHello.\n")
    File.write(File.join(config.episodes_dir, "#{base}.mp3"), "x" * 100)
    File.write(config.history_path, [{ "date" => "2026-01-15", "title" => "Title", "topics" => [], "urls" => [],
                                       "duration" => 300.0, "basename" => base }].to_yaml)
    voice_kwargs = nil
    fake_voicer = Object.new
    fake_voicer.define_singleton_method(:voice) { |**kw| voice_kwargs = kw }
    fake_translator = Object.new
    fake_translator.define_singleton_method(:translate) { |script| script }

    code = nil
    TranslationAgent.stub(:new, ->(**) { fake_translator }) do
      Voicer.stub(:new, ->(**) { fake_voicer }) do
        AudioAssembler.stub(:probe_duration, 42.5) do
          capture_io { code = PodgenCLI::TranslateCommand.new(["mypod", "--date", "2026-01-15"], { verbosity: :quiet }).run }
        end
      end
    end

    assert_equal 0, code
    assert_equal "eleven_v3", voice_kwargs[:tts_model_id]
    entry = YAML.load_file(config.history_path).first
    assert_equal 42.5, entry.dig("languages", "it", "duration")
    assert_equal 300.0, entry["duration"], "the primary duration is untouched"
  ensure
    ENV.delete("PODGEN_ROOT")
  end

  def test_run_voices_a_non_primary_language_with_its_own_pls_when_present
    config = setup_podcast("mypod", %w[en it])
    base = "mypod-2026-01-15"
    File.write(File.join(config.episodes_dir, "#{base}_script.md"), "# Title\n\n## Intro\n\nHello.\n")
    File.write(File.join(config.episodes_dir, "#{base}.mp3"), "x" * 100)
    %w[pronunciation.pls pronunciation-it.pls].each { |f| File.write(File.join(config.podcast_dir, f), "<lexicon/>") }
    voice_kwargs = nil
    fake_voicer = Object.new
    fake_voicer.define_singleton_method(:voice) { |**kw| voice_kwargs = kw }
    fake_translator = Object.new
    fake_translator.define_singleton_method(:translate) { |script| script }

    TranslationAgent.stub(:new, ->(**) { fake_translator }) do
      Voicer.stub(:new, ->(**) { fake_voicer }) do
        AudioAssembler.stub(:probe_duration, 42.5) do
          capture_io { PodgenCLI::TranslateCommand.new(["mypod", "--date", "2026-01-15"], { verbosity: :quiet }).run }
        end
      end
    end

    assert_equal "pronunciation-it.pls", File.basename(voice_kwargs[:pronunciation_pls_path].to_s)
  ensure
    ENV.delete("PODGEN_ROOT")
  end

  # A script made by this command is voiced by it too: it gets the same
  # mechanical fixes a language script gets in a full run.
  def test_run_fixes_markup_in_the_language_script_before_voicing
    config = setup_podcast("mypod", %w[en it])
    base = "mypod-2026-01-15"
    File.write(File.join(config.episodes_dir, "#{base}_script.md"), "# Title\n\n## Intro\n\nHello.\n")
    File.write(File.join(config.episodes_dir, "#{base}.mp3"), "x" * 100)
    voice_kwargs = nil
    fake_voicer = Object.new
    fake_voicer.define_singleton_method(:voice) { |**kw| voice_kwargs = kw }
    fake_translator = Object.new
    fake_translator.define_singleton_method(:translate) do |script|
      script.merge(segments: script[:segments].map { |s| s.merge(text: "Buon **giorno**. [pause] Ciao.") })
    end

    TranslationAgent.stub(:new, ->(**) { fake_translator }) do
      Voicer.stub(:new, ->(**) { fake_voicer }) do
        AudioAssembler.stub(:probe_duration, 42.5) do
          capture_io { PodgenCLI::TranslateCommand.new(["mypod", "--date", "2026-01-15"], { verbosity: :quiet }).run }
        end
      end
    end

    assert_equal ["Buon giorno. Ciao."], voice_kwargs[:segments].map { |s| s[:text] }
    assert_includes File.read(File.join(config.episodes_dir, "#{base}-it_script.md")), "Buon giorno. Ciao."
  ensure
    ENV.delete("PODGEN_ROOT")
  end

  # --- P34-10 (5): exit code and history write, as `voice` reports them ---

  def test_run_one_language_failed_exits_one
    config, base = translatable_podcast(%w[en it es])
    write_history(config, base)
    translator_new = lambda do |target_language:, **|
      Object.new.tap do |t|
        t.define_singleton_method(:translate) { |script| (target_language == "es") ? raise("api down") : script }
      end
    end

    code = run_translate(translator_new)

    assert_equal 1, code
    assert File.exist?(File.join(config.episodes_dir, "#{base}-it_script.md")), "the other language still ships"
  ensure
    ENV.delete("PODGEN_ROOT")
  end

  def test_run_history_write_failure_after_voicing_exits_one
    config, base = translatable_podcast(%w[en it])
    write_history(config, "mypod-2026-01-14")

    code = run_translate(->(**) { Object.new.tap { |t| t.define_singleton_method(:translate) { |s| s } } })

    assert_equal 1, code
    assert_match(/ERROR History not updated \(#{base}\/it\): RuntimeError: No history entry/,
      File.read(config.command_log_path("translate")))
  ensure
    ENV.delete("PODGEN_ROOT")
  end

  def test_run_positional_history_entry_records_the_language_and_exits_zero
    config, _base = translatable_podcast(%w[en it])
    File.write(config.history_path, %w[First Second].map { |t|
      {"date" => "2026-01-15", "title" => t, "topics" => [], "urls" => []}
    }.to_yaml)

    code = run_translate(->(**) { Object.new.tap { |t| t.define_singleton_method(:translate) { |s| s } } })

    assert_equal 0, code
    saved = YAML.load_file(config.history_path)
    assert_equal [{"it" => 42.5}, nil], saved.map { |e| e["languages"]&.transform_values { |m| m["duration"] } }
    assert(saved.none? { |e| e.key?("basename") })
  ensure
    ENV.delete("PODGEN_ROOT")
  end

  def test_run_unreadable_history_refuses_before_any_translation
    config, _base = translatable_podcast(%w[en it])
    File.write(config.history_path, "---\n")
    built = false

    code = nil
    _out, err = capture_io do
      code = run_translate(->(**) { built = true }, capture: false)
    end

    assert_equal 1, code
    refute built, "no translation or TTS is paid for while history.yml is unreadable"
    assert_includes err, "exists but is empty"
  ensure
    ENV.delete("PODGEN_ROOT")
  end

  # P37-7: translate logs under its own name, never under a new episode slot.
  def test_run_logs_to_the_translate_log_not_the_next_free_slot
    config = setup_podcast("mypod", %w[en it])
    today = Date.today.strftime("%Y-%m-%d")
    File.write(File.join(config.episodes_dir, "mypod-#{today}.mp3"), "x")

    capture_io { PodgenCLI::TranslateCommand.new(["mypod"], {verbosity: :quiet}).run }

    assert_equal ["mypod-#{today}-translate.log"], Dir.children(config.log_dir)
  ensure
    ENV.delete("PODGEN_ROOT")
  end

  private

  def translatable_podcast(codes)
    config = setup_podcast("mypod", codes)
    base = "mypod-2026-01-15"
    File.write(File.join(config.episodes_dir, "#{base}_script.md"), "# Title\n\n## Intro\n\nHello.\n")
    File.write(File.join(config.episodes_dir, "#{base}.mp3"), "x" * 100)
    [config, base]
  end

  def write_history(config, basename)
    File.write(config.history_path, [{"date" => "2026-01-15", "title" => "Title", "topics" => [], "urls" => [],
                                      "basename" => basename}].to_yaml)
  end

  def run_translate(translator_new, capture: true)
    fake_voicer = Object.new
    fake_voicer.define_singleton_method(:voice) { |**| nil }
    code = nil
    run = -> { code = PodgenCLI::TranslateCommand.new(["mypod", "--date", "2026-01-15"], {verbosity: :quiet}).run }
    TranslationAgent.stub(:new, translator_new) do
      Voicer.stub(:new, ->(**) { fake_voicer }) do
        AudioAssembler.stub(:probe_duration, 42.5) { capture ? capture_io(&run) : run.call }
      end
    end
    code
  end

  def setup_podcast(name, codes, extra: "")
    require "podcast_config"
    FileUtils.mkdir_p(File.join(@tmpdir, "podcasts", name))
    File.write(File.join(@tmpdir, "podcasts", name, "guidelines.md"),
      "## Podcast\n- name: #{name}\n- language:\n#{codes.map { |c| "  - #{c}\n" }.join}#{extra}")
    ENV["PODGEN_ROOT"] = @tmpdir
    config = PodcastConfig.new(name)
    FileUtils.mkdir_p(config.episodes_dir)
    config
  end
end
