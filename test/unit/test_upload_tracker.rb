# frozen_string_literal: true

require_relative "../test_helper"
require "upload_tracker"

class TestUploadTracker < Minitest::Test
  def setup
    @tmpdir = Dir.mktmpdir("podgen_upload_tracker_test")
    @path = File.join(@tmpdir, "uploads.yml")
    @tracker = UploadTracker.new(@path)
  end

  def teardown
    FileUtils.rm_rf(@tmpdir)
  end

  # --- verify! (Q-140) ---

  def test_verify_corrupt_file_raises_naming_the_file
    File.write(@path, "- not a hash\n")
    error = assert_raises(RuntimeError) { @tracker.verify! }
    assert_includes error.message, @path
  end

  def test_verify_never_migrates_the_legacy_file
    legacy = File.join(@tmpdir, "lingq_uploads.yml")
    File.write(legacy, { "123" => { "ep" => 1 } }.to_yaml)

    assert_nil @tracker.verify!
    assert File.exist?(legacy)
    refute File.exist?(@path)
  end

  # Q-160 point 15: with only the legacy ledger on disk, it is the ledger —
  # the preflight and the writers read it strictly, never as {}.
  def test_verify_corrupt_legacy_only_ledger_raises
    legacy = File.join(@tmpdir, "lingq_uploads.yml")
    File.write(legacy, "123: [unclosed\n")

    error = assert_raises(RuntimeError) { @tracker.verify! }
    assert_includes error.message, legacy
  end

  def test_record_corrupt_legacy_only_ledger_raises_and_writes_nothing
    legacy = File.join(@tmpdir, "lingq_uploads.yml")
    File.write(legacy, "123: [unclosed\n")

    assert_raises(RuntimeError) { @tracker.record(:lingq, "123", "ep", 1) }
    assert_raises(RuntimeError) { @tracker.record(:lingq, "123", "ep", 1) }
    refute File.exist?(@path), "no fresh uploads.yml over an unreadable legacy ledger"
    assert_equal "123: [unclosed\n", File.read(legacy)
  end

  # --- load ---

  def test_load_empty_when_no_file
    assert_equal({}, @tracker.load)
  end

  def test_load_returns_hash
    File.write(@path, { "lingq" => { "12345" => { "ep-2026-03-01" => 100 } } }.to_yaml)
    data = @tracker.load
    assert_equal({ "lingq" => { "12345" => { "ep-2026-03-01" => 100 } } }, data)
  end

  def test_load_normalizes_symbol_keys_to_strings
    File.write(@path, { lingq: { collection: { episode: 99 } } }.to_yaml)
    data = @tracker.load
    assert data.key?("lingq"), "Platform keys should be strings"
    assert data["lingq"].key?("collection"), "Group keys should be strings"
    assert data["lingq"]["collection"].key?("episode"), "Basename keys should be strings"
  end

  # Q-108: a display read of a corrupt file still returns the default...
  def test_load_handles_corrupt_file
    File.write(@path, "not: valid: yaml: [[[")
    assert_equal({}, @tracker.load)
  end

  # ...but a write never rewrites it from that default.
  def test_record_corrupt_file_raises_and_leaves_bytes_unchanged
    File.write(@path, "not: valid: yaml: [[[")
    assert_raises(RuntimeError) { @tracker.record(:youtube, "pl", "ep-2026-03-01", "vid") }
    assert_equal "not: valid: yaml: [[[", File.read(@path)
  end

  # Q-144: readers about to upload ask for the strict read; the default stays lenient.
  def test_entries_for_and_pending_steps_strict_raise_on_corrupt_file
    File.write(@path, "[not: a: map")
    assert_equal({}, @tracker.entries_for(:youtube, "pl"))
    assert_equal({}, @tracker.pending_steps(:youtube, "pl"))
    assert_raises(RuntimeError) { @tracker.entries_for(:youtube, "pl", strict: true) }
    assert_raises(RuntimeError) { @tracker.pending_steps(:youtube, "pl", strict: true) }
  end

  def test_remove_wrong_top_level_type_raises_and_leaves_bytes_unchanged
    File.write(@path, "- ep-2026-03-01\n")
    assert_raises(RuntimeError) { @tracker.remove("ep-2026-03-01") }
    assert_equal "- ep-2026-03-01\n", File.read(@path)
  end

  # --- save ---

  def test_save_writes_file
    @tracker.save({ "lingq" => { "12345" => { "ep-2026-03-01" => 100 } } })
    assert File.exist?(@path)
    data = YAML.load_file(@path)
    assert_equal 100, data["lingq"]["12345"]["ep-2026-03-01"]
  end

  # --- record ---

  def test_record_adds_entry
    @tracker.record(:lingq, "12345", "ep-2026-03-01", 100)

    data = @tracker.load
    assert_equal 100, data["lingq"]["12345"]["ep-2026-03-01"]
  end

  def test_record_appends_to_existing_group
    @tracker.record(:lingq, "12345", "ep-2026-03-01", 100)
    @tracker.record(:lingq, "12345", "ep-2026-03-02", 200)

    data = @tracker.load
    assert_equal 100, data["lingq"]["12345"]["ep-2026-03-01"]
    assert_equal 200, data["lingq"]["12345"]["ep-2026-03-02"]
  end

  def test_record_multiple_groups
    @tracker.record(:lingq, "col_a", "ep-2026-03-01", 100)
    @tracker.record(:lingq, "col_b", "ep-2026-03-01", 200)

    data = @tracker.load
    assert_equal 100, data["lingq"]["col_a"]["ep-2026-03-01"]
    assert_equal 200, data["lingq"]["col_b"]["ep-2026-03-01"]
  end

  def test_record_multiple_platforms
    @tracker.record(:lingq, "col_a", "ep-2026-03-01", 100)
    @tracker.record(:youtube, "PLabc", "ep-2026-03-01", "dQw4w9WgXcQ")

    data = @tracker.load
    assert_equal 100, data["lingq"]["col_a"]["ep-2026-03-01"]
    assert_equal "dQw4w9WgXcQ", data["youtube"]["PLabc"]["ep-2026-03-01"]
  end

  # --- remove ---

  def test_remove_deletes_entry_from_all_platforms
    @tracker.record(:lingq, "12345", "ep-2026-03-01", 100)
    @tracker.record(:youtube, "PLabc", "ep-2026-03-01", "vid123")
    @tracker.record(:lingq, "12345", "ep-2026-03-02", 200)

    result = @tracker.remove("ep-2026-03-01")
    assert result, "Should return true when entry found"

    data = @tracker.load
    refute data["lingq"]["12345"].key?("ep-2026-03-01")
    refute data.key?("youtube"), "the platform its only entry emptied is gone (Q-152 point 6)"
    assert_equal 200, data["lingq"]["12345"]["ep-2026-03-02"]
  end

  # The pending marker's key goes once nothing is owed; remove used to
  # leave an empty group behind (youtube_pending: {PLabc: {}}).
  def test_remove_last_owed_base_drops_the_pending_key
    @tracker.record(:youtube, "PLabc", "ep-2026-03-01", "vid123")
    @tracker.mark_pending(:youtube, "PLabc", "ep-2026-03-01", %w[captions])

    @tracker.remove("ep-2026-03-01")

    raw = YAML.safe_load_file(@path)
    refute raw.key?("youtube_pending"), "no empty pending group is left: #{raw.inspect}"
  end

  # Q-152 point 6: a group (and platform) the removal empties goes too;
  # groups that still hold entries, or were empty before, stay.
  def test_remove_drops_groups_and_platforms_it_empties
    File.write(@path, YAML.dump(
      "lingq" => {"123" => {"ep-2026-03-01" => 1, "ep-2026-03-02" => 2}, "456" => {}},
      "youtube" => {"PLabc" => {"ep-2026-03-01" => "vid1"}}
    ))

    assert @tracker.remove("ep-2026-03-01")

    assert_equal({"lingq" => {"123" => {"ep-2026-03-02" => 2}, "456" => {}}}, YAML.safe_load_file(@path))
  end

  def test_remove_keeps_other_owed_bases
    @tracker.record(:youtube, "PLabc", "ep-2026-03-01", "vid1")
    @tracker.record(:youtube, "PLabc", "ep-2026-03-02", "vid2")
    @tracker.mark_pending(:youtube, "PLabc", "ep-2026-03-01", %w[captions])
    @tracker.mark_pending(:youtube, "PLabc", "ep-2026-03-02", %w[playlist])

    @tracker.remove("ep-2026-03-01")

    assert_equal({"ep-2026-03-02" => %w[playlist]}, @tracker.pending_steps(:youtube, "PLabc"))
  end

  def test_rename_prunes_an_empty_pending_group
    File.write(@path, YAML.dump("youtube" => {"PLabc" => {"ep-2026-03-01" => "vid1"}},
      "youtube_pending" => {"PLabc" => {}}))

    @tracker.rename("ep-2026-03-01", "ep-2026-03-05")

    refute YAML.safe_load_file(@path).key?("youtube_pending")
  end

  def test_remove_nonexistent_returns_false
    @tracker.record(:lingq, "12345", "ep-2026-03-01", 100)
    result = @tracker.remove("ep-9999-99-99")
    refute result
  end

  # --- tracked? ---

  def test_tracked_returns_true_for_existing
    @tracker.record(:lingq, "12345", "ep-2026-03-01", 100)
    assert @tracker.tracked?(:lingq, "12345", "ep-2026-03-01")
  end

  def test_tracked_returns_false_for_missing
    refute @tracker.tracked?(:lingq, "12345", "ep-2026-03-01")
  end

  def test_tracked_scoped_to_platform
    @tracker.record(:lingq, "12345", "ep-2026-03-01", 100)
    refute @tracker.tracked?(:youtube, "12345", "ep-2026-03-01")
  end

  # --- entries_for ---

  def test_entries_for_returns_group_entries
    @tracker.record(:lingq, "12345", "ep-2026-03-01", 100)
    @tracker.record(:lingq, "12345", "ep-2026-03-02", 200)

    entries = @tracker.entries_for(:lingq, "12345")
    assert_equal({ "ep-2026-03-01" => 100, "ep-2026-03-02" => 200 }, entries)
  end

  def test_entries_for_returns_empty_hash_when_missing
    assert_equal({}, @tracker.entries_for(:lingq, "nonexistent"))
  end

  # --- video_ids_for (YouTube convenience) ---

  def test_video_ids_for_returns_youtube_ids_for_basename
    @tracker.record(:youtube, "PLabc", "ep-2026-03-01", "vid123")
    @tracker.record(:youtube, "PLxyz", "ep-2026-03-01", "vid456")

    ids = @tracker.video_ids_for("ep-2026-03-01")
    assert_includes ids, "vid123"
    assert_includes ids, "vid456"
    assert_equal 2, ids.length
  end

  def test_video_ids_for_returns_empty_when_no_youtube
    @tracker.record(:lingq, "12345", "ep-2026-03-01", 100)
    assert_equal [], @tracker.video_ids_for("ep-2026-03-01")
  end

  # --- migration ---

  def test_migrate_from_lingq_uploads_yml
    old_path = File.join(@tmpdir, "lingq_uploads.yml")
    File.write(old_path, { "12345" => { "ep-2026-03-01" => 100 } }.to_yaml)

    tracker = UploadTracker.new(@path)
    data = tracker.load

    assert_equal 100, data["lingq"]["12345"]["ep-2026-03-01"]
    refute File.exist?(old_path), "Old file should be removed after migration"
    assert File.exist?(@path), "New file should exist after migration"
  end

  def test_no_migration_when_uploads_yml_exists
    old_path = File.join(@tmpdir, "lingq_uploads.yml")
    File.write(old_path, { "12345" => { "ep-old" => 999 } }.to_yaml)
    File.write(@path, { "lingq" => { "12345" => { "ep-new" => 100 } } }.to_yaml)

    tracker = UploadTracker.new(@path)
    data = tracker.load

    assert_equal 100, data["lingq"]["12345"]["ep-new"]
    refute data["lingq"]["12345"].key?("ep-old"), "Old data should not overwrite"
  end

  def test_no_migration_when_no_old_file
    tracker = UploadTracker.new(@path)
    data = tracker.load
    assert_equal({}, data)
  end
  # --- P37-5: ledger writes are serialized across processes ---

  def lock_path = "#{@path}.lock"

  def test_record_waits_while_another_process_holds_the_ledger_lock
    reader, writer = IO.pipe
    release_r, release_w = IO.pipe
    holder = fork do
      reader.close
      release_w.close
      File.open(lock_path, File::RDWR | File::CREAT, 0o644).flock(File::LOCK_EX)
      writer.write("1")
      writer.close
      release_r.read(1)
    end
    writer.close
    release_r.close
    reader.read(1)

    recorder = Thread.new { @tracker.record("youtube", "PL1", "ep-a", "vid-a") }
    sleep 0.3
    assert recorder.alive?, "record must wait for the ledger lock"
    refute File.exist?(@path), "nothing written while another writer holds the lock"

    release_w.write("1")
    release_w.close
    Process.wait(holder)
    holder = nil
    recorder.join(5)

    assert_equal({"youtube" => {"PL1" => {"ep-a" => "vid-a"}}}, YAML.safe_load_file(@path))
  ensure
    if holder
      Process.kill(:KILL, holder)
      Process.wait(holder)
    end
  end

  def test_concurrent_records_from_two_processes_keep_every_row
    pids = %w[a b].map do |tag|
      fork do
        tracker = UploadTracker.new(@path)
        25.times { |i| tracker.record("youtube", "PL1", "ep-#{tag}-#{i}", "vid-#{tag}-#{i}") }
        exit!(0)
      end
    end
    pids.each { Process.wait(it) }

    assert_equal 50, YAML.safe_load_file(@path)["youtube"]["PL1"].size
  end

  def test_locked_record_writes_the_same_ledger_bytes
    @tracker.record("lingq", "coll", "ep-1", 42)
    @tracker.mark_pending("youtube", "PL1", "ep-1", %w[captions])

    expected = {"lingq" => {"coll" => {"ep-1" => 42}},
                "youtube_pending" => {"PL1" => {"ep-1" => %w[captions]}}}.to_yaml
    assert_equal expected, File.read(@path)
  end
end
