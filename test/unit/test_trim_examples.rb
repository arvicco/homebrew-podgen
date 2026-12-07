# frozen_string_literal: true

require_relative "../test_helper"
require "yaml"
require "tmpdir"
require "fileutils"
require "trim_examples"
require "trim_feed_profile"

# P26-4: examples of earlier human-checked cuts for the story-boundary marker.
class TestTrimExamples < Minitest::Test
  def rec(method, title, start_text: "Once upon a time.", end_text: "The end.", kept: [[12.26, 300.0]], plan: nil,
    duration: 310.0, edges: true)
    record = {"title" => title, "method" => method, "source_duration" => duration, "kept_segments" => kept}
    record["plan"] = plan if plan
    if edges
      record["edges"] = {"start" => {"tale_line" => start_text, "confidence" => "high"},
                         "end" => {"tale_line" => end_text, "confidence" => "medium"}}
    end
    record
  end

  def test_build_describes_edges_and_what_was_kept_newest_first
    records = [rec("reviewed", "Fox"), rec("corrected", "Bear", start_text: "Long ago, in a wood.",
      kept: [[3.0, 200.5]], plan: {"skip" => 9.5, "cut_point" => 190.0})]

    assert_equal [
      %(Bear (corrected): the tale starts at "Long ago, in a wood." and ends at "The end."; ) +
        "the editor kept 3.0s-200.5s of 310.0s (the plan said 9.5s-190.0s)",
      %(Fox (reviewed): the tale starts at "Once upon a time." and ends at "The end."; kept 12.3s-300.0s of 310.0s)
    ], TrimExamples.build(records)
  end

  def test_build_takes_only_reviewed_corrected_or_manual_records_with_edges
    records = [rec("manual", "M"), rec("auto", "A"), rec(nil, "N"), rec("corrected", "C", edges: false),
      rec("reviewed", "R")]

    assert_equal %w[R M], TrimExamples.build(records).map { it[/\A\w+/] }
  end

  def test_build_manual_record_with_edges_is_an_example
    assert_equal 1, TrimExamples.build([rec("manual", "M")]).length
  end

  def test_build_keeps_the_most_recent_three
    records = (1..5).map { rec("reviewed", "T#{it}") }

    assert_equal %w[T5 T4 T3], TrimExamples.build(records).map { it[/\A\w+/] }
    assert_equal %w[T5], TrimExamples.build(records, limit: 1).map { it[/\A\w+/] }
  end

  def test_build_shortens_long_lines_and_tolerates_odd_shapes
    long = "word " * 60
    records = [rec("reviewed", "Long", start_text: long, kept: []),
      {"title" => "Odd", "method" => "reviewed", "edges" => "bogus"},
      {"title" => "Half", "method" => "reviewed", "edges" => {"start" => {"tale_line" => "Only a start."}}}]

    examples = TrimExamples.build(records)

    assert_equal 1, examples.length
    assert_operator examples.first.length, :<, 260
    assert_includes examples.first, "…"
    assert_includes examples.first, "kept the whole source"
  end

  def test_profile_examples_reads_the_feed_and_leaves_one_out
    dir = Dir.mktmpdir("trim_examples")
    {"demo-2026-01-01" => "host.example/a", "demo-2026-01-02" => "host.example/a",
     "demo-2026-01-03" => "host.example/b"}.each_with_index do |(name, feed), i|
      File.write(File.join(dir, "#{name}.trim.yml"),
        rec("reviewed", "T#{i + 1}").merge("feed_key" => feed, "recorded_at" => "2026-01-0#{i + 1}T00:00:00Z").to_yaml)
    end
    reader = TrimFeedProfile.new(archive_dir: dir)

    assert_equal %w[T2 T1], reader.examples("host.example/a").map { it[/\A\w+/] }
    assert_equal %w[T1], reader.examples("host.example/a", exclude: "demo-2026-01-02").map { it[/\A\w+/] }
    assert_equal({profile: reader.profile("host.example/a", exclude: "demo-2026-01-01"), examples: [reader.examples("host.example/a").first]},
      reader.inputs("host.example/a", exclude: "demo-2026-01-01"))
  ensure
    FileUtils.rm_rf(dir)
  end
end
