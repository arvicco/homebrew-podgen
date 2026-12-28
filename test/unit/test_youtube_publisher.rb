# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../support/fakes"
require "youtube_publisher"
require "video_generator"
require "youtube_uploader"
require "regen_cache"
require "google/apis/errors"
require "transcription/engine_manager"
require "subtitle_reconciliation_runner"

class TestYouTubePublisher < Minitest::Test
  def setup
    @tmpdir = Dir.mktmpdir("podgen_yt_pub")
    @episodes_dir = File.join(@tmpdir, "episodes")
    FileUtils.mkdir_p(@episodes_dir)
    @uploads_path = File.join(@tmpdir, "uploads.yml")
    RegenCache.reset!
    YouTubePublisher.reset_playlist_cache!
  end

  def teardown
    FileUtils.rm_rf(@tmpdir)
    RegenCache.reset!
    YouTubePublisher.reset_playlist_cache!
  end

  def test_returns_zero_when_youtube_not_configured
    config = stub_config(youtube_enabled: false)
    publisher = build_publisher(config: config)

    result = nil
    capture_io { result = publisher.run }

    assert_equal 0, result.uploaded
    assert_equal 0, result.attempted
    refute result.rate_limited
    refute_empty result.errors
    assert_equal :not_configured, result.errors.first[:type]
  end

  def test_returns_empty_result_when_nothing_pending
    config = stub_config(youtube_enabled: true)
    publisher = build_publisher(config: config)

    result = nil
    capture_io { result = publisher.run }

    assert_equal 0, result.uploaded
    assert_equal 0, result.attempted
    refute result.rate_limited
    assert_empty result.errors
  end

  def test_uploads_pending_episodes_returns_count
    seed_ep("ep-2026-01-15")
    seed_ep("ep-2026-01-16")

    config = stub_config(youtube_enabled: true)
    uploader = stub_uploader { |b| b.upload_video_returns "vid_1" }
    publisher = build_publisher(config: config, uploader: uploader)

    result = nil
    capture_io { result = publisher.run }

    assert_equal 2, result.uploaded
    assert_equal 2, result.attempted
    refute result.rate_limited
    assert_empty result.errors
  end

  def test_max_caps_uploads
    %w[ep-2026-01-15 ep-2026-01-16 ep-2026-01-17].each { |b| seed_ep(b) }

    config = stub_config(youtube_enabled: true)
    uploader = stub_uploader
    publisher = build_publisher(config: config, uploader: uploader, options: { max: 1 })

    result = nil
    capture_io { result = publisher.run }

    assert_equal 1, result.uploaded
    assert_equal 1, uploader.uploads.length
  end

  def test_quota_exceeded_sets_rate_limited_and_breaks
    seed_ep("ep-2026-01-15")
    seed_ep("ep-2026-01-16")

    config = stub_config(youtube_enabled: true)
    uploader = stub_uploader do |b|
      b.upload_video_raises Google::Apis::ClientError.new("quotaExceeded: daily limit hit")
    end
    publisher = build_publisher(config: config, uploader: uploader)

    result = nil
    capture_io { result = publisher.run }

    assert result.rate_limited
    assert_equal 0, result.uploaded
    assert_equal 1, result.attempted, "should stop after first rate-limited attempt"
  end

  def test_upload_limit_exceeded_sets_rate_limited
    seed_ep("ep-2026-01-15")

    config = stub_config(youtube_enabled: true)
    uploader = stub_uploader do |b|
      b.upload_video_raises Google::Apis::ClientError.new("uploadLimitExceeded")
    end
    publisher = build_publisher(config: config, uploader: uploader)

    result = nil
    capture_io { result = publisher.run }

    assert result.rate_limited
  end

  def test_per_episode_failure_does_not_halt_batch
    seed_ep("ep-2026-01-15")
    seed_ep("ep-2026-01-16")

    config = stub_config(youtube_enabled: true)
    call = 0
    uploader = stub_uploader do |b|
      b.upload_video_with do |*_args, **_kw|
        call += 1
        raise StandardError, "transient" if call == 1
        "vid_#{call}"
      end
    end
    publisher = build_publisher(config: config, uploader: uploader)

    result = nil
    capture_io { result = publisher.run }

    assert_equal 1, result.uploaded
    assert_equal 2, result.attempted
    refute result.rate_limited
    assert_equal 1, result.errors.length
  end

  def test_playlist_verification_failure_returns_error_no_uploads
    seed_ep("ep-2026-01-15")

    config = stub_config(youtube_enabled: true, playlist: "PLbad")
    uploader = stub_uploader { |b| b.verify_playlist_raises "Playlist not found" }
    publisher = build_publisher(config: config, uploader: uploader)

    result = nil
    capture_io { result = publisher.run }

    assert_equal 0, result.uploaded
    refute_empty result.errors
    assert_equal :playlist_verification, result.errors.first[:type]
    assert_empty uploader.uploads
  end

  # Q-77 / I-9: a consent that cannot happen (no terminal) is fatal for the
  # run, typed so the batch can stop, and never retried per episode.

  def test_not_interactive_at_playlist_verification_returns_not_authorized
    seed_ep("ep-2026-01-15")

    config = stub_config(youtube_enabled: true, playlist: "PLx")
    uploader = stub_uploader { |b| b.verify_playlist_raises YouTubeUploader::NotInteractive.new("no terminal") }
    publisher = build_publisher(config: config, uploader: uploader)

    result = nil
    _out, err = capture_io { result = publisher.run }

    assert_equal 0, result.uploaded
    assert_equal :not_authorized, result.errors.first[:type]
    assert_equal "YouTubeUploader::NotInteractive", result.errors.first[:error_class]
    assert_empty uploader.uploads
    assert_match(/YouTube not authorized: no terminal/, err)
  end

  def test_upload_episode_types_not_interactive_from_playlist_verification
    seed_ep("ep-2026-01-15")

    config = stub_config(youtube_enabled: true, playlist: "PLx")
    uploader = stub_uploader { |b| b.verify_playlist_raises YouTubeUploader::NotInteractive.new("no terminal") }
    publisher = build_publisher(config: config, uploader: uploader)
    ep = { base_name: "ep-2026-01-15", mp3_path: File.join(@episodes_dir, "ep-2026-01-15.mp3"),
           transcript_path: File.join(@episodes_dir, "ep-2026-01-15_transcript.md") }

    result = nil
    capture_io { result = publisher.upload_episode(ep) }

    assert_equal :not_authorized, result.status
    assert_equal :not_authorized, result.error[:type]
    assert_kind_of YouTubeUploader::NotInteractive, result.exception
    assert_empty uploader.uploads
  end

  def test_not_interactive_during_upload_stops_the_loop_after_one_episode
    seed_ep("ep-2026-01-15")
    seed_ep("ep-2026-01-16")

    config = stub_config(youtube_enabled: true)
    uploader = stub_uploader { |b| b.upload_video_raises YouTubeUploader::NotInteractive.new("no terminal") }
    publisher = build_publisher(config: config, uploader: uploader)

    result = nil
    capture_io { result = publisher.run }

    assert_equal 1, uploader.uploads.length, "the second episode is not attempted"
    assert_equal 0, result.attempted, "a refused upload never reached YouTube"
    assert_equal 1, result.errors.length
    assert_equal :not_authorized, result.errors.first[:type]
    refute result.rate_limited
  end

  # Q-80: run authorizes before any per-episode work, so a refused consent
  # never costs a (possibly paid) retranscription or an mp4 build first.

  def test_run_without_playlist_not_interactive_authorize_prepares_nothing_and_returns_not_authorized
    seed_ep("ep-2026-01-15")

    config = stub_config(youtube_enabled: true)
    uploader = stub_uploader { |b| b.authorize_raises YouTubeUploader::NotInteractive.new("no terminal") }
    publisher = build_publisher(config: config, uploader: uploader)
    prepared = []
    publisher.define_singleton_method(:prepare_subtitles) { |ep, **_kw| prepared << ep[:base_name] }

    result = nil
    _out, err = capture_io { result = publisher.run }

    assert_empty prepared, "no subtitle work before authorization"
    assert_equal 0, result.attempted
    assert_equal 0, result.uploaded
    assert_equal [:not_authorized], result.errors.map { |e| e[:type] }
    assert_equal "YouTubeUploader::NotInteractive", result.errors.first[:error_class]
    assert_empty uploader.uploads
    assert_match(/YouTube not authorized: no terminal/, err)
  end

  def test_run_authorize_plain_error_keeps_its_message
    seed_ep("ep-2026-01-15")

    config = stub_config(youtube_enabled: true)
    uploader = stub_uploader { |b| b.authorize_raises RuntimeError.new("No authorization code provided") }
    publisher = build_publisher(config: config, uploader: uploader)

    result = nil
    _out, err = capture_io { result = publisher.run }

    # Only Signet errors are reduced to class names (their messages carry the
    # token-endpoint body); an ordinary error keeps its actionable message.
    assert_match(/YouTube authorization failed: RuntimeError: No authorization code provided/, err)
    assert_equal "RuntimeError: No authorization code provided", result.errors.first[:message]
  end

  def test_run_authorize_transport_failure_prepares_nothing_and_returns_typed_error
    seed_ep("ep-2026-01-15")

    config = stub_config(youtube_enabled: true)
    uploader = stub_uploader { |b| b.authorize_raises SocketError.new("getaddrinfo failed") }
    publisher = build_publisher(config: config, uploader: uploader)
    prepared = []
    publisher.define_singleton_method(:prepare_subtitles) { |ep, **_kw| prepared << ep[:base_name] }

    result = nil
    _out, err = capture_io { result = publisher.run }

    assert_empty prepared, "no subtitle work before authorization"
    assert_equal 0, result.attempted
    assert_equal [:authorization], result.errors.map { |e| e[:type] }
    assert_equal "SocketError", result.errors.first[:error_class]
    assert_empty uploader.uploads
    assert_match(/YouTube authorization failed: SocketError/, err)
  end

  # CRPR W1: googleauth's message for an exhausted retry is
  # "Unexpected error: #{cause.inspect}", which for a Google 5xx embeds the
  # response body. Only class names reach the log and the result.
  def test_run_authorize_remote_server_error_keeps_response_body_out_of_log_and_result
    seed_ep("ep-2026-01-15")
    error = begin
      raise Signet::RemoteServerError, "Remote server error.  Server message:\nSECRET-BODY-LINE"
    rescue => cause
      begin
        raise Google::Auth::AuthorizationError, "Unexpected error: #{cause.inspect}"
      rescue => wrapped
        wrapped
      end
    end
    uploader = stub_uploader { |b| b.authorize_raises error }
    publisher = build_publisher(config: stub_config(youtube_enabled: true), uploader: uploader)

    result = nil
    _out, err = capture_io { result = publisher.run }

    assert_includes err, "YouTube authorization failed: Google::Auth::AuthorizationError (cause Signet::RemoteServerError)"
    refute_includes err, "SECRET-BODY-LINE"
    refute_includes result.errors.inspect, "SECRET-BODY-LINE"
    assert_equal({type: :authorization, error_class: "Google::Auth::AuthorizationError",
                  cause_class: "Signet::RemoteServerError",
                  message: "Google::Auth::AuthorizationError (cause Signet::RemoteServerError)"}, result.errors.first)
  end

  # CRPR r2: the generate path authorizes lazily inside upload_episode, so
  # the same body-bearing refresh failure can arrive there.
  def test_upload_episode_authorization_error_keeps_response_body_out_of_log_and_error
    seed_ep("ep-2026-01-15")
    uploader = stub_uploader { |b| b.upload_video_raises body_bearing_auth_error }
    publisher = build_publisher(config: stub_config(youtube_enabled: true), uploader: uploader)

    result = nil
    _out, err = capture_io { result = publisher.upload_episode(episode_hash("ep-2026-01-15")) }

    assert_equal :failed, result.status
    assert_includes err, "✗ ep-2026-01-15 failed: Google::Auth::AuthorizationError (cause Signet::RemoteServerError)"
    refute_includes err, "SECRET-BODY-LINE"
    refute_includes result.error.inspect, "SECRET-BODY-LINE"
    assert_equal "Google::Auth::AuthorizationError (cause Signet::RemoteServerError)", result.error[:message]
  end

  def test_upload_episode_playlist_authorization_error_keeps_response_body_out_of_log_and_error
    seed_ep("ep-2026-01-15")
    uploader = stub_uploader { |b| b.verify_playlist_raises body_bearing_auth_error }
    publisher = build_publisher(config: stub_config(youtube_enabled: true, playlist: "PLx"), uploader: uploader)

    result = nil
    _out, err = capture_io { result = publisher.upload_episode(episode_hash("ep-2026-01-15")) }

    assert_equal :skipped, result.status
    refute_includes err, "SECRET-BODY-LINE"
    refute_includes result.error.inspect, "SECRET-BODY-LINE"
    assert_includes err, "playlist verification failed: Google::Auth::AuthorizationError (cause Signet::RemoteServerError)"
  end

  def test_upload_episode_other_error_message_still_logged_and_stored
    seed_ep("ep-2026-01-15")
    uploader = stub_uploader { |b| b.upload_video_raises RuntimeError.new("disk full") }
    publisher = build_publisher(config: stub_config(youtube_enabled: true), uploader: uploader)

    result = nil
    _out, err = capture_io { result = publisher.upload_episode(episode_hash("ep-2026-01-15")) }

    assert_includes err, "✗ ep-2026-01-15 failed: RuntimeError: disk full"
    assert_equal "disk full", result.error[:message]
  end

  def test_calls_regen_cache_so_block_runs_once_per_pod
    seed_ep("ep-2026-01-15")

    config = stub_config(youtube_enabled: true)
    regen_block_calls = 0
    publisher = build_publisher(config: config, uploader: stub_uploader)
    publisher.define_singleton_method(:regenerate!) { regen_block_calls += 1 }

    capture_io { publisher.run }
    capture_io { build_publisher(config: config, uploader: stub_uploader).tap { |p| p.define_singleton_method(:regenerate!) { regen_block_calls += 1 } }.run }

    assert_equal 1, regen_block_calls,
      "regen block should run once across multiple publisher instances for the same pod (in-process memo)"
  end

  def test_regen_runs_again_for_different_pod
    seed_ep("ep-2026-01-15")
    cfg_a = stub_config(youtube_enabled: true)
    cfg_b = stub_config(youtube_enabled: true)
    cfg_b.name = "other_pod"

    calls = []
    [cfg_a, cfg_b].each do |cfg|
      pub = build_publisher(config: cfg, uploader: stub_uploader)
      pub.define_singleton_method(:regenerate!) { calls << cfg.name }
      capture_io { pub.run }
    end

    assert_equal %w[test_pod other_pod], calls
  end

  def test_verify_playlist_cached_across_publisher_instances
    # Regression: round-robin creates a fresh YouTubePublisher per upload.
    # Without caching, verify_playlist! would hit YouTube's API N×M times
    # per tick (N pods × M pending eps per pod) instead of once per pod.
    seed_ep("ep-2026-01-15")

    config = stub_config(youtube_enabled: true, playlist: "PLcacheme")

    verify_calls = 0
    make_uploader = lambda do
      u = StubUploader.new
      u.singleton_class.send(:define_method, :verify_playlist!) { |_| verify_calls += 1 }
      u
    end

    3.times do
      publisher = build_publisher(config: config, uploader: make_uploader.call)
      capture_io { publisher.run }
    end

    assert_equal 1, verify_calls,
      "verify_playlist! should run once per (pod, playlist) per process, not once per publisher"
  end

  def test_verify_playlist_cache_segregated_by_pod
    seed_ep("ep-2026-01-15")
    cfg_a = stub_config(youtube_enabled: true, playlist: "PLshared")
    cfg_b = stub_config(youtube_enabled: true, playlist: "PLshared")
    cfg_b.name = "other_pod"

    verify_keys = []
    [cfg_a, cfg_b].each do |cfg|
      u = StubUploader.new
      u.singleton_class.send(:define_method, :verify_playlist!) { |id| verify_keys << "#{cfg.name}:#{id}" }
      # force: true bypasses the upload tracker so both runs reach verify_playlist
      capture_io { build_publisher(config: cfg, uploader: u, options: { force: true }).run }
    end

    assert_equal 2, verify_keys.length,
      "different pods sharing the same playlist id should each verify once"
  end

  def test_dry_run_skips_uploads
    seed_ep("ep-2026-01-15")

    config = stub_config(youtube_enabled: true)
    uploader = stub_uploader
    publisher = build_publisher(config: config, uploader: uploader, options: { dry_run: true })

    result = nil
    capture_io { result = publisher.run }

    assert_equal 0, result.uploaded
    assert_empty uploader.uploads
  end

  def test_records_in_upload_tracker
    seed_ep("ep-2026-01-15")

    config = stub_config(youtube_enabled: true)
    uploader = stub_uploader { |b| b.upload_video_returns "vid_xyz" }
    publisher = build_publisher(config: config, uploader: uploader)

    capture_io { publisher.run }

    require "yaml"
    assert File.exist?(@uploads_path), "should persist tracker to #{@uploads_path}"
    data = YAML.load_file(@uploads_path)
    assert data["youtube"]["default"]["ep-2026-01-15"]
  end

  # Q-144: a corrupt uploads.yml used to read as {} — every episode looked
  # untracked, upload_video ran, then the strict record raised: a duplicate
  # video live and untracked, repeated every tick.
  def test_run_corrupt_ledger_uploads_nothing_and_names_the_file
    ["[not: a: map", "- a\n- b\n"].each do |corrupt|
      File.write(@uploads_path, corrupt)
      seed_ep("ep-2026-01-15")
      config = stub_config(youtube_enabled: true)
      uploader = stub_uploader { |b| b.upload_video_returns "vid_dup" }
      publisher = build_publisher(config: config, uploader: uploader)

      result = nil
      _out, err = capture_io { result = publisher.run }

      assert_empty uploader.uploads, "no video may go up against an unreadable ledger (#{corrupt.inspect})"
      assert_includes err, "uploads ledger unreadable, uploading nothing"
      assert_includes err, @uploads_path
      assert_equal 0, result.uploaded
      assert_equal :publisher_crash, result.errors.first[:type]
      assert_equal corrupt, File.read(@uploads_path), "the corrupt ledger is never rewritten"
    end
  end

  # Regression: `publish --youtube --date X` used to upload every episode
  # because YouTubePublisher consumed its own scan_episodes which never
  # honored the date filter. Combined with --force, that re-uploaded the
  # entire back-catalog.
  def test_episode_id_filters_uploads_to_matching_episode
    seed_ep("ep-2026-01-14")
    seed_ep("ep-2026-01-15")
    seed_ep("ep-2026-01-16")

    config = stub_config(youtube_enabled: true)
    uploader = stub_uploader { |b| b.upload_video_returns "vid_x" }
    publisher = build_publisher(config: config, uploader: uploader, episode_id: "2026-01-15")

    result = nil
    capture_io { result = publisher.run }

    assert_equal 1, result.uploaded
    assert_equal 1, uploader.uploads.length
    assert_match(/ep-2026-01-15/, uploader.uploads.first[1][:title])
  end

  # Q-132 (P18-3): an explicit id that matches nothing is a failed run.
  def test_episode_id_matching_nothing_is_an_error
    seed_ep("ep-2026-01-14")
    config = stub_config(youtube_enabled: true)
    publisher = build_publisher(config: config, uploader: stub_uploader, episode_id: "2026-01-15")

    result = nil
    _out, err = capture_io { result = publisher.run }

    assert_equal [:no_match], result.errors.map { |e| e[:type] }
    assert_includes err, "No episode found matching '2026-01-15'"
  end

  def test_no_episode_id_and_no_episodes_is_no_error
    config = stub_config(youtube_enabled: true)
    publisher = build_publisher(config: config, uploader: stub_uploader)

    result = nil
    capture_io { result = publisher.run }

    assert_empty result.errors
  end

  def test_episode_id_with_force_does_not_pull_in_other_episodes
    seed_ep("ep-2026-01-14")
    seed_ep("ep-2026-01-15")
    seed_ep("ep-2026-01-16")

    # Pre-populate the tracker as if all three were already uploaded.
    require "yaml"
    File.write(@uploads_path, YAML.dump(
      "youtube" => { "default" => {
        "ep-2026-01-14" => "vid_a",
        "ep-2026-01-15" => "vid_b",
        "ep-2026-01-16" => "vid_c"
      } }
    ))

    config = stub_config(youtube_enabled: true)
    uploader = stub_uploader { |b| b.upload_video_returns "vid_new" }
    publisher = build_publisher(
      config: config, uploader: uploader,
      episode_id: "2026-01-15", options: { force: true, verbosity: :quiet }
    )

    result = nil
    capture_io { result = publisher.run }

    # --force ignores the tracker; --date narrows to one. Result: exactly 1 upload.
    assert_equal 1, result.uploaded
    assert_equal 1, uploader.uploads.length
    assert_match(/ep-2026-01-15/, uploader.uploads.first[1][:title])
  end

  # --- upload_episode: the one per-episode routine (P4-8) ---

  def test_upload_episode_checks_cover_before_preparing_subtitles
    base = "ep-2026-01-20"
    File.write(File.join(@episodes_dir, "#{base}.mp3"), "x" * 100)
    File.write(File.join(@episodes_dir, "#{base}_transcript.md"), "# T\n\n## Transcript\n\nHello.\n")
    config = stub_config(youtube_enabled: true)
    config.transcription_engines = %w[groq]
    uploader = stub_uploader
    publisher = build_publisher(config: config, uploader: uploader)

    result = nil
    Transcription::EngineManager.stub(:new, ->(**) { flunk "paid re-transcription ran for a skipped episode" }) do
      capture_io { result = publisher.upload_episode(ep_hash(base)) }
    end

    assert_equal :skipped, result.status
    refute result.attempted
    assert_equal({type: :missing_cover, base: base, message: "no cover image"}, result.error)
    assert_empty uploader.uploads
  end

  # P34-1: the re-transcription for subtitles keeps its engine's text and
  # model in the episode's engine record, beside the other engines.
  def test_upload_episode_retranscription_keeps_the_engine_record
    base = "ep-2026-01-15"
    seed_ep(base)
    config = stub_config(youtube_enabled: true)
    config.transcription_engines = %w[groq]
    record_path = File.join(@tmpdir, "engine_transcripts", "#{base}.json")
    FileUtils.mkdir_p(File.dirname(record_path))
    File.write(record_path, JSON.generate({"engines" => {"open" => {"model" => "m-o", "text" => "open"}}, "errors" => {}}))
    manager = Object.new
    manager.define_singleton_method(:transcribe) do |*, **|
      {text: "groq raw", cleaned: "clean", models: {"groq" => "model-g"},
       segments: [{start: 0.0, end: 1.0, text: "groq raw"}]}
    end

    skipped = Struct.new(:status, :message).new(:no_api_key, "")
    Transcription::EngineManager.stub(:new, ->(**) { manager }) do
      SubtitleReconciliationRunner.stub(:run, ->(**) { skipped }) do
        capture_io { build_publisher(config: config, uploader: stub_uploader).upload_episode(ep_hash(base)) }
      end
    end

    assert_equal({"engines" => {"open" => {"model" => "m-o", "text" => "open"},
                                "groq" => {"model" => "model-g", "text" => "groq raw"}}, "errors" => {}},
      JSON.parse(File.read(record_path)))
    assert File.exist?(File.join(@episodes_dir, "#{base}_timestamps.json"))
  end

  # P34-4: the re-transcription's cleanup sees the episode's title and description.
  def test_upload_episode_retranscription_hands_title_and_description_to_the_merge
    base = "ep-2026-01-15"
    seed_ep(base)
    config = stub_config(youtube_enabled: true)
    config.transcription_engines = %w[groq]
    passed = nil
    manager = Object.new
    manager.define_singleton_method(:transcribe) do |_path, captions: nil, context: nil|
      passed = context
      {text: "g", segments: [{start: 0.0, end: 1.0, text: "g"}]}
    end
    skipped = Struct.new(:status, :message).new(:no_api_key, "")

    Transcription::EngineManager.stub(:new, ->(**) { manager }) do
      SubtitleReconciliationRunner.stub(:run, ->(**) { skipped }) do
        capture_io do
          build_publisher(config: config, uploader: stub_uploader)
            .upload_episode(ep_hash(base), metadata: {title: "Hash Title", description: "Hash Desc"})
        end
      end
    end

    assert_equal({title: "Hash Title", description: "Hash Desc"}, passed)
  end

  def test_upload_episode_record_write_failure_still_writes_the_timestamps
    base = "ep-2026-01-15"
    seed_ep(base)
    config = stub_config(youtube_enabled: true)
    config.transcription_engines = %w[groq]
    manager = Object.new
    manager.define_singleton_method(:transcribe) do |*, **|
      {text: "groq raw", cleaned: "clean", models: {"groq" => "model-g"},
       segments: [{start: 0.0, end: 1.0, text: "groq raw"}]}
    end

    skipped = Struct.new(:status, :message).new(:no_api_key, "")
    _out, err = capture_io do
      Transcription::EngineManager.stub(:new, ->(**) { manager }) do
        Transcription::EngineTranscripts.stub(:write, ->(*, **) { raise Errno::EACCES, "record" }) do
          SubtitleReconciliationRunner.stub(:run, ->(**) { skipped }) do
            build_publisher(config: config, uploader: stub_uploader).upload_episode(ep_hash(base))
          end
        end
      end
    end

    assert File.exist?(File.join(@episodes_dir, "#{base}_timestamps.json"))
    assert_includes err, "engine transcript not kept"
  end

  def test_upload_episode_caller_metadata_wins_over_transcript_file
    seed_ep("ep-2026-01-15")
    uploader = stub_uploader
    publisher = build_publisher(config: stub_config(youtube_enabled: true), uploader: uploader)

    capture_io do
      publisher.upload_episode(ep_hash("ep-2026-01-15"),
        metadata: {title: "Hash Title", description: "Hash Desc"})
    end

    kw = uploader.uploads.first[1]
    assert_equal "Hash Title", kw[:title]
    assert_equal "Hash Desc", kw[:description]
  end

  def test_upload_episode_missing_caller_field_falls_back_to_transcript_file
    seed_ep("ep-2026-01-15")
    uploader = stub_uploader
    publisher = build_publisher(config: stub_config(youtube_enabled: true), uploader: uploader)

    capture_io do
      publisher.upload_episode(ep_hash("ep-2026-01-15"), metadata: {title: nil, description: "Hash Desc"})
    end

    assert_equal "Title ep-2026-01-15", uploader.uploads.first[1][:title]
    assert_equal "Hash Desc", uploader.uploads.first[1][:description]
  end

  def test_upload_episode_verifies_playlist_once_per_pod_and_playlist
    seed_ep("ep-2026-01-15")
    seed_ep("ep-2026-01-16")
    verified = 0
    uploader = stub_uploader
    uploader.define_singleton_method(:verify_playlist!) { |_id| verified += 1 }
    config = stub_config(youtube_enabled: true, playlist: "PLx")

    capture_io do
      build_publisher(config: config, uploader: uploader).upload_episode(ep_hash("ep-2026-01-15"))
      build_publisher(config: config, uploader: uploader).upload_episode(ep_hash("ep-2026-01-16"))
    end

    assert_equal 1, verified
    assert_equal 2, uploader.uploads.length
  end

  def test_upload_episode_authoritative_timestamps_skip_retranscription_and_reconcile
    base = "ep-2026-01-15"
    seed_ep(base)
    config = stub_config(youtube_enabled: true)
    config.transcription_engines = %w[groq]
    publisher = build_publisher(config: config, uploader: stub_uploader)

    result = nil
    Transcription::EngineManager.stub(:new, ->(**) { flunk "re-transcribed authoritative timestamps" }) do
      SubtitleReconciliationRunner.stub(:run, ->(**) { flunk "reconciled authoritative timestamps" }) do
        capture_io { result = publisher.upload_episode(ep_hash(base), timestamps_authoritative: true) }
      end
    end

    assert_equal :uploaded, result.status
    assert_equal "vid_default", result.video_id
  end

  def test_upload_episode_regenerates_mp4_older_than_audio
    base = "ep-2026-01-15"
    seed_ep(base)
    mp4 = File.join(@episodes_dir, "#{base}.mp4")
    File.utime(Time.now - 120, Time.now - 120, mp4)
    File.write(File.join(@episodes_dir, "#{base}_cover.jpg"), "jpg")
    generated = []
    gen = Object.new
    gen.define_singleton_method(:generate) { |_a, _i, out| (generated << out) && File.write(out, "new") && out }
    uploader = stub_uploader
    publisher = build_publisher(config: stub_config(youtube_enabled: true), uploader: uploader)

    out = nil
    result = nil
    VideoGenerator.stub(:new, ->(**) { gen }) do
      out, _ = capture_io { result = publisher.upload_episode(ep_hash(base)) }
    end

    assert_equal [mp4], generated
    assert_includes out, "video regenerated: mp4 older than audio"
    assert_equal :uploaded, result.status
  end

  # --- P14-1 (Q-116): batch truthfulness ---

  def test_captions_failure_marks_pending_and_next_run_retries_captions
    base = "ep-2026-01-15"
    seed_ep(base)
    File.write(File.join(@episodes_dir, "#{base}.srt"), "1\n00:00:00,000 --> 00:00:01,000\nHi.\n")
    config = stub_config(youtube_enabled: true)
    failing = stub_uploader do |b|
      b.upload_video_returns "vid_cap"
      b.upload_captions_with { |*| raise StandardError, "captions 500" }
    end

    first = nil
    capture_io { first = build_publisher(config: config, uploader: failing).run }

    tracker = UploadTracker.new(@uploads_path)
    assert_equal "vid_cap", tracker.entries_for(:youtube, "default")[base], "the live video stays tracked"
    assert_equal({base => %w[captions]}, tracker.pending_steps(:youtube, "default"))
    refute_empty first.errors

    healthy = stub_uploader
    second = nil
    capture_io { second = build_publisher(config: config, uploader: healthy).run }

    assert_equal [["vid_cap", File.join(@episodes_dir, "#{base}.srt")]], healthy.captions_calls
    assert_empty healthy.uploads, "a tracked video is never uploaded again"
    assert_equal({}, UploadTracker.new(@uploads_path).pending_steps(:youtube, "default"))
    assert_empty second.errors
  end

  # CRPR round 1 (P16-1): with nothing owed, finish_owed: false still prints
  # the (true) all-done line.
  def test_finish_owed_false_with_nothing_owed_reports_all_done
    base = "ep-2026-01-15"
    seed_ep(base)
    tracker = UploadTracker.new(@uploads_path)
    tracker.record(:youtube, "default", base, "vid_done")

    out, _err = capture_io { build_publisher(config: stub_config(youtube_enabled: true), uploader: stub_uploader, options: { finish_owed: false }).run }

    assert_includes out, "All episodes already uploaded to YouTube"
  end

  # Q-152 point 9: an owed video whose episode is no longer scanned (mp3
  # gone) is never finished here, so it does not suppress the all-done line.
  def test_finish_owed_false_owed_video_without_episode_reports_all_done
    base = "ep-2026-01-15"
    seed_ep(base)
    tracker = UploadTracker.new(@uploads_path)
    tracker.record(:youtube, "default", base, "vid_done")
    tracker.record(:youtube, "default", "ep-2026-01-10", "vid_gone")
    tracker.mark_pending(:youtube, "default", "ep-2026-01-10", %w[captions])

    out, _err = capture_io { build_publisher(config: stub_config(youtube_enabled: true), uploader: stub_uploader, options: { finish_owed: false }).run }

    assert_includes out, "All episodes already uploaded to YouTube"
  end

  # CRPR round 1 (P16-1): a 404 on the playlist step names the step; the
  # marker is cleared like a missing video.
  def test_finish_owed_playlist_404_names_the_step_and_clears_the_marker
    base = seed_owed("ep-2026-01-15", "vid_pl", %w[playlist], group: "PL1")
    gone = stub_uploader do |b|
      b.add_to_playlist_with { |*| raise Google::Apis::ClientError.new("notFound", status_code: 404) }
    end

    _out, err = capture_io { build_publisher(config: stub_config(youtube_enabled: true, playlist: "PL1"), uploader: gone).run }

    assert_equal({}, UploadTracker.new(@uploads_path).pending_steps(:youtube, "PL1"))
    assert_includes err, "#{base}: playlist step: video vid_pl or its target not found on YouTube"
  end

  def test_finish_owed_false_leaves_owed_steps_for_a_later_run
    base = "ep-2026-01-15"
    seed_ep(base)
    File.write(File.join(@episodes_dir, "#{base}.srt"), "1\n00:00:00,000 --> 00:00:01,000\nHi.\n")
    config = stub_config(youtube_enabled: true)
    tracker = UploadTracker.new(@uploads_path)
    tracker.record(:youtube, "default", base, "vid_cap")
    tracker.mark_pending(:youtube, "default", base, %w[captions])

    healthy = stub_uploader
    out, _err = capture_io { build_publisher(config: config, uploader: healthy, options: { finish_owed: false }).run }

    assert_empty healthy.captions_calls, "owed steps are skipped when the batch has already tried them this tick"
    refute_includes out, "already uploaded", "a skipped owed step is not reported as all done"
    assert_equal({base => %w[captions]}, UploadTracker.new(@uploads_path).pending_steps(:youtube, "default"))
  end

  # An owed step that can never succeed used to be retried every tick
  # forever: the video removed by hand (404), the srt deleted (ENOENT),
  # captions already on the video (409).
  def test_finish_owed_video_gone_404_clears_the_marker_and_logs_once
    base = seed_owed("ep-2026-01-15", "vid_gone", %w[captions])
    gone = stub_uploader do |b|
      b.upload_captions_with { |*| raise Google::Apis::ClientError.new("videoNotFound", status_code: 404) }
    end

    result = nil
    _out, err = capture_io { result = build_publisher(config: stub_config(youtube_enabled: true), uploader: gone).run }

    assert_equal({}, UploadTracker.new(@uploads_path).pending_steps(:youtube, "default"))
    assert_includes err, "#{base}: captions step: video vid_gone not found on YouTube"
    assert_empty result.errors
    refute_includes File.read(@uploads_path), "youtube_pending"

    again = stub_uploader
    capture_io { build_publisher(config: stub_config(youtube_enabled: true), uploader: again).run }
    assert_empty again.captions_calls, "a cleared step is not retried"
  end

  def test_finish_owed_srt_missing_drops_captions_and_finishes_playlist
    base = seed_owed("ep-2026-01-15", "vid_x", %w[captions playlist], group: "PLx")
    uploader = stub_uploader do |b|
      b.upload_captions_with { |_vid, path, **| raise Errno::ENOENT, path }
    end

    _out, err = capture_io { build_publisher(config: stub_config(youtube_enabled: true, playlist: "PLx"), uploader: uploader).run }

    assert_equal [%w[vid_x PLx]], uploader.playlist_calls, "the later owed step still runs"
    assert_equal({}, UploadTracker.new(@uploads_path).pending_steps(:youtube, "PLx"))
    assert_includes err, "#{base}: captions step dropped"
  end

  # P34-8: the uploads batch runs quiet; a finished owed step must still
  # leave a trace in its stderr log, as the dropped and failed ones do.
  def test_quiet_finished_owed_step_is_reported
    base = seed_owed("ep-2026-01-15", "vid_x", %w[captions playlist], group: "PLx")
    File.write(File.join(@episodes_dir, "#{base}.srt"), "1\n00:00:00,000 --> 00:00:01,000\nHi.\n")
    uploader = stub_uploader

    out, err = capture_io do
      build_publisher(config: stub_config(youtube_enabled: true, playlist: "PLx"), uploader: uploader,
        options: {verbosity: :quiet}).run
    end

    assert_equal({}, UploadTracker.new(@uploads_path).pending_steps(:youtube, "PLx"))
    assert_includes err, "  ✓ #{base}: owed steps finished (captions, playlist) → https://youtu.be/vid_x"
    refute_includes out, "✓"
  end

  def test_finish_owed_captions_conflict_409_clears_the_marker
    base = seed_owed("ep-2026-01-15", "vid_x", %w[captions])
    uploader = stub_uploader do |b|
      b.upload_captions_with { |*| raise Google::Apis::ClientError.new("captionExists", status_code: 409) }
    end

    _out, err = capture_io { build_publisher(config: stub_config(youtube_enabled: true), uploader: uploader).run }

    assert_equal({}, UploadTracker.new(@uploads_path).pending_steps(:youtube, "default"))
    assert_includes err, "#{base}: captions step dropped"
  end

  def test_finish_owed_transient_failure_keeps_the_marker
    base = seed_owed("ep-2026-01-15", "vid_x", %w[captions])
    uploader = stub_uploader do |b|
      b.upload_captions_with { |*| raise Google::Apis::ServerError.new("backendError", status_code: 500) }
    end

    result = nil
    capture_io { result = build_publisher(config: stub_config(youtube_enabled: true), uploader: uploader).run }

    assert_equal({base => %w[captions]}, UploadTracker.new(@uploads_path).pending_steps(:youtube, "default"))
    refute_empty result.errors
  end

  def test_playlist_failure_marks_pending_and_retry_runs_before_new_uploads
    seed_ep("ep-2026-01-15")
    config = stub_config(youtube_enabled: true, playlist: "PLx")
    failing = stub_uploader do |b|
      b.upload_video_returns "vid_old"
      b.add_to_playlist_with { |*| raise StandardError, "playlist 500" }
    end
    capture_io { build_publisher(config: config, uploader: failing).run }
    assert_equal({"ep-2026-01-15" => %w[playlist]}, UploadTracker.new(@uploads_path).pending_steps(:youtube, "PLx"))

    seed_ep("ep-2026-01-16")
    healthy = stub_uploader { |b| b.upload_video_returns "vid_new" }
    order = []
    healthy.add_to_playlist_with { |vid, _pl| order << vid }
    capture_io { build_publisher(config: config, uploader: healthy).run }

    assert_equal %w[vid_old vid_new], order, "pending steps run before any new upload"
    assert_equal 1, healthy.uploads.length
    assert_equal({}, UploadTracker.new(@uploads_path).pending_steps(:youtube, "PLx"))
  end

  def test_rate_limit_error_sets_rate_limited_and_stops_the_loop
    seed_ep("ep-2026-01-15")
    seed_ep("ep-2026-01-16")
    config = stub_config(youtube_enabled: true)
    uploader = stub_uploader { |b| b.upload_video_raises Google::Apis::RateLimitError.new("Rate limit exceeded") }

    result = nil
    capture_io { result = build_publisher(config: config, uploader: uploader).run }

    assert result.rate_limited
    assert_equal 1, uploader.uploads.length, "the batch stops at the first rate limit"
    assert_equal :rate_limit, result.errors.first[:type]
  end

  def test_retranscription_failure_line_reaches_the_logger
    base = "ep-2026-01-15"
    seed_ep(base)
    config = stub_config(youtube_enabled: true)
    config.transcription_engines = %w[groq]
    logger = LineLogger.new
    publisher = YouTubePublisher.new(config: config, uploader: stub_uploader, tracker_path: @uploads_path, logger: logger)

    _, err = capture_io do
      Transcription::EngineManager.stub(:new, ->(**) { raise "engine down" }) do
        publisher.upload_episode(ep_hash(base))
      end
    end

    assert(logger.lines.any? { |l| l.include?("uploading without subtitles") }, logger.lines.inspect)
    refute_includes err, "uploading without subtitles"
  end

  # The board keys "uploaded without captions" on a line printed only once
  # the video is up; a failed upload prints none.
  def test_upload_episode_without_srt_says_uploaded_without_captions_only_after_upload
    base = "ep-2026-01-15"
    seed_ep(base)
    config = stub_config(youtube_enabled: true)
    config.transcription_engines = %w[groq]
    failing = stub_uploader { |b| b.upload_video_raises RuntimeError.new("upload broke") }
    ok = stub_uploader { |b| b.upload_video_returns "vid_nocap" }

    _, failed_err = capture_io do
      Transcription::EngineManager.stub(:new, ->(**) { raise "engine down" }) do
        YouTubePublisher.new(config: config, uploader: failing, tracker_path: @uploads_path).upload_episode(ep_hash(base))
      end
    end
    _, ok_err = capture_io do
      Transcription::EngineManager.stub(:new, ->(**) { raise "engine down" }) do
        YouTubePublisher.new(config: config, uploader: ok, tracker_path: @uploads_path).upload_episode(ep_hash(base))
      end
    end

    refute_includes failed_err, "uploaded without captions"
    assert_includes ok_err, "#{base}: uploaded without captions"
  end

  def test_reconciliation_failure_line_reaches_the_logger
    base = "ep-2026-01-15"
    seed_ep(base)
    File.write(File.join(@episodes_dir, "#{base}_timestamps.json"),
      JSON.generate({"version" => 1, "engine" => "groq", "intro_duration" => 0.0, "segments" => []}))
    config = stub_config(youtube_enabled: true)
    logger = LineLogger.new
    publisher = YouTubePublisher.new(config: config, uploader: stub_uploader, tracker_path: @uploads_path, logger: logger)
    failed = Struct.new(:status, :message).new(:failed, "bad reply")

    _, err = capture_io do
      SubtitleReconciliationRunner.stub(:run, ->(**) { failed }) { publisher.upload_episode(ep_hash(base)) }
    end

    assert(logger.lines.any? { |l| l.include?("subtitle reconciliation failed") }, logger.lines.inspect)
    refute_includes err, "subtitle reconciliation failed"
  end

  # P37-5: the ledger write after a live upload fails (here: the file is
  # corrupted while the video goes up). The video id is reported as an
  # untracked upload and no further episode goes up in this run.
  def test_record_failure_after_upload_reports_untracked_video_id
    seed_ep("ep-2026-01-15")
    seed_ep("ep-2026-01-16")
    ledger = @uploads_path
    uploader = stub_uploader do |u|
      u.upload_video_with do |*, **|
        File.write(ledger, "- not a hash\n")
        "vid_live"
      end
    end

    result = nil
    _out, err = capture_io { result = build_publisher(config: stub_config(youtube_enabled: true), uploader: uploader).run }

    assert_equal 1, uploader.uploads.length, "no further upload after an untracked one"
    assert_equal 1, result.errors.length
    error = result.errors.first
    assert_equal :untracked_upload, error[:type]
    assert_equal "vid_live", error[:video_id]
    assert_equal "ep-2026-01-15", error[:base]
    assert_includes error[:message], "vid_live"
    assert_includes err, "vid_live"
  end

  def test_upload_episode_record_failure_returns_untracked_upload_with_the_id
    seed_ep("ep-2026-01-15")
    ledger = @uploads_path
    uploader = stub_uploader do |u|
      u.upload_video_with do |*, **|
        File.write(ledger, "- not a hash\n")
        "vid_live"
      end
    end

    result = nil
    capture_io { result = build_publisher(config: stub_config(youtube_enabled: true), uploader: uploader).upload_episode(ep_hash("ep-2026-01-15")) }

    assert_equal :untracked_upload, result.status
    assert_equal "vid_live", result.video_id
    assert_kind_of UploadTracker::UntrackedUpload, result.exception
    assert_equal "vid_live", result.exception.upload_id
    assert_includes result.exception.message, "vid_live"
  end

  private

  def ep_hash(base)
    {base_name: base, mp3_path: File.join(@episodes_dir, "#{base}.mp3"),
     transcript_path: File.join(@episodes_dir, "#{base}_transcript.md")}
  end

  StubYouTubeConfig = Struct.new(:episodes_dir, :name, :transcription_language,
    :target_language, :transcription_engines, :_yt, :base_url,
    keyword_init: true) do
    def initialize(episodes_dir:, name: "test_pod", transcription_language: nil,
                   target_language: nil, transcription_engines: [],
                   _yt: nil, base_url: nil)
      super
    end

    def youtube_enabled? = !_yt.nil?
    def youtube_config = _yt
    def language_for_episode(_) = transcription_language || "en"
    def primary_language = transcription_language || "en"
    def site_episode_url(_) = nil
    def uploads_yml_path = nil
  end

  def stub_config(youtube_enabled:, playlist: nil)
    yt = youtube_enabled ? { playlist: playlist, privacy: "unlisted", category: "27", tags: [] } : nil
    StubYouTubeConfig.new(
      episodes_dir: @episodes_dir,
      name: "test_pod",
      transcription_language: "en",
      _yt: yt
    )
  end

  def episode_hash(base)
    { base_name: base, mp3_path: File.join(@episodes_dir, "#{base}.mp3"),
      transcript_path: File.join(@episodes_dir, "#{base}_transcript.md") }
  end

  # googleauth's exhausted-retry shape: the 5xx body rides in the message.
  def body_bearing_auth_error
    raise Signet::RemoteServerError, "Remote server error.  Server message:\nSECRET-BODY-LINE"
  rescue => cause
    begin
      raise Google::Auth::AuthorizationError, "Unexpected error: #{cause.inspect}"
    rescue => wrapped
      wrapped
    end
  end

  def seed_ep(base)
    File.write(File.join(@episodes_dir, "#{base}.mp3"), "x" * 100)
    File.write(File.join(@episodes_dir, "#{base}.mp4"), "x" * 100) # skip video gen
    File.write(File.join(@episodes_dir, "#{base}_transcript.md"), "# Title #{base}\n\n## Transcript\n\nHello.\n")
  end

  def build_publisher(config:, uploader: nil, options: {}, episode_id: nil)
    YouTubePublisher.new(
      config: config,
      options: options,
      uploader: uploader,
      tracker_path: @uploads_path,
      episode_id: episode_id
    )
  end

  def seed_owed(base, video_id, steps, group: "default")
    seed_ep(base)
    File.write(File.join(@episodes_dir, "#{base}.srt"), "1\n00:00:00,000 --> 00:00:01,000\nHi.\n")
    tracker = UploadTracker.new(@uploads_path)
    tracker.record(:youtube, group, base, video_id)
    tracker.mark_pending(:youtube, group, base, steps)
    base
  end

  def stub_uploader
    u = StubUploader.new
    yield(u) if block_given?
    u
  end

  class StubUploader
    attr_reader :uploads, :playlist_calls

    def initialize
      @uploads = []
      @playlist_calls = []
      @upload_video_block = ->(*_a, **_kw) { "vid_default" }
      @verify_block = ->(_id) {}
    end

    def upload_video_returns(id)
      @upload_video_block = ->(*_a, **_kw) { id }
    end

    def upload_video_raises(err)
      @upload_video_block = ->(*_a, **_kw) { raise err }
    end

    def upload_video_with(&blk)
      @upload_video_block = blk
    end

    def verify_playlist_raises(msg)
      @verify_block = ->(id) { raise msg }
    end

    def authorize_raises(err)
      @authorize_block = -> { raise err }
    end

    def authorize! = @authorize_block&.call
    def verify_playlist!(id) = @verify_block.call(id)
    def upload_video(*args, **kw)
      @uploads << [args, kw]
      @upload_video_block.call(*args, **kw)
    end
    def captions_calls = (@captions_calls ||= [])

    def upload_captions_with(&blk)
      @captions_block = blk
    end

    def add_to_playlist_with(&blk)
      @playlist_block = blk
    end

    def upload_captions(*args, **kw)
      captions_calls << args
      @captions_block&.call(*args, **kw)
      nil
    end

    def add_to_playlist(*args)
      @playlist_calls << args
      @playlist_block&.call(*args)
      nil
    end
  end
end
