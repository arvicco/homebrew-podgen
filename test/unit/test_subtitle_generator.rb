# frozen_string_literal: true

require_relative "../test_helper"
require "subtitle_generator"

class TestSubtitleGenerator < Minitest::Test
  def setup
    @tmpdir = Dir.mktmpdir("podgen_subtitle_test")
  end

  def teardown
    FileUtils.rm_rf(@tmpdir)
  end

  # --- format_srt_time ---

  def test_format_srt_time_zero
    assert_equal "00:00:00,000", SubtitleGenerator.format_srt_time(0.0)
  end

  def test_format_srt_time_seconds_only
    assert_equal "00:00:05,200", SubtitleGenerator.format_srt_time(5.2)
  end

  def test_format_srt_time_minutes_and_seconds
    assert_equal "00:01:23,456", SubtitleGenerator.format_srt_time(83.456)
  end

  def test_format_srt_time_hours
    assert_equal "01:02:03,500", SubtitleGenerator.format_srt_time(3723.5)
  end

  def test_format_srt_time_near_second_boundary_no_overflow
    # 59.9999 should not produce "00:00:59,1000" (4-digit millis)
    result = SubtitleGenerator.format_srt_time(59.9999)
    assert_match(/\A\d{2}:\d{2}:\d{2},\d{3}\z/, result, "Must be exactly 3 millisecond digits")
  end

  # --- generate_srt ---

  def test_generate_srt_basic
    ts_path = write_timestamps([
      { "start" => 0.0, "end" => 4.2, "text" => "First sentence." },
      { "start" => 4.2, "end" => 9.1, "text" => "Second sentence." }
    ])
    srt_path = File.join(@tmpdir, "episode.srt")

    SubtitleGenerator.generate_srt(ts_path, srt_path)

    content = File.read(srt_path)
    lines = content.strip.split("\n")
    assert_equal "1", lines[0]
    assert_equal "00:00:00,000 --> 00:00:04,200", lines[1]
    assert_equal "First sentence.", lines[2]
    assert_equal "", lines[3]
    assert_equal "2", lines[4]
    assert_equal "00:00:04,200 --> 00:00:09,100", lines[5]
    assert_equal "Second sentence.", lines[6]
  end

  # P1-4 (Q-05): generate_srt shares the guarded load path
  def test_generate_srt_raises_corrupt_sidecar_error_for_truncated_json
    ts = File.join(@tmpdir, "ep_timestamps.json")
    File.write(ts, '{"segments": [{"start": 0.0, "end": 1.0, "te')

    assert_raises(TimestampPersister::CorruptSidecarError) do
      SubtitleGenerator.generate_srt(ts, File.join(@tmpdir, "ep.srt"))
    end
  end

  def test_generate_srt_empty_segments
    ts_path = write_timestamps([])
    srt_path = File.join(@tmpdir, "episode.srt")

    SubtitleGenerator.generate_srt(ts_path, srt_path)

    assert_equal "", File.read(srt_path).strip
  end

  # P14-2 (Q-131): a blank segment writes no cue; numbering stays dense
  def test_generate_srt_blank_segment_writes_no_cue
    ts_path = write_timestamps([
      { "start" => 0.0, "end" => 1.0, "text" => "First." },
      { "start" => 1.0, "end" => 2.0, "text" => "   " },
      { "start" => 2.0, "end" => 3.0, "text" => "Third." }
    ])
    srt_path = File.join(@tmpdir, "episode.srt")

    SubtitleGenerator.generate_srt(ts_path, srt_path)

    cues = File.read(srt_path).strip.split("\n\n")
    assert_equal 2, cues.length
    assert_equal "2", cues[1].lines.first.strip
    assert_equal "Third.", cues[1].lines.last.strip
  end

  # P14-2 (Q-131): the tail remainder is not duplicated when the text
  # ends on a sentence terminator but the joined length differs
  def test_split_text_double_space_no_duplicate_tail
    parts = SubtitleGenerator.send(:split_text, "A long one.  B long two.")

    assert_equal 1, parts.join(" ").scan("B long two").length
  end

  def test_split_text_keeps_unterminated_tail
    parts = SubtitleGenerator.send(:split_text, "A long one. B long two")

    assert_equal "A long one. B long two", parts.join(" ")
  end

  def test_generate_srt_splits_long_segments
    long_text = "This is a very long sentence that exceeds the maximum character limit " \
                "and should be split into multiple subtitle entries for readability."
    ts_path = write_timestamps([
      { "start" => 0.0, "end" => 10.0, "text" => long_text }
    ])
    srt_path = File.join(@tmpdir, "episode.srt")

    SubtitleGenerator.generate_srt(ts_path, srt_path)

    content = File.read(srt_path)
    entries = content.strip.split("\n\n")
    assert entries.length > 1, "Long segment should be split into multiple entries"
    # All parts combined should equal the original text
    texts = entries.map { |e| e.split("\n")[2..].join("\n") }
    assert_equal long_text, texts.join(" ")
  end

  def test_generate_srt_preserves_short_segments
    ts_path = write_timestamps([
      { "start" => 0.0, "end" => 5.0, "text" => "Short." }
    ])
    srt_path = File.join(@tmpdir, "episode.srt")

    SubtitleGenerator.generate_srt(ts_path, srt_path)

    entries = File.read(srt_path).strip.split("\n\n")
    assert_equal 1, entries.length
  end

  def test_generate_srt_split_distributes_time_proportionally
    text = "Short part. " + ("A" * 70 + " long part.")
    ts_path = write_timestamps([
      { "start" => 0.0, "end" => 10.0, "text" => text }
    ])
    srt_path = File.join(@tmpdir, "episode.srt")

    SubtitleGenerator.generate_srt(ts_path, srt_path)

    content = File.read(srt_path)
    entries = content.strip.split("\n\n")
    # First part should get a proportionally smaller time slice
    first_end = parse_srt_time(entries[0].split("\n")[1].split(" --> ")[1])
    assert first_end < 5.0, "Shorter text should get proportionally less time"
  end

  def test_generate_srt_returns_output_path
    ts_path = write_timestamps([{ "start" => 0.0, "end" => 1.0, "text" => "Hi." }])
    srt_path = File.join(@tmpdir, "episode.srt")

    result = SubtitleGenerator.generate_srt(ts_path, srt_path)
    assert_equal srt_path, result
  end

  def test_generate_srt_returns_nil_for_missing_timestamps
    result = SubtitleGenerator.generate_srt(File.join(@tmpdir, "nonexistent.json"), File.join(@tmpdir, "out.srt"))
    assert_nil result
  end

  # P37-9: a direct caller (regen, the video path) never leaves a cut-off
  # file under the .srt name: the file is written under a temporary name.
  def test_generate_srt_keeps_the_old_file_when_the_write_fails
    ts_path = write_timestamps([{ "start" => 0.0, "end" => 1.0, "text" => "Hi." }])
    srt_path = File.join(@tmpdir, "episode.srt")
    File.write(srt_path, "old")

    File.stub(:rename, ->(*) { raise IOError, "disk gone" }) do
      assert_raises(IOError) { SubtitleGenerator.generate_srt(ts_path, srt_path) }
    end

    assert_equal "old", File.read(srt_path)
    assert_equal [srt_path], Dir.glob(File.join(@tmpdir, "episode.srt*"))
  end

  # --- write_missing (P36-6) ---

  def test_write_missing_writes_srt_only_where_absent_and_mp3_exists
    ts = write_timestamps([{ "start" => 0.0, "end" => 1.0, "text" => "Hi." }])
    %w[pod-2026-01-15 pod-2026-01-16 pod-2026-01-17].each do |b|
      FileUtils.cp(ts, File.join(@tmpdir, "#{b}_timestamps.json"))
    end
    File.write(File.join(@tmpdir, "pod-2026-01-15.mp3"), "x")
    File.write(File.join(@tmpdir, "pod-2026-01-16.mp3"), "x")
    File.write(File.join(@tmpdir, "pod-2026-01-16.srt"), "kept")
    # 01-17 has a timing file but no mp3: no orphan caption is written.

    written = SubtitleGenerator.write_missing(@tmpdir)

    assert_equal 1, written
    assert_match(/Hi\./, File.read(File.join(@tmpdir, "pod-2026-01-15.srt")))
    assert_equal "kept", File.read(File.join(@tmpdir, "pod-2026-01-16.srt")), "an existing srt is never rewritten"
    refute File.exist?(File.join(@tmpdir, "pod-2026-01-17.srt"))
  end

  def test_write_missing_skips_a_corrupt_timing_file_with_a_warning
    File.write(File.join(@tmpdir, "pod-2026-01-15_timestamps.json"), '{"segments": [')
    File.write(File.join(@tmpdir, "pod-2026-01-15.mp3"), "x")

    written = nil
    _out, err = capture_io { written = SubtitleGenerator.write_missing(@tmpdir) }

    assert_equal 0, written
    assert_match(/pod-2026-01-15/, err)
    refute File.exist?(File.join(@tmpdir, "pod-2026-01-15.srt"))
  end

  def test_write_missing_skips_unreconciled_and_empty_timing_files
    File.write(File.join(@tmpdir, "pod-2026-01-15_timestamps.json"), JSON.generate(
      "version" => 1, "segments" => [{ "start" => 0.0, "end" => 1.0, "text" => "Raw." }]
    ))
    File.write(File.join(@tmpdir, "pod-2026-01-16_timestamps.json"), JSON.generate("version" => 1, "reconciled" => true, "segments" => []))
    File.write(File.join(@tmpdir, "pod-2026-01-17_timestamps.json"), JSON.generate(
      "version" => 1, "reconciled" => true, "segments" => [{ "start" => 0.0, "end" => 1.0, "text" => " " }]
    ))
    %w[pod-2026-01-15 pod-2026-01-16 pod-2026-01-17].each { File.write(File.join(@tmpdir, "#{it}.mp3"), "x") }

    assert_equal 0, SubtitleGenerator.write_missing(@tmpdir)
    assert_empty Dir.glob(File.join(@tmpdir, "*.srt"))
  end

  def test_write_missing_leaves_no_file_when_the_write_fails
    ts = write_timestamps([{ "start" => 0.0, "end" => 1.0, "text" => "Hi." }])
    FileUtils.cp(ts, File.join(@tmpdir, "pod-2026-01-15_timestamps.json"))
    File.write(File.join(@tmpdir, "pod-2026-01-15.mp3"), "x")

    File.stub(:rename, ->(*) { raise IOError, "disk gone" }) do
      capture_io { assert_equal 0, SubtitleGenerator.write_missing(@tmpdir) }
    end

    assert_empty Dir.glob(File.join(@tmpdir, "pod-2026-01-15.srt*"))
  end

  private

  def write_timestamps(segments)
    path = File.join(@tmpdir, "ep_timestamps.json")
    data = { "version" => 1, "engine" => "groq", "intro_duration" => 0.0, "reconciled" => true, "segments" => segments }
    File.write(path, JSON.generate(data))
    path
  end

  def parse_srt_time(time_str)
    parts = time_str.match(/(\d+):(\d+):(\d+),(\d+)/)
    parts[1].to_f * 3600 + parts[2].to_f * 60 + parts[3].to_f + parts[4].to_f / 1000
  end
end
