# frozen_string_literal: true

require_relative "../test_helper"
require "yaml"
require "json"
require "cli/move_command"

class TestMoveCommand < Minitest::Test
  def setup
    @tmpdir = Dir.mktmpdir("podgen_move")
    ENV["PODGEN_ROOT"] = @tmpdir
    @config = setup_fake_podcast("mypod")
  end

  def teardown
    ENV.delete("PODGEN_ROOT")
    FileUtils.rm_rf(@tmpdir)
  end

  # ───── single-episode form ─────────────────────────────────────────

  def test_single_renames_all_artifacts_to_target_date
    write_episode("mypod-2026-05-16")
    stub_rss { run_move("mypod", "2026-05-16", "2026-05-20") }

    refute File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-16.mp3"))
    assert File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-20.mp3"))
    assert File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-20_transcript.md"))
    assert File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-20_timestamps.json"))
  end

  # P35-4: the engine record (outside episodes/) is renamed with its episode.
  def test_single_renames_the_engine_record_with_the_episode
    write_episode("mypod-2026-05-16")
    dir = File.join(File.dirname(@config.episodes_dir), "engine_transcripts")
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "mypod-2026-05-16.json"), "{\"engines\":{}}")
    File.write(File.join(dir, "mypod-2026-05-17.json"), "{}")

    stub_rss { run_move("mypod", "2026-05-16", "2026-05-20") }

    assert_equal %w[mypod-2026-05-17.json mypod-2026-05-20.json], Dir.children(dir).sort
    assert_equal "{\"engines\":{}}", File.read(File.join(dir, "mypod-2026-05-20.json"))
  end

  # P36-5: the outro tail and the listening archive pair are renamed with
  # their episode, like the engine record; another base's files stay.
  def test_single_renames_the_outro_tail_and_archive_pair_with_the_episode
    write_episode("mypod-2026-05-16")
    write_episode("mypod-2026-05-16a")
    tail = write_derived("tails", "mypod-2026-05-16_tail.mp3", "tail")
    write_derived("archive", "mypod-2026-05-16.source.mp3", "src")
    write_derived("archive", "mypod-2026-05-16.trim.yml", "cut: 1\n")
    write_derived("archive", "mypod-2026-05-16a.trim.yml", "other\n")

    stub_rss { @code = run_move("mypod", "2026-05-16", "2026-05-20") }

    assert_equal 0, @code
    assert_equal %w[mypod-2026-05-20_tail.mp3], Dir.children(File.dirname(tail))
    archive = File.join(File.dirname(@config.episodes_dir), "archive")
    assert_equal %w[mypod-2026-05-16a.trim.yml mypod-2026-05-20.source.mp3 mypod-2026-05-20.trim.yml],
      Dir.children(archive).sort
    assert_equal "cut: 1\n", File.read(File.join(archive, "mypod-2026-05-20.trim.yml"))
  end

  def test_single_with_explicit_target_suffix_errors_when_a_tail_holds_it
    write_episode("mypod-2026-05-16")
    stray = write_derived("tails", "mypod-2026-05-20c_tail.mp3", "stray")

    _, err = capture_io { @code = run_move("mypod", "2026-05-16", "2026-05-20c") }

    assert_equal 1, @code
    assert_match(/target 'mypod-2026-05-20c' already has .*tails\/mypod-2026-05-20c_tail\.mp3/, err)
    assert File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-16.mp3")), "source must remain untouched"
    assert_equal "stray", File.read(stray)
  end

  def test_single_auto_suffix_skips_a_slot_held_by_an_archive_pair
    write_episode("mypod-2026-05-16")
    stray = write_derived("archive", "mypod-2026-05-20.trim.yml", "stray\n")

    stub_rss { @code = run_move("mypod", "2026-05-16", "2026-05-20") }

    assert_equal 0, @code
    assert File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-20a.mp3"))
    assert_equal "stray\n", File.read(stray)
  end

  def test_wildcard_errors_when_a_tail_holds_a_target_base
    write_episode("mypod-2026-05-16")
    write_episode("mypod-2026-05-16a")
    stray = write_derived("tails", "mypod-2026-05-20a_tail.mp3", "stray")

    _, err = capture_io { @code = run_move("mypod", "2026-05-16+", "2026-05-20") }

    assert_equal 1, @code
    assert_match(/target date 2026-05-20 already has .*mypod-2026-05-20a/, err)
    assert File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-16a.mp3"))
    assert_equal "stray", File.read(stray)
  end

  # P35-4: an engine record already at the target base belongs to another
  # episode; the move must not overwrite it nor hand it to the moved one.
  def test_single_with_explicit_target_suffix_errors_when_an_engine_record_holds_it
    write_episode("mypod-2026-05-16")
    stray = write_engine_record("mypod-2026-05-20c", "{\"stray\":1}")

    _, err = capture_io { @code = run_move("mypod", "2026-05-16", "2026-05-20c") }

    assert_equal 1, @code
    assert_match(%r{target 'mypod-2026-05-20c' already has engine_transcripts/mypod-2026-05-20c\.json}, err)
    assert File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-16.mp3")), "source must remain untouched"
    assert_equal "{\"stray\":1}", File.read(stray)
  end

  def test_single_auto_suffix_skips_a_slot_held_by_an_engine_record
    write_episode("mypod-2026-05-16")
    write_engine_record("mypod-2026-05-16", "{\"own\":1}")
    stray = write_engine_record("mypod-2026-05-20", "{\"stray\":1}")

    stub_rss { @code = run_move("mypod", "2026-05-16", "2026-05-20") }

    assert_equal 0, @code
    assert File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-20a.mp3"))
    assert_equal "{\"stray\":1}", File.read(stray)
    assert_equal "{\"own\":1}", File.read(File.join(File.dirname(stray), "mypod-2026-05-20a.json"))
  end

  # P29-3: a moved episode's old guid may be held by subscribers; the
  # vacated day's next episode takes the next letter, also after the feed
  # was regenerated without it.
  def test_moved_from_slot_is_not_reused_by_a_new_episode
    write_episode("mypod-2026-05-16")
    feed = File.join(File.dirname(@config.episodes_dir), "feed.xml")
    File.write(feed, "<rss><channel><item><guid isPermaLink=\"false\">mypod-2026-05-16.mp3</guid></item></channel></rss>")

    capture_io { run_move("mypod", "2026-05-16", "2026-05-20") }

    refute_includes File.read(feed), "mypod-2026-05-16.mp3", "the feed was regenerated without the vacated guid"
    assert_equal "mypod-2026-05-16a", PodcastConfig.new("mypod").episode_basename(Date.new(2026, 5, 16))
  end

  def test_single_with_source_suffix_preserves_target_when_bare
    # source has suffix d → user wants it on target as bare
    write_episode("mypod-2026-05-16d")
    stub_rss { run_move("mypod", "2026-05-16d", "2026-05-20") }
    assert File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-20.mp3"))
  end

  def test_single_auto_suffixes_on_target_collision
    write_episode("mypod-2026-05-16")
    write_episode("mypod-2026-05-20")          # bare on target taken
    stub_rss { @code = run_move("mypod", "2026-05-16", "2026-05-20") }

    assert_equal 0, @code
    refute File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-16.mp3"))
    assert File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-20.mp3"))   # original untouched
    assert File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-20a.mp3"))  # moved here
  end

  def test_single_auto_suffixes_to_next_free_letter
    write_episode("mypod-2026-05-16")
    write_episode("mypod-2026-05-20")
    write_episode("mypod-2026-05-20a")
    write_episode("mypod-2026-05-20b")
    stub_rss { run_move("mypod", "2026-05-16", "2026-05-20") }
    assert File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-20c.mp3"))
  end

  def test_single_with_explicit_target_suffix_errors_when_taken
    write_episode("mypod-2026-05-16")
    write_episode("mypod-2026-05-20c")
    _, err = capture_io { @code = run_move("mypod", "2026-05-16", "2026-05-20c") }
    assert_equal 1, @code
    assert_match(/exists/i, err)
    assert File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-16.mp3")), "source must remain untouched"
  end

  def test_single_with_explicit_target_suffix_succeeds_when_free
    write_episode("mypod-2026-05-16")
    write_episode("mypod-2026-05-20")
    stub_rss { run_move("mypod", "2026-05-16", "2026-05-20c") }
    assert File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-20c.mp3"))
  end

  def test_single_errors_when_source_missing
    _, err = capture_io { @code = run_move("mypod", "2026-05-16", "2026-05-20") }
    assert_equal 1, @code
    assert_match(/no episode/i, err)
  end

  def test_single_errors_when_source_missing_lists_nearby
    write_episode("mypod-2026-05-16a")
    write_episode("mypod-2026-05-16d")
    _, err = capture_io { @code = run_move("mypod", "2026-05-16", "2026-05-20") }
    assert_match(/did you mean/i, err)
    assert_match(/mypod-2026-05-16a/, err)
    assert_match(/mypod-2026-05-16d/, err)
  end

  def test_single_errors_when_from_equals_to
    write_episode("mypod-2026-05-16")
    _, err = capture_io { @code = run_move("mypod", "2026-05-16", "2026-05-16") }
    assert_equal 1, @code
    assert_match(/same/i, err)
  end

  def test_single_updates_history_entry
    write_episode("mypod-2026-05-16", with_history: { date: "2026-05-16", title: "Old", basename: "mypod-2026-05-16" })
    stub_rss { run_move("mypod", "2026-05-16", "2026-05-20") }

    hist = YAML.load_file(@config.history_path)
    entry = hist.find { |e| e["basename"] == "mypod-2026-05-20" }
    refute_nil entry, "history must contain the renamed entry"
    assert_equal "2026-05-20", entry["date"]
    assert_nil hist.find { |e| e["basename"] == "mypod-2026-05-16" }
  end

  # P19-3 (Q-124): rows without an explicit basename map by same-day position.

  def test_single_history_row_without_basename_gains_new_date_and_basename
    write_episode("mypod-2026-05-16")
    write_history([{ "date" => "2026-05-16", "title" => "Old", "timestamp" => "2026-05-16T08:00:00+00:00" }])
    stub_rss { run_move("mypod", "2026-05-16", "2026-05-20") }

    hist = YAML.load_file(@config.history_path)
    expected = { "date" => "2026-05-20", "title" => "Old", "timestamp" => "2026-05-16T08:00:00+00:00", "basename" => "mypod-2026-05-20" }
    assert_equal [expected], hist
    assert_equal "Old", feed_titles["mypod-2026-05-20.mp3"]
  end

  def test_single_move_of_first_positional_row_keeps_sibling_mapping
    write_episode("mypod-2026-05-16")
    write_episode("mypod-2026-05-16a")
    write_history([{ "date" => "2026-05-16", "title" => "A" }, { "date" => "2026-05-16", "title" => "B" }])
    stub_rss { run_move("mypod", "2026-05-16", "2026-05-20") }

    titles = feed_titles
    assert_equal "A", titles["mypod-2026-05-20.mp3"]
    assert_equal "B", titles["mypod-2026-05-16a.mp3"]
    refute titles.key?("mypod-2026-05-16.mp3")
  end

  def test_wildcard_moves_positional_rows_keeping_their_slots
    write_episode("mypod-2026-05-16")
    write_episode("mypod-2026-05-16a")
    write_history([{ "date" => "2026-05-16", "title" => "A" }, { "date" => "2026-05-16", "title" => "B" }])
    stub_rss { run_move("mypod", "2026-05-16+", "2026-05-20") }

    hist = YAML.load_file(@config.history_path)
    assert_equal [["2026-05-20", "mypod-2026-05-20"], ["2026-05-20", "mypod-2026-05-20a"]],
      hist.map { |e| [e["date"], e["basename"]] }
    titles = feed_titles
    assert_equal "A", titles["mypod-2026-05-20.mp3"]
    assert_equal "B", titles["mypod-2026-05-20a.mp3"]
  end

  def test_single_warns_when_no_history_row_matches
    write_episode("mypod-2026-05-16")
    write_history([{ "date" => "2026-05-01", "title" => "Other" }])
    _, err = capture_io { stub_rss { run_move("mypod", "2026-05-16", "2026-05-20") } }

    assert_includes err, "no history entry for mypod-2026-05-16"
    assert_equal [{ "date" => "2026-05-01", "title" => "Other" }], YAML.load_file(@config.history_path)
  end

  def test_single_updates_upload_tracker
    write_episode("mypod-2026-05-16")
    uploads_path = File.join(File.dirname(@config.episodes_dir), "uploads.yml")
    File.write(uploads_path, YAML.dump(
      "lingq" => { "1234" => { "mypod-2026-05-16" => 999 } },
      "youtube" => { "PLabc" => { "mypod-2026-05-16" => "vid1" } }
    ))
    stub_rss { run_move("mypod", "2026-05-16", "2026-05-20") }

    data = YAML.load_file(uploads_path)
    assert_equal 999, data["lingq"]["1234"]["mypod-2026-05-20"]
    assert_equal "vid1", data["youtube"]["PLabc"]["mypod-2026-05-20"]
    refute data["lingq"]["1234"].key?("mypod-2026-05-16")
    refute data["youtube"]["PLabc"].key?("mypod-2026-05-16")
  end

  def test_single_moves_language_variants_together
    write_episode("mypod-2026-05-16")
    File.write(File.join(@config.episodes_dir, "mypod-2026-05-16-jp.mp3"), "audio")
    File.write(File.join(@config.episodes_dir, "mypod-2026-05-16-jp_script.md"), "jp")
    stub_rss { run_move("mypod", "2026-05-16", "2026-05-20") }

    assert File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-20-jp.mp3"))
    assert File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-20-jp_script.md"))
    refute File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-16-jp.mp3"))
  end

  # Moving covers every dash tail (P4-9, CRPR round 1): a language commented
  # out of the config (config here is [en, jp]) still moves with its episode,
  # so nothing is left under the old basename for a later episode to collide with.
  def test_single_moves_unconfigured_language_variant_together
    write_episode("mypod-2026-05-16")
    File.write(File.join(@config.episodes_dir, "mypod-2026-05-16-it.mp3"), "audio")
    File.write(File.join(@config.episodes_dir, "mypod-2026-05-16-it_script.md"), "it")
    stub_rss { run_move("mypod", "2026-05-16", "2026-05-20") }

    assert File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-20-it.mp3"))
    assert File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-20-it_script.md"))
    refute File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-16-it.mp3"))
    refute File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-16-it_script.md"))
  end

  def test_wildcard_moves_unconfigured_language_variant_with_its_episode
    write_episode("mypod-2026-05-16")
    File.write(File.join(@config.episodes_dir, "mypod-2026-05-16-it.mp3"), "audio")
    out = nil
    stub_rss { out, = capture_io { PodgenCLI::MoveCommand.new(["mypod", "2026-05-16+", "2026-05-20"], {}).run } }

    assert File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-20-it.mp3"))
    assert_match(/Moved 1 episode\(s\)/, out, "the -it file is a variant, not a separate episode")
  end

  def test_single_skips_concat_files
    write_episode("mypod-2026-05-16")
    File.write(File.join(@config.episodes_dir, "mypod-2026-05-16_concat.txt"), "scratch")
    stub_rss { run_move("mypod", "2026-05-16", "2026-05-20") }

    # _concat is intermediate scratch — left untouched at source path.
    assert File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-16_concat.txt"))
    refute File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-20_concat.txt"))
  end

  # ───── wildcard form ───────────────────────────────────────────────

  def test_wildcard_renames_all_same_day_episodes_preserving_suffixes
    write_episode("mypod-2026-05-16")
    write_episode("mypod-2026-05-16a")
    write_episode("mypod-2026-05-16d")
    stub_rss { run_move("mypod", "2026-05-16+", "2026-05-20") }

    %w[mypod-2026-05-20 mypod-2026-05-20a mypod-2026-05-20d].each do |base|
      assert File.exist?(File.join(@config.episodes_dir, "#{base}.mp3")), "expected #{base}.mp3 to exist"
    end
    refute File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-16.mp3"))
    refute File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-16a.mp3"))
    refute File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-16d.mp3"))
  end

  def test_wildcard_errors_on_any_target_collision
    write_episode("mypod-2026-05-16")
    write_episode("mypod-2026-05-16a")
    write_episode("mypod-2026-05-20c")  # unrelated collision on target date
    _, err = capture_io { @code = run_move("mypod", "2026-05-16+", "2026-05-20") }

    assert_equal 1, @code
    assert_match(/conflict|exists|already/i, err)
    # source must remain untouched
    assert File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-16.mp3"))
    assert File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-16a.mp3"))
  end

  def test_wildcard_errors_when_an_engine_record_holds_a_target_base
    write_episode("mypod-2026-05-16")
    write_episode("mypod-2026-05-16a")
    stray = write_engine_record("mypod-2026-05-20a", "{\"stray\":1}")

    _, err = capture_io { @code = run_move("mypod", "2026-05-16+", "2026-05-20") }

    assert_equal 1, @code
    assert_match(/target date 2026-05-20 already has engine records, tails or archive pairs: mypod-2026-05-20a/, err)
    assert File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-16.mp3"))
    assert File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-16a.mp3"))
    assert_equal "{\"stray\":1}", File.read(stray)
  end

  def test_wildcard_lists_conflicting_basenames_in_error
    write_episode("mypod-2026-05-16")
    write_episode("mypod-2026-05-20")
    write_episode("mypod-2026-05-20b")
    _, err = capture_io { run_move("mypod", "2026-05-16+", "2026-05-20") }
    assert_match(/mypod-2026-05-20/, err)
    assert_match(/mypod-2026-05-20b/, err)
  end

  def test_wildcard_rejects_target_with_suffix
    write_episode("mypod-2026-05-16")
    _, err = capture_io { @code = run_move("mypod", "2026-05-16+", "2026-05-20c") }
    assert_equal 2, @code
    assert_match(/suffix/i, err)
  end

  def test_wildcard_rejects_target_with_wildcard
    write_episode("mypod-2026-05-16")
    _, err = capture_io { @code = run_move("mypod", "2026-05-16+", "2026-05-20+") }
    assert_equal 2, @code
    assert_match(/wildcard|target/i, err)
  end

  def test_wildcard_rejects_same_source_target_date
    write_episode("mypod-2026-05-16")
    _, err = capture_io { @code = run_move("mypod", "2026-05-16+", "2026-05-16") }
    assert_equal 1, @code
    assert_match(/same/i, err)
  end

  def test_wildcard_errors_when_no_episodes_on_source_date
    _, err = capture_io { @code = run_move("mypod", "2026-05-16+", "2026-05-20") }
    assert_equal 1, @code
    assert_match(/no episodes/i, err)
  end

  # ───── pre-flight: no partial state ────────────────────────────────

  def test_validation_failure_leaves_source_untouched
    write_episode("mypod-2026-05-16")
    write_episode("mypod-2026-05-20c")
    capture_io { run_move("mypod", "2026-05-16", "2026-05-20c") }  # explicit suffix, collision
    assert File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-16.mp3"))
    assert File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-16_transcript.md"))
  end

  # Regression: a File.rename failure mid-move used to leave half-renamed
  # state on disk + propagate a raw Ruby exception. Now the partial moves
  # are rolled back and a clear error surfaces with a non-zero exit code.
  def test_rename_failure_rolls_back_partial_state
    write_episode("mypod-2026-05-16")
    rename_call_count = 0
    failed_yet = false
    real_rename = File.method(:rename)

    # Use Minitest::Mock-style stub via the canonical File.stub helper so
    # the global File.rename is restored after the block — monkey-patching
    # via define_singleton_method + remove_method strips the C built-in
    # and breaks subsequent tests.
    failing_rename = lambda do |src, dst|
      rename_call_count += 1
      if rename_call_count == 3 && !failed_yet
        failed_yet = true
        raise Errno::ENOSPC, "disk full"
      end
      real_rename.call(src, dst)
    end

    err_text = nil
    File.stub(:rename, failing_rename) do
      stub_rss do
        _, err = capture_io { @code = run_move("mypod", "2026-05-16", "2026-05-20") }
        err_text = err
      end
    end
    assert_equal 1, @code
    assert_match(/disk full/, err_text)
    assert_match(/[Rr]oll(ed|ing).back/, err_text)

    # Source files must all be back in place.
    assert File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-16.mp3"))
    assert File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-16_transcript.md"))
    assert File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-16_timestamps.json"))
    refute File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-20.mp3"))
    refute File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-20_transcript.md"))
  end

  # CRPR: a corrupt uploads.yml fails the move before any file is renamed.
  def test_corrupt_uploads_file_fails_before_any_rename
    write_episode("mypod-2026-05-16")
    File.write(File.join(File.dirname(@config.episodes_dir), "uploads.yml"), "- not a hash\n")

    assert_raises(RuntimeError) { stub_rss { run_move("mypod", "2026-05-16", "2026-05-20") } }

    assert File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-16.mp3"))
    refute File.exist?(File.join(@config.episodes_dir, "mypod-2026-05-20.mp3"))
  end

  # ───── RSS regeneration is invoked ─────────────────────────────────

  def test_rss_regen_is_invoked_on_success
    write_episode("mypod-2026-05-16")
    invoked = false
    fake_rss = Object.new
    fake_rss.define_singleton_method(:run) { invoked = true; 0 }
    PodgenCLI::RssCommand.stub(:new, fake_rss) do
      run_move("mypod", "2026-05-16", "2026-05-20")
    end
    assert invoked, "MoveCommand should trigger RSS regeneration after a successful move"
  end

  private

  def run_move(*args)
    PodgenCLI::MoveCommand.new(args, { verbosity: :quiet }).run
  end

  def stub_rss
    fake_rss = Object.new
    fake_rss.define_singleton_method(:run) { 0 }
    PodgenCLI::RssCommand.stub(:new, fake_rss) { yield }
  end

  def write_engine_record(base, json)
    dir = File.join(File.dirname(@config.episodes_dir), "engine_transcripts")
    FileUtils.mkdir_p(dir)
    File.join(dir, "#{base}.json").tap { File.write(it, json) }
  end

  def write_derived(subdir, name, content)
    dir = File.join(File.dirname(@config.episodes_dir), subdir)
    FileUtils.mkdir_p(dir)
    File.join(dir, name).tap { File.write(it, content) }
  end

  def write_history(entries)
    File.write(@config.history_path, YAML.dump(entries))
  end

  # The title each mp3 gets in the feed (HistoryMaps, as RssGenerator reads it).
  def feed_titles
    require "history_maps"
    HistoryMaps.build(history_path: @config.history_path, podcast_name: "mypod", episodes_dir: @config.episodes_dir).first
  end

  def setup_fake_podcast(name)
    require "podcast_config"
    FileUtils.mkdir_p(File.join(@tmpdir, "podcasts", name))
    File.write(File.join(@tmpdir, "podcasts", name, "guidelines.md"), "## Podcast\n- name: #{name}\n- language:\n  - en\n  - jp\n")
    config = PodcastConfig.new(name)
    FileUtils.mkdir_p(config.episodes_dir)
    config
  end

  def write_episode(base, with_history: nil)
    dir = @config.episodes_dir
    File.write(File.join(dir, "#{base}.mp3"), "audio")
    File.write(File.join(dir, "#{base}_transcript.md"), "# T\n\n## Transcript\n\nC.\n")
    File.write(File.join(dir, "#{base}_timestamps.json"), JSON.pretty_generate(
      "version" => 1, "engine" => "groq", "intro_duration" => 0.0,
      "segments" => [{ "start" => 0.0, "end" => 1.0, "text" => "x" }]
    ))
    return unless with_history

    require "yaml"
    history_path = @config.history_path
    existing = File.exist?(history_path) ? YAML.load_file(history_path) : []
    existing << {
      "date" => with_history[:date],
      "title" => with_history[:title],
      "basename" => with_history[:basename]
    }
    File.write(history_path, YAML.dump(existing))
  end
end
