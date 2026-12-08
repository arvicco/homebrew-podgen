# frozen_string_literal: true

require_relative "../test_helper"
require "json"
require "yaml"
require "tmpdir"
require "fileutils"
require "trim_replay"
require "agents/story_boundary_agent"

# P26-1: replaying story-boundary marking over archived manual trims.
class TestTrimReplay < Minitest::Test
  def l(i, s, e) = {index: i, text: "line #{i}", start: s, end: e}

  # demo-2026-01-01: soft title before the tale, an ad right after it.
  LINES_A = [[0.5, 2.0], [4.0, 5.0], [5.2, 10.0], [10.5, 20.0], [20.1, 25.0]].freeze
  MARK_A = {first: 2, last: 3, labels: {0 => "hard", 1 => "soft", 4 => "hard"}, start_confidence: "high",
            end_confidence: "high", start_note: "", end_note: "", tale: true}.freeze
  # demo-2026-01-02: an ad glued to the tale; the markings disagree about
  # the farewell (line 3).
  LINES_B = [[0.0, 1.0], [1.1, 5.0], [5.5, 9.0], [9.8, 10.5], [12.0, 14.0]].freeze
  MARK_B1 = {first: 1, last: 2, labels: {0 => "hard", 3 => "soft", 4 => "hard"}, start_confidence: "medium",
             end_confidence: "high", start_note: "", end_note: "", tale: true}.freeze
  MARK_B2 = MARK_B1.merge(last: 3, labels: {0 => "hard", 4 => "hard"})

  class FakeEngine
    attr_reader :calls

    def initialize(by_name) = (@by_name = by_name
                               @calls = [])

    def transcribe_lines(path)
      @calls << path
      name = File.basename(path).sub(/\.source\..*\z/, "")
      {text: "t", lines: @by_name.fetch(name), events: [{text: "(music)", start: 0.0, end: 0.4}]}
    end
  end

  class FakeAgent
    attr_reader :calls

    def initialize(by_title) = (@by_title = by_title.transform_values(&:dup)
                                @calls = [])

    def mark(**kw)
      @calls << kw
      reply = @by_title.fetch(kw[:title]).shift
      raise reply if reply.is_a?(Exception)

      reply
    end
  end

  def setup
    @dir = Dir.mktmpdir("trim_replay")
    @archive = File.join(@dir, "archive")
    FileUtils.mkdir_p(@archive)
    write_record("demo-2026-01-01", title: "Fox", feed_key: "host.example/storyshow", duration: 26.0,
      kept: [[3.6, 20.45]])
    write_record("demo-2026-01-02", title: "Bear", feed_key: "other.example/feed/extra", duration: 15.0,
      kept: [[0.0, 9.5]])
    @engine = FakeEngine.new("demo-2026-01-01" => lines(LINES_A), "demo-2026-01-02" => lines(LINES_B))
    @agent = FakeAgent.new("Fox" => [MARK_A, MARK_A], "Bear" => [MARK_B1, MARK_B2])
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def lines(spans) = spans.each_with_index.map { |(s, e), i| l(i, s, e) }

  def write_record(basename, title:, feed_key:, duration:, kept:)
    File.write(File.join(@archive, "#{basename}.source.mp3"), "audio")
    File.write(File.join(@archive, "#{basename}.trim.yml"), {
      "audio_url" => "https://#{feed_key}/#{basename}.mp3", "title" => title, "feed_key" => feed_key,
      "source_duration" => duration, "kept_segments" => kept
    }.to_yaml)
  end

  def build_replay(**opts)
    out = StringIO.new
    replay = TrimReplay.new(archive_dir: @archive, language: "English", engine: @engine, agent: @agent, out: out, **opts)
    [replay, out]
  end

  def test_run_rows_compare_plan_with_manual
    replay, out = build_replay
    rows = replay.run

    a, b = rows
    assert_equal "same", a[:start][:lines]
    assert_equal "same", a[:end][:lines]
    assert_in_delta 0.1, a[:start][:time_diff]
    assert_in_delta(-0.4, a[:end][:time_diff])
    assert_equal({start: 90, end: 75, cut: 75}, a[:rating])
    assert_equal [{line: 0, tag: "hard", kept_by: "manual"}], b[:start][:lines]
    assert_equal [{line: 3, tag: "tale", kept_by: "plan"}], b[:end][:lines]
    assert_equal({start: 45, end: 55, cut: 45}, b[:rating])
    assert_equal({start: true, end: false}, b[:agree])
    refute b[:plan_drops_tale]
    refute b[:manual_drops_tale]

    text = out.string
    assert_match(/^demo-2026-01-01\s+75\s+start same \(\+0\.10s high moved 1\)\s+end same \(-0\.40s high fade\)$/, text)
    assert_match(/^demo-2026-01-02\s+45\s+start 0 hard\/manual \(\+1\.05s medium fade\)\s+end 3 tale\/plan \(\+1\.50s high disagree\)$/, text)
  end

  def test_run_prints_call_counts_feed_summary_and_totals
    _, out = build_replay.tap { it.first.run }
    text = out.string

    assert_includes text, "2 episode(s): 2 transcription(s), 4 model call(s)"
    assert_match(/^host\.example\/storyshow\s+1\s+1\s+1\s+1$/, text)
    assert_match(/^other\.example\/feed\/extra\s+1\s+0\s+0\s+0$/, text)
    assert_match(/^TOTAL\s+2\s+1\s+1\s+1$/, text)
    assert_match(/hard kept by manual:\s+1$/, text)
    assert_match(/soft kept by manual:\s+0$/, text)
    assert_match(/tale dropped by manual:\s+1$/, text)
    assert_match(/tale dropped by plan:\s+0$/, text)
    assert_match(/mean \|time diff\| where lines agree: 0\.25s over 2 edge\(s\)/, text)
    assert_match(/^\s*40-59\s+1\s+0\s+0$/, text)
    assert_match(/^\s*60-79\s+1\s+1\s+0$/, text)
    assert_match(/^\s*0-39\s+0\s+0\s+0$/, text)
  end

  # P26-4: per band, the cuts that drop a tale line; per review threshold,
  # what a review would have caught and what it would have let through.
  def test_run_prints_plan_drops_tale_per_band_and_threshold_lines
    # Bear marked twice the same, all high: rated 75 although its start
    # differs from the manual cut.
    bear = MARK_B1.merge(start_confidence: "high")
    @agent = FakeAgent.new("Fox" => [MARK_A, MARK_A], "Bear" => [bear, bear])
    rows, text = build_replay.then { |replay, out| [replay.run, out.string] }

    assert_equal [75, 75], rows.map { it[:rating][:cut] }
    refute rows[1][:start][:lines] == "same"
    assert_match(/^rating\s+episodes both-same plan-drops-tale$/, text)
    assert_match(/^\s*60-79\s+2\s+1\s+0$/, text)
    assert_includes text, "threshold 60 → reviewed 0 of 2, unreviewed with a difference 1\n"
    assert_includes text, "threshold 70 → reviewed 0 of 2, unreviewed with a difference 1\n"
    assert_includes text, "threshold 80 → reviewed 2 of 2, unreviewed with a difference 0\n"
    assert_includes text, "threshold 90 → reviewed 2 of 2, unreviewed with a difference 0\n"
  end

  def test_run_long_feed_key_is_cut_to_host_and_two_segments
    key = "very-long-host-name.example.org/aaaa/bbbb/cccc"
    File.write(File.join(@archive, "demo-2026-01-02.trim.yml"),
      YAML.load_file(File.join(@archive, "demo-2026-01-02.trim.yml")).merge("feed_key" => key).to_yaml)
    rows, text = build_replay.then { |replay, out| [replay.run, out.string] }

    assert_equal "very-long-host-name.example.org/aaaa/bbbb", rows[1][:feed]
    assert_match(%r{^very-long-host-name\.example\.org/aaaa/bbbb\s+1\s+0\s+0\s+0$}, text)
  end

  # Earlier records of Fox's feed, without sources (only the profile and
  # the examples read them): kept starts 3..4 s, tails 5.5..6.5 s.
  def write_history(count)
    count.times do |i|
      name = "demo-2025-12-#{format("%02d", i + 1)}"
      File.write(File.join(@archive, "#{name}.trim.yml"), {
        "title" => "Earlier #{i + 1}", "feed_key" => "host.example/storyshow", "source_duration" => 30.0,
        "kept_segments" => [[3.0 + i * 0.25, 30.0 - 5.5 - i * 0.25]], "method" => "reviewed",
        "recorded_at" => "2025-12-#{format("%02d", i + 1)}T00:00:00Z",
        "edges" => {"start" => {"tale_line" => "start #{i + 1}"}, "end" => {"tale_line" => "end #{i + 1}"}}
      }.to_yaml)
    end
  end

  def test_run_feed_profile_and_examples_leave_the_episode_out
    write_history(5)
    mark_fox(method: "reviewed")
    replay, = build_replay(only: ["demo-2026-01-01"])
    row = replay.run.first

    # Fox's own record would make it 6; the profile counts the 5 others.
    assert_equal 5, row[:feed_records]
    assert_equal({in_feed_range: true, anchor: nil}, row[:feed_inputs][:start])
    assert_equal({in_feed_range: true, anchor: nil}, row[:feed_inputs][:end])
    assert_equal({start: 95, end: 80, cut: 80}, row[:rating])
    examples = @agent.calls.first[:examples]
    assert_equal 3, examples.length
    assert_match(/\AEarlier 5 \(reviewed\)/, examples.first)
    refute(examples.any? { it.include?("Fox") })
  end

  def test_run_too_little_feed_history_leaves_the_rating_unchanged
    write_history(4)
    mark_fox(method: "reviewed")
    row = build_replay(only: ["demo-2026-01-01"]).first.run.first

    assert_equal 4, row[:feed_records]
    assert_nil row[:feed_inputs][:start][:in_feed_range]
    assert_equal({start: 90, end: 75, cut: 75}, row[:rating])
  end

  def test_run_out_of_range_cut_is_marked_and_penalised
    write_history(5)
    File.write(File.join(@archive, "demo-2026-01-01.trim.yml"),
      YAML.load_file(File.join(@archive, "demo-2026-01-01.trim.yml")).merge("source_duration" => 60.0).to_yaml)
    rows, text = build_replay(only: ["demo-2026-01-01"]).then { |replay, out| [replay.run, out.string] }

    # duration 60: the planned tail is ~40 s, far outside 5.5..6.5 (+3)
    assert_equal false, rows.first[:feed_inputs][:end][:in_feed_range]
    assert_equal 55, rows.first[:rating][:end]
    assert_match(/end same \([^)]*out of feed range\)/, text)
  end

  def test_run_passes_matched_feed_anchors_to_marker_and_rating
    feeds = [{url: "https://host.example/storyshow/rss", starts_after: "line 0", ends_with: "LINE 3."},
      {url: "https://feeds.example/other.xml", tag: "o"}]
    rows, text = build_replay(feeds: feeds).then { |replay, out| [replay.run, out.string] }

    fox_calls = @agent.calls.select { it[:title] == "Fox" }
    assert_equal [{starts_after: "line 0", ends_with: "LINE 3."}] * 2, fox_calls.map { it[:anchors] }
    assert_equal({start: 100, end: 85, cut: 85}, rows[0][:rating])
    assert_match(/start same \([^)]*anchor ok\)\s+end same \([^)]*anchor ok\)/, text)
    assert_nil @agent.calls.find { it[:title] == "Bear" }[:anchors]
    assert_equal({start: 45, end: 55, cut: 45}, rows[1][:rating])
    assert_includes text, "anchors: other.example/feed/extra: no configured feed matched; none applied"
  end

  def test_run_missed_anchor_is_penalised
    feeds = [{url: "https://host.example/storyshow/rss", starts_after: "nowhere said"}]
    rows, text = build_replay(only: ["demo-2026-01-01"], feeds: feeds).then { |replay, out| [replay.run, out.string] }

    assert_equal({start: 65, end: 75, cut: 65}, rows[0][:rating])
    assert_match(/start same \([^)]*anchor missed\)/, text)
  end

  def mark_fox(**extra)
    path = File.join(@archive, "demo-2026-01-01.trim.yml")
    File.write(path, YAML.load_file(path).merge("recorded_at" => "2026-01-01T00:00:00Z",
      "edges" => {"start" => {"tale_line" => "Fox start"}, "end" => {"tale_line" => "Fox end"}}, **extra.transform_keys(&:to_s)).to_yaml)
  end

  def test_run_writes_json_rows
    path = File.join(@dir, "rows.json")
    replay, = build_replay
    replay.run(json_path: path)

    data = JSON.parse(File.read(path))
    assert_equal %w[demo-2026-01-01 demo-2026-01-02], data.map { it["basename"] }
    assert_equal 3.7, data[0]["plan"]["skip"]
    assert_equal({"start" => 3.6, "end" => 20.45, "first" => 1, "last" => 3}, data[0]["manual"])
    assert_equal 2, data[1]["markings"].length
  end

  def test_run_cache_skips_second_transcription
    cache = File.join(@dir, "cache")
    build_replay(cache_dir: cache).first.run
    @agent = FakeAgent.new("Fox" => [MARK_A, MARK_A], "Bear" => [MARK_B1, MARK_B2])
    _, out = build_replay(cache_dir: cache).tap { it.first.run }

    assert_equal 2, @engine.calls.length
    assert_includes out.string, "0 transcription(s) (2 cached)"
  end

  def test_run_only_and_last_select_records
    replay, = build_replay(only: ["demo-2026-01-02"])
    assert_equal ["demo-2026-01-02"], replay.run.map { it[:basename] }

    replay, = build_replay(last: 1)
    assert_equal ["demo-2026-01-02"], replay.run.map { it[:basename] }
  end

  def test_run_markings_one_has_no_agreement
    replay, = build_replay(markings: 1)
    rows = replay.run

    assert_equal({start: nil, end: nil}, rows[1][:agree])
    assert_equal 2, @agent.calls.length
  end

  def test_run_dry_run_makes_no_calls
    replay = TrimReplay.new(archive_dir: @archive, language: "English", engine: nil, agent: nil, out: (out = StringIO.new))

    assert_equal [], replay.run(dry_run: true)
    assert_includes out.string, "2 episode(s): 2 transcription(s), 4 model call(s)"
    assert_includes out.string, "demo-2026-01-01"
  end

  def test_run_agent_error_becomes_error_row_and_run_continues
    @agent = FakeAgent.new("Fox" => [StoryBoundaryAgent::RefusalError.new("refused")], "Bear" => [MARK_B1, MARK_B2])
    replay, out = build_replay
    rows = replay.run

    assert_match(/RefusalError/, rows[0][:error])
    assert_equal 45, rows[1][:rating][:cut]
    assert_match(/^demo-2026-01-01\s+ERROR/, out.string)
    assert_match(/^TOTAL\s+1\s+0\s+0\s+0$/, out.string)
    assert_includes out.string, "errors: 1"
  end

  # P26-4: an auto cut is no reference; only human-checked records are
  # compared, and the skipped auto records are counted.
  def test_run_auto_records_are_skipped_and_counted
    write_record("demo-2026-01-03", title: "Owl", feed_key: "host.example/storyshow", duration: 26.0, kept: [[3.6, 20.45]])
    path = File.join(@archive, "demo-2026-01-03.trim.yml")
    File.write(path, YAML.load_file(path).merge("method" => "auto").to_yaml)
    replay, out = build_replay

    assert_equal %w[demo-2026-01-01 demo-2026-01-02], replay.run.map { it[:basename] }
    assert_includes out.string, "1 auto record(s) skipped (cut without a human check)"
    assert_includes out.string, "2 episode(s): 2 transcription(s)"
  end

  def test_run_record_without_source_is_skipped
    File.delete(File.join(@archive, "demo-2026-01-01.source.mp3"))
    replay, out = build_replay

    assert_equal ["demo-2026-01-02"], replay.run.map { it[:basename] }
    assert_includes out.string, "demo-2026-01-01: no source file, skipped"
  end

  def test_run_drops_tale_flags
    # The plan keeps 2..3 but a second marking put line 1 in the tale; the
    # manual window drops line 3 that both markings call tale.
    second = MARK_A.merge(first: 1, labels: {0 => "hard", 4 => "hard"})
    first = MARK_A.merge(labels: {0 => "soft", 1 => "hard", 4 => "hard"})
    @agent = FakeAgent.new("Fox" => [first, second], "Bear" => [MARK_B1, MARK_B2])
    File.write(File.join(@archive, "demo-2026-01-01.trim.yml"),
      YAML.load_file(File.join(@archive, "demo-2026-01-01.trim.yml")).merge("kept_segments" => [[3.6, 12.0]]).to_yaml)
    rows = build_replay.first.run

    assert rows[0][:plan_drops_tale]
    assert rows[0][:manual_drops_tale]
  end

  # P28-1: the replay shows what the screening would have said.
  def test_run_screen_verdict_per_row_and_in_the_summary
    @agent = FakeAgent.new("Fox" => [MARK_A, MARK_A.merge(tale: false, start_note: "an ad only")],
      "Bear" => [MARK_B1, MARK_B2])
    replay, out = build_replay
    rows = replay.run

    assert_equal ["not a story (an ad only)"], rows[0][:screen]
    assert_empty rows[1][:screen]
    assert_match(/^demo-2026-01-01 .*SCREEN REJECTS: not a story \(an ad only\)$/, out.string)
    refute_match(/^demo-2026-01-02 .*SCREEN/, out.string)
    assert_includes out.string, "screen rejects: 1 of 2"
  end
end
