# frozen_string_literal: true

require_relative "../test_helper"
require "cli"
require "cli/uploads_command"
require "r2_publisher"
require "lingq_publisher"
require "youtube_publisher"
require "upload_tracker"
require "production_run"

class TestUploadsCommand < Minitest::Test
  R2Result = R2Publisher::Result
  LQResult = LingQPublisher::Result
  YTResult = YouTubePublisher::Result

  def setup
    @tmpdir = Dir.mktmpdir("podgen_uploads_cmd")
    ENV["PODGEN_ROOT"] = @tmpdir
  end

  def teardown
    ENV.delete("PODGEN_ROOT")
    FileUtils.rm_rf(@tmpdir)
  end

  # ── publisher crash fallbacks ──

  def test_run_lingq_for_crash_records_error_class_like_youtube
    cmd = stub_cmd(["pod_a"])
    result = nil
    PodcastConfig.stub(:new, ->(_) { raise Errno::ENOENT, "guidelines.md" }) do
      capture_io { result = cmd.send(:run_lingq_for, "pod_a") }
    end

    assert_equal [{type: :publisher_crash, error_class: "Errno::ENOENT", message: "No such file or directory - guidelines.md"}],
      result.errors
  end

  # ── a missing ledger with evidence of past uploads ──

  # .mp4/.srt files are written before a first upload too (and by regen),
  # so they do not prove a lost ledger: the R2 file sync (which never reads
  # it) still runs; only the ledger-reading steps that could post again —
  # YouTube, LingQ, tweets — are skipped, and the tick fails.
  def test_batch_missing_ledger_and_past_videos_syncs_r2_only
    episodes_dir = File.join(@tmpdir, "output", "pod_a", "episodes")
    FileUtils.mkdir_p(episodes_dir)
    FileUtils.touch(File.join(episodes_dir, "pod_a-2026-01-16.mp4"))
    FileUtils.touch(File.join(episodes_dir, "pod_a-2026-01-16.srt"))
    calls = []
    cmd = stub_cmd(["pod_a"])
    cmd.define_singleton_method(:run_r2_for) { |pod, **opts|
      calls << [:r2, pod, opts]
      R2Result.new(synced: true, tweets_posted: 0, errors: [])
    }
    cmd.define_singleton_method(:run_lingq_for) { |pod|
      calls << [:lingq, pod]
      LQResult.new(uploaded: 0, attempted: 0, errors: [])
    }
    cmd.define_singleton_method(:pending_count_for) { |_| 1 }
    cmd.define_singleton_method(:run_yt_for) { |pod, max:, **|
      calls << [:yt, pod]
      YTResult.new(uploaded: 1, attempted: 1, rate_limited: false, errors: [])
    }

    out = err = nil
    PodcastConfig.stub(:new, ->(_) { Struct.new(:episodes_dir).new(episodes_dir) }) do
      out, err = capture_io { @code = cmd.run }
    end

    assert_equal [[:r2, "pod_a", { tweets: false }]], calls, "R2 file sync only: no tweets, LingQ or YouTube"
    assert_includes err, "uploads ledger missing for pod_a — YouTube, LingQ and tweets skipped (R2 file sync only)"
    assert_includes err, File.join(@tmpdir, "output", "pod_a", "uploads.yml")
    assert_includes err, "podgen publish pod_a --youtube"
    assert_includes out, "pod_a: ledger"
    assert_equal 1, @code
  end

  def test_batch_runs_pod_with_missing_ledger_and_no_past_uploads
    episodes_dir = File.join(@tmpdir, "output", "pod_a", "episodes")
    FileUtils.mkdir_p(episodes_dir)
    FileUtils.touch(File.join(episodes_dir, "pod_a-2026-01-16.mp3"))
    cmd = wire_cmd(["pod_a"], r2: ok_r2_result, lingq: nil, yt: ok_yt_result)

    PodcastConfig.stub(:new, ->(_) { Struct.new(:episodes_dir).new(episodes_dir) }) do
      capture_io { @code = cmd.run }
    end

    assert_equal 0, @code, "a new show's first batch uploads as before"
  end

  # ── parsing ──

  def test_parses_comma_separated_pods
    cmd = stub_cmd(["pod_a,pod_b"])
    assert_equal %w[pod_a pod_b], cmd.send(:parse_pods, cmd.instance_variable_get(:@pods_arg))
  end

  def test_default_mode_is_priority
    cmd = stub_cmd(["pod_a"])
    assert_equal :priority, cmd.instance_variable_get(:@mode)
  end

  def test_round_robin_flag
    cmd = stub_cmd(["--mode", "round-robin", "pod_a"])
    assert_equal :round_robin, cmd.instance_variable_get(:@mode)
  end

  def test_max_flag_parsed
    cmd = stub_cmd(["--max", "5", "pod_a"])
    assert_equal 5, cmd.instance_variable_get(:@max)
  end

  def test_rejects_empty_pods
    cmd = stub_cmd([])
    capture_io { @code = cmd.run }
    assert_equal 2, @code
  end

  def test_single_pod_works
    cmd = wire_cmd(["pod_a"], r2: ok_r2_result, lingq: nil, yt: ok_yt_result)
    capture_io { @code = cmd.run }
    assert_equal 0, @code
  end

  # ── R2 failure hard-skips pod from later phases ──

  def test_r2_failure_skips_lingq_and_yt_for_that_pod
    yt_invocations = []
    ok = ok_r2_result
    bad = fail_r2_result
    yt_ok = ok_yt_result
    cmd = stub_cmd(["pod_a,pod_b"])
    cmd.define_singleton_method(:run_r2_for) { |pod| pod == "pod_a" ? bad : ok }
    cmd.define_singleton_method(:run_lingq_for) { |_| LQResult.new(uploaded: 0, attempted: 0, errors: []) }
    cmd.define_singleton_method(:pending_count_for) { |_| 1 }
    cmd.define_singleton_method(:run_yt_for) do |pod, max:, **|
      yt_invocations << pod
      yt_ok
    end

    capture_io { @code = cmd.run }

    assert_equal ["pod_b"], yt_invocations, "pod_a R2 fail must skip its YT phase"
    refute_equal 0, @code, "any failure should produce non-zero exit"
  end

  # Q-152 point 1: a synced show whose tweets hit an unreadable ledger is a
  # counted failure, not a failed sync — LingQ and YouTube still run (and
  # refuse on the same ledger themselves).
  def test_r2_synced_with_ledger_error_counts_failure_and_keeps_pod
    yt_invocations = []
    crash = R2Result.new(synced: true, tweets_posted: 0,
      errors: [{ type: :publisher_crash, error_class: "RuntimeError", message: "uploads.yml unreadable" }])
    yt_ok = ok_yt_result
    cmd = stub_cmd(["pod_a"])
    cmd.define_singleton_method(:run_r2_for) { |_| crash }
    cmd.define_singleton_method(:run_lingq_for) { |_| LQResult.new(uploaded: 0, attempted: 0, errors: []) }
    cmd.define_singleton_method(:pending_count_for) { |_| 1 }
    cmd.define_singleton_method(:run_yt_for) do |pod, max:, **|
      yt_invocations << pod
      yt_ok
    end

    out, err = capture_io { @code = cmd.run }

    assert_equal ["pod_a"], yt_invocations
    refute_includes err, "R2 sync FAILED"
    assert_includes out, "pod_a: r2 (uploads.yml unreadable)"
    assert_equal 1, @code
  end

  def test_r2_success_means_pod_reaches_yt_phase
    yt_invocations = []
    ok = ok_r2_result
    yt_ok = ok_yt_result
    cmd = stub_cmd(["pod_a,pod_b"])
    cmd.define_singleton_method(:run_r2_for) { |_| ok }
    cmd.define_singleton_method(:run_lingq_for) { |_| LQResult.new(uploaded: 0, attempted: 0, errors: []) }
    cmd.define_singleton_method(:pending_count_for) { |_| 1 }
    cmd.define_singleton_method(:run_yt_for) do |pod, max:, **|
      yt_invocations << pod
      yt_ok
    end

    capture_io { @code = cmd.run }

    assert_equal %w[pod_a pod_b], yt_invocations
    assert_equal 0, @code
  end

  # ── LingQ failure does NOT skip YT ──

  def test_lingq_failure_keeps_pod_in_yt_phase
    yt_invocations = []
    ok = ok_r2_result
    yt_ok = ok_yt_result
    cmd = stub_cmd(["pod_a"])
    cmd.define_singleton_method(:run_r2_for) { |_| ok }
    cmd.define_singleton_method(:run_lingq_for) { |_| LQResult.new(uploaded: 0, attempted: 1, errors: [{ type: :upload, message: "503" }]) }
    cmd.define_singleton_method(:pending_count_for) { |_| 1 }
    cmd.define_singleton_method(:run_yt_for) do |pod, max:, **|
      yt_invocations << pod
      yt_ok
    end

    capture_io { @code = cmd.run }

    assert_equal ["pod_a"], yt_invocations
  end

  # ── --max only applies to YT phase ──

  def test_max_applies_only_to_yt
    yt_calls = []
    ok = ok_r2_result
    pending = { "pod_a" => 5, "pod_b" => 5 }
    cmd = stub_cmd(["--max", "1", "pod_a,pod_b"])
    cmd.define_singleton_method(:run_r2_for) { |_| ok }
    cmd.define_singleton_method(:run_lingq_for) { |_| LQResult.new(uploaded: 5, attempted: 5, errors: []) }
    cmd.define_singleton_method(:pending_count_for) { |pod| pending[pod] || 0 }
    cmd.define_singleton_method(:run_yt_for) do |pod, max:, **|
      yt_calls << [pod, max]
      pending[pod] -= 1
      YTResult.new(uploaded: 1, attempted: 1, rate_limited: false, errors: [])
    end

    capture_io { cmd.run }

    # priority mode: pod_a uses up the 1-cap, pod_b not invoked
    assert_equal [["pod_a", 1]], yt_calls
  end

  # ── Rate limit returns 0 (expected daily occurrence) ──

  def test_rate_limit_returns_zero
    ok = ok_r2_result
    cmd = stub_cmd(["pod_a"])
    cmd.define_singleton_method(:run_r2_for) { |_| ok }
    cmd.define_singleton_method(:run_lingq_for) { |_| LQResult.new(uploaded: 0, attempted: 0, errors: []) }
    cmd.define_singleton_method(:pending_count_for) { |_| 1 }
    cmd.define_singleton_method(:run_yt_for) do |_, max:, **|
      YTResult.new(uploaded: 0, attempted: 1, rate_limited: true, errors: [{ type: :rate_limit }])
    end

    capture_io { @code = cmd.run }
    assert_equal 0, @code
  end

  # P36-5: a quota stop is reported by the STOPPED line; the episode it
  # interrupted is not an error in the per-pod summary. Other errors of
  # the same result still count.
  def test_priority_quota_stop_is_not_counted_as_a_yt_error
    cmd = wire_cmd(["pod_a"], r2: ok_r2_result, lingq: nil,
      yt: YTResult.new(uploaded: 1, attempted: 3, rate_limited: true,
        errors: [{ type: :upload, message: "503" }, { type: :rate_limit, message: "quota" }]))

    out, = capture_io { cmd.run }

    assert_includes out, "pod_a: yt-uploaded 1 (1 yt-errors)"
    assert_includes out, "STOPPED on YouTube rate limit"
  end

  def test_round_robin_quota_stop_is_not_counted_as_a_yt_error
    cmd = stub_cmd(["pod_a"])
    cmd.define_singleton_method(:pending_count_for) { |_| 5 }
    cmd.define_singleton_method(:run_yt_for) do |_, max:, **|
      YTResult.new(uploaded: 0, attempted: 1, rate_limited: true, errors: [{ type: :rate_limit, message: "quota" }])
    end

    tick = nil
    capture_io { tick = cmd.send(:run_round_robin, %w[pod_a]) }

    assert tick.rate_limited
    assert_equal 0, tick.per_pod["pod_a"][:errors]
  end

  # ── R2 fails for ALL pods → exit 1 ──

  def test_all_r2_fail_returns_one
    bad = fail_r2_result
    cmd = stub_cmd(["pod_a,pod_b"])
    cmd.define_singleton_method(:run_r2_for) { |_| bad }
    cmd.define_singleton_method(:run_lingq_for) { |_| LQResult.new(uploaded: 0, attempted: 0, errors: []) }
    cmd.define_singleton_method(:pending_count_for) { |_| 0 }
    cmd.define_singleton_method(:run_yt_for) { |_, max:, **| YTResult.new(uploaded: 0, attempted: 0, rate_limited: false, errors: []) }

    capture_io { @code = cmd.run }
    assert_equal 1, @code
  end

  # ── LingQ failure makes overall exit non-zero ──

  def test_lingq_failure_returns_one
    ok = ok_r2_result
    cmd = stub_cmd(["pod_a"])
    cmd.define_singleton_method(:run_r2_for) { |_| ok }
    cmd.define_singleton_method(:run_lingq_for) { |_| LQResult.new(uploaded: 0, attempted: 1, errors: [{ type: :upload, message: "x" }]) }
    cmd.define_singleton_method(:pending_count_for) { |_| 0 }
    cmd.define_singleton_method(:run_yt_for) { |_, max:, **| YTResult.new(uploaded: 0, attempted: 0, rate_limited: false, errors: []) }

    capture_io { @code = cmd.run }
    assert_equal 1, @code, "LingQ failure (non-rate-limit) should produce non-zero exit"
  end

  # P34-8: the batch stderr names the pod whose LingQ phase failed, as it
  # does for a failed site sync, so `podgen status` can attribute it.
  def test_lingq_failure_names_the_pod_on_stderr
    ok = ok_r2_result
    cmd = stub_cmd(["pod_a"])
    cmd.define_singleton_method(:run_r2_for) { |_| ok }
    cmd.define_singleton_method(:run_lingq_for) do |_|
      LQResult.new(uploaded: 0, attempted: 2, errors: [{type: :upload, message: "x"}, {type: :upload, message: "y"}])
    end
    cmd.define_singleton_method(:pending_count_for) { |_| 0 }

    _out, err = capture_io { cmd.run }

    assert_includes err, "uploads: pod_a LingQ upload FAILED (2 error(s))\n"
  end

  def test_lingq_not_configured_prints_no_failure_line
    ok = ok_r2_result
    cmd = stub_cmd(["pod_a"])
    cmd.define_singleton_method(:run_r2_for) { |_| ok }
    cmd.define_singleton_method(:run_lingq_for) { |_| LQResult.new(uploaded: 0, attempted: 0, errors: [{type: :not_configured, message: "x"}]) }
    cmd.define_singleton_method(:pending_count_for) { |_| 0 }

    _out, err = capture_io { cmd.run }

    refute_includes err, "LingQ upload FAILED"
  end

  # ── run_round_robin (characterization, private) ──

  def test_round_robin_rotates_one_upload_per_pod_per_round
    yt_calls = []
    pending = { "pod_a" => 2, "pod_b" => 2 }
    cmd = round_robin_cmd(["pod_a,pod_b"], yt_calls, pending)

    tick = nil
    capture_io { tick = cmd.send(:run_round_robin, %w[pod_a pod_b]) }

    assert_equal %w[pod_a pod_b pod_a pod_b], yt_calls
    assert_equal 2, tick.per_pod["pod_a"][:uploaded]
    assert_equal 2, tick.per_pod["pod_b"][:uploaded]
    refute tick.rate_limited
  end

  def test_round_robin_tries_owed_steps_once_per_pod_per_tick
    finish_flags = Hash.new { |h, k| h[k] = [] }
    pending = { "pod_a" => 2, "pod_b" => 1 }
    cmd = stub_cmd(["pod_a,pod_b"])
    cmd.define_singleton_method(:pending_count_for) { |pod| pending[pod] || 0 }
    cmd.define_singleton_method(:run_yt_for) do |pod, max:, finish_owed: true|
      finish_flags[pod] << finish_owed
      pending[pod] -= 1
      YouTubePublisher::Result.new(uploaded: 1, attempted: 1, rate_limited: false, errors: [])
    end

    capture_io { cmd.send(:run_round_robin, %w[pod_a pod_b]) }

    assert_equal [true, false], finish_flags["pod_a"], "owed steps are tried on the pod's first round only"
    assert_equal [true], finish_flags["pod_b"]
  end

  # A publisher crash tried nothing, so the owed steps are still untried.
  def test_round_robin_publisher_crash_does_not_count_as_owed_steps_tried
    finish_flags = Hash.new { |h, k| h[k] = [] }
    pending = { "pod_a" => 1, "pod_b" => 2 }
    crashed = false
    cmd = stub_cmd(["pod_a,pod_b"])
    cmd.define_singleton_method(:pending_count_for) { |pod| pending[pod] || 0 }
    cmd.define_singleton_method(:run_yt_for) do |pod, max:, finish_owed: true|
      finish_flags[pod] << finish_owed
      if pod == "pod_a" && !crashed
        crashed = true
        next YouTubePublisher::Result.new(uploaded: 0, attempted: 0, rate_limited: false,
          errors: [{ type: :publisher_crash, error_class: "RuntimeError", message: "boom" }])
      end
      pending[pod] -= 1
      YouTubePublisher::Result.new(uploaded: 1, attempted: 1, rate_limited: false, errors: [])
    end

    capture_io { cmd.send(:run_round_robin, %w[pod_a pod_b]) }

    assert_equal [true, true], finish_flags["pod_a"], "a crashed round has not tried the owed steps"
  end

  def test_round_robin_stops_when_max_reached
    yt_calls = []
    pending = { "pod_a" => 5, "pod_b" => 5 }
    cmd = round_robin_cmd(["--max", "3", "pod_a,pod_b"], yt_calls, pending)

    tick = nil
    capture_io { tick = cmd.send(:run_round_robin, %w[pod_a pod_b]) }

    assert_equal %w[pod_a pod_b pod_a], yt_calls
    assert_equal 3, tick.per_pod.values.sum { |v| v[:uploaded] }
  end

  def test_round_robin_halts_on_rate_limit
    yt_calls = []
    cmd = stub_cmd(["pod_a,pod_b"])
    cmd.define_singleton_method(:pending_count_for) { |_| 5 }
    cmd.define_singleton_method(:run_yt_for) do |pod, max:, **|
      yt_calls << pod
      if pod == "pod_b"
        YTResult.new(uploaded: 0, attempted: 1, rate_limited: true, errors: [{ type: :rate_limit }])
      else
        YTResult.new(uploaded: 1, attempted: 1, rate_limited: false, errors: [])
      end
    end

    tick = nil
    capture_io { tick = cmd.send(:run_round_robin, %w[pod_a pod_b]) }

    assert_equal %w[pod_a pod_b], yt_calls, "rate limit must halt the whole YT phase"
    assert tick.rate_limited
  end

  def test_yt_pending_count_counts_a_tracked_video_with_owed_steps
    episodes_dir = File.join(@tmpdir, "pod", "episodes")
    FileUtils.mkdir_p(episodes_dir)
    FileUtils.touch(File.join(episodes_dir, "ep-2026-01-16.mp3"))
    FileUtils.touch(File.join(episodes_dir, "ep-2026-01-16_transcript.md"))
    tracker = UploadTracker.new(File.join(@tmpdir, "pod", "uploads.yml"))
    tracker.record(:youtube, "PL1", "ep-2026-01-16", "vid1")
    cmd = stub_cmd(["pod"])

    assert_equal 0, cmd.send(:yt_pending_count, tracker, "PL1", episodes_dir)

    tracker.mark_pending(:youtube, "PL1", "ep-2026-01-16", ["captions"])

    assert_equal 1, cmd.send(:yt_pending_count, tracker, "PL1", episodes_dir),
      "a caught-up pod with an owed captions step must still be reached by the batch"
  end

  def test_yt_pending_count_corrupt_ledger_counts_zero_with_one_warning
    episodes_dir = File.join(@tmpdir, "pod", "episodes")
    FileUtils.mkdir_p(episodes_dir)
    FileUtils.touch(File.join(episodes_dir, "ep-2026-01-16.mp3"))
    FileUtils.touch(File.join(episodes_dir, "ep-2026-01-16_transcript.md"))
    path = File.join(@tmpdir, "pod", "uploads.yml")
    File.write(path, "[not: a: map")
    tracker = UploadTracker.new(path)
    logs = []
    cmd = PodgenCLI::UploadsCommand.new(%w[pod], { log: ->(m) { logs << m } })

    assert_equal 0, cmd.send(:yt_pending_count, tracker, "PL1", episodes_dir)
    assert_equal 0, cmd.send(:yt_pending_count, tracker, "PL1", episodes_dir)

    assert_equal 1, logs.length, logs.inspect
    assert_includes logs.first, path
  end

  # Only the strict ledger read's error means "ledger unreadable"; any
  # other failure is not relabelled as one.
  def test_yt_pending_count_non_loader_error_propagates
    tracker = Object.new
    tracker.define_singleton_method(:entries_for) { |*_a, **_kw| raise TypeError, "not a ledger problem" }
    logs = []
    cmd = PodgenCLI::UploadsCommand.new(%w[pod], { log: ->(m) { logs << m } })

    assert_raises(TypeError) { cmd.send(:yt_pending_count, tracker, "PL1", @tmpdir) }
    assert_empty logs
  end

  # Q-152 point 3: a RuntimeError outside the strict read (the episode
  # scan) is not relabelled "ledger unreadable" either.
  def test_yt_pending_count_runtime_error_outside_the_ledger_read_propagates
    tracker = UploadTracker.new(File.join(@tmpdir, "uploads.yml"))
    logs = []
    cmd = PodgenCLI::UploadsCommand.new(%w[pod], { log: ->(m) { logs << m } })
    cmd.define_singleton_method(:mp3_basenames_with_transcripts) { |_| raise "episode scan failed" }

    error = assert_raises(RuntimeError) { cmd.send(:yt_pending_count, tracker, "PL1", @tmpdir) }
    assert_equal "episode scan failed", error.message
    assert_empty logs
  end

  def test_round_robin_skips_pod_with_no_pending_without_yt_call
    yt_calls = []
    pending = { "pod_a" => 0, "pod_b" => 1 }
    cmd = round_robin_cmd(["pod_a,pod_b"], yt_calls, pending)

    tick = nil
    capture_io { tick = cmd.send(:run_round_robin, %w[pod_a pod_b]) }

    assert_equal %w[pod_b], yt_calls
    assert_equal 0, tick.per_pod["pod_a"][:uploaded]
  end

  def test_round_robin_missing_cover_only_drains_pod_permanently
    yt_calls = []
    cmd = stub_cmd(["pod_a,pod_b"])
    pending = { "pod_a" => 5, "pod_b" => 1 }
    cmd.define_singleton_method(:pending_count_for) { |pod| pending[pod] }
    cmd.define_singleton_method(:run_yt_for) do |pod, max:, **|
      yt_calls << pod
      if pod == "pod_a"
        # uploads nothing, only missing_cover errors — permanent skip
        YTResult.new(uploaded: 0, attempted: 1, rate_limited: false, errors: [{ type: :missing_cover }])
      else
        pending[pod] -= 1
        YTResult.new(uploaded: 1, attempted: 1, rate_limited: false, errors: [])
      end
    end

    tick = nil
    capture_io { tick = cmd.send(:run_round_robin, %w[pod_a pod_b]) }

    assert_equal %w[pod_a pod_b], yt_calls, "pod_a must not be retried after missing-cover-only round"
    assert_equal 0, tick.per_pod["pod_a"][:uploaded]
    assert_equal 1, tick.per_pod["pod_a"][:errors]
    assert_equal 1, tick.per_pod["pod_b"][:uploaded]
  end

  def test_round_robin_caps_rounds_at_initial_pending_total
    yt_calls = []
    cmd = stub_cmd(["pod_a,pod_b"])
    cmd.define_singleton_method(:pending_count_for) { |_| 2 } # never drains
    cmd.define_singleton_method(:run_yt_for) do |pod, max:, **|
      yt_calls << pod
      YTResult.new(uploaded: 1, attempted: 1, rate_limited: false, errors: [])
    end

    capture_io { cmd.send(:run_round_robin, %w[pod_a pod_b]) }

    # initial pending sum = 4 -> at most 4 rounds x 2 pods
    assert_equal 8, yt_calls.length
  end

  def test_round_robin_permanent_skip_logs_one_line_per_pod
    logs = []
    cmd = PodgenCLI::UploadsCommand.new(%w[pod_a,pod_b], { log: ->(m) { logs << m } })
    pending = { "pod_a" => 5, "pod_b" => 3 }
    cmd.define_singleton_method(:pending_count_for) { |pod| pending[pod] }
    cmd.define_singleton_method(:run_yt_for) do |pod, max:, **|
      if pod == "pod_a"
        YTResult.new(uploaded: 0, attempted: 1, rate_limited: false, errors: [{ type: :missing_cover }])
      else
        pending[pod] -= 1
        YTResult.new(uploaded: 1, attempted: 1, rate_limited: false, errors: [])
      end
    end

    capture_io { cmd.send(:run_round_robin, %w[pod_a pod_b]) }

    assert_equal 1, logs.length
    assert_includes logs.first, "pod_a"
    assert_includes logs.first, "missing_cover"
  end

  # ── same error two rounds running → permanent skip (P3-3) ──

  def test_round_robin_same_error_two_rounds_logs_one_permanent_skip_line
    logs = []
    yt_calls = []
    cmd = PodgenCLI::UploadsCommand.new(%w[pod_a,pod_b], { log: ->(m) { logs << m } })
    pending = { "pod_a" => 5, "pod_b" => 4 }
    cmd.define_singleton_method(:pending_count_for) { |pod| pending[pod] }
    cmd.define_singleton_method(:run_yt_for) do |pod, max:, **|
      yt_calls << pod
      if pod == "pod_a"
        YTResult.new(uploaded: 0, attempted: 1, rate_limited: false,
          errors: [{ type: :upload, message: "A lesson with the same URL already exists" }])
      else
        pending[pod] -= 1
        YTResult.new(uploaded: 1, attempted: 1, rate_limited: false, errors: [])
      end
    end

    tick = nil
    capture_io { tick = cmd.send(:run_round_robin, %w[pod_a pod_b]) }

    skip_lines = logs.grep(/permanently skipped/)
    assert_equal 1, skip_lines.length
    assert_equal "uploads: pod_a permanently skipped — upload: A lesson with the same URL already exists " \
                 "(same error 2 rounds running)", skip_lines.first
    assert_equal 2, yt_calls.count("pod_a"), "pod_a must not be retried after the second identical failure"
    assert_equal 4, tick.per_pod["pod_b"][:uploaded]
    assert_equal 2, tick.per_pod["pod_a"][:errors]
  end

  def test_round_robin_publisher_crash_same_class_names_exception_class
    logs = []
    ok = ok_yt_result
    cmd = PodgenCLI::UploadsCommand.new(%w[pod_a,pod_b], { log: ->(m) { logs << m } })
    cmd.define_singleton_method(:pending_count_for) { |_| 3 }
    # pod_a goes through the real crash path: no such podcast under a
    # PODGEN_ROOT of this test's own (never the real repo root).
    cmd.define_singleton_method(:run_yt_for) do |pod, max:, **|
      pod == "pod_a" ? super(pod, max: max) : ok
    end

    saved_root = ENV["PODGEN_ROOT"]
    Dir.mktmpdir("podgen_uploads_crash") do |root|
      ENV["PODGEN_ROOT"] = root
      refute Dir.exist?(File.join(root, "podcasts", "pod_a"))
      capture_io { cmd.send(:run_round_robin, %w[pod_a pod_b]) }
    ensure
      ENV["PODGEN_ROOT"] = saved_root
    end

    skip_lines = logs.grep(/permanently skipped/)
    assert_equal 1, skip_lines.length
    assert_includes skip_lines.first, "pod_a permanently skipped — RuntimeError: Unknown podcast: pod_a"
    assert_includes skip_lines.first, "(same error 2 rounds running)"
  end

  def test_round_robin_fail_once_then_succeed_is_not_skipped
    logs = []
    yt_calls = []
    cmd = PodgenCLI::UploadsCommand.new(%w[pod_a,pod_b], { log: ->(m) { logs << m } })
    pending = { "pod_a" => 2, "pod_b" => 3 }
    failed_once = false
    cmd.define_singleton_method(:pending_count_for) { |pod| pending[pod] }
    cmd.define_singleton_method(:run_yt_for) do |pod, max:, **|
      yt_calls << pod
      if pod == "pod_a" && !failed_once
        failed_once = true
        YTResult.new(uploaded: 0, attempted: 1, rate_limited: false, errors: [{ type: :upload, message: "503" }])
      else
        pending[pod] -= 1
        YTResult.new(uploaded: 1, attempted: 1, rate_limited: false, errors: [])
      end
    end

    tick = nil
    capture_io { tick = cmd.send(:run_round_robin, %w[pod_a pod_b]) }

    assert_empty logs.grep(/permanently skipped/)
    assert_equal 2, tick.per_pod["pod_a"][:uploaded]
    assert_equal 3, tick.per_pod["pod_b"][:uploaded]
  end

  def test_round_robin_alternating_error_classes_not_skipped_but_capped
    logs = []
    yt_calls = []
    cmd = PodgenCLI::UploadsCommand.new(%w[pod_a,pod_b], { log: ->(m) { logs << m } })
    cmd.define_singleton_method(:pending_count_for) { |_| 2 } # never drains
    cmd.define_singleton_method(:run_yt_for) do |pod, max:, **|
      yt_calls << pod
      if pod == "pod_a"
        type = yt_calls.count("pod_a").odd? ? :upload : :video
        YTResult.new(uploaded: 0, attempted: 1, rate_limited: false, errors: [{ type: type, message: "x" }])
      else
        YTResult.new(uploaded: 1, attempted: 1, rate_limited: false, errors: [])
      end
    end

    capture_io { cmd.send(:run_round_robin, %w[pod_a pod_b]) }

    assert_empty logs.grep(/permanently skipped/)
    # initial pending sum = 4 -> bounded by the round cap
    assert_equal 4, yt_calls.count("pod_a")
  end

  # ── mode validation happens before side effects ──

  def test_bogus_mode_raises_parse_error_at_construction
    assert_raises(OptionParser::ParseError) { stub_cmd(["--mode", "bogus", "pod_a"]) }
  end

  def test_bogus_mode_exits_2_with_no_collaborator_calls
    calls = []
    refuse = lambda do |k|
      lambda do |*, **|
        calls << k
        raise "must not be constructed"
      end
    end

    code = nil
    saved = ENV.delete("CLAUDECODE") # else the owner-action guard would also return 2
    R2Publisher.stub(:new, refuse.call(R2Publisher)) do
      LingQPublisher.stub(:new, refuse.call(LingQPublisher)) do
        YouTubePublisher.stub(:new, refuse.call(YouTubePublisher)) do
          capture_io { code = PodgenCLI.run(%w[uploads --mode bogus pod_a]) }
        end
      end
    end

    assert_equal 2, code
    assert_empty calls
  ensure
    ENV["CLAUDECODE"] = saved if saved
  end

  # ── Q-77 / I-9: YouTube not authorized (no terminal) ends the YT phase once ──

  def test_priority_stops_the_yt_phase_on_not_authorized_and_exits_non_zero
    yt_calls = []
    ok = ok_r2_result
    na = not_authorized_yt_result
    logs = []
    cmd = stub_cmd(["pod_a,pod_b"])
    cmd.instance_variable_set(:@log, ->(m) { logs << m })
    cmd.define_singleton_method(:run_r2_for) { |_| ok }
    cmd.define_singleton_method(:run_lingq_for) { |_| LQResult.new(uploaded: 0, attempted: 0, errors: []) }
    cmd.define_singleton_method(:pending_count_for) { |_| 1 }
    cmd.define_singleton_method(:run_yt_for) do |pod, max:, **|
      yt_calls << pod
      na
    end

    out, _err = capture_io { @code = cmd.run }

    assert_equal %w[pod_a], yt_calls, "pod_b must not be asked to authorize again"
    assert_equal 1, @code, "the status board must see it"
    assert_equal 1, logs.count { |l| l.include?("YouTube not authorized") }
    assert_match(/YouTube NOT AUTHORIZED/, out)
  end

  def test_round_robin_stops_the_yt_phase_on_not_authorized
    yt_calls = []
    ok = ok_r2_result
    na = not_authorized_yt_result
    cmd = stub_cmd(["--mode", "round-robin", "pod_a,pod_b"])
    cmd.instance_variable_set(:@log, ->(_) {})
    cmd.define_singleton_method(:run_r2_for) { |_| ok }
    cmd.define_singleton_method(:run_lingq_for) { |_| LQResult.new(uploaded: 0, attempted: 0, errors: []) }
    cmd.define_singleton_method(:pending_count_for) { |_| 2 }
    cmd.define_singleton_method(:run_yt_for) do |pod, max:, **|
      yt_calls << pod
      na
    end

    capture_io { @code = cmd.run }

    assert_equal %w[pod_a], yt_calls
    assert_equal 1, @code
  end

  def not_authorized_yt_result
    YTResult.new(uploaded: 0, attempted: 0, rate_limited: false,
      errors: [{ type: :not_authorized, error_class: "YouTubeUploader::NotInteractive",
                 message: "YouTube token missing (x: 7 bytes)" }])
  end

  # ── P18-5 (Q-128): the batch holds output/uploads.lock for its lifetime ──

  def uploads_lock
    File.join(@tmpdir, "output", "uploads.lock")
  end

  # The probe runs in a forked child: an in-process flock doesn't contend.
  def held_by_other_process?(path)
    pid = fork { exit!(ProductionRun.locked?(path) ? 0 : 1) }
    Process.wait(pid)
    $?.exitstatus.zero?
  end

  def test_run_releases_uploads_lock_when_the_batch_raises
    cmd = wire_cmd(["pod_a"], r2: ok_r2_result, lingq: nil, yt: ok_yt_result)
    cmd.singleton_class.send(:remove_method, :run_r2_for)
    cmd.define_singleton_method(:run_r2_for) { |_| raise "rclone exploded" }

    assert_raises(RuntimeError) { capture_io { cmd.run } }

    refute held_by_other_process?(uploads_lock), "the lock is released when the batch raises"
  end

  def test_run_holds_uploads_lock_during_the_batch
    held = nil
    ok = ok_r2_result
    probe = -> { held_by_other_process?(uploads_lock) }
    cmd = wire_cmd(["pod_a"], r2: ok, lingq: nil, yt: ok_yt_result)
    cmd.singleton_class.send(:remove_method, :run_r2_for)
    cmd.define_singleton_method(:run_r2_for) do |_|
      held = probe.call
      ok
    end

    capture_io { @code = cmd.run }

    assert_equal 0, @code
    assert held, "the lock must be held while the batch runs"
    refute held_by_other_process?(uploads_lock), "the lock is released on exit"
  end

  def test_run_while_another_batch_holds_lock_refuses_before_any_upload
    FileUtils.mkdir_p(File.dirname(uploads_lock))
    File.write(uploads_lock, "")
    reader, writer = IO.pipe
    holder = fork do
      reader.close
      File.open(uploads_lock, File::RDWR).flock(File::LOCK_EX)
      writer.write("1")
      writer.close
      sleep 30
    end
    writer.close
    reader.read(1)
    r2_called = false
    ok = ok_r2_result
    cmd = wire_cmd(["pod_a"], r2: ok, lingq: nil, yt: ok_yt_result)
    cmd.singleton_class.send(:remove_method, :run_r2_for)
    cmd.define_singleton_method(:run_r2_for) do |_|
      r2_called = true
      ok
    end

    out, err = capture_io { @code = cmd.run }

    # Q-159 (12): a refusal is its own exit code and stdout line, so the
    # board reads a skipped tick, not a failed batch.
    assert_equal PodgenCLI::UploadsCommand::LOCK_HELD_EXIT, @code
    assert_equal 3, @code
    assert_equal "uploads: batch skipped: another batch was running\n", out
    refute r2_called, "no phase runs while another batch holds the lock"
    assert_includes err, "uploads.lock"
  ensure
    if holder
      Process.kill(:KILL, holder)
      Process.wait(holder)
    end
  end

  # ── P37-5: a show whose production run is active is skipped ──

  # Holds output/<pod>/<name> in a forked child (an in-process flock does
  # not contend); yields, then releases.
  def with_pod_lock_held(pod, name)
    holder = start_pod_lock_holder(pod, name)
    yield
  ensure
    if holder
      Process.kill(:KILL, holder)
      Process.wait(holder)
    end
  end

  # The holder's pid, once its lock is taken.
  def start_pod_lock_holder(pod, name)
    path = File.join(@tmpdir, "output", pod, name)
    FileUtils.mkdir_p(File.dirname(path))
    reader, writer = IO.pipe
    pid = fork do
      reader.close
      File.open(path, File::RDWR | File::CREAT, 0o644).flock(File::LOCK_EX)
      writer.write("1")
      writer.close
      sleep 30
    end
    writer.close
    reader.read(1)
    pid
  end

  def recording_cmd(args, calls)
    cmd = stub_cmd(args)
    cmd.define_singleton_method(:run_r2_for) do |pod, **|
      calls << [:r2, pod]
      R2Result.new(synced: true, tweets_posted: 0, errors: [])
    end
    cmd.define_singleton_method(:run_lingq_for) do |pod|
      calls << [:lingq, pod]
      LQResult.new(uploaded: 0, attempted: 0, errors: [])
    end
    cmd.define_singleton_method(:pending_count_for) { |_| 1 }
    cmd.define_singleton_method(:run_yt_for) { |pod, max:, **|
      calls << [:yt, pod]
      YTResult.new(uploaded: 1, attempted: 1, rate_limited: false, errors: [])
    }
    cmd
  end

  def test_batch_skips_pod_whose_run_lock_is_held
    calls = []
    cmd = recording_cmd(["pod_a,pod_b"], calls)

    out = nil
    with_pod_lock_held("pod_a", "run.lock") { out, _err = capture_io { @code = cmd.run } }

    assert_equal [[:r2, "pod_b"], [:lingq, "pod_b"], [:yt, "pod_b"]], calls, "nothing runs for pod_a"
    assert_includes out, "uploads: pod_a skipped: production run active"
    assert_equal 0, @code, "a skipped show is not a failed batch"
  end

  def test_batch_skips_pod_whose_scheduled_job_lock_is_held
    calls = []
    cmd = recording_cmd(["pod_a"], calls)

    out = nil
    with_pod_lock_held("pod_a", ProductionRun::JOB_LOCK) { out, _err = capture_io { @code = cmd.run } }

    assert_empty calls
    assert_includes out, "uploads: pod_a skipped: production run active"
  end

  def test_batch_skips_youtube_for_pod_whose_run_started_after_its_first_phase
    calls = []
    cmd = recording_cmd(["pod_a,pod_b"], calls)
    holder = nil
    start = method(:start_pod_lock_holder)
    # pod_a's generate starts while pod_b's LingQ step runs.
    cmd.singleton_class.send(:remove_method, :run_lingq_for)
    cmd.define_singleton_method(:run_lingq_for) do |pod|
      calls << [:lingq, pod]
      holder = start.call("pod_a", "run.lock") if pod == "pod_b"
      LQResult.new(uploaded: 0, attempted: 0, errors: [])
    end

    out, _err = capture_io { @code = cmd.run }

    assert_includes calls, [:r2, "pod_a"]
    refute_includes calls, [:yt, "pod_a"]
    assert_includes calls, [:yt, "pod_b"]
    assert_includes out, "uploads: pod_a skipped: production run active"
  ensure
    if holder
      Process.kill(:KILL, holder)
      Process.wait(holder)
    end
  end

  def test_round_robin_skips_pod_whose_run_starts_after_round_one
    calls = []
    holder = nil
    start = method(:start_pod_lock_holder)
    cmd = stub_cmd(["--mode", "round-robin", "pod_a,pod_b"])
    cmd.define_singleton_method(:run_r2_for) { |_pod, **| R2Result.new(synced: true, tweets_posted: 0, errors: []) }
    cmd.define_singleton_method(:run_lingq_for) { |_| LQResult.new(uploaded: 0, attempted: 0, errors: []) }
    pending = { "pod_a" => 3, "pod_b" => 3 }
    cmd.define_singleton_method(:pending_count_for) { |pod| pending[pod] }
    cmd.define_singleton_method(:run_yt_for) do |pod, max:, **|
      calls << pod
      pending[pod] -= 1
      # pod_a's generate starts while pod_b's first upload runs.
      holder ||= start.call("pod_a", "run.lock") if pod == "pod_b"
      YTResult.new(uploaded: 1, attempted: 1, rate_limited: false, errors: [])
    end

    out, _err = capture_io { @code = cmd.run }

    assert_equal %w[pod_a pod_b pod_b pod_b], calls, "pod_a gets no upload once its run holds the lock"
    assert_equal 1, out.scan("uploads: pod_a skipped: production run active").size, "reported once, not per round"
    assert_equal 0, @code
  ensure
    if holder
      Process.kill(:KILL, holder)
      Process.wait(holder)
    end
  end

  def test_priority_skips_pod_whose_run_starts_during_an_earlier_pods_uploads
    calls = []
    holder = nil
    start = method(:start_pod_lock_holder)
    cmd = recording_cmd(["pod_a,pod_b"], calls)
    cmd.singleton_class.send(:remove_method, :run_yt_for)
    cmd.define_singleton_method(:run_yt_for) do |pod, max:, **|
      calls << [:yt, pod]
      holder ||= start.call("pod_b", ProductionRun::JOB_LOCK) if pod == "pod_a"
      YTResult.new(uploaded: 1, attempted: 1, rate_limited: false, errors: [])
    end

    out, _err = capture_io { @code = cmd.run }

    assert_includes calls, [:yt, "pod_a"]
    refute_includes calls, [:yt, "pod_b"]
    assert_includes out, "uploads: pod_b skipped: production run active"
  ensure
    if holder
      Process.kill(:KILL, holder)
      Process.wait(holder)
    end
  end

  # ── P37-5: an untracked upload stops the show and fails the batch ──

  def untracked_result(id)
    YTResult.new(uploaded: 0, attempted: 1, rate_limited: false,
      errors: [{ type: :untracked_upload, base: "pod_a-2026-01-16", video_id: id,
                 message: "youtube upload #{id} of pod_a-2026-01-16 is live but not recorded" }])
  end

  def test_round_robin_untracked_upload_stops_the_pod_and_names_the_id
    calls = []
    untracked = untracked_result("vid_u")
    ok = ok_yt_result
    cmd = stub_cmd(["--mode", "round-robin", "pod_a,pod_b"])
    cmd.define_singleton_method(:run_r2_for) { |_| R2Result.new(synced: true, tweets_posted: 0, errors: []) }
    cmd.define_singleton_method(:run_lingq_for) { |_| LQResult.new(uploaded: 0, attempted: 0, errors: []) }
    pending = { "pod_a" => 3, "pod_b" => 2 }
    cmd.define_singleton_method(:pending_count_for) { |pod| pending[pod] }
    cmd.define_singleton_method(:run_yt_for) do |pod, max:, **|
      calls << pod
      next untracked if pod == "pod_a"

      pending[pod] -= 1
      ok
    end

    out, _err = capture_io { @code = cmd.run }

    assert_equal %w[pod_a pod_b pod_b], calls, "pod_a is not tried again after an untracked upload"
    assert_includes out, "untracked_upload"
    assert_includes out, "vid_u"
    assert_equal 1, @code
  end

  def test_priority_untracked_upload_fails_the_batch_and_names_the_id
    cmd = wire_cmd(["pod_a"], r2: ok_r2_result, lingq: nil, yt: untracked_result("vid_u"))

    out, _err = capture_io { @code = cmd.run }

    assert_includes out, "untracked_upload"
    assert_includes out, "vid_u"
    assert_equal 1, @code
  end

  def test_lingq_untracked_upload_is_reported_with_the_lesson_id
    lq = LQResult.new(uploaded: 0, attempted: 1,
      errors: [{ type: :untracked_upload, base: "pod_a-2026-01-16", lesson_id: 77,
                 message: "lingq upload 77 of pod_a-2026-01-16 is live but not recorded" }])
    yt_calls = []
    cmd = wire_cmd(["pod_a"], r2: ok_r2_result, lingq: lq, yt: ok_yt_result)
    cmd.singleton_class.send(:remove_method, :run_yt_for)
    cmd.define_singleton_method(:run_yt_for) do |pod, max:, **|
      yt_calls << pod
      YTResult.new(uploaded: 1, attempted: 1, rate_limited: false, errors: [])
    end

    out, _err = capture_io { @code = cmd.run }

    assert_includes out, "lingq upload 77"
    assert_empty yt_calls, "the show's YouTube uploads stop too: the same ledger write would fail"
    assert_equal 1, @code
  end

  private

  # Round-robin harness: each yt call uploads 1 and decrements pending.
  def round_robin_cmd(args, yt_calls, pending)
    cmd = stub_cmd(args)
    cmd.define_singleton_method(:pending_count_for) { |pod| pending[pod] || 0 }
    cmd.define_singleton_method(:run_yt_for) do |pod, max:, **|
      yt_calls << pod
      pending[pod] -= 1
      YouTubePublisher::Result.new(uploaded: 1, attempted: 1, rate_limited: false, errors: [])
    end
    cmd
  end

  def stub_cmd(args)
    PodgenCLI::UploadsCommand.new(args, {})
  end

  def wire_cmd(args, r2:, lingq:, yt:)
    lq = lingq || LQResult.new(uploaded: 0, attempted: 0, errors: [])
    cmd = stub_cmd(args)
    cmd.define_singleton_method(:run_r2_for) { |_| r2 }
    cmd.define_singleton_method(:run_lingq_for) { |_| lq }
    cmd.define_singleton_method(:pending_count_for) { |_| 1 }
    cmd.define_singleton_method(:run_yt_for) { |_, max:, **| yt }
    cmd
  end

  def ok_yt_result = YTResult.new(uploaded: 1, attempted: 1, rate_limited: false, errors: [])
  def ok_r2_result = R2Result.new(synced: true, tweets_posted: 0, errors: [])
  def fail_r2_result = R2Result.new(synced: false, tweets_posted: 0, errors: [{ type: :rclone_failed, message: "x" }])
end
