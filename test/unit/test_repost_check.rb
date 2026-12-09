# frozen_string_literal: true

require_relative "../test_helper"
require "tmpdir"
require "fileutils"
require "repost_check"

# P28-7: re-post detection by the narrated text.
class TestRepostCheck < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("repost")
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def tale(seed, sentences = 30)
    (1..sentences).map { |i| "#{seed}a#{i} #{seed}b#{i} #{seed}c#{i} #{seed}d#{i} #{seed}e#{i} river." }.join(" ")
  end

  def publish(basename, body, vocabulary: nil)
    text = "# Title\n\nA description.\n\n## Transcript\n\n#{body}\n"
    text << "\n## Vocabulary (English)\n\n#{vocabulary}\n" if vocabulary
    File.write(File.join(@dir, "#{basename}_transcript.md"), text)
  end

  def check = RepostCheck.new(episodes_dir: @dir)

  def test_match_same_text_under_other_packaging_is_a_repost
    publish("show-2026-01-01", tale("red"))

    match = check.match("Welcome back, friends. #{tale("red")} Write to us and subscribe.")

    assert_equal "show-2026-01-01", match[:basename]
    assert_operator match[:overlap], :>=, 0.9
  end

  def test_match_folds_case_marks_punctuation_and_vocabulary_emphasis
    publish("show-2026-01-01", tale("red").gsub("river", "**river**"), vocabulary: "- **river** — a stream")

    match = check.match(tale("red").upcase.tr(".", "!"))

    assert_equal "show-2026-01-01", match[:basename]
    assert_in_delta 1.0, match[:overlap]
  end

  def test_match_another_tale_is_nil
    publish("show-2026-01-01", tale("red"))

    assert_nil check.match(tale("blue"))
  end

  def test_match_picks_the_closest_published_episode
    publish("show-2026-01-01", tale("red", 30) + " " + tale("green", 30))
    publish("show-2026-01-02", tale("red"))

    assert_equal "show-2026-01-02", check.match(tale("red") + " One more closing line that is new here.")[:basename]
  end

  def test_match_leaves_out_the_episode_being_built
    publish("show-2026-01-01", tale("red"))

    assert_nil check.match(tale("red"), except: "show-2026-01-01")
  end

  def test_match_text_too_short_to_judge_is_nil
    publish("show-2026-01-01", tale("red"))

    assert_nil check.match(tale("red", 2))
  end

  def test_match_empty_or_missing_directory_is_nil
    assert_nil check.match(tale("red"))
    assert_nil RepostCheck.new(episodes_dir: File.join(@dir, "none")).match(tale("red"))
  end

  def test_threshold_and_shingle_live_in_named_constants
    assert_equal [5, 0.5, 50], [RepostCheck::SHINGLE, RepostCheck::THRESHOLD, RepostCheck::MIN_SHINGLES]
  end
end
