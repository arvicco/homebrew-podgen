# frozen_string_literal: true

require_relative "../test_helper"
require "yaml"
require "cli/scrap_command"

class TestScrapCommand < Minitest::Test
  def setup
    @tmpdir = Dir.mktmpdir("podgen_scrap_test")
    @episodes_dir = File.join(@tmpdir, "episodes")
    FileUtils.mkdir_p(@episodes_dir)
  end

  def teardown
    FileUtils.rm_rf(@tmpdir)
  end

  # --- resolve_by_id ---

  def test_resolve_by_id_parses_date_only
    File.write(File.join(@episodes_dir, "test-2026-03-15.mp3"), "x")

    cmd = build_command_with_id("2026-03-15")
    base, date, idx = cmd.send(:resolve_by_id, @episodes_dir)

    assert_equal "test-2026-03-15", base
    assert_equal "2026-03-15", date
    assert_equal 0, idx
  end

  def test_resolve_by_id_parses_date_with_suffix
    File.write(File.join(@episodes_dir, "test-2026-03-15b.mp3"), "x")

    cmd = build_command_with_id("2026-03-15b")
    base, date, idx = cmd.send(:resolve_by_id, @episodes_dir)

    assert_equal "test-2026-03-15b", base
    assert_equal "2026-03-15", date
    assert_equal 2, idx # "" is 0, "a" is 1, "b" is 2
  end

  def test_resolve_by_id_does_not_match_longer_suffix
    # test-2026-03-15a.mp3 exists but we're looking for test-2026-03-15
    File.write(File.join(@episodes_dir, "test-2026-03-15a.mp3"), "x")

    cmd = build_command_with_id("2026-03-15")
    result = cmd.send(:resolve_by_id, @episodes_dir)
    assert_nil result
  end

  def test_resolve_by_id_returns_nil_for_invalid_format
    cmd = build_command_with_id("not-a-date")
    result = cmd.send(:resolve_by_id, @episodes_dir)
    assert_nil result
  end

  def test_resolve_by_id_returns_nil_when_no_files_match
    cmd = build_command_with_id("2026-03-15")
    result = cmd.send(:resolve_by_id, @episodes_dir)
    assert_nil result
  end

  # Deleting covers every dash tail (P4-9, CRPR round 1): a lone variant
  # file still resolves the episode, configured language or not.
  def test_resolve_by_id_any_dash_tail_counts_as_this_episode
    File.write(File.join(@episodes_dir, "test-2026-03-15-ai.mp3"), "x")

    cmd = build_command_with_id("2026-03-15")
    assert_equal "test-2026-03-15", cmd.send(:resolve_by_id, @episodes_dir).first
  end

  # --- run: files removed ---

  # A language commented out of the config (README documents this) must not
  # leave its -it files behind when the episode is scrapped.
  def test_run_removes_variant_files_of_unconfigured_language
    ENV["PODGEN_ROOT"] = @tmpdir
    pod_dir = File.join(@tmpdir, "podcasts", "scrappod")
    FileUtils.mkdir_p(pod_dir)
    File.write(File.join(pod_dir, "guidelines.md"), "## Podcast\n- name: scrappod\n- language:\n  - en\n  - es\n")
    require "podcast_config"
    episodes_dir = PodcastConfig.new("scrappod").episodes_dir
    FileUtils.mkdir_p(episodes_dir)
    files = %w[scrappod-2026-03-15.mp3 scrappod-2026-03-15-es.mp3 scrappod-2026-03-15-it.mp3 scrappod-2026-03-15-it_script.md]
    files.each { |f| File.write(File.join(episodes_dir, f), "x") }

    $stdin = StringIO.new("y\n")
    code = nil
    capture_io { code = PodgenCLI::ScrapCommand.new(["scrappod", "2026-03-15"], {}).run }

    assert_equal 0, code
    assert_equal [], Dir.children(episodes_dir).sort
  ensure
    $stdin = STDIN
    ENV.delete("PODGEN_ROOT")
  end

  # Q-109: after a backfill the newest file and the last-appended row diverge;
  # `scrap <pod>` must remove the row of the episode whose files it deletes.
  def test_run_latest_after_backfill_removes_row_of_deleted_episode
    ENV["PODGEN_ROOT"] = @tmpdir
    pod_dir = File.join(@tmpdir, "podcasts", "scrappod")
    FileUtils.mkdir_p(pod_dir)
    File.write(File.join(pod_dir, "guidelines.md"), "## Podcast\n- name: scrappod\n")
    require "podcast_config"
    config = PodcastConfig.new("scrappod")
    FileUtils.mkdir_p(config.episodes_dir)
    %w[scrappod-2026-03-15.mp3 scrappod-2026-03-10.mp3].each { |f| File.write(File.join(config.episodes_dir, f), "x") }
    File.write(config.history_path, [
      { "date" => "2026-03-15", "title" => "D2", "basename" => "scrappod-2026-03-15" },
      { "date" => "2026-03-10", "title" => "D1", "basename" => "scrappod-2026-03-10" }
    ].to_yaml)

    $stdin = StringIO.new("y\n")
    code = nil
    capture_io { code = PodgenCLI::ScrapCommand.new(["scrappod"], {}).run }

    assert_equal 0, code
    assert_equal ["scrappod-2026-03-10.mp3"], Dir.children(config.episodes_dir)
    assert_equal ["D1"], YAML.load_file(config.history_path).map { |e| e["title"] }
  ensure
    $stdin = STDIN
    ENV.delete("PODGEN_ROOT")
  end

  # P28-8: everything derived from the episode goes with it, and what
  # scrap cannot remove is named.
  def scrap_fixture
    ENV["PODGEN_ROOT"] = @tmpdir
    pod_dir = File.join(@tmpdir, "podcasts", "scrappod")
    FileUtils.mkdir_p(pod_dir)
    File.write(File.join(pod_dir, "guidelines.md"), "## Podcast\n- name: scrappod\n")
    require "podcast_config"
    config = PodcastConfig.new("scrappod")
    FileUtils.mkdir_p(config.episodes_dir)
    %w[scrappod-2026-03-15.mp3 scrappod-2026-03-10.mp3].each { |f| File.write(File.join(config.episodes_dir, f), "x") }
    File.write(config.history_path, [
      {"date" => "2026-03-10", "title" => "D1", "basename" => "scrappod-2026-03-10"},
      {"date" => "2026-03-15", "title" => "D2", "basename" => "scrappod-2026-03-15"}
    ].to_yaml)
    [config, File.dirname(config.episodes_dir)]
  end

  # Runs scrap of 2026-03-15 with the site regeneration recorded, not performed.
  def run_scrap(answer: "y\n", options: {})
    cmd = PodgenCLI::ScrapCommand.new(["scrappod", "2026-03-15"], options)
    regenerated = []
    cmd.define_singleton_method(:regenerate_site) { |config| regenerated << config.name }
    $stdin = StringIO.new(answer)
    code = nil
    out, = capture_io { code = cmd.run }
    [code, out, regenerated]
  ensure
    $stdin = STDIN
  end

  def test_run_removes_the_outro_tail_of_the_episode
    _config, root = scrap_fixture
    FileUtils.mkdir_p(File.join(root, "tails"))
    %w[scrappod-2026-03-15_tail.mp3 scrappod-2026-03-10_tail.mp3 scrappod-2026-03-15a_tail.mp3].each do |f|
      File.write(File.join(root, "tails", f), "x")
    end

    code, out, = run_scrap

    assert_equal 0, code
    assert_equal %w[scrappod-2026-03-10_tail.mp3 scrappod-2026-03-15a_tail.mp3], Dir.children(File.join(root, "tails")).sort
    assert_includes out, "tails/scrappod-2026-03-15_tail.mp3"
  ensure
    ENV.delete("PODGEN_ROOT")
  end

  def test_run_regenerates_the_site_when_the_show_has_one
    _config, root = scrap_fixture
    FileUtils.mkdir_p(File.join(root, "site"))

    code, out, regenerated = run_scrap

    assert_equal 0, code
    assert_equal ["scrappod"], regenerated
    assert_includes out, "Site regenerated without it"
  ensure
    ENV.delete("PODGEN_ROOT")
  end

  # The feed on disk keeps the scrapped guid: that is what keeps the slot
  # taken until the next sync (see test_podcast_config, P17-1).
  def test_run_never_rewrites_the_feed_on_disk
    _config, root = scrap_fixture
    feed = File.join(root, "feed.xml")
    File.write(feed, "<rss><guid>scrappod-2026-03-15.mp3</guid></rss>")

    _code, _out, regenerated = run_scrap

    assert_empty regenerated, "a feed alone triggers no regeneration"
    assert_equal "<rss><guid>scrappod-2026-03-15.mp3</guid></rss>", File.read(feed)
  ensure
    ENV.delete("PODGEN_ROOT")
  end

  def test_run_show_without_a_site_regenerates_nothing
    scrap_fixture

    _code, _out, regenerated = run_scrap

    assert_empty regenerated
  ensure
    ENV.delete("PODGEN_ROOT")
  end

  # P29-6: --exclude on a show without source URLs says why nothing is excluded.
  def test_run_exclude_on_a_news_pod_says_nothing_is_excluded
    scrap_fixture
    cmd = PodgenCLI::ScrapCommand.new(["scrappod", "2026-03-15", "--exclude"], {dry_run: true})
    out, = capture_io { cmd.run }

    assert_includes out, "--exclude: nothing excluded (only a language pipeline episode with a recorded source URL can be)"
  ensure
    ENV.delete("PODGEN_ROOT")
  end

  # P29-7: the vocabulary cache no longer names the scrapped episode.
  def test_run_clears_the_scrapped_episodes_first_seen_labels
    _config, root = scrap_fixture
    cache = File.join(root, "vocab_cache.yml")
    File.write(cache, {"gatto" => {"translations" => {"English" => "cat"}, "first_seen" => "scrappod-2026-03-15"},
                       "cane" => {"translations" => {"English" => "dog"}, "first_seen" => "scrappod-2026-03-10"}}.to_yaml)

    _code, dry, = run_scrap(options: {dry_run: true})
    assert_includes dry, "[dry-run] Would clear 1 first_seen label(s) in vocab_cache.yml."
    assert_equal "scrappod-2026-03-15", YAML.load_file(cache)["gatto"]["first_seen"]

    _code, out, = run_scrap

    data = YAML.load_file(cache)
    assert_nil data["gatto"]["first_seen"]
    assert_equal "scrappod-2026-03-10", data["cane"]["first_seen"]
    assert_includes out, "Vocabulary cache: 1 first_seen label(s) cleared."
  ensure
    ENV.delete("PODGEN_ROOT")
  end

  def test_run_dry_run_counts_the_outro_tail_like_the_real_run
    _config, root = scrap_fixture
    FileUtils.mkdir_p(File.join(root, "tails"))
    File.write(File.join(root, "tails", "scrappod-2026-03-15_tail.mp3"), "x")

    _code, dry, = run_scrap(options: {dry_run: true})
    _code, real, = run_scrap(answer: "y\n")

    assert_equal real[/Scrapped (\d+) file/, 1], dry[/Would remove (\d+) file/, 1]
  ensure
    ENV.delete("PODGEN_ROOT")
  end

  def test_run_aborted_or_dry_run_regenerates_nothing_and_says_what_it_would_do
    _config, root = scrap_fixture
    FileUtils.mkdir_p(File.join(root, "site"))

    _code, _out, regenerated = run_scrap(answer: "n\n")
    assert_empty regenerated

    _code, out, regenerated = run_scrap(options: {dry_run: true})
    assert_empty regenerated
    assert_includes out, "[dry-run] Would regenerate the site."
  ensure
    ENV.delete("PODGEN_ROOT")
  end

  def test_run_names_the_uploaded_copies_that_stay_online
    _config, root = scrap_fixture
    File.write(File.join(root, "uploads.yml"), {
      "youtube" => {"default" => {"scrappod-2026-03-15" => "vid15", "scrappod-2026-03-10" => "vid10"}},
      "lingq" => {"777" => {"scrappod-2026-03-15" => 4615}},
      "youtube_pending" => {"default" => {"scrappod-2026-03-15" => ["captions"]}}
    }.to_yaml)

    _code, dry, = run_scrap(options: {dry_run: true})
    code, out, = run_scrap

    [dry, out].each do |text|
      assert_includes text, "Uploaded copies stay online"
      assert_includes text, "youtube (default): vid15"
      assert_includes text, "lingq (777): 4615"
      refute_includes text, "vid10"
      refute_includes text, "youtube_pending"
    end
    assert_equal 0, code
    assert_equal({"youtube" => {"default" => {"scrappod-2026-03-10" => "vid10"}}}, YAML.load_file(File.join(root, "uploads.yml")))
  ensure
    ENV.delete("PODGEN_ROOT")
  end

  def test_run_keeps_the_listening_archive_pair_and_says_so
    _config, root = scrap_fixture
    FileUtils.mkdir_p(File.join(root, "archive"))
    pair = %w[scrappod-2026-03-15.source.mp3 scrappod-2026-03-15.trim.yml]
    pair.each { |f| File.write(File.join(root, "archive", f), "x") }

    code, out, = run_scrap

    assert_equal 0, code
    assert_equal pair, Dir.children(File.join(root, "archive")).sort
    assert_includes out, "Kept (the cut record of this source): archive/scrappod-2026-03-15.source.mp3, archive/scrappod-2026-03-15.trim.yml"
  ensure
    ENV.delete("PODGEN_ROOT")
  end

  # P35-4: the engine record goes with the episode (a later episode on the
  # freed base name must not inherit it), listed with the files removed.
  def test_run_removes_the_engine_record_and_lists_it
    _config, root = scrap_fixture
    dir = File.join(root, "engine_transcripts")
    FileUtils.mkdir_p(dir)
    %w[scrappod-2026-03-15.json scrappod-2026-03-10.json].each { File.write(File.join(dir, it), "{}") }

    code, out, = run_scrap(options: {dry_run: true})
    assert_equal 0, code
    assert_includes out, "  engine_transcripts/scrappod-2026-03-15.json"
    assert_includes out, "[dry-run] Would remove 2 file(s)"

    code, out, = run_scrap

    assert_equal 0, code
    assert_equal ["scrappod-2026-03-10.json"], Dir.children(dir)
    assert_includes out, "  engine_transcripts/scrappod-2026-03-15.json"
    refute_includes out, "Kept (each engine"
    assert_includes out, "Scrapped 2 file(s)"
  ensure
    ENV.delete("PODGEN_ROOT")
  end

  # CRPR: a corrupt uploads.yml fails the scrap before any file or row is removed.
  def test_run_corrupt_uploads_file_fails_before_deleting_anything
    ENV["PODGEN_ROOT"] = @tmpdir
    pod_dir = File.join(@tmpdir, "podcasts", "scrappod")
    FileUtils.mkdir_p(pod_dir)
    File.write(File.join(pod_dir, "guidelines.md"), "## Podcast\n- name: scrappod\n")
    require "podcast_config"
    config = PodcastConfig.new("scrappod")
    FileUtils.mkdir_p(config.episodes_dir)
    File.write(File.join(config.episodes_dir, "scrappod-2026-03-15.mp3"), "x")
    File.write(config.history_path, [{ "date" => "2026-03-15", "title" => "D1", "basename" => "scrappod-2026-03-15" }].to_yaml)
    File.write(File.join(File.dirname(config.episodes_dir), "uploads.yml"), "- not a hash\n")

    $stdin = StringIO.new("y\n")
    capture_io do
      assert_raises(RuntimeError) { PodgenCLI::ScrapCommand.new(["scrappod", "2026-03-15"], {}).run }
    end

    assert_equal ["scrappod-2026-03-15.mp3"], Dir.children(config.episodes_dir)
    assert_equal ["D1"], YAML.load_file(config.history_path).map { |e| e["title"] }
  ensure
    $stdin = STDIN
    ENV.delete("PODGEN_ROOT")
  end

  # Q-140 (P19-4): a dry run reports the corrupt uploads.yml the real run
  # stops on (the same RuntimeError), and writes nothing — no legacy
  # migration, no deletion.
  def test_run_dry_run_corrupt_uploads_file_raises_like_the_real_run
    ENV["PODGEN_ROOT"] = @tmpdir
    pod_dir = File.join(@tmpdir, "podcasts", "scrappod")
    FileUtils.mkdir_p(pod_dir)
    File.write(File.join(pod_dir, "guidelines.md"), "## Podcast\n- name: scrappod\n")
    require "podcast_config"
    config = PodcastConfig.new("scrappod")
    FileUtils.mkdir_p(config.episodes_dir)
    File.write(File.join(config.episodes_dir, "scrappod-2026-03-15.mp3"), "x")
    uploads_path = File.join(File.dirname(config.episodes_dir), "uploads.yml")
    File.write(uploads_path, "- not a hash\n")

    real = nil
    dry = nil
    $stdin = StringIO.new("y\n")
    capture_io { real = assert_raises(RuntimeError) { PodgenCLI::ScrapCommand.new(["scrappod", "2026-03-15"], {}).run } }
    out, _ = capture_io do
      dry = assert_raises(RuntimeError) { PodgenCLI::ScrapCommand.new(["scrappod", "2026-03-15"], {dry_run: true}).run }
    end

    assert_equal real.message, dry.message
    assert_includes dry.message, "uploads.yml"
    refute_includes out, "[dry-run] Would remove"
    assert_equal ["scrappod-2026-03-15.mp3"], Dir.children(config.episodes_dir)
    assert_equal "- not a hash\n", File.read(uploads_path)
  ensure
    $stdin = STDIN
    ENV.delete("PODGEN_ROOT")
  end

  # Q-140 (P19-4): the dry-run preflight reads uploads.yml without the
  # legacy migration, which writes uploads.yml and deletes lingq_uploads.yml.
  def test_run_dry_run_does_not_migrate_legacy_uploads_file
    ENV["PODGEN_ROOT"] = @tmpdir
    pod_dir = File.join(@tmpdir, "podcasts", "scrappod")
    FileUtils.mkdir_p(pod_dir)
    File.write(File.join(pod_dir, "guidelines.md"), "## Podcast\n- name: scrappod\n")
    require "podcast_config"
    config = PodcastConfig.new("scrappod")
    FileUtils.mkdir_p(config.episodes_dir)
    File.write(File.join(config.episodes_dir, "scrappod-2026-03-15.mp3"), "x")
    output_dir = File.dirname(config.episodes_dir)
    File.write(File.join(output_dir, "lingq_uploads.yml"), { "123" => { "scrappod-2026-03-15" => 1 } }.to_yaml)

    code = nil
    capture_io { code = PodgenCLI::ScrapCommand.new(["scrappod", "2026-03-15"], {dry_run: true}).run }

    assert_equal 0, code
    assert File.exist?(File.join(output_dir, "lingq_uploads.yml"))
    refute File.exist?(File.join(output_dir, "uploads.yml"))
  ensure
    ENV.delete("PODGEN_ROOT")
  end

  # Q-140 (P19-4): a corrupt excluded_urls.yml is reported by the dry run of
  # a language scrap that would exclude, as the real run reports it.
  def test_run_dry_run_corrupt_excluded_urls_raises_like_the_real_run
    ENV["PODGEN_ROOT"] = @tmpdir
    pod_dir = File.join(@tmpdir, "podcasts", "scrappod")
    FileUtils.mkdir_p(pod_dir)
    File.write(File.join(pod_dir, "guidelines.md"), "## Podcast\n- name: scrappod\n- type: language\n")
    require "podcast_config"
    config = PodcastConfig.new("scrappod")
    FileUtils.mkdir_p(config.episodes_dir)
    File.write(File.join(config.episodes_dir, "scrappod-2026-03-15.mp3"), "x")
    File.write(config.history_path, [{ "date" => "2026-03-15", "title" => "D1", "basename" => "scrappod-2026-03-15",
                                       "urls" => ["https://a.example/ep.mp3"] }].to_yaml)
    File.write(config.excluded_urls_path, "not: a list\n")

    dry = nil
    capture_io do
      dry = assert_raises(RuntimeError) { PodgenCLI::ScrapCommand.new(["scrappod", "2026-03-15", "--exclude"], {dry_run: true}).run }
    end

    assert_includes dry.message, File.basename(config.excluded_urls_path)
    assert_equal ["scrappod-2026-03-15.mp3"], Dir.children(config.episodes_dir)
  ensure
    ENV.delete("PODGEN_ROOT")
  end

  # --- find_history_entry ---

  def test_find_history_entry_by_basename
    entries = [
      { "date" => "2026-03-01", "title" => "First", "basename" => "pod-2026-03-01" },
      { "date" => "2026-03-01", "title" => "Second", "basename" => "pod-2026-03-01a" }
    ]
    cmd = build_command(stub_config)

    assert_equal "First", cmd.send(:find_history_entry, entries, "pod-2026-03-01")["title"]
    assert_equal "Second", cmd.send(:find_history_entry, entries, "pod-2026-03-01a")["title"]
    assert_nil cmd.send(:find_history_entry, entries, "pod-2026-03-99")
  end

  def test_find_history_entry_by_date_fallback
    entries = [
      { "date" => "2026-03-01", "title" => "First" },
      { "date" => "2026-03-01", "title" => "Second" },
      { "date" => "2026-03-02", "title" => "Third" }
    ]
    cmd = build_command(stub_config)

    assert_equal "First", cmd.send(:find_history_entry_by_date, entries, "2026-03-01", 0)["title"]
    assert_equal "Second", cmd.send(:find_history_entry_by_date, entries, "2026-03-01", 1)["title"]
    assert_equal "Third", cmd.send(:find_history_entry_by_date, entries, "2026-03-02", 0)["title"]
    assert_nil cmd.send(:find_history_entry_by_date, entries, "2026-03-05", 0)
  end

  def test_find_history_entry_by_date_explicit_basename_resolves_letter_via_history_mapping
    entries = [
      { "date" => "2026-03-01", "title" => "First", "basename" => "pod-2026-03-01" },
      { "date" => "2026-03-01", "title" => "Third", "basename" => "pod-2026-03-01b" }
    ]
    cmd = build_command(stub_config)

    assert_nil cmd.send(:find_history_entry_by_date, entries, "2026-03-01", 1)
    assert_equal "Third", cmd.send(:find_history_entry_by_date, entries, "2026-03-01", 2)["title"]
  end

  # --- remove_upload_tracking ---

  def test_remove_upload_tracking_deletes_entry
    tracking = { "lingq" => { "123" => { "ep-a" => 1, "ep-b" => 2 } } }
    tracking_path = File.join(@tmpdir, "uploads.yml")
    File.write(tracking_path, tracking.to_yaml)

    config = stub_config
    cmd = build_command(config)
    cmd.send(:remove_upload_tracking, config, "ep-a")

    data = YAML.load_file(tracking_path)
    refute data["lingq"]["123"].key?("ep-a")
    assert_equal 2, data["lingq"]["123"]["ep-b"]
  end

  def test_remove_upload_tracking_preserves_other_collections
    tracking = {
      "lingq" => { "123" => { "ep-a" => 1 }, "456" => { "ep-x" => 10 } }
    }
    tracking_path = File.join(@tmpdir, "uploads.yml")
    File.write(tracking_path, tracking.to_yaml)

    config = stub_config
    cmd = build_command(config)
    cmd.send(:remove_upload_tracking, config, "ep-a")

    data = YAML.load_file(tracking_path)
    assert_equal 10, data["lingq"]["456"]["ep-x"]
  end

  def test_remove_upload_tracking_missing_file_no_error
    config = stub_config
    cmd = build_command(config)
    # Should not raise
    cmd.send(:remove_upload_tracking, config, "ep-a")
  end

  def test_remove_upload_tracking_no_matching_entry_no_rewrite
    tracking = { "lingq" => { "123" => { "ep-other" => 1 } } }
    tracking_path = File.join(@tmpdir, "uploads.yml")
    File.write(tracking_path, tracking.to_yaml)
    original_mtime = File.mtime(tracking_path)

    config = stub_config
    cmd = build_command(config)
    sleep 0.01
    cmd.send(:remove_upload_tracking, config, "ep-missing")

    # File should not be rewritten since no entry was removed
    assert_equal original_mtime, File.mtime(tracking_path)
  end

  # Q-108: a non-Hash uploads.yml is corruption — the write path names the
  # file and leaves its bytes alone.
  def test_remove_upload_tracking_non_hash_file_raises_and_leaves_bytes_unchanged
    path = File.join(@tmpdir, "uploads.yml")
    File.write(path, "just a string")

    config = stub_config
    cmd = build_command(config)
    err = assert_raises(RuntimeError) { cmd.send(:remove_upload_tracking, config, "ep-a") }
    assert_includes err.message, path
    assert_equal "just a string", File.read(path)
  end

  def test_remove_upload_tracking_removes_from_all_platforms
    tracking = {
      "lingq" => { "123" => { "ep-a" => 1 } },
      "youtube" => { "PLabc" => { "ep-a" => "vid123" } }
    }
    tracking_path = File.join(@tmpdir, "uploads.yml")
    File.write(tracking_path, tracking.to_yaml)

    config = stub_config
    cmd = build_command(config)
    cmd.send(:remove_upload_tracking, config, "ep-a")

    # Q-152 point 6: groups and platforms the removal empties go too.
    assert_equal({}, YAML.load_file(tracking_path))
  end

  # --- resolve_from_path ---

  def test_resolve_from_path_mp3
    cmd = PodgenCLI::ScrapCommand.allocate
    name, id = cmd.send(:resolve_from_path, "/output/lahko_noc/episodes/lahko_noc-2026-02-23.mp3")

    assert_equal "lahko_noc", name
    assert_equal "2026-02-23", id
  end

  def test_resolve_from_path_mp3_with_suffix
    cmd = PodgenCLI::ScrapCommand.allocate
    name, id = cmd.send(:resolve_from_path, "/output/lahko_noc/episodes/lahko_noc-2026-02-23b.mp3")

    assert_equal "lahko_noc", name
    assert_equal "2026-02-23b", id
  end

  def test_resolve_from_path_transcript_md
    cmd = PodgenCLI::ScrapCommand.allocate
    name, id = cmd.send(:resolve_from_path, "/output/lahko_noc/episodes/lahko_noc-2026-02-23_transcript.md")

    assert_equal "lahko_noc", name
    assert_equal "2026-02-23", id
  end

  def test_resolve_from_path_script_html
    cmd = PodgenCLI::ScrapCommand.allocate
    name, id = cmd.send(:resolve_from_path, "/output/fulgur_news/episodes/fulgur_news-2026-03-15a_script.html")

    assert_equal "fulgur_news", name
    assert_equal "2026-03-15a", id
  end

  def test_resolve_from_path_language_suffix
    cmd = PodgenCLI::ScrapCommand.allocate
    name, id = cmd.send(:resolve_from_path, "/output/ruby_world/episodes/ruby_world-2026-01-10-es.mp3")

    assert_equal "ruby_world", name
    assert_equal "2026-01-10", id
  end

  def test_resolve_from_path_returns_nil_for_unrecognized
    cmd = PodgenCLI::ScrapCommand.allocate
    result = cmd.send(:resolve_from_path, "/some/random/file.txt")

    assert_nil result
  end

  def test_initialize_accepts_file_path
    path = File.join(@episodes_dir, "test-2026-03-15.mp3")
    File.write(path, "x")

    cmd = PodgenCLI::ScrapCommand.new([path], {})

    assert_equal "test", cmd.instance_variable_get(:@podcast_name)
    assert_equal "2026-03-15", cmd.normalized_episode_id
  end

  def test_initialize_accepts_file_path_with_suffix
    path = File.join(@episodes_dir, "test-2026-03-15b_transcript.md")
    File.write(path, "text")

    cmd = PodgenCLI::ScrapCommand.new([path], {})

    assert_equal "test", cmd.instance_variable_get(:@podcast_name)
    assert_equal "2026-03-15b", cmd.normalized_episode_id
  end

  def test_initialize_accepts_positional_date
    cmd = PodgenCLI::ScrapCommand.new(["mypod", "2026-03-15"], {})
    assert_equal "mypod", cmd.instance_variable_get(:@podcast_name)
    assert_equal "2026-03-15", cmd.normalized_episode_id
  end

  def test_initialize_accepts_positional_date_short_form
    cmd = PodgenCLI::ScrapCommand.new(["mypod", "0315b"], {})
    today = Date.today
    assert_equal "#{today.year}-03-15b", cmd.normalized_episode_id
  end

  def test_initialize_accepts_date_flag
    cmd = PodgenCLI::ScrapCommand.new(["mypod", "--date", "2026-03-15"], {})
    assert_equal "2026-03-15", cmd.normalized_episode_id
  end

  def test_initialize_rejects_date_flag_and_positional_together
    assert_raises(OptionParser::ParseError) do
      PodgenCLI::ScrapCommand.new(["mypod", "2026-03-15", "--date", "2026-03-16"], {})
    end
  end

  private

  StubScrapConfig = Struct.new(:episodes_dir, keyword_init: true)

  def stub_config
    StubScrapConfig.new(episodes_dir: @episodes_dir)
  end

  def build_command(config)
    cmd = PodgenCLI::ScrapCommand.allocate
    cmd.instance_variable_set(:@podcast_name, "test")
    cmd.instance_variable_set(:@episode_id, nil)
    cmd
  end

  def build_command_with_id(episode_id)
    cmd = PodgenCLI::ScrapCommand.allocate
    cmd.instance_variable_set(:@podcast_name, "test")
    cmd.instance_variable_set(:@episode_id, episode_id)
    cmd
  end
end
