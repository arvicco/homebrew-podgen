# frozen_string_literal: true

require_relative "../test_helper"
require "yaml"
require "tmpdir"
require "fileutils"
require "trim_feed_profile"

# P26-4: a feed's own trim history, read from the listening archive.
class TestTrimFeedProfile < Minitest::Test
  FEED = "host.example/storyshow"

  def setup
    @dir = Dir.mktmpdir("trim_feed_profile")
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def write(basename, record)
    File.write(File.join(@dir, "#{basename}.trim.yml"), record.to_yaml)
  end

  # kept start, tail length (duration - kept end)
  def write_kept(basename, start, tail, feed: FEED, duration: 100.0, **extra)
    write(basename, {"feed_key" => feed, "source_duration" => duration,
                     "kept_segments" => [[start, duration - tail]]}.merge(extra))
  end

  def profile(feed = FEED, **opts) = TrimFeedProfile.new(archive_dir: @dir).profile(feed, **opts)

  # [starts, expected stable_start]: >= 5 records and the middle 80 % of
  # starts within 4 s.
  STABLE_TABLE = [
    [[10.0, 11.0, 12.0, 13.0, 14.0], true],
    [[10.0, 11.0, 12.0, 13.0], false],
    [[10.0, 11.0, 12.0, 13.0, 14.5], false],
    [[1.0, 10.0, 11.0, 12.0, 13.0, 14.0, 10.5, 11.5, 12.5, 40.0], true],
    [[1.0, 10.0, 11.0, 12.0, 13.0, 14.0, 10.5, 11.5, 30.0, 40.0], false]
  ].freeze

  STABLE_TABLE.each_with_index do |(starts, expected), i|
    define_method(:"test_profile_stable_start_row_#{i}_matches_table") do
      starts.each_with_index { |s, j| write_kept(format("demo-2026-01-%02d", j + 1), s, 2.0) }

      assert_equal expected, profile[:stable_start], starts.inspect
    end
  end

  def test_profile_ranges_and_medians
    [[10.0, 1.0], [12.0, 3.0], [11.0, 2.0], [30.0, 0.5]].each_with_index do |(s, t), j|
      write_kept("demo-2026-01-0#{j + 1}", s, t)
    end

    result = profile

    assert_equal 4, result[:records]
    assert_equal({min: 10.0, max: 30.0, median: 11.5}, result[:start])
    assert_equal({min: 0.5, max: 3.0, median: 1.5}, result[:tail])
    refute result[:stable_start]
  end

  def test_profile_other_feeds_and_excluded_basename_are_left_out
    write_kept("demo-2026-01-01", 10.0, 1.0)
    write_kept("demo-2026-01-02", 20.0, 1.0)
    write_kept("demo-2026-01-03", 50.0, 9.0, feed: "other.example/feed")

    result = profile(exclude: "demo-2026-01-02")

    assert_equal 1, result[:records]
    assert_equal({min: 10.0, max: 10.0, median: 10.0}, result[:start])
  end

  def test_profile_empty_kept_segments_keep_the_whole_source
    write("demo-2026-01-01", {"feed_key" => FEED, "source_duration" => 50.0, "kept_segments" => []})

    assert_equal({min: 0.0, max: 0.0, median: 0.0}, profile[:start])
    assert_equal({min: 0.0, max: 0.0, median: 0.0}, profile[:tail])
  end

  def test_profile_auto_records_are_counted_apart_and_left_out_of_the_ranges
    write_kept("demo-2026-01-01", 10.0, 1.0) # an older manual record: no method
    write_kept("demo-2026-01-02", 12.0, 2.0, "method" => "manual")
    write_kept("demo-2026-01-03", 13.0, 3.0, "method" => "reviewed")
    write_kept("demo-2026-01-04", 14.0, 4.0, "method" => "corrected")
    write_kept("demo-2026-01-05", 90.0, 9.0, "method" => "auto")
    write_kept("demo-2026-01-06", 91.0, 9.5, "method" => "auto")

    result = profile

    assert_equal 4, result[:records]
    assert_equal 2, result[:auto]
    assert_equal 0, result[:skipped]
    assert_equal({min: 10.0, max: 14.0, median: 12.5}, result[:start])
    assert_equal({min: 1.0, max: 4.0, median: 2.5}, result[:tail])
  end

  def test_examples_leave_auto_records_out
    edges = {"start" => {"tale_line" => "Once."}, "end" => {"tale_line" => "The end."}}
    write_kept("demo-2026-01-01", 10.0, 1.0, "title" => "Checked", "method" => "reviewed", "edges" => edges)
    write_kept("demo-2026-01-02", 10.0, 1.0, "title" => "Unchecked", "method" => "auto", "edges" => edges)

    examples = TrimFeedProfile.new(archive_dir: @dir).examples(FEED)

    assert_equal ["Checked"], examples.map { it[/\A\w+/] }
  end

  def test_profile_unusable_and_unreadable_records_are_skipped_and_counted
    write_kept("demo-2026-01-01", 10.0, 1.0, "method" => "manual", "edges" => {"start" => {"tale_line" => "x"}})
    write("demo-2026-01-02", {"feed_key" => FEED, "kept_segments" => [[1.0, 2.0]]}) # no duration
    write("demo-2026-01-03", {"feed_key" => FEED, "source_duration" => 9.0, "kept_segments" => "bogus"})
    File.write(File.join(@dir, "demo-2026-01-04.trim.yml"), "feed_key: [unclosed")
    File.write(File.join(@dir, "demo-2026-01-05.trim.yml"), "- a list\n")
    reader = TrimFeedProfile.new(archive_dir: @dir)

    result = reader.profile(FEED)

    assert_equal 1, result[:records]
    assert_equal 2, result[:skipped]
    assert_equal 2, reader.unreadable
  end

  def test_profile_no_records_has_no_ranges
    result = profile

    assert_equal({feed_key: FEED, records: 0, skipped: 0, auto: 0, start: nil, tail: nil, stable_start: false}, result)
  end

  def test_records_are_ordered_by_recorded_at_then_basename
    write_kept("demo-2026-01-02", 1.0, 1.0, "recorded_at" => "2026-01-01T00:00:00Z")
    write_kept("demo-2026-01-01", 1.0, 1.0, "recorded_at" => "2026-01-03T00:00:00Z")
    write_kept("demo-2026-01-03", 1.0, 1.0)

    names = TrimFeedProfile.new(archive_dir: @dir).records.map { it[:basename] }

    assert_equal %w[demo-2026-01-03 demo-2026-01-02 demo-2026-01-01], names
  end

  ANCHORED = {url: "https://host.example/storyshow/rss", starts_after: "here is your story", skip: 3.0}.freeze
  OTHER = {url: "https://feeds.example/other.xml", ends_with: "good night"}.freeze

  # [feeds, feed_key, feed_url, expected]
  ANCHOR_TABLE = [
    [[ANCHORED, OTHER], "host.example/storyshow", nil, {starts_after: "here is your story"}],
    [[ANCHORED, OTHER], "cdn.example/media", "https://feeds.example/other.xml", {ends_with: "good night"}],
    [[ANCHORED, OTHER], "cdn.example/media", nil, nil],
    [[OTHER], "cdn.example/media", nil, {ends_with: "good night"}],
    [["https://host.example/storyshow/rss", OTHER], "host.example/storyshow", nil, nil],
    [[{url: "https://host.example/storyshow/rss", tag: "t"}], "host.example/storyshow", nil, nil],
    [[], "host.example/storyshow", nil, nil],
    [nil, nil, nil, nil]
  ].freeze

  ANCHOR_TABLE.each_with_index do |(feeds, key, url, expected), i|
    define_method(:"test_anchors_for_row_#{i}_matches_table") do
      result = TrimFeedProfile.anchors_for(feeds, feed_key: key, feed_url: url)

      expected.nil? ? assert_nil(result) : assert_equal(expected, result)
    end
  end

  def test_profile_missing_archive_dir_is_empty
    reader = TrimFeedProfile.new(archive_dir: File.join(@dir, "none"))

    assert_equal 0, reader.profile(FEED)[:records]
    assert_equal 0, reader.unreadable
  end
end
