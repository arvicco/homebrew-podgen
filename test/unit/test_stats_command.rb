# frozen_string_literal: true

require_relative "../test_helper"
require "yaml"
require "cli/stats_command"

class TestStatsCommand < Minitest::Test
  def setup
    @tmpdir = Dir.mktmpdir("podgen_stats_test")
    @podcast_dir = File.join(@tmpdir, "mypod")
    @episodes_dir = File.join(@podcast_dir, "episodes")
    @history_path = File.join(@podcast_dir, "history.yml")
    FileUtils.mkdir_p(@episodes_dir)
  end

  def teardown
    FileUtils.rm_rf(@tmpdir)
  end

  # P34-10 (6): an unknown podcast is a usage error (exit 2), not a crash.
  def test_run_unknown_podcast_is_a_usage_error
    FileUtils.mkdir_p(File.join(@tmpdir, "podcasts", "mypod"))
    File.write(File.join(@tmpdir, "podcasts", "mypod", "guidelines.md"), "## Podcast\n- name: mypod\n")
    ENV["PODGEN_ROOT"] = @tmpdir
    code = nil
    out, err = capture_io { code = PodgenCLI::StatsCommand.new(["mypd"], {}).run }

    assert_equal 2, code
    assert_equal "", out
    assert_includes err, "Unknown podcast: mypd"
    assert_includes err, "  - mypod"
  ensure
    ENV.delete("PODGEN_ROOT")
  end

  # P35-4: every sub-mode that reads local data checks the name like the
  # default mode, before any config load.
  def test_run_sub_modes_unknown_podcast_is_a_usage_error
    FileUtils.mkdir_p(File.join(@tmpdir, "podcasts", "mypod"))
    File.write(File.join(@tmpdir, "podcasts", "mypod", "guidelines.md"), "## Podcast\n- name: mypod\n")
    ENV["PODGEN_ROOT"] = @tmpdir

    [["--words"], ["--vocab-health"], ["--trim-replay", "--dry-run"], ["--words", "--downloads"]].each do |flags|
      code = nil
      out, err = capture_io { code = PodgenCLI::StatsCommand.new(["mypd", *flags], {}).run }

      assert_equal 2, code, flags.inspect
      assert_equal "", out, flags.inspect
      assert_includes err, "Unknown podcast: mypd", flags.inspect
    end
  ensure
    ENV.delete("PODGEN_ROOT")
  end

  # P35-4: --downloads asks the analytics service by name and builds no
  # config, so a show without a local directory can still be queried.
  def test_run_downloads_podcast_without_local_directory_is_queried
    require "analytics_client"
    FileUtils.mkdir_p(File.join(@tmpdir, "podcasts", "mypod"))
    File.write(File.join(@tmpdir, "podcasts", "mypod", "guidelines.md"), "## Podcast\n- name: mypod\n")
    ENV["PODGEN_ROOT"] = @tmpdir
    asked = []
    client = Object.new
    client.define_singleton_method(:configured?) { true }
    %i[episode_downloads country_breakdown app_breakdown daily_breakdown].each do |query|
      client.define_singleton_method(query) { |podcast:, days:| (asked << [query, podcast]) && [] }
    end

    code = nil
    out, err = AnalyticsClient.stub(:new, client) do
      capture_io { code = PodgenCLI::StatsCommand.new(["gonepod", "--downloads"], {}).run }
    end

    assert_equal 0, code, err
    assert_includes out, "Downloads for gonepod"
    assert_equal ["gonepod"] * 4, asked.map(&:last)
  ensure
    ENV.delete("PODGEN_ROOT")
  end

  # --- format_duration ---

  def test_format_duration_minutes_only
    cmd = build_command
    assert_equal "5m", cmd.send(:format_duration, 300)
  end

  def test_format_duration_hours_and_minutes
    cmd = build_command
    assert_equal "1h 30m", cmd.send(:format_duration, 5400)
  end

  def test_format_duration_zero
    cmd = build_command
    assert_equal "0m", cmd.send(:format_duration, 0)
  end

  def test_format_duration_fractional_seconds
    cmd = build_command
    assert_equal "2m", cmd.send(:format_duration, 150.7)
  end

  # --- format_duration_short ---

  def test_format_duration_short_basic
    cmd = build_command
    assert_equal "3:05", cmd.send(:format_duration_short, 185)
  end

  def test_format_duration_short_zero
    cmd = build_command
    assert_equal "0:00", cmd.send(:format_duration_short, 0)
  end

  def test_format_duration_short_exact_minute
    cmd = build_command
    assert_equal "10:00", cmd.send(:format_duration_short, 600)
  end

  # --- format_size ---

  def test_format_size_bytes
    cmd = build_command
    assert_equal "500 B", cmd.send(:format_size, 500)
  end

  def test_format_size_kilobytes
    cmd = build_command
    assert_equal "10 KB", cmd.send(:format_size, 10_000)
  end

  def test_format_size_megabytes
    cmd = build_command
    assert_equal "2 MB", cmd.send(:format_size, 1_500_000)
  end

  def test_format_size_gigabytes
    cmd = build_command
    assert_equal "2.3 GB", cmd.send(:format_size, 2_300_000_000)
  end

  # --- truncate ---

  def test_truncate_short_string
    cmd = build_command
    assert_equal "hello", cmd.send(:truncate, "hello", 10)
  end

  def test_truncate_long_string
    cmd = build_command
    result = cmd.send(:truncate, "a very long string", 10)
    assert_equal 10, result.length
    assert result.end_with?("…")
  end

  def test_truncate_exact_length
    cmd = build_command
    assert_equal "abcde", cmd.send(:truncate, "abcde", 5)
  end

  # --- build_duration_map ---

  def test_build_duration_map_from_history
    File.write(@history_path, [
      { "date" => "2026-01-15", "title" => "Ep 1", "duration" => 120.5 },
      { "date" => "2026-01-16", "title" => "Ep 2", "duration" => 200.0 }
    ].to_yaml)

    cmd = build_command
    config = stub_config
    map = cmd.send(:build_duration_map, config)

    assert_in_delta 120.5, map["mypod-2026-01-15.mp3"]
    assert_in_delta 200.0, map["mypod-2026-01-16.mp3"]
  end

  def test_build_duration_map_same_date_suffixes
    File.write(@history_path, [
      { "date" => "2026-01-15", "title" => "Ep A", "duration" => 60.0 },
      { "date" => "2026-01-15", "title" => "Ep B", "duration" => 90.0 }
    ].to_yaml)

    cmd = build_command
    config = stub_config
    map = cmd.send(:build_duration_map, config)

    assert_in_delta 60.0, map["mypod-2026-01-15.mp3"]
    assert_in_delta 90.0, map["mypod-2026-01-15a.mp3"]
  end

  # A translated mp3 is not the English episode's length: stats keeps no
  # language-variant keys so those files fall back to ffprobe.
  def test_build_duration_map_with_languages_has_no_variant_keys
    File.write(@history_path, [
      { "date" => "2026-01-15", "title" => "Ep 1", "duration" => 120.5 }
    ].to_yaml)
    config = StubStatsConfig.new(episodes_dir: @episodes_dir, history_path: @history_path)
    config.define_singleton_method(:language_codes) { %w[en es] }

    map = build_command.send(:build_duration_map, config)

    assert_equal({ "mypod-2026-01-15.mp3" => 120.5 }, map)
  end

  def test_build_duration_map_missing_history
    cmd = build_command
    config = stub_config(history_path: "/nonexistent.yml")
    map = cmd.send(:build_duration_map, config)

    assert_equal({}, map)
  end

  def test_build_duration_map_skips_entries_without_duration
    File.write(@history_path, [
      { "date" => "2026-01-15", "title" => "No Duration" }
    ].to_yaml)

    cmd = build_command
    config = stub_config
    map = cmd.send(:build_duration_map, config)

    assert_empty map
  end

  # --- count_feed_items ---

  def test_count_feed_items_counts_items_in_valid_feed
    feed = File.join(@podcast_dir, "feed.xml")
    File.write(feed, "<rss><channel><item/><item/><item/></channel></rss>")

    assert_equal 3, build_command.send(:count_feed_items, feed)
  end

  def test_count_feed_items_warns_and_returns_nil_on_malformed_feed
    feed = File.join(@podcast_dir, "feed.xml")
    File.write(feed, "<rss><channel><item>broken")

    count = nil
    _out, err = capture_io { count = build_command.send(:count_feed_items, feed) }

    assert_nil count
    assert_match(/feed\.xml/, err, "malformed feed must produce a visible warning, not silent nil")
  end

  # --- truncate (characterization) ---
  # NOTE: stats_command.rb defines truncate TWICE (once near run_vocab,
  # once at the bottom of the class); the second definition silently
  # overrides the first. Both happen to be behaviorally identical
  # (cut to max-1 chars + "…"), so these tests pin the LIVE (second) def.

  def test_truncate_short_string_unchanged
    assert_equal "hello", build_command.send(:truncate, "hello", 10)
  end

  def test_truncate_at_exactly_max_unchanged
    assert_equal "hello", build_command.send(:truncate, "hello", 5)
  end

  def test_truncate_over_max_cuts_to_max_minus_one_plus_ellipsis
    result = build_command.send(:truncate, "hello world", 8)
    assert_equal "hello w…", result
    assert_equal 8, result.length
  end

  # --- --vocab-health (P9-0) ---

  def test_vocab_health_single_pod_prints_census_with_per_minute
    root = vocab_root
    write_history(root, "lang", [{ "date" => "2026-01-01", "duration" => 120 }])

    out, code = run_stats(root, ["--vocab-health", "lang"])

    assert_equal 0, code
    assert_includes out, "lang (2 episodes): 3 entries (2 unique lemmas)"
    assert_includes out, "repeat share 33%"
    assert_includes out, "1.0/min" # 2 entries over 2 minutes; the second episode has no duration
  end

  def test_vocab_health_last_n_restricts_window
    root = vocab_root

    out, = run_stats(root, ["--vocab-health", "lang", "--last", "1"])

    assert_includes out, "lang (last 1 of 2 episodes): 1 entries (1 unique lemmas)"
    assert_includes out, "repeat share 100%"
    refute_includes out, "/min"
  end

  def test_vocab_health_all_skips_shows_without_vocabulary_level
    root = vocab_root
    FileUtils.mkdir_p(File.join(root, "podcasts", "news"))
    File.write(File.join(root, "podcasts", "news", "guidelines.md"), "# News\n\n## Format\n- short\n")

    out, code = run_stats(root, ["--vocab-health", "--all"])

    assert_equal 0, code
    assert_includes out, "lang (2 episodes)"
    refute_includes out, "news"
  end

  def test_vocab_health_split_renders_before_and_after_columns
    out, code = run_stats(vocab_root, ["--vocab-health", "lang", "--split", "2026-01-02"])

    assert_equal 0, code
    assert_match(/^metric\s+before\s+after\s+before, last 1$/, out)
    assert_match(/^episodes\s+1\s+1\s+1$/, out)
  end

  def test_vocab_health_split_invalid_date_is_parse_error
    assert_raises(OptionParser::InvalidArgument) do
      PodgenCLI::StatsCommand.new(["--vocab-health", "lang", "--split", "2026-13-01"], {})
    end
  end

  def test_vocab_health_split_partial_date_is_parse_error
    assert_raises(OptionParser::InvalidArgument) do
      PodgenCLI::StatsCommand.new(["--vocab-health", "lang", "--split", "2026-10"], {})
    end
  end

  def test_vocab_health_split_with_last_is_usage_error
    _, code = run_stats(vocab_root, ["--vocab-health", "lang", "--split", "2026-01-02", "--last", "1"])

    assert_equal 2, code
  end

  def test_vocab_health_without_pod_or_all_is_usage_error
    _, code = run_stats(vocab_root, ["--vocab-health"])

    assert_equal 2, code
  end

  # --- --trim-replay (P26-1) ---

  def test_trim_replay_dry_run_lists_records_and_call_counts
    root = trim_root

    out, code = run_stats(root, ["demo", "--trim-replay", "--dry-run", "--markings", "3"])

    assert_equal 0, code
    assert_includes out, "1 episode(s): 1 transcription(s), 3 model call(s)"
    assert_includes out, "demo-2026-01-01"
  end

  def test_trim_replay_runs_with_injected_engine_and_agent
    root = trim_root
    lines = [{index: 0, text: "Hi.", start: 0.5, end: 1.0}, {index: 1, text: "Tale.", start: 2.0, end: 8.0}]
    engine = Object.new
    engine.define_singleton_method(:transcribe_lines) { |_| {lines: lines, events: []} }
    agent = Object.new
    agent.define_singleton_method(:mark) do |**kw|
      raise "language #{kw[:language]}" unless kw[:language] == "Slovenian"

      {first: 1, last: 1, labels: {0 => "hard"}, start_confidence: "high", end_confidence: "high",
       start_note: "", end_note: "", tale: true}
    end
    json = File.join(@tmpdir, "rows.json")
    old = ENV["PODGEN_ROOT"]
    ENV["PODGEN_ROOT"] = root
    cmd = PodgenCLI::StatsCommand.new(["demo", "--trim-replay", "--markings", "1", "--json", json,
      "--cache", File.join(@tmpdir, "cache"), "--only", "demo-2026-01-01"], {})
    cmd.define_singleton_method(:trim_replay_engine) { |_code| engine }
    cmd.define_singleton_method(:trim_replay_agent) { agent }
    code = nil
    out, = capture_io { code = cmd.run }

    assert_equal 0, code
    assert_match(/^demo-2026-01-01\s+75\s+start same/, out)
    assert_equal 1, JSON.parse(File.read(json)).length
    assert File.exist?(File.join(@tmpdir, "cache", "demo-2026-01-01.lines.json"))
  ensure
    old ? ENV["PODGEN_ROOT"] = old : ENV.delete("PODGEN_ROOT")
  end

  # P26-4: the show's feed anchors and min_pause reach the marker and plan.
  def test_trim_replay_passes_config_anchors_and_min_pause
    root = trim_root
    File.write(File.join(root, "podcasts", "demo", "guidelines.md"),
      "# Demo\n\n## Format\n- short\n\n## Sources\n- rss:\n  - https://host.example/demo/rss starts_after: \"hi\"\n" \
      "\n## Audio\n- language: sl\n- min_pause: 5\n")
    lines = [{index: 0, text: "Hi.", start: 0.5, end: 1.0}, {index: 1, text: "Tale.", start: 2.0, end: 8.0}]
    engine = Object.new
    engine.define_singleton_method(:transcribe_lines) { |_| {lines: lines, events: []} }
    seen = []
    agent = Object.new
    agent.define_singleton_method(:mark) do |**kw|
      seen << kw
      {first: 1, last: 1, labels: {0 => "hard"}, start_confidence: "high", end_confidence: "high",
       start_note: "", end_note: "", tale: true}
    end
    old = ENV["PODGEN_ROOT"]
    ENV["PODGEN_ROOT"] = root
    cmd = PodgenCLI::StatsCommand.new(["demo", "--trim-replay", "--markings", "1"], {})
    cmd.define_singleton_method(:trim_replay_engine) { |_code| engine }
    cmd.define_singleton_method(:trim_replay_agent) { agent }
    code = nil
    out, = capture_io { code = cmd.run }

    assert_equal 0, code
    assert_equal({starts_after: "hi"}, seen.first[:anchors])
    assert_equal [], seen.first[:examples]
    # The 1.0 s pause before the tale is under min_pause 5 and line 0 is
    # hard: the start fades (-25) and its anchor holds (+10).
    assert_match(/^demo-2026-01-01\s+60\s+start same \(\S+ high fade anchor ok\)/, out)
  ensure
    old ? ENV["PODGEN_ROOT"] = old : ENV.delete("PODGEN_ROOT")
  end

  def test_trim_replay_without_pod_is_usage_error
    _, code = run_stats(trim_root, ["--trim-replay"])

    assert_equal 2, code
  end

  def test_trim_replay_markings_must_be_positive
    assert_raises(OptionParser::InvalidArgument) do
      PodgenCLI::StatsCommand.new(["demo", "--trim-replay", "--markings", "0"], {})
    end
  end

  # --- --spend (P37-4) ---

  def test_spend_totals_per_step_from_fixture_log
    root = spend_root

    out, code = run_stats(root, ["demo", "--spend"])

    assert_equal 0, code
    assert_includes out, "Spend for demo: 2 run(s) in 2 log file(s)"
    topic = out.lines.find { |l| l.include?("TopicAgent") }
    assert_match(/claude-opus-5-5\s+2\s+4000\s+600\s+1000\s+0\s+\$0\.0330/, topic)
    script = out.lines.find { |l| l.include?("ScriptAgent") }
    assert_match(/claude-opus-5-5\s+1\s+10000\s+6000\s+0\s+3000\s+\$0\.1606/, script)
    translation = out.lines.find { |l| l.include?("TranslationAgent") }
    assert_match(/gpt-6\.2-sol\s+1\s+2800\s+3600\s+0\s+0\s+-/, translation)
    description = out.lines.find { |l| l.include?("DescriptionAgent") }
    assert_match(/\(not logged\)\s+1\s+500\s+100\s+0\s+0\s+\?/, description)
    tts = out.lines.find { |l| l.include?("TTSAgent") }
    assert_match(/TTSAgent\s+-\s+3\s+-\s+-\s+-\s+-\s+-\s+1500\s*\z/, tts)
    assert_match(/Total\s.*\$0\.1936\s+1500/, out)
    assert_includes out, "Unparsed usage lines: 1"
    assert_includes out, "Usage lines without a priced Claude model: 1"
  end

  # A call without a priced model is left out of the dollar sum, so the
  # total line says it covers the priced calls only.
  def test_spend_total_is_labelled_partial_when_a_call_has_no_price
    out, = run_stats(spend_root, ["demo", "--spend"])

    assert_match(/^\s+Total \(priced only\)\s/, out)
  end

  # A usage line that does not parse is left out of the sum as well.
  def test_spend_total_is_labelled_partial_when_a_usage_line_does_not_parse
    root = spend_root
    logs = File.join(root, "logs", "demo")
    FileUtils.rm_f(Dir.glob(File.join(logs, "*.log")))
    File.write(File.join(logs, "demo-2026-01-03.log"), <<~LOG)
      [2026-01-03 10:00:00] Podcast Agent started for 'demo'
      [2026-01-03 10:00:01] [ScriptAgent] Generating script with claude-opus-5-5
      [2026-01-03 10:00:02] [ScriptAgent]   Input: 1000 tokens | Output: 500 tokens
      [2026-01-03 10:00:03] [ScriptAgent]   Input: 1,000,000 tokens | Output: 500 tokens
    LOG

    out, = run_stats(root, ["demo", "--spend"])

    assert_includes out, "Unparsed usage lines: 1"
    assert_includes out, "Usage lines without a priced Claude model: 0"
    assert_match(/^\s+Total \(priced only\)\s/, out)
  end

  def test_spend_last_n_takes_the_latest_runs
    root = spend_root

    out, code = run_stats(root, ["demo", "--spend", "--last", "1"])

    assert_equal 0, code
    assert_includes out, "Spend for demo: last 1 of 2 run(s) in 2 log file(s)"
    assert_match(/TopicAgent\s+claude-opus-5-5\s+1\s+2000\s+300\s+0\s+0\s+\$0\.0140/, out)
    refute_includes out, "ScriptAgent"
    assert_includes out, "Unparsed usage lines: 0"
  end

  def test_spend_without_pod_is_usage_error
    out, code = run_stats(spend_root, ["--spend"])

    assert_equal 2, code
    assert_equal "", out
  end

  private

  # Real log line shapes (usage_logger, tts_agent, translation_agent).
  SPEND_LOG_1 = <<~LOG
    [2026-01-01 07:30:06] Loaded guidelines (2975 chars)
    [2026-01-01 07:30:06] Podcast Agent started for 'demo'
    [2026-01-01 07:30:06] START Topics
    [2026-01-01 07:30:06] [TopicAgent] Generating topics with claude-opus-5-5
    [2026-01-01 07:30:10] [TopicAgent] Topics generated in 4.56s (end_turn)
    [2026-01-01 07:30:10] [TopicAgent]   Input: 2000 tokens | Output: 300 tokens
    [2026-01-01 07:30:10] [TopicAgent]   Cache create: 1000 | Cache read: 0
    [2026-01-01 07:30:10] END Topics (4.6s)
    [2026-01-01 07:30:24] [ScriptAgent] Generating script with claude-opus-5-5
    [2026-01-01 07:31:21] [ScriptAgent] Script generated in 57.35s (end_turn)
    [2026-01-01 07:31:21] [ScriptAgent]   Input: 10000 tokens | Output: 6000 tokens
    [2026-01-01 07:31:21] [ScriptAgent]   Cache create: 0 | Cache read: 3000
    [2026-01-01 07:31:22] [ScriptAgent]   Input: many tokens | Output: 5 tokens
    [2026-01-01 07:33:00] [TTSAgent] Model: eleven_v3, voice: v1 (max 4500 chars/chunk)
    [2026-01-01 07:33:00] [TTSAgent] Synthesizing segment 1/2: Opening Brief (600 chars)
    [2026-01-01 07:33:13] [TTSAgent]   Done in 13.5s
    [2026-01-01 07:33:13] [TTSAgent] Synthesizing segment 2/2: Closing Takeaway (400 chars)
    [2026-01-01 07:37:00] [TranslationAgent] Translating script to Spanish (es) with gpt-6.2-sol (openai)
    [2026-01-01 07:37:43] [TranslationAgent] Translation generated in 42.89s (completed)
    [2026-01-01 07:37:43] [TranslationAgent]   Input: 2800 tokens | Output: 3600 tokens
    [2026-01-01 07:38:00] [DescriptionAgent] Description generate in 1.2s (end_turn)
    [2026-01-01 07:38:00] [DescriptionAgent]   Input: 500 tokens | Output: 100 tokens
  LOG

  SPEND_LOG_2 = <<~LOG
    [2026-01-02 07:30:06] Podcast Agent started for 'demo'
    [2026-01-02 07:30:06] [TopicAgent] Generating topics with claude-opus-5-5
    [2026-01-02 07:30:10] [TopicAgent]   Input: 2000 tokens | Output: 300 tokens
    [2026-01-02 07:33:00] [TTSAgent] Synthesizing segment 1/1: Opening Brief (500 chars)
  LOG

  def spend_root
    root = File.join(@tmpdir, "sroot")
    FileUtils.mkdir_p(File.join(root, "podcasts", "demo"))
    File.write(File.join(root, "podcasts", "demo", "guidelines.md"), "# Demo\n\n## Format\n- short\n")
    logs = File.join(root, "logs", "demo")
    FileUtils.mkdir_p(logs)
    File.write(File.join(logs, "demo-2026-01-01.log"), SPEND_LOG_1)
    File.write(File.join(logs, "demo-2026-01-02.log"), SPEND_LOG_2)
    root
  end

  def trim_root
    root = File.join(@tmpdir, "troot")
    FileUtils.mkdir_p(File.join(root, "podcasts", "demo"))
    File.write(File.join(root, "podcasts", "demo", "guidelines.md"),
      "# Demo\n\n## Format\n- short\n\n## Audio\n- language: sl\n")
    archive = File.join(root, "output", "demo", "archive")
    FileUtils.mkdir_p(archive)
    File.write(File.join(archive, "demo-2026-01-01.source.mp3"), "audio")
    File.write(File.join(archive, "demo-2026-01-01.trim.yml"),
      {"title" => "Fox", "feed_key" => "host.example/demo", "source_duration" => 9.0,
       "kept_segments" => [[1.7, 8.5]]}.to_yaml)
    root
  end

  def vocab_root
    root = File.join(@tmpdir, "root")
    FileUtils.mkdir_p(File.join(root, "podcasts", "lang"))
    File.write(File.join(root, "podcasts", "lang", "guidelines.md"),
      "# Lang\n\n## Vocabulary\n- level: B1\n")
    eps = File.join(root, "output", "lang", "episodes")
    FileUtils.mkdir_p(eps)
    File.write(File.join(eps, "lang-2026-01-01_transcript.md"),
      "# T\n\n## Transcript\n\nIl lupo.\n\n## Vocabulary\n\n- **lupo** (B1 noun) — wolf\n- **mela** (B2 noun) — apple\n")
    File.write(File.join(eps, "lang-2026-01-02_transcript.md"),
      "# T\n\n## Transcript\n\nIl lupo.\n\n## Vocabulary\n\n- **lupo** (B1 noun) — wolf\n")
    root
  end

  def write_history(root, pod, entries)
    File.write(File.join(root, "output", pod, "history.yml"), entries.to_yaml)
  end

  def run_stats(root, args)
    old = ENV["PODGEN_ROOT"]
    ENV["PODGEN_ROOT"] = root
    code = nil
    out, = capture_io { code = PodgenCLI::StatsCommand.new(args, {}).run }
    [out, code]
  ensure
    old ? ENV["PODGEN_ROOT"] = old : ENV.delete("PODGEN_ROOT")
  end

  def create_mp3(name, size)
    File.write(File.join(@episodes_dir, name), "x" * size)
  end

  StubStatsConfig = Struct.new(:episodes_dir, :history_path, keyword_init: true) do
    def language_codes = %w[en]
  end

  def stub_config(**overrides)
    defaults = {
      episodes_dir: @episodes_dir,
      history_path: @history_path
    }
    StubStatsConfig.new(**defaults.merge(overrides))
  end

  def build_command
    PodgenCLI::StatsCommand.allocate
  end
end
