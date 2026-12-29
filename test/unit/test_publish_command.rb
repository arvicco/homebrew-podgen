# frozen_string_literal: true

require_relative "../test_helper"
require "json"
require "yaml"
require "cli/publish_command"
require "regen_cache"
require "youtube_publisher"
require "youtube_uploader"

class TestPublishCommand < Minitest::Test
  def setup
    @tmpdir = Dir.mktmpdir("podgen_publish_test")
    @episodes_dir = File.join(@tmpdir, "episodes")
    FileUtils.mkdir_p(@episodes_dir)
    RegenCache.reset!
    YouTubePublisher.reset_playlist_cache!
  end

  def teardown
    FileUtils.rm_rf(@tmpdir)
    RegenCache.reset!
    YouTubePublisher.reset_playlist_cache!
  end

  # The following per-method behaviors used to live on PublishCommand and
  # are now in their dedicated classes; their tests moved with them:
  #   parse_transcript            → test_transcript_parser.rb
  #   scan_episodes               → test_episode_scanner.rb
  #   upload_tracker              → test_upload_tracker.rb
  #   reconcile_subtitles_if_needed → test_subtitle_reconciliation_runner.rb
  #                                  + test_youtube_publisher.rb integration
  #   retranscribe_for_timestamps → covered by the publisher tests' setup
  #   pick_timestamp_engine       → folded into the publishers (private)
  #   cleanup_cover               → covered by test_cover_resolver.rb
  #   rclone_available?           → covered by test_r2_publisher.rb

  # --- publish_to_youtube: playlist verification ---

  def test_publish_to_youtube_verifies_playlist_before_uploading
    create_mp3("ep-2026-01-15.mp3")
    File.write(File.join(@episodes_dir, "ep-2026-01-15_transcript.md"), "# Title\n\n## Transcript\n\nHello.")

    yt_config = { playlist: "PLbadplaylist", privacy: "unlisted", category: "27", tags: [] }
    cmd = build_command(youtube_config: yt_config)

    uploaded = []
    verified = []

    stub_uploader = Object.new
    stub_uploader.define_singleton_method(:authorize!) { nil }
    stub_uploader.define_singleton_method(:verify_playlist!) { |id| verified << id; raise "Playlist not found: #{id}" }
    stub_uploader.define_singleton_method(:upload_video) { |*args, **kw| uploaded << args; "vid_123" }
    stub_uploader.define_singleton_method(:upload_captions) { |*args, **kw| nil }
    stub_uploader.define_singleton_method(:add_to_playlist) { |*args| nil }

    cmd.define_singleton_method(:build_youtube_uploader) { stub_uploader }

    _, err = capture_io { code = cmd.send(:publish_to_youtube); assert_equal 1, code }

    assert_equal ["PLbadplaylist"], verified, "should have called verify_playlist!"
    assert_empty uploaded, "should NOT upload any videos when playlist verification fails"
    assert_includes err, "Playlist not found"
  end

  def test_publish_to_youtube_caps_uploads_at_max
    %w[ep-2026-01-15 ep-2026-01-16 ep-2026-01-17].each do |b|
      create_mp3("#{b}.mp3")
      File.write(File.join(@episodes_dir, "#{b}.mp4"), "x" * 100) # pre-existing video, skips cover lookup
      File.write(File.join(@episodes_dir, "#{b}_transcript.md"), "# Title\n\n## Transcript\n\nHello.")
    end

    yt_config = { privacy: "unlisted", category: "27", tags: [] }
    cmd = build_command(youtube_config: yt_config)
    cmd.instance_variable_get(:@options)[:max] = 1

    uploaded = []
    stub_uploader = Object.new
    stub_uploader.define_singleton_method(:authorize!) { nil }
    stub_uploader.define_singleton_method(:verify_playlist!) { |_| nil }
    stub_uploader.define_singleton_method(:upload_video) { |*args, **kw| uploaded << args.first; "vid_#{uploaded.length}" }
    stub_uploader.define_singleton_method(:upload_captions) { |*args, **kw| nil }
    stub_uploader.define_singleton_method(:add_to_playlist) { |*args| nil }

    cmd.define_singleton_method(:build_youtube_uploader) { stub_uploader }
    tmp_uploads = File.join(@tmpdir, "uploads.yml")
    cmd.define_singleton_method(:upload_tracker) { @ut ||= UploadTracker.new(tmp_uploads) }

    capture_io { cmd.send(:publish_to_youtube) }

    assert_equal 1, uploaded.length, "should upload at most --max episodes (got #{uploaded.length})"
  end

  def test_max_flag_parsed_from_cli
    cmd = PodgenCLI::PublishCommand.new(["testpod", "--youtube", "--max", "2"], {})
    assert_equal 2, cmd.instance_variable_get(:@options)[:max]
  end

  def test_max_delete_flag_parsed_from_cli
    cmd = PodgenCLI::PublishCommand.new(["testpod", "--max-delete", "400"], {})
    assert_equal 400, cmd.instance_variable_get(:@options)[:max_delete]
  end

  def test_publish_to_youtube_requires_youtube_uploader_before_building
    # Regression: build_youtube_uploader does YouTubeUploader.new — the
    # production code MUST require_relative "youtube_uploader" itself
    # before that call. We can't rely on `defined?(::YouTubeUploader)`
    # because other test files (test_youtube_uploader.rb) require it at
    # file-load time, so the constant is globally defined regardless.
    #
    # Instead: spy on require_relative via singleton-class prepend, record
    # call order, and assert the require precedes build_youtube_uploader.
    create_mp3("ep-2026-01-15.mp3")
    File.write(File.join(@episodes_dir, "ep-2026-01-15_transcript.md"), "# Title\n\n## Transcript\n\nHello.")
    File.write(File.join(@episodes_dir, "ep-2026-01-15.mp4"), "x" * 100)

    yt_config = { privacy: "unlisted", category: "27", tags: [] }
    cmd = build_command(youtube_config: yt_config)

    required = []
    spy = Module.new
    spy.send(:define_method, :require_relative) do |path|
      required << path
      super(path)
    end
    cmd.singleton_class.prepend(spy)

    build_called_at = nil
    cmd.define_singleton_method(:build_youtube_uploader) do
      build_called_at = required.length
      stub = Object.new
      stub.define_singleton_method(:authorize!) { nil }
      stub.define_singleton_method(:verify_playlist!) { |_| nil }
      stub.define_singleton_method(:upload_video) { |*_, **_| "vid_x" }
      stub.define_singleton_method(:upload_captions) { |*_, **_| nil }
      stub.define_singleton_method(:add_to_playlist) { |*_| nil }
      stub
    end

    capture_io { cmd.send(:publish_to_youtube) }

    refute_nil build_called_at, "build_youtube_uploader was never called"
    assert required[0...build_called_at].any? { |r| r.end_with?("youtube_uploader") },
      "publish_to_youtube must require_relative 'youtube_uploader' BEFORE calling build_youtube_uploader; " \
      "saw requires before build: #{required[0...build_called_at].inspect}"
  end

  # Q-77 (CRPR W1): a consent that cannot happen is exit 1, like a bad playlist.
  # Auth is lazy (first API call), so the refusal surfaces from verify_playlist!.
  def test_publish_to_youtube_returns_1_when_not_authorized
    create_mp3("ep-2026-01-15.mp3")
    File.write(File.join(@episodes_dir, "ep-2026-01-15_transcript.md"), "# Title\n\n## Transcript\n\nHello.")

    yt_config = { playlist: "PLx", privacy: "unlisted", category: "27", tags: [] }
    cmd = build_command(youtube_config: yt_config)

    uploaded = []
    stub_uploader = Object.new
    stub_uploader.define_singleton_method(:authorize!) { nil }
    stub_uploader.define_singleton_method(:verify_playlist!) { |_id| raise YouTubeUploader::NotInteractive, "no terminal" }
    stub_uploader.define_singleton_method(:upload_video) { |*args, **kw| uploaded << args; "vid_123" }
    cmd.define_singleton_method(:build_youtube_uploader) { stub_uploader }

    code = nil
    _, err = capture_io { code = cmd.send(:publish_to_youtube) }

    assert_equal 1, code
    assert_empty uploaded
    assert_includes err, "YouTube not authorized: no terminal"
  end

  def test_publish_to_youtube_returns_1_when_authorization_fails_before_any_upload
    create_mp3("ep-2026-01-15.mp3")
    File.write(File.join(@episodes_dir, "ep-2026-01-15_transcript.md"), "# Title\n\n## Transcript\n\nHello.")

    yt_config = { playlist: nil, privacy: "unlisted", category: "27", tags: [] }
    cmd = build_command(youtube_config: yt_config)

    uploaded = []
    stub_uploader = Object.new
    stub_uploader.define_singleton_method(:authorize!) { raise SocketError, "getaddrinfo: nodename nor servname provided" }
    stub_uploader.define_singleton_method(:upload_video) { |*args, **kw| uploaded << args; "vid_123" }
    cmd.define_singleton_method(:build_youtube_uploader) { stub_uploader }

    code = nil
    _, err = capture_io { code = cmd.send(:publish_to_youtube) }

    assert_equal 1, code # P7-4 (Q-80): nothing reached YouTube; the board must see it
    assert_empty uploaded
    assert_includes err, "YouTube authorization failed: SocketError"
  end

  def test_publish_to_youtube_returns_2_when_youtube_not_configured
    cmd = build_command(youtube_config: nil)
    code = nil
    capture_io { code = cmd.send(:publish_to_youtube) }
    assert_equal 2, code
  end

  def test_publish_to_youtube_skips_verification_when_no_playlist
    create_mp3("ep-2026-01-15.mp3")
    File.write(File.join(@episodes_dir, "ep-2026-01-15_transcript.md"), "# Title\n\n## Transcript\n\nHello.")

    yt_config = { privacy: "unlisted", category: "27", tags: [] }
    cmd = build_command(youtube_config: yt_config)

    verified = []

    stub_uploader = Object.new
    stub_uploader.define_singleton_method(:authorize!) { nil }
    stub_uploader.define_singleton_method(:verify_playlist!) { |id| verified << id }
    # Raise on upload to stop execution after we've confirmed verify was skipped
    stub_uploader.define_singleton_method(:upload_video) { |*args, **kw| raise "stop" }

    cmd.define_singleton_method(:build_youtube_uploader) { stub_uploader }

    capture_io { cmd.send(:publish_to_youtube) }

    assert_empty verified, "should NOT call verify_playlist! when no playlist configured"
  end

  # --- --date flag ---

  def test_date_flag_sets_episode_id
    cmd = PodgenCLI::PublishCommand.new(["testpod", "--date", "2026-03-10"], {})
    assert_equal "2026-03-10", cmd.instance_variable_get(:@episode_id)
  end

  # Q-132 (P18-3): the id is normalised through DateParser like every other
  # episode command, so a short form names one date, not a suffix.
  def test_positional_short_day_is_normalised_to_a_full_date
    cmd = PodgenCLI::PublishCommand.new(["testpod", "17"], {})
    assert_equal "#{Date.today.strftime("%Y-%m")}-17", cmd.instance_variable_get(:@episode_id)
  end

  def test_date_flag_keeps_the_slot_suffix
    cmd = PodgenCLI::PublishCommand.new(["testpod", "--date", "20260310b"], {})
    assert_equal "2026-03-10b", cmd.instance_variable_get(:@episode_id)
  end

  def test_full_basename_id_is_kept_for_exact_matching
    cmd = PodgenCLI::PublishCommand.new(["testpod", "testpod-2026-05-16a"], {})
    assert_equal "testpod-2026-05-16a", cmd.instance_variable_get(:@episode_id)
  end

  def test_basename_of_another_podcast_is_a_usage_error
    assert_raises(OptionParser::ParseError) { PodgenCLI::PublishCommand.new(["testpod", "otherpod-2026-05-16a"], {}) }
  end

  def test_publish_to_youtube_returns_1_when_explicit_id_matches_nothing
    assert_equal 1, youtube_code_for(errors: [{type: :no_match, message: "No episode found matching '2026-01-15'"}])
  end

  # Q-159 (13): with no podcast argument the missing-podcast usage line is
  # the error, not DateParser's "Invalid date" for an unprefixed basename.
  def test_date_basename_without_podcast_is_missing_podcast_usage
    cmd = PodgenCLI::PublishCommand.new(["--date", "testpod-2026-05-16a"], {})
    code = nil
    _out, err = capture_io { code = cmd.run }

    assert_equal 2, code
    assert_includes err, "Usage: podgen publish <podcast_name>"
    refute_includes err, "Invalid date"
  end

  def test_unparseable_episode_id_is_a_usage_error
    assert_raises(OptionParser::ParseError) { PodgenCLI::PublishCommand.new(["testpod", "--date", "soon"], {}) }
  end

  def test_date_flag_with_positional_date_is_rejected
    # Passing both is ambiguous — fail loud rather than silently dropping one.
    err = assert_raises(OptionParser::ParseError) do
      PodgenCLI::PublishCommand.new(["testpod", "2026-01-01", "--date", "2026-03-10"], {})
    end
    assert_includes err.message, "2026-01-01"
  end

  # find_text_file moved to EpisodeScanner — see test_episode_scanner.rb.

  # --- --all flag (R2 + LingQ + YouTube in one invocation) ---

  def test_all_dispatches_to_all_three_publishers
    invocations = run_with_all_stubs(@episodes_dir, options: { all: true })
    assert_equal [:r2, :lingq, :youtube], invocations.map { |i| i[:target] }
  end

  def test_all_threads_options_and_episode_id_to_each_target
    invocations = run_with_all_stubs(
      @episodes_dir,
      options: { all: true, force: true, dry_run: true },
      episode_id: "2026-05-15"
    )
    invocations.each do |i|
      assert_equal "2026-05-15", i[:kwargs][:episode_id], "#{i[:target]} missing episode_id"
      assert_equal true, i[:kwargs][:options][:force],    "#{i[:target]} missing force"
      assert_equal true, i[:kwargs][:options][:dry_run],  "#{i[:target]} missing dry_run"
    end
  end

  def test_all_skips_lingq_when_not_configured
    results = {
      r2:      mk_result(errors: []),
      lingq:   mk_result(errors: [{ type: :not_configured, message: "lingq off" }]),
      youtube: mk_result(errors: [])
    }
    invocations, out, _ = capture_all_run(@episodes_dir, options: { all: true }, results: results)
    assert_equal 3, invocations.length, "lingq stub still invoked even when unconfigured (skip is post-call)"
    assert_match(/LingQ: skipped/, out)
  end

  def test_all_skips_youtube_when_not_configured
    results = {
      r2:      mk_result(errors: []),
      lingq:   mk_result(errors: []),
      youtube: mk_result(errors: [{ type: :not_configured, message: "yt off" }])
    }
    _, out, _ = capture_all_run(@episodes_dir, options: { all: true }, results: results)
    assert_match(/YouTube: skipped/, out)
  end

  def test_all_returns_zero_when_every_target_succeeds_or_is_skipped
    results = {
      r2:      mk_result(errors: []),
      lingq:   mk_result(errors: [{ type: :not_configured, message: "lingq off" }]),
      youtube: mk_result(errors: [])
    }
    _, _, code = capture_all_run(@episodes_dir, options: { all: true }, results: results)
    assert_equal 0, code
  end

  def test_all_returns_worst_exit_code_among_real_failures
    # R2 succeeds, LingQ fails with rclone_failed-equivalent (exit 1),
    # YouTube fails with playlist_verification (exit 1). Worst = 1.
    results = {
      r2:      mk_result(errors: []),
      lingq:   mk_result(errors: [{ type: :upload_failed, message: "boom" }]),  # → exit 1: any error that is not "not configured" (Q-132)
      youtube: mk_result(errors: [{ type: :playlist_verification, message: "playlist not found" }])
    }
    _, _, code = capture_all_run(@episodes_dir, options: { all: true }, results: results)
    assert_equal 1, code
  end

  # Q-132 (P18-3): per-episode failures reach the exit code (launchd saw
  # success when every upload failed).
  def test_publish_to_youtube_returns_1_when_episode_uploads_fail
    %i[upload video rate_limit missing_cover publisher_crash].each do |type|
      code = youtube_code_for(errors: [{ type: type, base: "ep-2026-01-15", message: "boom" }])
      assert_equal 1, code, "error type #{type}"
    end
  end

  # Q-160 point 10: a wrong explicit id fails the R2 run like the others.
  # Q-152 point 1: so does an unreadable ledger behind the tweets.
  def test_publish_to_r2_returns_1_for_an_unmatched_episode_id
    %i[no_match publisher_crash].each do |type|
      code = nil
      with_publisher_stubs(results: { r2: mk_result(errors: [{ type: type, message: "boom" }]) }) do
        capture_io { code = build_command.send(:publish_to_r2) }
      end
      assert_equal 1, code, "error type #{type}"
    end
  end

  def test_publish_to_youtube_returns_0_without_errors
    assert_equal 0, youtube_code_for(errors: [])
  end

  def test_publish_to_lingq_returns_1_when_episode_uploads_fail
    %i[upload publisher_crash].each do |type|
      code = nil
      with_publisher_stubs(results: { lingq: mk_result(errors: [{ type: type, message: "boom" }]) }) do
        capture_io { code = build_command.send(:publish_to_lingq) }
      end
      assert_equal 1, code, "error type #{type}"
    end
  end

  def test_publish_to_lingq_unconfigured_alone_still_returns_2
    code = nil
    with_publisher_stubs(results: { lingq: mk_result(errors: [{ type: :not_configured, message: "off" }]) }) do
      capture_io { code = build_command.send(:publish_to_lingq) }
    end
    assert_equal 2, code
  end

  def test_all_continues_after_target_failure
    # R2 hard-fails (exit 2 — rclone missing). LingQ and YouTube must still run.
    results = {
      r2:      mk_result(errors: [{ type: :rclone_missing, message: "no rclone" }]),
      lingq:   mk_result(errors: []),
      youtube: mk_result(errors: [])
    }
    invocations, _, code = capture_all_run(@episodes_dir, options: { all: true }, results: results)
    assert_equal 3, invocations.length, "later targets must still run after R2 failure"
    assert_equal 2, code, "worst exit (R2 rclone_missing = 2) propagates"
  end

  def test_all_default_dispatch_unchanged_when_flag_absent
    # No flags → R2 only (matches pre-existing behavior).
    invocations = run_with_all_stubs(@episodes_dir, options: {})
    assert_equal [:r2], invocations.map { |i| i[:target] }
  end

  # --- regenerate_site / regenerate_rss: failure buckets (P7-3) ---

  def test_regenerate_site_failure_at_default_verbosity_warns_with_class
    cmd = build_command
    failing = Object.new
    failing.define_singleton_method(:generate) { raise IOError, "disk gone" }

    err = nil
    SiteGenerator.stub(:new, ->(**) { failing }) do
      _out, err = capture_io { cmd.send(:regenerate_site) }
    end

    assert_includes err, "Warning: site/feed regen failed: IOError: disk gone"
  end

  def test_regenerate_site_failure_when_quiet_still_warns
    cmd = build_command
    cmd.instance_variable_set(:@options, { verbosity: :quiet })
    failing = Object.new
    failing.define_singleton_method(:generate) { raise IOError, "disk gone" }

    err = nil
    SiteGenerator.stub(:new, ->(**) { failing }) do
      _out, err = capture_io { cmd.send(:regenerate_site) }
    end

    assert_includes err, "Warning: site/feed regen failed: IOError"
  end

  def test_regenerate_rss_failure_raises_fatal
    cmd = build_command
    cmd.instance_variable_set(:@podcast_name, "test")

    PodgenCLI::RssCommand.stub(:new, ->(*) { raise IOError, "feed write failed" }) do
      assert_raises(IOError) { cmd.send(:regenerate_rss) }
    end
  end

  # P36-6: publish's own regen writes missing SRTs before the feed.
  def test_regenerate_rss_writes_missing_srts_before_the_feed
    cmd = build_command
    cmd.instance_variable_set(:@podcast_name, "test")
    base = File.join(@episodes_dir, "test-2026-01-15")
    File.write("#{base}.mp3", "x")
    File.write("#{base}_timestamps.json",
      JSON.generate({ "version" => 1, "reconciled" => true, "segments" => [{ "start" => 0.0, "end" => 1.0, "text" => "Hi." }] }))
    seen_at_feed = nil
    fake_rss = Object.new
    fake_rss.define_singleton_method(:run) { seen_at_feed = File.exist?("#{base}.srt"); 0 }

    PodgenCLI::RssCommand.stub(:new, ->(*) { fake_rss }) do
      cmd.send(:regenerate_rss)
    end

    assert_equal true, seen_at_feed
  end

  # P37-9: a dry run writes no caption files.
  def test_regenerate_rss_on_a_dry_run_writes_no_srt
    cmd = build_command
    cmd.instance_variable_set(:@podcast_name, "test")
    cmd.instance_variable_set(:@options, { dry_run: true })
    base = File.join(@episodes_dir, "test-2026-01-15")
    File.write("#{base}.mp3", "x")
    File.write("#{base}_timestamps.json",
      JSON.generate({ "version" => 1, "reconciled" => true, "segments" => [{ "start" => 0.0, "end" => 1.0, "text" => "Hi." }] }))
    fake_rss = Object.new
    fake_rss.define_singleton_method(:run) { 0 }

    PodgenCLI::RssCommand.stub(:new, ->(*) { fake_rss }) do
      cmd.send(:regenerate_rss)
    end

    assert_empty Dir.glob("#{base}.srt*")
  end

  private

  StubPublishConfig = Struct.new(:episodes_dir, :name, :transcription_language,
    :target_language, :transcription_engines, :youtube_config_data, keyword_init: true) do
    def initialize(episodes_dir:, name: "test", transcription_language: nil,
                   target_language: nil, transcription_engines: %w[groq],
                   youtube_config_data: nil)
      super
    end

    def youtube_enabled?
      !youtube_config_data.nil?
    end

    def youtube_config
      youtube_config_data
    end
  end

  def create_mp3(name)
    File.write(File.join(@episodes_dir, name), "x" * 1000)
  end

  def write_transcript(content)
    path = File.join(@episodes_dir, "test_transcript.md")
    File.write(path, content)
    path
  end

  def build_command(transcription_language: nil, transcription_engines: %w[groq],
                    target_language: nil, episode_id: nil, youtube_config: nil)
    cmd = PodgenCLI::PublishCommand.allocate
    config = StubPublishConfig.new(
      episodes_dir: @episodes_dir,
      name: "test",
      transcription_language: transcription_language,
      target_language: target_language,
      transcription_engines: transcription_engines,
      youtube_config_data: youtube_config
    )
    cmd.instance_variable_set(:@config, config)
    cmd.instance_variable_set(:@options, {})
    cmd.instance_variable_set(:@episode_id, episode_id)
    cmd
  end

  def youtube_code_for(errors:)
    code = nil
    with_publisher_stubs(results: { youtube: mk_result(errors: errors) }) do
      cmd = build_command(youtube_config: { privacy: "unlisted", category: "27", tags: [] })
      cmd.define_singleton_method(:build_youtube_uploader) { Object.new }
      capture_io { code = cmd.send(:publish_to_youtube) }
    end
    code
  end

  # Builds a fake Result struct that quacks like each publisher's own.
  def mk_result(errors:)
    Struct.new(:errors).new(errors)
  end

  # Stubs `.new(...).run` on each publisher class to capture its kwargs and
  # return either the caller-provided result (per target) or a no-error one.
  # Yields the publisher block; restores stubs on return.
  def with_publisher_stubs(results: {})
    invocations = []

    stub_new = lambda do |target|
      lambda do |**kwargs|
        invocations << { target: target, kwargs: kwargs }
        fake_publisher = Object.new
        fake_publisher.define_singleton_method(:run) do
          results[target] || Struct.new(:errors).new([])
        end
        fake_publisher
      end
    end

    R2Publisher.stub(:new, stub_new.call(:r2)) do
      LingQPublisher.stub(:new, stub_new.call(:lingq)) do
        YouTubePublisher.stub(:new, stub_new.call(:youtube)) do
          yield invocations
        end
      end
    end
  end

  # Drives PublishCommand.run by setting up the command directly (skipping
  # require_podcast! / load_config! / RegenCache by stubbing them) and
  # routing through the publish dispatch with the given options.
  def run_with_all_stubs(episodes_dir, options:, episode_id: nil)
    invocations = nil
    with_publisher_stubs do |inv|
      invocations = inv
      cmd = build_command(youtube_config: { privacy: "unlisted", category: "27", tags: [] })
      cmd.instance_variable_set(:@options, options)
      cmd.instance_variable_set(:@episode_id, episode_id)
      capture_io { cmd.send(:dispatch_publish) }
    end
    invocations
  end

  # Like run_with_all_stubs but returns [invocations, stdout, exit_code].
  def capture_all_run(episodes_dir, options:, results:, episode_id: nil)
    invocations = nil
    code = nil
    out = nil
    with_publisher_stubs(results: results) do |inv|
      invocations = inv
      cmd = build_command(youtube_config: { privacy: "unlisted", category: "27", tags: [] })
      cmd.instance_variable_set(:@options, options)
      cmd.instance_variable_set(:@episode_id, episode_id)
      out, _ = capture_io { code = cmd.send(:dispatch_publish) }
    end
    [invocations, out, code]
  end
end
