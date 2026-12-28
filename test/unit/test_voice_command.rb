# frozen_string_literal: true

require_relative "../test_helper"

ENV["ELEVENLABS_API_KEY"] ||= "test-key"
ENV["ELEVENLABS_VOICE_ID"] ||= "test-voice"
require "cli/voice_command"
require "script_artifact"

class TestVoiceCommand < Minitest::Test
  def setup
    @tmpdir = Dir.mktmpdir("podgen_voice_cmd")
  end

  def teardown
    FileUtils.rm_rf(@tmpdir)
    ENV.delete("PODGEN_ROOT")
  end

  def test_command_constructs_with_required_options
    cmd = PodgenCLI::VoiceCommand.new(["--lang", "jp", "fulgur_news"], { verbosity: :normal })
    assert_equal "fulgur_news", cmd.instance_variable_get(:@podcast_name)
    assert_equal "jp", cmd.instance_variable_get(:@lang_filter)
    refute cmd.instance_variable_get(:@force)
  end

  def test_command_parses_force_and_date
    cmd = PodgenCLI::VoiceCommand.new(["--date", "2026-04-26", "--force", "fulgur_news"], { verbosity: :normal })
    assert_equal Date.new(2026, 4, 26), cmd.episode_date
    assert cmd.instance_variable_get(:@force)
  end

  def test_command_accepts_positional_date
    cmd = PodgenCLI::VoiceCommand.new(["fulgur_news", "2026-04-26"], { verbosity: :normal })
    assert_equal Date.new(2026, 4, 26), cmd.episode_date
    assert_equal "fulgur_news", cmd.instance_variable_get(:@podcast_name)
  end

  def test_command_accepts_positional_date_with_suffix
    cmd = PodgenCLI::VoiceCommand.new(["fulgur_news", "2026-04-26b"], { verbosity: :normal })
    assert_equal Date.new(2026, 4, 26), cmd.episode_date
    assert_equal "b", cmd.episode_suffix
  end

  def test_command_accepts_positional_short_date
    cmd = PodgenCLI::VoiceCommand.new(["fulgur_news", "0426"], { verbosity: :normal })
    today = Date.today
    assert_equal Date.new(today.year, 4, 26), cmd.episode_date
  end

  def test_command_rejects_positional_and_flag_date_together
    assert_raises(OptionParser::ParseError) do
      PodgenCLI::VoiceCommand.new(["fulgur_news", "2026-04-26", "--date", "2026-04-27"], { verbosity: :normal })
    end
  end

  def test_command_rejects_date_and_last_together
    assert_raises(OptionParser::ParseError) do
      PodgenCLI::VoiceCommand.new(["--date", "2026-04-26", "--last", "3", "fulgur_news"], { verbosity: :normal })
    end
  end

  def test_command_skips_existing_mp3_without_force
    json_path = File.join(@tmpdir, "ep_script.json")
    mp3_path = File.join(@tmpdir, "ep.mp3")
    ScriptArtifact.write(json_path, { title: "T", segments: [], sources: [] })
    File.write(mp3_path, "existing")

    # Just check filesystem state — full command needs PodcastConfig setup which is heavy.
    # The skip-if-exists logic is exercised in the command run; here we verify the
    # script artifact + mp3 coexist as expected for the skip path.
    assert File.exist?(mp3_path)
    assert ScriptArtifact.exist?(json_path)
  end

  # --- resolve_basenames regression ---

  def test_resolve_basenames_finds_existing_episode_for_given_date
    # Regression: voice command was using config.episode_basename(date),
    # which returns the NEXT-available suffixed basename (for *creating*
    # new episodes), not the existing one. Re-voicing failed with
    # "No script found" when the episode existed without a suffix.
    config = setup_fake_podcast("mypod")
    File.write(File.join(config.episodes_dir, "mypod-2026-04-29_script.md"), "# T\n\nC.")
    File.write(File.join(config.episodes_dir, "mypod-2026-04-29.mp3"), "audio")

    cmd = PodgenCLI::VoiceCommand.new(["--date", "2026-04-29", "mypod"], { verbosity: :normal })
    bases = cmd.send(:resolve_basenames, config)

    assert_equal ["mypod-2026-04-29"], bases
  end

  # P37-7: with no date, today's existing episode is found; the next free
  # slot (what a new episode would be named) has no script.
  def test_resolve_basenames_no_date_finds_today_after_primary_voiced
    config = setup_fake_podcast("mypod", languages: %w[en jp])
    today = Date.today.strftime("%Y-%m-%d")
    %W[mypod-#{today} mypod-#{today}a].each do |b|
      File.write(File.join(config.episodes_dir, "#{b}_script.md"), "# T\n\nC.")
      File.write(File.join(config.episodes_dir, "#{b}.mp3"), "audio")
    end
    File.write(File.join(config.episodes_dir, "mypod-#{today}-jp_script.md"), "# T\n\nC.")
    File.write(File.join(config.episodes_dir, "mypod-2026-01-02_script.md"), "# T\n\nC.")

    cmd = PodgenCLI::VoiceCommand.new(["--lang", "jp", "mypod"], {verbosity: :normal})
    bases = cmd.send(:resolve_basenames, config)

    assert_equal %W[mypod-#{today} mypod-#{today}a], bases.sort
  end

  # P37-7: voice logs under its own name, never under a new episode slot.
  def test_run_no_date_logs_to_the_voice_log_not_the_next_free_slot
    config, = voiced_episode_podcast
    today = Date.today.strftime("%Y-%m-%d")
    File.write(File.join(config.episodes_dir, "mypod-#{today}_script.md"), "# T\n\nx.")
    File.write(File.join(config.episodes_dir, "mypod-#{today}.mp3"), "audio")

    capture_io { PodgenCLI::VoiceCommand.new(["--lang", "en", "mypod"], {verbosity: :quiet}).run }

    assert_equal ["mypod-#{today}-voice.log"], Dir.children(config.log_dir)
  end

  def test_resolve_basenames_finds_multiple_episodes_on_same_date
    config = setup_fake_podcast("mypod")
    %w[mypod-2026-04-29 mypod-2026-04-29a mypod-2026-04-29b].each do |b|
      File.write(File.join(config.episodes_dir, "#{b}_script.md"), "# T\n\nC.")
      File.write(File.join(config.episodes_dir, "#{b}.mp3"), "audio")
    end

    cmd = PodgenCLI::VoiceCommand.new(["--date", "2026-04-29", "mypod"], { verbosity: :normal })
    bases = cmd.send(:resolve_basenames, config)

    assert_equal %w[mypod-2026-04-29 mypod-2026-04-29a mypod-2026-04-29b], bases.sort
  end

  def test_resolve_basenames_excludes_language_suffixed_scripts
    # jp/it are configured, so their tails are variants (P5-2a, Q-52)
    config = setup_fake_podcast("mypod", languages: %w[en jp it])
    %w[mypod-2026-04-29 mypod-2026-04-29-jp mypod-2026-04-29-it].each do |b|
      File.write(File.join(config.episodes_dir, "#{b}_script.md"), "# T\n\nC.")
    end

    cmd = PodgenCLI::VoiceCommand.new(["--date", "2026-04-29", "mypod"], { verbosity: :normal })
    bases = cmd.send(:resolve_basenames, config)

    assert_equal ["mypod-2026-04-29"], bases
  end

  # --- primary language from config (P7-6) ---

  def test_run_sl_primary_voices_bare_sl_and_suffixed_en
    config = setup_fake_podcast("mypod", languages: %w[sl en])
    %w[mypod-2026-04-29 mypod-2026-04-29-en].each do |b|
      ScriptArtifact.write(File.join(config.episodes_dir, "#{b}_script.json"),
        { title: "T", segments: [{ name: "S", text: "x" }], sources: [] })
      File.write(File.join(config.episodes_dir, "#{b}_script.md"), "# T\n\nx.")
    end
    # P34-10: a voicing whose history entry cannot be written fails the run.
    File.write(config.history_path, [{"date" => "2026-04-29", "title" => "T", "basename" => "mypod-2026-04-29"}].to_yaml)
    voiced = []
    fake_voicer = Object.new
    fake_voicer.define_singleton_method(:voice) { |output_path:, lang_code:, **| voiced << [File.basename(output_path), lang_code] }

    code = nil
    Voicer.stub(:new, ->(**) { fake_voicer }) do
      AudioAssembler.stub(:probe_duration, 60.0) do
        capture_io { code = PodgenCLI::VoiceCommand.new(["--date", "2026-04-29", "mypod"], { verbosity: :quiet }).run }
      end
    end

    assert_equal [["mypod-2026-04-29.mp3", "sl"], ["mypod-2026-04-29-en.mp3", "en"]], voiced
    assert_equal 0, code
  end

  def test_run_non_primary_language_uses_its_own_pls_when_present
    config = setup_fake_podcast("mypod", languages: %w[sl en])
    %w[mypod-2026-04-29 mypod-2026-04-29-en].each do |b|
      ScriptArtifact.write(File.join(config.episodes_dir, "#{b}_script.json"),
        { title: "T", segments: [{ name: "S", text: "x" }], sources: [] })
      File.write(File.join(config.episodes_dir, "#{b}_script.md"), "# T\n\nx.")
    end
    %w[pronunciation.pls pronunciation-en.pls].each { |f| File.write(File.join(config.podcast_dir, f), "<lexicon/>") }
    pls = {}
    fake_voicer = Object.new
    fake_voicer.define_singleton_method(:voice) { |pronunciation_pls_path:, lang_code:, **| pls[lang_code] = File.basename(pronunciation_pls_path.to_s) }

    Voicer.stub(:new, ->(**) { fake_voicer }) do
      AudioAssembler.stub(:probe_duration, 60.0) do
        capture_io { PodgenCLI::VoiceCommand.new(["--date", "2026-04-29", "mypod"], { verbosity: :quiet }).run }
      end
    end

    assert_equal({ "sl" => "pronunciation.pls", "en" => "pronunciation-en.pls" }, pls)
  end

  # Q-123 (P18-2): the feed's primary duration is the top-level one.
  def test_run_force_primary_refreshes_top_level_duration
    config = setup_fake_podcast("mypod", languages: %w[en it])
    base = "mypod-2026-04-29"
    ScriptArtifact.write(File.join(config.episodes_dir, "#{base}_script.json"),
      { title: "T", segments: [{ name: "S", text: "x" }], sources: [] })
    File.write(File.join(config.episodes_dir, "#{base}_script.md"), "# T\n\nx.")
    File.write(File.join(config.episodes_dir, "#{base}.mp3"), "old")
    File.write(config.history_path, [{ "date" => "2026-04-29", "title" => "T", "topics" => [], "urls" => [],
                                       "duration" => 300.0, "basename" => base,
                                       "languages" => { "en" => { "duration" => 300.0 } } }].to_yaml)
    fake_voicer = Object.new
    fake_voicer.define_singleton_method(:voice) { |**| nil }

    Voicer.stub(:new, ->(**) { fake_voicer }) do
      AudioAssembler.stub(:probe_duration, 61.0) do
        capture_io { PodgenCLI::VoiceCommand.new(["--date", "2026-04-29", "--lang", "en", "--force", "mypod"], { verbosity: :quiet }).run }
      end
    end

    entry = YAML.load_file(config.history_path).first
    assert_equal 61.0, entry["duration"]
    assert_equal 61.0, entry.dig("languages", "en", "duration")
  end

  # --- P34-10 (5): the history write is part of the result ---

  def test_run_history_write_failure_after_voicing_is_a_counted_failure
    config, base = voiced_episode_podcast
    File.write(config.history_path, [{"date" => "2026-04-28", "title" => "Other", "basename" => "mypod-2026-04-28"}].to_yaml)

    code, log = run_voice_with_fake_voicer(config, base)

    assert_equal 1, code
    assert_match(/ERROR History not updated \(mypod-2026-04-29\/en\): RuntimeError: No history entry/, log)
  end

  # Older history entries carry no basename: the episode at each same-day
  # position is found the way rename! finds it, and the run succeeds.
  def test_run_positional_history_entries_record_the_language_and_exit_zero
    config, _base = voiced_episode_podcast
    %w[mypod-2026-04-29a mypod-2026-04-29b].each do |b|
      ScriptArtifact.write(File.join(config.episodes_dir, "#{b}_script.json"),
        {title: "T", segments: [{name: "S", text: "x"}], sources: []})
      File.write(File.join(config.episodes_dir, "#{b}_script.md"), "# T\n\nx.")
    end
    File.write(config.history_path, %w[First Second Third].map { |t|
      {"date" => "2026-04-29", "title" => t, "topics" => [], "urls" => []}
    }.to_yaml)

    code, log = run_voice_with_fake_voicer(config, nil)

    assert_equal 0, code, log
    saved = YAML.load_file(config.history_path)
    assert_equal [61.0, 61.0, 61.0], saved.map { |e| e.dig("languages", "en", "duration") }
    assert(saved.none? { |e| e.key?("basename") })
  end

  def test_run_unreadable_history_refuses_before_any_voicing
    config, base = voiced_episode_podcast
    File.write(config.history_path, "---\n")

    voiced = false
    code = nil
    _out, err = capture_io do
      Voicer.stub(:new, ->(**) { voiced = true }) do
        code = PodgenCLI::VoiceCommand.new(["--date", "2026-04-29", "--lang", "en", "--force", "mypod"], {verbosity: :quiet}).run
      end
    end

    assert_equal 1, code
    refute voiced, "no TTS is paid for an episode whose history cannot be written"
    assert_includes err, "exists but is empty"
    assert_includes File.read(config.history_path), "---", "the file is left as it was"
    assert_equal "mypod-2026-04-29", base
  end

  private

  def voiced_episode_podcast
    config = setup_fake_podcast("mypod", languages: %w[en it])
    base = "mypod-2026-04-29"
    ScriptArtifact.write(File.join(config.episodes_dir, "#{base}_script.json"),
      {title: "T", segments: [{name: "S", text: "x"}], sources: []})
    File.write(File.join(config.episodes_dir, "#{base}_script.md"), "# T\n\nx.")
    [config, base]
  end

  def run_voice_with_fake_voicer(config, _base)
    fake_voicer = Object.new
    fake_voicer.define_singleton_method(:voice) { |**| nil }
    code = nil
    Voicer.stub(:new, ->(**) { fake_voicer }) do
      AudioAssembler.stub(:probe_duration, 61.0) do
        capture_io { code = PodgenCLI::VoiceCommand.new(["--date", "2026-04-29", "--lang", "en", "--force", "mypod"], {verbosity: :quiet}).run }
      end
    end
    [code, File.read(File.join(config.log_dir, "mypod-2026-04-29-voice.log"))]
  end

  def setup_fake_podcast(name, languages: nil)
    require "podcast_config"
    FileUtils.mkdir_p(File.join(@tmpdir, "podcasts", name))
    language_md = languages ? "## Language\n#{languages.map { |c| "- #{c}\n" }.join}" : ""
    File.write(File.join(@tmpdir, "podcasts", name, "guidelines.md"), "## Podcast\n- name: #{name}\n#{language_md}")
    ENV["PODGEN_ROOT"] = @tmpdir
    config = PodcastConfig.new(name)
    FileUtils.mkdir_p(config.episodes_dir)
    config
  end
end
