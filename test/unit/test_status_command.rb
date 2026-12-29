# frozen_string_literal: true

require_relative "../test_helper"
require "json"
require "yaml"
require "cli"
require "cli/status_command"
require "served_feed"

class TestStatusCommand < Minitest::Test
  TODAY = Date.new(2026, 10, 11)
  JSON_KEYS = %w[podcast verdict newest age_days reasons announcements uploads next].sort.freeze

  def setup
    @tmpdir = Dir.mktmpdir("podgen_status")
    @plist_dir = File.join(@tmpdir, "LaunchAgents")
    FileUtils.mkdir_p(@plist_dir)
    ENV["PODGEN_ROOT"] = @tmpdir
    @token_file = File.join(@tmpdir, "youtube_token.json") # never the owner's token
  end

  def teardown
    ENV.delete("PODGEN_ROOT")
    FileUtils.rm_rf(@tmpdir)
  end

  # --- verdicts ---

  def test_run_fresh_podcast_reports_ok_with_exit_zero
    make_pod("alpha", dates: %w[2026-10-07 2026-10-08 2026-10-09 2026-10-10])
    out, code = run_status
    assert_equal 0, code
    assert_match(/alpha\s+OK\s+newest 2026-10-10 \(1d old\)/, out)
  end

  def test_run_stale_podcast_reports_old_with_exit_one
    make_pod("alpha", dates: %w[2026-09-01 2026-09-02 2026-09-03 2026-09-04])
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+OLD\s+.*2026-09-04.*37 days old/, out)
  end

  def test_run_freshness_off_reports_ok_even_when_old
    make_pod("alpha", dates: %w[2025-01-01 2025-01-02 2025-01-03], freshness_off: true)
    out, code = run_status
    assert_equal 0, code
    assert_match(/alpha\s+OK\s+\(freshness off\)/, out)
  end

  def test_run_latest_log_ending_in_error_reports_warn_naming_line
    make_pod("alpha", dates: fresh_dates)
    write_log("alpha", "a-2026-10-10.log", ["[2026-10-10 06:00:01] START research",
      "[2026-10-10 06:00:09] ERROR TTS failed: quota exceeded"], mtime: Time.new(2026, 10, 10, 6))
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+.*ERROR TTS failed: quota exceeded/, out)
  end

  def test_run_warning_line_in_latest_log_reports_warn
    make_pod("alpha", dates: fresh_dates)
    write_log("alpha", "a-2026-10-10.log", ["[2026-10-10 06:00:01] Warning: cover missing",
      "[2026-10-10 06:00:09] END done"], mtime: Time.new(2026, 10, 10, 6))
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+.*Warning: cover missing/, out)
  end

  def test_run_repeated_warning_across_runs_reports_warn_once
    make_pod("alpha", dates: fresh_dates)
    3.times do |i|
      write_log("alpha", "a-2026-10-0#{7 + i}.log",
        ["[2026-10-0#{7 + i} 06:00:01] Warning: Twitter credits depleted (#{402 + i})",
          "[2026-10-0#{7 + i} 06:00:09] END done"], mtime: Time.new(2026, 10, 7 + i, 6))
    end
    out, code = run_status
    assert_equal 1, code
    assert_equal 1, out.scan("credits depleted").size, out
    assert_match(/alpha\s+WARN\s+.*repeated in last 3 runs/, out)
  end

  def test_run_warning_in_only_some_runs_is_not_repeated
    make_pod("alpha", dates: fresh_dates)
    [["07", "all fine"], ["08", "all fine"], ["09", "all fine"]].each do |d, line|
      write_log("alpha", "a-2026-10-#{d}.log", ["[x] #{line}", "[x] END"], mtime: Time.new(2026, 10, d.to_i, 6))
    end
    write_log("alpha", "a-2026-10-06.log", ["[x] Warning: flaky", "[x] END"], mtime: Time.new(2026, 10, 6, 6))
    out, code = run_status
    assert_equal 0, code, out
  end

  def test_run_indented_reviewer_findings_are_not_warnings
    make_pod("alpha", dates: fresh_dates)
    write_log("alpha", "a-2026-10-10.log", ["[2026-10-10 06:00:01] Script review",
      "[2026-10-10 06:00:02]   WARNING: [COVERAGE] The research includes CFTC proposals",
      "[2026-10-10 06:00:02]   WARNING: [NATURAL_FLOW] 'First, Meanwhile' reads oddly",
      "[2026-10-10 06:00:09] \u2713 Episode ready"], mtime: Time.new(2026, 10, 10, 6))
    out, code = run_status
    assert_equal 0, code, out
    assert_match(/alpha\s+OK\s+newest 2026-10-10/, out)
  end

  def test_run_unindented_warning_line_reports_warn
    make_pod("alpha", dates: fresh_dates)
    write_log("alpha", "a-2026-10-10.log", ["[2026-10-10 06:00:01]   WARNING: [COVERAGE] minor gap",
      "[2026-10-10 06:00:05] WARNING: Response truncated at max_tokens and salvage failed",
      "[2026-10-10 06:00:09] \u2713 Episode ready"], mtime: Time.new(2026, 10, 10, 6))
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+.*WARNING: Response truncated at max_tokens/, out)
    refute_includes out, "COVERAGE"
  end

  def test_run_repeated_agent_warning_across_runs_reports_warn
    make_pod("alpha", dates: fresh_dates)
    3.times do |i|
      write_log("alpha", "a-2026-10-0#{7 + i}.log",
        ["[2026-10-0#{7 + i} 06:00:01] [TweetAgent] Warning: credits depleted",
          "[2026-10-0#{7 + i} 06:00:09] \u2713 Episode ready"], mtime: Time.new(2026, 10, 7 + i, 6))
    end
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+.*repeated in last 3 runs: \[TweetAgent\] Warning: credits depleted/, out)
  end

  # --- RUN-OUTCOME line (P7-0) ---

  def test_run_outcome_line_with_warnings_reports_warn_with_first_warning
    make_pod("alpha", dates: fresh_dates)
    write_log("alpha", "a-2026-10-10.log", ["[2026-10-10 06:00:01] ERROR Language es failed: RuntimeError: x",
      "[2026-10-10 06:00:08] ⚠ 1 episode(s) produced (with warnings)",
      "[2026-10-10 06:00:08]   - Language es failed: RuntimeError: x",
      "[2026-10-10 06:00:09] RUN-OUTCOME status=warn warnings=1 errors=1 first=Language es failed: RuntimeError: x"],
      mtime: Time.new(2026, 10, 10, 6))
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+a-2026-10-10\.log: Language es failed: RuntimeError: x/, out)
  end

  def test_run_outcome_line_with_error_status_reports_run_failed
    make_pod("alpha", dates: fresh_dates)
    write_log("alpha", "a-2026-10-10.log", ["[2026-10-10 06:00:01] ERROR RuntimeError: TTS quota",
      "[2026-10-10 06:00:09] RUN-OUTCOME status=error warnings=0 errors=2 first=RuntimeError: TTS quota"],
      mtime: Time.new(2026, 10, 10, 6))
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+a-2026-10-10\.log: run failed: RuntimeError: TTS quota/, out)
  end

  def test_run_outcome_line_ok_reports_ok
    make_pod("alpha", dates: fresh_dates)
    write_log("alpha", "a-2026-10-10.log", ["[2026-10-10 06:00:01] ✓ 1 episode(s) produced",
      "[2026-10-10 06:00:09] RUN-OUTCOME status=ok warnings=0 errors=0"], mtime: Time.new(2026, 10, 10, 6))
    out, code = run_status
    assert_equal 0, code, out
  end

  def test_run_same_library_warning_in_three_runs_reports_one_repeated_reason
    make_pod("alpha", dates: fresh_dates)
    warning = "[SourceManager] Warning: Source 'hn' failed: 503"
    3.times do |i|
      day = "2026-10-0#{7 + i}"
      write_log("alpha", "a-#{day}.log", ["[#{day} 06:00:01] #{warning}",
        "[#{day} 06:00:09] RUN-OUTCOME status=warn warnings=1 errors=0 first=#{warning}"],
        mtime: Time.new(2026, 10, 7 + i, 6))
    end
    out, code = run_status
    assert_equal 1, code
    assert_equal 1, out.scan("repeated in last 3 runs").size, out
    refute_match(/repeated in last 3 runs: RUN-OUTCOME/, out)
  end

  def test_run_outcome_line_ok_still_scans_for_uncounted_warning_lines
    make_pod("alpha", dates: fresh_dates)
    write_log("alpha", "a-2026-10-10.log", ["[2026-10-10 06:00:01] Warning: cover missing",
      "[2026-10-10 06:00:09] RUN-OUTCOME status=ok warnings=0 errors=0"], mtime: Time.new(2026, 10, 10, 6))
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+.*Warning: cover missing/, out)
  end

  # --- generate runs only (Q-118, P20-1) ---

  # render/voice/translate log to the same run-log dir; their logs carry no
  # generate start line and must not hide the failed generate before them.
  def test_run_failed_generate_followed_by_newer_render_log_reports_warn
    make_pod("alpha", dates: fresh_dates)
    write_log("alpha", "a-2026-10-10.log", ["[2026-10-10 06:00:01] ERROR RuntimeError: TTS quota",
      "[2026-10-10 06:00:09] RUN-OUTCOME status=error warnings=0 errors=2 first=RuntimeError: TTS quota"],
      mtime: Time.new(2026, 10, 10, 6))
    write_log("alpha", "a-2026-10-10a.log", ["[2026-10-10 09:00:01] Rendered /x/a-2026-10-09_script.md (from JSON)",
      "[2026-10-10 09:00:01] Re-rendered 1 script(s)"], mtime: Time.new(2026, 10, 10, 9), start: false)
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+a-2026-10-10\.log: run failed: RuntimeError: TTS quota/, out)
  end

  def test_run_repeated_window_counts_generate_runs_only
    make_pod("alpha", dates: fresh_dates)
    3.times do |i|
      write_log("alpha", "a-2026-10-0#{7 + i}.log",
        ["[2026-10-0#{7 + i} 06:00:01] Warning: Twitter credits depleted",
          "[2026-10-0#{7 + i} 06:00:09] END done"], mtime: Time.new(2026, 10, 7 + i, 6))
    end
    write_log("alpha", "a-2026-10-10.log", ["[2026-10-10 06:00:01] Translate started for 'alpha'",
      "[2026-10-10 06:00:02] All episodes already translated"], mtime: Time.new(2026, 10, 10, 6), start: false)
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+.*repeated in last 3 runs: Warning: Twitter credits depleted/, out)
  end

  # A run killed past every rescue (kill -9, power loss) leaves a start line
  # and no RUN-OUTCOME; once the show's runs write outcomes, that is a finding.
  def test_run_log_with_phases_and_no_outcome_reports_did_not_finish
    make_pod("alpha", dates: fresh_dates)
    write_log("alpha", "a-2026-10-09.log", ["[2026-10-09 06:00:09] RUN-OUTCOME status=ok warnings=0 errors=0"],
      mtime: Time.new(2026, 10, 9, 6))
    write_log("alpha", "a-2026-10-10.log", ["[2026-10-10 06:00:01] START Topics",
      "[2026-10-10 06:00:05] END Topics (4.0s)", "[2026-10-10 06:00:06] START Research"],
      mtime: Time.new(2026, 10, 10, 6))
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+a-2026-10-10\.log: run did not finish \(last line: START Research\)/, out)
  end

  # A generate still running holds output/<pod>/run.lock: a started run with
  # no outcome yet is a note, not a WARN (the owner's 14:4x bajke run).
  def test_run_started_log_without_outcome_while_lock_held_reports_in_progress
    unfinished_run_logs
    lock = File.open(File.join(@tmpdir, "output", "alpha", "run.lock"), File::RDWR | File::CREAT)
    lock.flock(File::LOCK_EX)
    out, code = run_status
    assert_equal 0, code, out
    assert_match(/alpha\s+OK\s+run in progress since 06:00 \(started a-2026-10-10\.log\)/, out)
    refute_includes out, "did not finish"
  ensure
    lock&.close
  end

  def test_run_started_log_without_outcome_lock_free_reports_did_not_finish
    unfinished_run_logs
    FileUtils.touch(File.join(@tmpdir, "output", "alpha", "run.lock")) # left behind, not held
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+a-2026-10-10\.log: run did not finish/, out)
  end

  # Second signal (a lock file gone): a log written in the last 10 minutes.
  def test_run_started_log_without_outcome_written_minutes_ago_reports_in_progress
    unfinished_run_logs
    @now = Time.new(2026, 10, 10, 6, 9)
    out, code = run_status
    assert_equal 0, code, out
    assert_match(/alpha\s+OK\s+run in progress since 06:00 \(started a-2026-10-10\.log\)/, out)
  end

  # A log from before RUN-OUTCOME existed (no outcome in any of the show's
  # logs) keeps the line scan: a dormant show's last run is not "unfinished".
  def test_run_log_without_outcome_before_outcome_era_keeps_line_scan
    make_pod("alpha", dates: fresh_dates)
    write_log("alpha", "a-2026-10-10.log", ["[2026-10-10 06:00:01] START Topics",
      "[2026-10-10 06:00:09] ✓ Episode ready"], mtime: Time.new(2026, 10, 10, 6))
    out, code = run_status
    assert_equal 0, code, out
  end

  # The board judges the run after the last start line: a failed generate
  # whose log a later command appended to (same slot) still reads failed.
  def test_run_failed_generate_with_appended_render_lines_reports_run_failed
    make_pod("alpha", dates: fresh_dates)
    write_log("alpha", "a-2026-10-10.log", ["[2026-10-10 06:00:01] ERROR RuntimeError: TTS quota",
      "[2026-10-10 06:00:09] RUN-OUTCOME status=error warnings=0 errors=2 first=RuntimeError: TTS quota",
      "[2026-10-10 09:00:01] Re-rendered 1 script(s)"], mtime: Time.new(2026, 10, 10, 9))
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+a-2026-10-10\.log: run failed: RuntimeError: TTS quota/, out)
  end

  # --- publish stderr (launchd_stderr.log, P3-2) ---

  def test_run_twitter_warning_in_three_publishes_reports_warn_with_count_and_since
    make_pod("alpha", dates: fresh_dates, sections: TWITTER)
    write_publish_log(publishes(%w[2026-10-08 2026-10-09 2026-10-10], CREDITS))
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+.*publish warning in last 3 publishes \(since 2026-10-08\): .*credits depleted/, out)
  end

  def test_run_twitter_warning_in_two_publishes_is_ok
    make_pod("alpha", dates: fresh_dates, sections: TWITTER)
    write_publish_log(publishes(%w[2026-10-09 2026-10-10], CREDITS))
    out, code = run_status
    assert_equal 0, code, out
  end

  def test_run_clean_latest_publish_breaks_the_streak
    make_pod("alpha", dates: fresh_dates, sections: TWITTER)
    write_publish_log(publishes(%w[2026-10-07 2026-10-08 2026-10-09], CREDITS) + publishes(%w[2026-10-10], nil))
    out, code = run_status
    assert_equal 0, code, out
  end

  def test_run_generate_errors_between_publishes_do_not_break_the_streak
    make_pod("alpha", dates: fresh_dates, sections: TWITTER)
    write_publish_log(publishes(%w[2026-10-07 2026-10-08], CREDITS) +
      ["[2026-10-09 19:19:21] ERROR RuntimeError: ScriptAgent failed after 4 attempts: Connection error.",
        "/x/lib/retryable.rb:35:in 'Retryable#with_retries'", "Generate failed with exit code 1"] +
      publishes(%w[2026-10-10], CREDITS))
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+.*last 3 publishes \(since 2026-10-07\)/, out)
  end

  def test_run_contiguous_rclone_lines_form_one_publish
    make_pod("alpha", dates: fresh_dates, sections: TWITTER)
    write_publish_log(%w[2026-10-08 2026-10-09 2026-10-10].flat_map { |d|
      [rclone_line(d), "#{d.tr("-", "/")} 16:52:09 NOTICE: second rclone line", CREDITS]
    })
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+.*last 3 publishes/, out)
  end

  def test_run_clean_publishes_on_adjacent_lines_stay_separate
    make_pod("alpha", dates: fresh_dates, sections: TWITTER)
    write_publish_log(publishes(%w[2026-10-04 2026-10-05 2026-10-06], nil) +
      publishes(%w[2026-10-07 2026-10-08 2026-10-09], CREDITS))
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+.*last 3 publishes \(since 2026-10-07\)/, out)
  end

  def test_run_twitter_warning_not_attributed_to_podcast_without_twitter_section
    make_pod("beta", dates: fresh_dates)
    File.write(File.join(@plist_dir, "com.podcastagent.beta.plist"), "<plist/>")
    write_publish_log(publishes(%w[2026-10-08 2026-10-09 2026-10-10], CREDITS))
    out, code = run_status
    assert_equal 0, code, out
  end

  def test_run_other_publish_warning_attributed_to_scheduled_podcast_only
    make_pod("alpha", dates: fresh_dates)
    make_pod("beta", dates: fresh_dates)
    File.write(File.join(@plist_dir, "com.podcastagent.beta.plist"), "<plist/>")
    write_publish_log(publishes(%w[2026-10-08 2026-10-09 2026-10-10], "Warning: site/feed regen failed: IOError: x"))
    out, code = run_status
    assert_equal 1, code
    assert_match(/beta\s+WARN\s+.*regen failed/, out)
    assert_match(/alpha\s+OK/, out)
  end

  def test_run_marked_publishes_attribute_warnings_by_podcast
    make_pod("alpha", dates: fresh_dates, sections: TWITTER)
    make_pod("beta", dates: fresh_dates, sections: TWITTER)
    File.write(File.join(@plist_dir, "com.podcastagent.beta.plist"), "<plist/>")
    write_publish_log(%w[2026-10-08 2026-10-09 2026-10-10].flat_map { |d|
      marked_publish("alpha", d, CREDITS) + marked_publish("beta", d, nil)
    })
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+.*publish warning in last 3 publishes \(since 2026-10-08\): .*credits depleted/, out)
    assert_match(/beta\s+OK/, out)
  end

  def test_run_marked_publish_warning_belongs_to_named_podcast_regardless_of_content
    make_pod("alpha", dates: fresh_dates)
    write_publish_log(%w[2026-10-08 2026-10-09 2026-10-10].flat_map { |d| marked_publish("alpha", d, CREDITS) })
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+.*last 3 publishes/, out)
  end

  def test_run_generate_warning_between_marked_publishes_not_counted
    make_pod("alpha", dates: fresh_dates, sections: TWITTER)
    File.write(File.join(@plist_dir, "com.podcastagent.alpha.plist"), "<plist/>")
    write_publish_log(%w[2026-10-08 2026-10-09 2026-10-10].flat_map { |d|
      ["Warning: guidelines.md: unknown section ## Foo"] + marked_publish("alpha", d, nil)
    } + ["Warning: guidelines.md: unknown section ## Foo"])
    out, code = run_status
    assert_equal 0, code, out
    refute_match(/guidelines/, out)
  end

  def test_run_streak_counts_across_legacy_and_marked_publishes
    make_pod("alpha", dates: fresh_dates, sections: TWITTER)
    write_publish_log(publishes(%w[2026-10-07 2026-10-08], CREDITS) +
      %w[2026-10-09 2026-10-10].flat_map { |d| marked_publish("alpha", d, CREDITS) })
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+.*last 4 publishes \(since 2026-10-07\)/, out)
  end

  def test_run_legacy_latest_superseded_by_later_marked_publish_not_reported
    # Once run.sh marks publishes, unnamed entries stop growing; a stale legacy
    # streak must not stay frozen as "latest" for a podcast with no named entry.
    make_pod("alpha", dates: fresh_dates, sections: TWITTER)
    write_publish_log(publishes(%w[2026-10-07 2026-10-08 2026-10-09], CREDITS) +
      marked_publish("beta", "2026-10-10", nil))
    out, code = run_status
    assert_equal 0, code, out
    refute_match(/credits depleted/, out)
  end

  def test_run_legacy_latest_still_reported_when_it_is_the_last_entry
    make_pod("alpha", dates: fresh_dates, sections: TWITTER)
    write_publish_log(publishes(%w[2026-10-07 2026-10-08 2026-10-09], CREDITS))
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+.*last 3 publishes \(since 2026-10-07\)/, out)
  end

  def test_run_mismatched_end_marker_does_not_close_named_entry
    make_pod("alpha", dates: fresh_dates)
    write_publish_log(%w[2026-10-08 2026-10-09 2026-10-10].flat_map { |d|
      stamp = "#{d.tr("-", "/")} 16:52:00"
      ["#{stamp} podgen publish alpha begin", "#{stamp} podgen publish beta end exit=0",
        CREDITS, "#{stamp} podgen publish alpha end exit=0"]
    })
    entries = publish_entries
    assert_equal %w[alpha alpha alpha], entries.map { it[:podcast] }
    assert(entries.all? { it[:warnings].values == [CREDITS] })
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+.*last 3 publishes/, out)
  end

  def test_parse_orphan_named_entry_closes_on_generate_line
    write_publish_log(["2026/10/09 16:52:00 podgen publish alpha begin",
      "[2026-10-10 07:00:01] ERROR RuntimeError: boom",
      "Warning: guidelines.md: unknown section ## Foo"])
    entries = publish_entries
    assert_equal [["alpha", {}]], entries.map { [it[:podcast], it[:warnings]] }
  end

  def test_parse_orphan_named_entry_closes_on_dated_line_of_a_later_day
    write_publish_log(["2026/10/09 16:52:00 podgen publish alpha begin",
      rclone_line("2026-10-10"), "Warning: guidelines.md: unknown section ## Foo"])
    entries = publish_entries
    assert_equal [["alpha", "2026-10-09", []], [nil, "2026-10-10", ["Warning: guidelines.md: unknown section ## Foo"]]],
      entries.map { [it[:podcast], it[:date], it[:warnings].values] }
  end

  def test_parse_named_entry_keeps_same_day_dated_lines
    write_publish_log(marked_publish("alpha", "2026-10-09", CREDITS))
    entries = publish_entries
    assert_equal [["alpha", [CREDITS]]], entries.map { [it[:podcast], it[:warnings].values] }
  end

  def test_run_publish_log_path_is_injectable
    make_pod("alpha", dates: fresh_dates, sections: TWITTER)
    path = File.join(@tmpdir, "elsewhere.log")
    File.write(path, publishes(%w[2026-10-08 2026-10-09 2026-10-10], CREDITS).join("\n"))
    code = nil
    out, = capture_io { code = status_command([], publish_log: path).run }
    assert_equal 1, code
    assert_match(/credits depleted/, out)
  end

  # --- announcement progress (Twitter, P3-2) ---

  def test_run_announcements_stalled_reports_warn_with_last_tweet_date
    make_pod("alpha", dates: fresh_dates, sections: TWITTER)
    make_episodes("alpha", %w[alpha-2026-08-19 alpha-2026-10-09 alpha-2026-10-10])
    write_tracker("alpha", %w[alpha-2026-08-19])
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+.*announcements stalled since 2026-08-19/, out)
    row = JSON.parse(run_status("--json").first).first
    assert_equal({"last_tweeted" => "2026-08-19", "newest_episode" => "2026-10-10", "stalled" => true}, row["announcements"])
  end

  def test_run_recent_tweet_within_since_is_ok
    make_pod("alpha", dates: fresh_dates, sections: TWITTER)
    make_episodes("alpha", %w[alpha-2026-10-05 alpha-2026-10-10])
    write_tracker("alpha", %w[alpha-2026-10-05])
    out, code = run_status
    assert_equal 0, code, out
    row = JSON.parse(run_status("--json").first).first
    assert_equal false, row["announcements"]["stalled"]
  end

  def test_run_announcements_ignore_languages_not_announced
    make_pod("alpha", dates: fresh_dates, extra: "- language:\n  - en\n  - es\n", sections: TWITTER)
    make_episodes("alpha", %w[alpha-2026-10-01 alpha-2026-10-10-es])
    write_tracker("alpha", %w[alpha-2026-10-01])
    out, code = run_status
    assert_equal 0, code, out
    assert_equal "2026-10-01", JSON.parse(run_status("--json").first).first["announcements"]["newest_episode"]
  end

  def test_run_never_tweeted_brand_new_show_is_ok
    make_pod("alpha", dates: fresh_dates, sections: TWITTER)
    make_episodes("alpha", %w[alpha-2026-10-09 alpha-2026-10-10])
    out, code = run_status
    assert_equal 0, code, out
    assert_nil JSON.parse(run_status("--json").first).first["announcements"]["last_tweeted"]
  end

  def test_run_never_tweeted_with_episode_older_than_since_reports_warn
    make_pod("alpha", dates: fresh_dates, sections: TWITTER)
    make_episodes("alpha", %w[alpha-2026-10-01 alpha-2026-10-10])
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+.*announcements never posted/, out)
  end

  def test_run_without_twitter_section_skips_announcement_check
    make_pod("alpha", dates: fresh_dates)
    make_episodes("alpha", %w[alpha-2026-08-19 alpha-2026-10-10])
    write_tracker("alpha", %w[alpha-2026-08-19])
    out, code = run_status
    assert_equal 0, code, out
    assert_nil JSON.parse(run_status("--json").first).first["announcements"]
  end

  def test_run_never_creates_tracker_file
    make_pod("alpha", dates: fresh_dates, sections: TWITTER)
    make_episodes("alpha", %w[alpha-2026-10-10])
    File.write(File.join(@tmpdir, "output", "alpha", "lingq_uploads.yml"), {"c1" => {"alpha-2026-10-10" => 1}}.to_yaml)
    run_status
    refute File.exist?(File.join(@tmpdir, "output", "alpha", "uploads.yml"))
  end

  # --- upload progress per platform (P7-1) ---

  def test_run_youtube_uploads_ten_days_behind_reports_warn
    make_pod("alpha", dates: fresh_dates, sections: YOUTUBE)
    make_episodes("alpha", %w[alpha-2026-09-30 alpha-2026-10-10])
    write_uploads("alpha", "youtube" => {"PL1" => {"alpha-2026-09-30" => "v1"}})
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+.*youtube uploads stalled since 2026-09-30 \(newest episode 2026-10-10\)/, out)
    row = JSON.parse(run_status("--json").first).first
    assert_equal({"youtube" => {"last_uploaded" => "2026-09-30", "newest_episode" => "2026-10-10", "stalled" => true,
                                "holes" => 0, "catching_up" => false, "recent_uploads" => 0, "behind" => 1,
                                "queued_behind" => nil}},
      row["uploads"])
  end

  def test_run_lingq_uploads_ten_days_behind_reports_warn
    make_pod("alpha", dates: fresh_dates, sections: LINGQ)
    make_episodes("alpha", %w[alpha-2026-09-30 alpha-2026-10-10])
    write_uploads("alpha", "lingq" => {"123" => {"alpha-2026-09-30" => 11}})
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+.*lingq uploads stalled since 2026-09-30/, out)
  end

  def test_run_uploads_within_since_window_are_ok
    make_pod("alpha", dates: fresh_dates, sections: YOUTUBE + LINGQ)
    make_episodes("alpha", %w[alpha-2026-10-05 alpha-2026-10-10])
    write_uploads("alpha", "youtube" => {"PL1" => {"alpha-2026-10-05" => "v1"}},
      "lingq" => {"123" => {"alpha-2026-10-10" => 11}})
    out, code = run_status
    assert_equal 0, code, out
  end

  def test_run_uploads_counted_per_configured_group_only
    make_pod("alpha", dates: fresh_dates, sections: YOUTUBE)
    make_episodes("alpha", %w[alpha-2026-09-30 alpha-2026-10-10])
    write_uploads("alpha", "youtube" => {"OTHER" => {"alpha-2026-10-10" => "v9"}, "PL1" => {"alpha-2026-09-30" => "v1"}})
    out, code = run_status
    assert_equal 1, code
    assert_match(/youtube uploads stalled since 2026-09-30/, out)
  end

  def test_run_youtube_never_uploaded_with_old_episode_reports_warn
    make_pod("alpha", dates: fresh_dates, sections: YOUTUBE)
    make_episodes("alpha", %w[alpha-2026-09-20 alpha-2026-10-10])
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+.*youtube uploads never made \(newest episode 2026-10-10\)/, out)
  end

  def test_run_no_upload_platform_configured_skips_check
    make_pod("alpha", dates: fresh_dates)
    make_episodes("alpha", %w[alpha-2026-08-01 alpha-2026-10-10])
    write_uploads("alpha", "youtube" => {"PL1" => {"alpha-2026-08-01" => "v1"}})
    out, code = run_status
    assert_equal 0, code, out
    assert_nil JSON.parse(run_status("--json").first).first["uploads"]
  end

  def test_run_uploads_stderr_not_authorized_reports_one_warn_line
    make_pod("alpha", dates: fresh_dates, sections: YOUTUBE)
    write_uploads_log(["  ✗ alpha-2026-10-10 skipped: YouTube not authorized: token file /x/y.json empty (0 bytes)",
      "  ✗ alpha-2026-10-09 skipped: YouTube not authorized: token file /x/y.json empty (0 bytes)"])
    out, code = run_status
    assert_equal 1, code
    assert_equal 1, out.scan("YouTube not authorized").size, out
    assert_match(/alpha\s+WARN\s+.*uploads_stderr\.log: YouTube not authorized/, out)
    refute_includes out, "/x/y.json"
  end

  def test_run_uploads_stderr_quota_exceeded_reports_warn_without_body
    make_pod("alpha", dates: fresh_dates, sections: YOUTUBE)
    write_uploads_log(["  ✗ alpha-2026-10-10 failed: uploadLimitExceeded: The user has exceeded the number " \
      "of videos they may upload. https://example.invalid/x"])
    out, code = run_status
    assert_equal 1, code
    assert_match(/uploads_stderr\.log: YouTube upload quota exceeded/, out)
    refute_includes out, "https://"
  end

  # P14-1 (Q-116): a video that went up without captions is named on the board
  def test_run_uploads_stderr_without_subtitles_reports_warn
    make_pod("alpha", dates: fresh_dates, sections: YOUTUBE)
    write_uploads_log(["  ⚠ alpha-2026-10-10: retranscription failed (RuntimeError: x), uploading without subtitles",
      "  ⚠ alpha-2026-10-10: uploaded without captions (no subtitles)"])
    out, code = run_status
    assert_equal 1, code
    assert_match(/uploads_stderr\.log: YouTube uploaded without captions/, out)
  end

  # The pre-upload "uploading without subtitles" line alone is no upload:
  # when upload_video then fails, nothing went up without captions.
  def test_run_uploads_stderr_failed_upload_is_not_labelled_without_captions
    make_pod("alpha", dates: fresh_dates, sections: YOUTUBE)
    write_uploads_log(["  ⚠ alpha-2026-10-10: retranscription failed (RuntimeError: x), uploading without subtitles",
      "  ✗ alpha-2026-10-10 failed: RuntimeError: upload broke"])
    out, = run_status
    refute_includes out, "uploaded without captions"
  end

  def test_run_uploads_stderr_captions_pending_reports_warn
    make_pod("alpha", dates: fresh_dates, sections: YOUTUBE)
    write_uploads_log(["  ⚠ alpha-2026-10-10: uploaded without captions (pending: captions), retried next batch"])
    out, = run_status
    assert_match(/uploads_stderr\.log: YouTube uploaded without captions/, out)
  end

  def test_run_uploads_stderr_older_than_since_is_ignored
    make_pod("alpha", dates: fresh_dates, sections: YOUTUBE)
    write_uploads_log(["  ✗ alpha-2026-09-01 skipped: YouTube not authorized: x"], mtime: Time.new(2026, 9, 1, 12))
    out, code = run_status
    assert_equal 0, code, out
  end

  def test_run_uploads_stderr_condition_before_a_newer_clean_batch_is_ignored
    make_pod("alpha", dates: fresh_dates, sections: YOUTUBE)
    lines = upload_batch("2026/10/08", ["  ✗ alpha-2026-10-08 failed: uploadLimitExceeded: x"]) +
      upload_batch("2026/10/09", ["  ✗ alpha-2026-10-09 skipped: YouTube not authorized: x"]) +
      upload_batch("2026/10/10", [])
    write_uploads_log(lines, marked: false)
    out, code = run_status
    assert_equal 0, code, out
  end

  def test_run_uploads_stderr_condition_after_last_marker_reports_warn
    make_pod("alpha", dates: fresh_dates, sections: YOUTUBE)
    lines = upload_batch("2026/10/09", []) +
      ["2026/10/10 17:00:00 podgen uploads alpha,beta begin", "  ✗ alpha-2026-10-10 failed: quotaExceeded: x"]
    write_uploads_log(lines, marked: false)
    out, code = run_status
    assert_equal 1, code
    assert_match(/uploads_stderr\.log: YouTube upload quota exceeded/, out)
  end

  def test_run_uploads_stderr_marker_with_empty_pod_list_is_still_a_batch
    make_pod("alpha", dates: fresh_dates, sections: YOUTUBE)
    lines = ["2026/10/10 17:00:00 podgen uploads  begin", "  ✗ alpha-2026-10-10 failed: quotaExceeded: x"]
    write_uploads_log(lines, marked: false)
    out, code = run_status
    assert_equal 1, code
    assert_match(/uploads_stderr\.log: YouTube upload quota exceeded/, out)
  end

  def test_run_uploads_stderr_without_any_marker_is_ignored
    make_pod("alpha", dates: fresh_dates, sections: YOUTUBE)
    write_uploads_log(["  ✗ alpha-2026-10-10 skipped: YouTube not authorized: x"], marked: false)
    out, code = run_status
    assert_equal 0, code, out
  end

  def test_upload_batch_script_brackets_the_batch_with_dated_markers
    script = File.read(Dir.glob(File.join(ROOT, "scripts", "run_upl*.sh")).first)
    assert_includes script, %(echo "$(date '+%Y/%m/%d %H:%M:%S') podgen uploads $PODS begin" >&2)
    assert_includes script, %(echo "$(date '+%Y/%m/%d %H:%M:%S') podgen uploads $PODS end exit=$UP_EXIT" >&2)
  end

  # Q-159 (12): a second batch refused while the first holds the lock ends
  # exit=3. The board names the skipped tick (OK level), reads conditions
  # from the running batch, and the running batch's stdout summary written
  # after the refused marker still counts.
  def test_run_refused_second_batch_reads_as_skipped_tick_not_failure
    catching_up_pod
    FileUtils.mkdir_p(File.join(@tmpdir, "logs"))
    File.write(File.join(@tmpdir, "logs", "uploads_stdout.log"), [
      "2026/10/10 10:30:00 podgen uploads alpha,beta begin", "uploads: priority mode across alpha, beta",
      "─── alpha ───", "2026/10/10 10:30:05 podgen uploads alpha,beta begin",
      "uploads: batch skipped: another batch was running", "─── summary ───", "  alpha: yt-uploaded 3",
      "uploads: total YT uploaded 3"
    ].join("\n") + "\n")
    write_uploads_log(["2026/10/10 10:30:00 podgen uploads alpha,beta begin",
      "2026/10/10 10:30:05 podgen uploads alpha,beta begin",
      "uploads: another uploads batch is running (lockfile: /x/output/uploads.lock)",
      "2026/10/10 10:30:06 podgen uploads alpha,beta end exit=3",
      "  ✗ alpha-2026-10-08 failed: uploadLimitExceeded: x",
      "2026/10/10 10:50:00 podgen uploads alpha,beta end exit=0"], marked: false)

    out, code = run_status

    assert_equal 0, code, out
    assert_match(/alpha\s+OK\s+.*youtube catching up: 3 uploaded in the last 7 d, 4 behind; batch stops at the daily quota/, out)
    assert_includes out, "uploads batch skipped 2026/10/10 10:30:05: another batch was running"
    refute_includes out, "stalled"
  end

  # Q-159 (12), buffered order: under launchd the running batch's stdout
  # reaches the file only at its exit, after the refused batch's marker and
  # skip line. The running batch's block keeps its own marker's date.
  def test_run_refused_second_batch_buffered_block_after_skip_still_counts
    catching_up_pod
    FileUtils.mkdir_p(File.join(@tmpdir, "logs"))
    File.write(File.join(@tmpdir, "logs", "uploads_stdout.log"), [
      "2026/10/10 10:30:00 podgen uploads alpha,beta begin", "2026/10/10 10:30:05 podgen uploads alpha,beta begin",
      "uploads: batch skipped: another batch was running", "uploads: priority mode across alpha, beta",
      "─── alpha ───", "─── summary ───", "  alpha: yt-uploaded 3", "uploads: total YT uploaded 3"
    ].join("\n") + "\n")
    write_uploads_log(["2026/10/10 10:30:00 podgen uploads alpha,beta begin",
      "2026/10/10 10:30:05 podgen uploads alpha,beta begin",
      "uploads: another uploads batch is running (lockfile: /x/output/uploads.lock)",
      "2026/10/10 10:30:06 podgen uploads alpha,beta end exit=3",
      "2026/10/10 10:50:00 podgen uploads alpha,beta end exit=0"], marked: false)

    out, code = run_status

    assert_equal 0, code, out
    assert_match(/alpha\s+OK\s+.*youtube catching up: 3 uploaded in the last 7 d, 4 behind/, out)
    refute_includes out, "stalled"
  end

  # Q-160 (11): N refused ticks inside one running batch, streamed and
  # buffered stdout: every one is skipped, the running block keeps counting.
  def test_run_two_refused_ticks_inside_one_streamed_batch_still_count
    catching_up_pod
    FileUtils.mkdir_p(File.join(@tmpdir, "logs"))
    File.write(File.join(@tmpdir, "logs", "uploads_stdout.log"), [
      "2026/10/10 10:30:00 podgen uploads alpha,beta begin", "uploads: priority mode across alpha, beta",
      "─── alpha ───", "2026/10/10 10:40:00 podgen uploads alpha,beta begin",
      "uploads: batch skipped: another batch was running", "  ✓ one",
      "2026/10/10 10:50:00 podgen uploads alpha,beta begin",
      "uploads: batch skipped: another batch was running", "─── summary ───", "  alpha: yt-uploaded 3",
      "uploads: total YT uploaded 3"
    ].join("\n") + "\n")
    write_uploads_log(["2026/10/10 10:30:00 podgen uploads alpha,beta begin",
      *refused_tick("2026/10/10 10:40:00", exit: 3), *refused_tick("2026/10/10 10:50:00", exit: 3),
      "2026/10/10 11:00:00 podgen uploads alpha,beta end exit=0"], marked: false)

    out, code = run_status

    assert_equal 0, code, out
    assert_match(/alpha\s+OK\s+.*youtube catching up: 3 uploaded in the last 7 d, 4 behind/, out)
    assert_includes out, "uploads batch skipped 2026/10/10 10:50:00: another batch was running"
  end

  def test_run_two_refused_ticks_before_a_buffered_block_still_count
    catching_up_pod
    FileUtils.mkdir_p(File.join(@tmpdir, "logs"))
    File.write(File.join(@tmpdir, "logs", "uploads_stdout.log"), [
      "2026/10/10 10:30:00 podgen uploads alpha,beta begin",
      "2026/10/10 10:40:00 podgen uploads alpha,beta begin", "uploads: batch skipped: another batch was running",
      "2026/10/10 10:50:00 podgen uploads alpha,beta begin", "uploads: batch skipped: another batch was running",
      "uploads: priority mode across alpha, beta", "─── alpha ───", "─── summary ───", "  alpha: yt-uploaded 3",
      "uploads: total YT uploaded 3"
    ].join("\n") + "\n")
    write_uploads_log(["2026/10/10 10:30:00 podgen uploads alpha,beta begin",
      *refused_tick("2026/10/10 10:40:00", exit: 3), *refused_tick("2026/10/10 10:50:00", exit: 3),
      "2026/10/10 11:00:00 podgen uploads alpha,beta end exit=0"], marked: false)

    out, code = run_status

    assert_equal 0, code, out
    assert_match(/alpha\s+OK\s+.*youtube catching up: 3 uploaded in the last 7 d, 4 behind/, out)
  end

  # Q-160 (11): logs from before the skip line (a refusal exited 1 and
  # printed nothing to stdout): the stderr refusal line marks the tick, so
  # its stdout marker no longer cuts the running batch's block, nor does its
  # begin marker open the latest batch.
  def test_run_old_refused_tick_without_stdout_skip_line_does_not_cut_the_block
    catching_up_pod
    FileUtils.mkdir_p(File.join(@tmpdir, "logs"))
    File.write(File.join(@tmpdir, "logs", "uploads_stdout.log"), [
      "2026/10/10 10:30:00 podgen uploads alpha,beta begin", "uploads: priority mode across alpha, beta",
      "─── alpha ───", "2026/10/10 10:40:00 podgen uploads alpha,beta begin", "─── summary ───",
      "  alpha: yt-uploaded 3", "uploads: total YT uploaded 3"
    ].join("\n") + "\n")
    write_uploads_log(["2026/10/10 10:30:00 podgen uploads alpha,beta begin",
      *refused_tick("2026/10/10 10:40:00", exit: 1),
      "  ✗ alpha-2026-10-08 failed: uploadLimitExceeded: x",
      "2026/10/10 11:00:00 podgen uploads alpha,beta end exit=0"], marked: false)

    out, code = run_status

    assert_equal 0, code, out
    assert_match(/alpha\s+OK\s+.*youtube catching up: 3 uploaded in the last 7 d, 4 behind; batch stops at the daily quota/, out)
    assert_includes out, "uploads batch skipped 2026/10/10 10:40:00: another batch was running"
  end

  def test_run_skipped_tick_before_a_newer_batch_is_not_named
    current_youtube_pod
    write_uploads_log(["2026/10/09 10:30:00 podgen uploads alpha,beta begin",
      "2026/10/09 10:30:01 podgen uploads alpha,beta end exit=3"] + upload_batch("2026/10/10", []), marked: false)

    out, code = run_status

    assert_equal 0, code, out
    refute_includes out, "skipped"
  end

  # --- P34-8: the latest batch's site sync, LingQ phase and exit code ---

  SYNC_FAILED = "uploads_stderr.log: R2 sync failed (site not updated; LingQ/YouTube skipped)"

  def test_latest_batch_r2_sync_failed_is_warn
    make_pod("alpha", dates: fresh_dates, sections: LINGQ)
    write_uploads_log(["uploads: alpha R2 sync FAILED — skipping LingQ + YT for this pod"])
    out, code = run_status

    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+/, out)
    assert_includes out, SYNC_FAILED
    assert_includes out, "→ next: read logs/uploads_stderr.log, then podgen publish alpha"
  end

  def test_latest_batch_r2_sync_failed_of_another_show_is_not_a_finding
    make_pod("alpha", dates: fresh_dates, sections: LINGQ)
    write_uploads_log(["uploads: beta R2 sync FAILED — skipping LingQ + YT for this pod"])
    out, code = run_status

    assert_equal 0, code, out
    refute_includes out, "R2 sync failed"
  end

  def test_r2_sync_failed_before_a_newer_clean_batch_is_not_a_finding
    make_pod("alpha", dates: fresh_dates, sections: LINGQ)
    lines = upload_batch("2026/10/09", ["uploads: alpha R2 sync FAILED"]) + upload_batch("2026/10/10", [])
    write_uploads_log(lines, marked: false)
    out, code = run_status

    assert_equal 0, code, out
  end

  def test_latest_batch_lingq_failed_is_warn
    make_pod("alpha", dates: fresh_dates, sections: LINGQ)
    write_uploads_log(["  ✗ alpha-2026-10-10 failed: RuntimeError: LingQ upload failed",
      "uploads: alpha LingQ upload FAILED (1 error(s))"])
    out, code = run_status

    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+.*uploads_stderr\.log: LingQ upload failed \(1 error\(s\)\)/, out)
    assert_includes out, "→ next: read logs/uploads_stderr.log, then podgen publish alpha --lingq"
  end

  def test_latest_batch_unexplained_nonzero_exit_is_warn_for_each_show_of_the_batch
    make_pod("alpha", dates: fresh_dates)
    make_pod("gamma", dates: fresh_dates)
    write_uploads_log(["2026/10/10 17:00:00 podgen uploads alpha,beta begin", "boom",
      "2026/10/10 17:20:00 podgen uploads alpha,beta end exit=1"], marked: false)
    out, code = run_status

    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+.*uploads_stderr\.log: uploads batch ended exit=1/, out)
    assert_match(/gamma\s+OK/, out, "a show outside the batch is not affected")
  end

  def test_latest_batch_exit_explained_by_another_show_failure_is_not_a_finding
    make_pod("alpha", dates: fresh_dates)
    write_uploads_log(["2026/10/10 17:00:00 podgen uploads alpha,beta begin", "uploads: beta R2 sync FAILED",
      "2026/10/10 17:20:00 podgen uploads alpha,beta end exit=1"], marked: false)
    out, code = run_status

    assert_equal 0, code, out
    refute_includes out, "exit=1"
  end

  def test_latest_batch_still_running_has_no_exit_finding
    make_pod("alpha", dates: fresh_dates)
    write_uploads_log(["2026/10/10 17:00:00 podgen uploads alpha,beta begin", "boom"], marked: false)
    out, code = run_status

    assert_equal 0, code, out
  end

  # P34-10 (7): a window of fewer than one run is a usage error, refused
  # before any show is read (it used to turn every show WARN and exit 1).
  def test_runs_below_one_is_a_usage_error
    make_pod("alpha", dates: fresh_dates)
    %w[0 -1].each do |n|
      error = assert_raises(OptionParser::InvalidArgument, n) { status_command(["--runs", n]) }
      assert_includes error.message, "--runs #{n}"
    end

    code = nil
    _out, err = capture_io { code = PodgenCLI.run(%w[status --runs 0]) }
    assert_equal 2, code
    assert_match(/\Astatus: invalid argument: --runs 0/, err)
    refute_match(/\.rb:\d+:in /, err, "no backtrace")
  end

  def test_run_uploads_stderr_ignored_for_podcast_without_youtube
    make_pod("alpha", dates: fresh_dates)
    write_uploads_log(["  ✗ beta-2026-10-10 skipped: YouTube not authorized: x"])
    out, code = run_status
    assert_equal 0, code, out
  end

  # --- P25-2: a story show's hunspell dictionary ---

  STORY = "\n## Audio\n- language: es\n\n## Vocabulary\n- level: B1\n"

  def test_board_names_a_show_whose_dictionary_is_missing
    make_pod("alpha", dates: fresh_dates, extra: "- type: language\n", sections: STORY)
    dicts = File.join(@tmpdir, "dicts")
    FileUtils.mkdir_p(dicts)
    out, code = Tell::Hunspell.stub(:dict_dirs, [dicts]) { run_status }
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+.*no hunspell dictionary for 'es' \(es_ES\)/, out)

    %w[es_ES.dic es_ES.aff].each { File.write(File.join(dicts, it), "") }
    out, code = Tell::Hunspell.stub(:dict_dirs, [dicts]) { run_status }
    assert_equal 0, code, out
    refute_match(/hunspell/, out)
  end

  def test_board_news_show_has_no_dictionary_finding
    make_pod("alpha", dates: fresh_dates)
    out, code = Tell::Hunspell.stub(:dict_dirs, []) { run_status }
    assert_equal 0, code, out
    refute_match(/dictionary/, out)
  end

  # --- P26-4: how often automatic story trims were corrected ---

  # methods oldest first, one archive record each, per feed
  def write_trims(name, feeds)
    archive = File.join(@tmpdir, "output", name, "archive")
    FileUtils.mkdir_p(archive)
    n = 0
    feeds.each do |feed, methods|
      methods.each do |method|
        n += 1
        record = {"feed_key" => feed, "source_duration" => 100.0, "kept_segments" => [[1.0, 99.0]],
                  "recorded_at" => format("2026-09-%02dT00:00:00Z", n)}
        record["method"] = method if method
        File.write(File.join(archive, format("#{name}-2026-09-%02d.trim.yml", n)), record.to_yaml)
      end
    end
  end

  def test_board_trim_line_counts_accepted_and_corrected_per_feed
    make_pod("alpha", dates: fresh_dates)
    write_trims("alpha", "host.example/a" => %w[auto reviewed auto corrected auto auto],
      "host.example/b" => %w[auto reviewed], "host.example/c" => %w[manual manual manual manual manual])
    out, code = run_status

    assert_equal 0, code, out
    assert_match(/alpha\s+OK\s+.*trims: 7\/8 accepted unchanged, 1 corrected \(host\.example\/a 5\/6\)/, out)
  end

  def test_board_trim_line_warns_when_a_feed_is_corrected_too_often
    make_pod("alpha", dates: fresh_dates)
    # the last 10 of feed a hold 4 corrections (40 %); 14 older ones are clean
    write_trims("alpha", "host.example/a" => %w[auto] * 14 + %w[corrected auto corrected auto corrected auto auto
      corrected auto auto])
    out, code = run_status

    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+.*trims of host\.example\/a: 4 of the last 10 corrected/, out)
    assert_match(/trims: 16\/20 accepted unchanged, 4 corrected/, out)
  end

  def test_board_trim_line_three_corrections_in_ten_do_not_warn
    make_pod("alpha", dates: fresh_dates)
    write_trims("alpha", "host.example/a" => %w[corrected auto corrected auto corrected auto auto auto auto auto])
    out, code = run_status

    assert_equal 0, code, out
    assert_match(/trims: 7\/10 accepted unchanged, 3 corrected \(host\.example\/a 7\/10\)/, out)
  end

  def test_board_no_trim_line_without_enough_automatic_records
    make_pod("alpha", dates: fresh_dates)
    write_trims("alpha", "host.example/a" => %w[auto auto corrected auto] + [nil, nil, "manual"])
    out, code = run_status

    assert_equal 0, code, out
    refute_match(/trims/, out)

    make_pod("beta", dates: fresh_dates)
    out, = run_status("beta")
    refute_match(/trims/, out)
  end

  # --- YouTube consent age (Q-102, P11-2) ---

  CONSENT_WARN = "youtube consent 6 d old — the token expires on day 7 while the OAuth app is in testing; " \
    "re-consent from a terminal: podgen youtube-auth"

  def test_run_youtube_consent_six_days_old_reports_warn
    make_pod("alpha", dates: fresh_dates, sections: YOUTUBE)
    File.write(@token_file, "{}\n")
    YouTubeConsent.record!(@token_file, Time.new(2026, 10, 5, 10, 30))
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+/, out)
    assert_includes out, CONSENT_WARN
  end

  def test_run_youtube_consent_sidecar_without_token_is_not_a_finding
    make_pod("alpha", dates: fresh_dates, sections: YOUTUBE)
    YouTubeConsent.record!(@token_file, Time.new(2026, 10, 1, 10, 30))
    out, = run_status
    refute_match(/youtube consent/, out)
  end

  def test_run_youtube_consent_five_days_old_is_not_a_finding
    make_pod("alpha", dates: fresh_dates, sections: YOUTUBE)
    File.write(@token_file, "{}\n")
    YouTubeConsent.record!(@token_file, Time.new(2026, 10, 6, 10, 30))
    out, = run_status
    refute_match(/youtube consent/, out)
  end

  def test_run_youtube_consent_old_but_app_published_is_not_a_finding
    make_pod("alpha", dates: fresh_dates, sections: YOUTUBE, extra: "- youtube_app_published: true\n")
    File.write(@token_file, "{}\n")
    YouTubeConsent.record!(@token_file, Time.new(2026, 10, 1, 10, 30))
    out, = run_status
    refute_match(/youtube consent/, out)
  end

  def test_run_youtube_consent_ignored_for_podcast_without_youtube
    make_pod("alpha", dates: fresh_dates)
    File.write(@token_file, "{}\n")
    YouTubeConsent.record!(@token_file, Time.new(2026, 10, 1, 10, 30))
    out, code = run_status
    assert_equal 0, code, out
  end

  # --- catching up: the batch stdout counts uploads (P10-3, Q-85) ---

  def test_run_youtube_behind_but_uploading_in_window_reports_ok_catching_up_with_quota
    catching_up_pod
    write_upload_batches([["2026/10/01", ["  alpha: yt-uploaded 5"], []],
      ["2026/10/09", ["  alpha: yt-uploaded 4", "  beta: yt-uploaded 2"], []],
      ["2026/10/10", ["  alpha: yt-uploaded 6 (1 yt-errors)"], ["  ✗ alpha-2026-10-08 failed: uploadLimitExceeded: x"]]],
      legacy: ["  alpha: yt-uploaded 7"])
    out, code = run_status
    assert_equal 0, code, out
    assert_match(/alpha\s+OK\s+youtube catching up: 10 uploaded in the last 7 d, 4 behind; batch stops at the daily quota/, out)
    refute_includes out, "stalled"
    refute_includes out, "quota exceeded"
    row = JSON.parse(run_status("--json").first).first
    assert_equal({"last_uploaded" => "2026-09-21", "newest_episode" => "2026-10-10", "stalled" => false,
                  "holes" => 0, "catching_up" => true, "recent_uploads" => 10, "behind" => 4,
                  "queued_behind" => nil}, row["uploads"]["youtube"])
  end

  def test_run_youtube_catching_up_without_quota_has_no_quota_clause
    catching_up_pod
    write_upload_batches([["2026/10/10", ["  alpha: yt-uploaded 3"], []]])
    out, code = run_status
    assert_equal 0, code, out
    assert_match(/youtube catching up: 3 uploaded in the last 7 d, 4 behind; newest/, out)
  end

  def test_run_youtube_behind_with_zero_uploads_in_window_reports_stalled_and_quota
    catching_up_pod
    write_upload_batches([["2026/10/01", ["  alpha: yt-uploaded 5"], []],
      ["2026/10/10", ["  alpha: yt-uploaded 0 (1 yt-errors)"], ["  ✗ alpha-2026-10-08 failed: uploadLimitExceeded: x"]]])
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+.*youtube uploads stalled since 2026-09-21 \(newest episode 2026-10-10\)/, out)
    assert_match(/uploads_stderr\.log: YouTube upload quota exceeded/, out)
    refute_includes out, "catching up"
  end

  # CRPR round 1 W2: stdout blocks are dated by the stdout marker before them.
  def test_run_batch_without_stdout_block_does_not_shift_older_block_into_window
    catching_up_pod
    write_upload_batches([["2026/09/25", ["  alpha: yt-uploaded 5"], []], ["2026/10/09", nil, []]])
    out, code = run_status
    assert_equal 1, code
    assert_match(/youtube uploads stalled since 2026-09-21/, out)
    refute_includes out, "catching up"
  end

  def test_run_legacy_stdout_without_markers_pairs_blocks_by_stderr_position
    catching_up_pod
    write_upload_batches([["2026/09/25", ["  alpha: yt-uploaded 5"], []], ["2026/10/09", ["  alpha: yt-uploaded 3"], []]],
      stdout_markers: false)
    out, = run_status
    assert_match(/youtube catching up: 3 uploaded in the last 7 d, 4 behind/, out)
  end

  # Q-160 (11): a refused tick wrote no stdout block, so its stderr marker
  # takes no part in pairing legacy blocks (today: the 10-01 block's
  # uploads land on the refused tick's 10-05 and read as recent).
  def test_run_legacy_pairing_skips_refused_tick_markers
    catching_up_pod
    FileUtils.mkdir_p(File.join(@tmpdir, "logs"))
    File.write(File.join(@tmpdir, "logs", "uploads_stdout.log"),
      (upload_block(["  alpha: yt-uploaded 3"]) + upload_block(["  alpha: yt-uploaded 0"])).join("\n") + "\n")
    write_uploads_log(upload_batch("2026/10/01", []) + refused_tick("2026/10/05 10:30:00", exit: 1) +
      upload_batch("2026/10/09", []), marked: false)
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+.*youtube uploads stalled since 2026-09-21/, out)
  end

  def test_run_legacy_blocks_before_first_stdout_marker_pair_with_older_stderr_markers
    catching_up_pod
    write_uploads_log(upload_batch("2026/10/05", []) + upload_batch("2026/10/09", []) + upload_batch("2026/10/10", []),
      marked: false)
    File.write(File.join(@tmpdir, "logs", "uploads_stdout.log"),
      (upload_block(["  alpha: yt-uploaded 9"]) + upload_block(["  alpha: yt-uploaded 2"]) +
        ["2026/10/10 17:00:00 podgen uploads alpha,beta begin"] + upload_block(["  alpha: yt-uploaded 4"])).join("\n") + "\n")
    out, = run_status
    # 10/05 → 9 and 10/09 → 2 by position among the pre-marker batches, 10/10 → 4 by its own marker
    assert_match(/youtube catching up: 15 uploaded in the last 7 d/, out)
  end

  # P10-3b: another show drained the batch's quota in the window; this one
  # waits its turn in priority order, which is not a failure.
  def test_run_youtube_stalled_while_another_show_uploads_reports_ok_queued_behind
    catching_up_pod
    write_upload_batches([["2026/10/09", ["  beta: yt-uploaded 4", "  alpha: yt-uploaded 0 (1 yt-errors)"], []],
      ["2026/10/10", ["  beta: yt-uploaded 6", "  gamma: yt-uploaded 2"],
        ["  ✗ beta-2026-10-08 failed: uploadLimitExceeded: x"]]])
    out, code = run_status
    assert_equal 0, code, out
    assert_match(/alpha\s+OK\s+youtube queued behind beta \(priority mode\): 0 uploaded in the last 7 d, 4 behind; newest/, out)
    refute_includes out, "stalled"
    refute_includes out, "quota exceeded"
    yt = JSON.parse(run_status("--json").first).first["uploads"]["youtube"]
    assert_equal ["beta", false, false], [yt["queued_behind"], yt["stalled"], yt["catching_up"]]
  end

  def test_run_youtube_stalled_with_other_show_progress_only_outside_window_reports_warn
    catching_up_pod
    write_upload_batches([["2026/10/01", ["  beta: yt-uploaded 10"], []],
      ["2026/10/10", ["  beta: yt-uploaded 0 (1 yt-errors)"], ["  ✗ beta-2026-10-08 failed: uploadLimitExceeded: x"]]])
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+.*youtube uploads stalled since 2026-09-21/, out)
    assert_match(/uploads_stderr\.log: YouTube upload quota exceeded/, out)
    refute_includes out, "queued behind"
    assert_nil JSON.parse(run_status("--json").first).first["uploads"]["youtube"]["queued_behind"]
  end

  # P10-3c: the shared quota stop warns only while the batch is stuck.
  def test_run_current_show_gets_no_quota_line_when_another_show_progressed
    current_youtube_pod
    write_upload_batches([["2026/10/10", ["  beta: yt-uploaded 10"], ["  ✗ beta-2026-10-08 failed: uploadLimitExceeded: x"]]])
    out, code = run_status
    assert_equal 0, code, out
    assert_match(/alpha\s+OK\s+newest 2026-10-10/, out)
    refute_includes out, "quota"
  end

  def test_run_current_show_quota_warns_when_no_show_progressed
    current_youtube_pod
    write_upload_batches([["2026/10/01", ["  beta: yt-uploaded 10"], []],
      ["2026/10/10", ["  beta: yt-uploaded 0 (1 yt-errors)"], ["  ✗ beta-2026-10-08 failed: uploadLimitExceeded: x"]]])
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+uploads_stderr\.log: YouTube upload quota exceeded/, out)
  end

  def test_run_not_authorized_still_warns_when_another_show_progressed
    current_youtube_pod
    write_upload_batches([["2026/10/10", ["  beta: yt-uploaded 10"], ["  ✗ alpha-2026-10-10 skipped: YouTube not authorized: x"]]])
    out, code = run_status
    assert_equal 1, code
    assert_match(/uploads_stderr\.log: YouTube not authorized/, out)
  end

  def test_run_served_feed_behind_for_unscheduled_show_is_owner_paced_ok
    make_pod("alpha", dates: fresh_dates, extra: BASE_URL)
    make_episodes("alpha", %w[alpha-2026-10-07 alpha-2026-10-10])
    @feed_fetcher = ->(_url) { feed_xml("Wed, 07 Oct 2026 06:00:00 +0200") }
    out, code = run_status
    assert_equal 0, code, out
    assert_match(/alpha\s+OK\s+local ahead of served by 3d \(owner-paced\)/, out)
    refute_includes out, "served feed behind"
  end

  # --- mid-gap upload holes (P10-4, Q-83) ---

  def test_run_untracked_episode_inside_uploaded_range_reports_hole_warn
    make_pod("alpha", dates: fresh_dates, sections: YOUTUBE)
    make_episodes("alpha", %w[alpha-2026-08-01 alpha-2026-08-20 alpha-2026-09-11 alpha-2026-10-10])
    tracked = {"alpha-2026-08-01" => "v1", "alpha-2026-08-20" => "v2", "alpha-2026-10-10" => "v4"}
    write_uploads("alpha", "youtube" => {"PL1" => tracked})
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+youtube: 1 untracked episode\(s\) inside the uploaded range, oldest alpha-2026-09-11/, out)
    assert_equal 1, JSON.parse(run_status("--json").first).first["uploads"]["youtube"]["holes"]
  end

  def test_run_lingq_holes_counted_with_oldest_named
    make_pod("alpha", dates: fresh_dates, sections: LINGQ)
    make_episodes("alpha", %w[alpha-2026-08-01 alpha-2026-08-20 alpha-2026-09-11 alpha-2026-10-10])
    write_uploads("alpha", "lingq" => {"123" => {"alpha-2026-08-01" => 1, "alpha-2026-10-10" => 4}})
    out, code = run_status
    assert_equal 1, code
    assert_match(/lingq: 2 untracked episode\(s\) inside the uploaded range, oldest alpha-2026-08-20/, out)
  end

  def test_run_backlog_after_newest_tracked_is_never_a_hole
    make_pod("alpha", dates: fresh_dates, sections: YOUTUBE)
    make_episodes("alpha", %w[alpha-2026-08-01 alpha-2026-08-20 alpha-2026-09-11 alpha-2026-10-10])
    write_uploads("alpha", "youtube" => {"PL1" => {"alpha-2026-08-01" => "v1", "alpha-2026-08-20" => "v2"}})
    out, = run_status
    refute_includes out, "inside the uploaded range"
    assert_equal 0, JSON.parse(run_status("--json").first).first["uploads"]["youtube"]["holes"]
  end

  def test_run_recent_untracked_episode_inside_range_is_not_a_hole_yet
    make_pod("alpha", dates: fresh_dates, sections: YOUTUBE)
    make_episodes("alpha", %w[alpha-2026-09-01 alpha-2026-10-04 alpha-2026-10-05 alpha-2026-10-10])
    write_uploads("alpha", "youtube" => {"PL1" => {"alpha-2026-09-01" => "v1", "alpha-2026-10-10" => "v2"}})
    out, code = run_status
    assert_equal 0, code, out
    refute_includes out, "inside the uploaded range"
  end

  # --- served feed read-back (P7-2) ---

  def test_run_served_feed_five_days_behind_local_reports_warn
    make_pod("alpha", dates: fresh_dates, extra: BASE_URL)
    File.write(File.join(@plist_dir, "com.podcastagent.alpha.plist"), "<plist/>") # scheduled: the lag escalates
    make_episodes("alpha", %w[alpha-2026-10-05 alpha-2026-10-10])
    seen = nil
    @feed_fetcher = ->(url) { (seen = url) && feed_xml("Mon, 05 Oct 2026 06:00:00 +0200") }
    out, code = run_status
    assert_equal 1, code
    assert_equal "https://media.example.com/alpha/feed.xml", seen
    assert_match(/alpha\s+WARN\s+.*served feed behind local by 5d \(served 2026-10-05, local 2026-10-10\)/, out)
  end

  def test_run_served_feed_fetch_socket_error_reports_warn_naming_class
    make_pod("alpha", dates: fresh_dates, extra: BASE_URL)
    make_episodes("alpha", %w[alpha-2026-10-10])
    @feed_fetcher = ->(_url) { raise SocketError, "getaddrinfo: secret-ish detail" }
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+.*served feed fetch failed: SocketError/, out)
    refute_includes out, "getaddrinfo"
  end

  def test_run_served_feed_host_down_is_fetched_once_but_warns_every_podcast
    make_pod("alpha", dates: fresh_dates, extra: BASE_URL)
    make_pod("beta", dates: fresh_dates, extra: "- base_url: https://media.example.com/beta\n")
    make_episodes("alpha", %w[alpha-2026-10-10])
    make_episodes("beta", %w[beta-2026-10-10])
    calls = 0
    @feed_fetcher = ->(_url) {
      calls += 1
      raise SocketError, "down"
    }
    out, code = run_status
    assert_equal 1, code
    assert_equal 2, calls # one attempt + one retry for the host, not per podcast
    assert_equal 2, out.scan("served feed fetch failed: SocketError").size, out
  end

  def test_run_served_feed_http_status_error_reports_code_only
    make_pod("alpha", dates: fresh_dates, extra: BASE_URL)
    make_episodes("alpha", %w[alpha-2026-10-10])
    write_tracker("alpha", %w[alpha-2026-10-09]) # published once: a 404 is a failure (Q-155)
    @feed_fetcher = ->(_url) { raise ServedFeed::StatusError, "HTTP 404" }
    out, code = run_status
    assert_equal 1, code
    assert_match(/served feed fetch failed: HTTP 404/, out)
  end

  # --- never-published shows (Q-155, P20-2) ---

  # ruby_world shape: base_url set, served feed 404, nothing in uploads.yml
  # and no scheduled publish logged: never published, not a failure.
  def test_run_served_feed_404_without_publish_record_reports_unpublished_exit_zero
    make_pod("ruby_world", dates: %w[2026-10-08 2026-10-09 2026-10-10],
      extra: "- base_url: https://media.example.com/ruby_world\n")
    make_episodes("ruby_world", %w[ruby_world-2026-10-10])
    @feed_fetcher = ->(_url) { raise ServedFeed::StatusError, "HTTP 404" }
    out, code = run_status
    assert_equal 0, code, out
    assert_match(/ruby_world\s+UNPUBLISHED\s+served feed HTTP 404 and no publish record \(uploads\.yml empty, no logged publish\)/, out)
  end

  def test_run_json_unpublished_show_keeps_key_set
    make_pod("alpha", dates: fresh_dates, extra: BASE_URL)
    make_episodes("alpha", %w[alpha-2026-10-10])
    @feed_fetcher = ->(_url) { raise ServedFeed::StatusError, "HTTP 404" }
    rows = JSON.parse(run_status("--json").first)
    assert_equal JSON_KEYS, rows.first.keys.sort
    assert_equal "UNPUBLISHED", rows.first["verdict"]
  end

  def test_run_served_feed_404_after_a_logged_publish_reports_warn
    make_pod("alpha", dates: fresh_dates, extra: BASE_URL)
    make_episodes("alpha", %w[alpha-2026-10-10])
    write_publish_log(marked_publish("alpha", "2026-10-09", nil))
    @feed_fetcher = ->(_url) { raise ServedFeed::StatusError, "HTTP 404" }
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+.*served feed fetch failed: HTTP 404/, out)
  end

  def test_run_served_feed_403_without_publish_record_still_warns
    make_pod("alpha", dates: fresh_dates, extra: BASE_URL)
    make_episodes("alpha", %w[alpha-2026-10-10])
    @feed_fetcher = ->(_url) { raise ServedFeed::StatusError, "HTTP 403" }
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+.*served feed fetch failed: HTTP 403/, out)
  end

  def test_run_served_feed_one_day_behind_is_ok
    make_pod("alpha", dates: fresh_dates, extra: BASE_URL)
    make_episodes("alpha", %w[alpha-2026-10-09 alpha-2026-10-10])
    @feed_fetcher = ->(_url) { feed_xml("Fri, 09 Oct 2026 16:31:00 +0200") }
    out, code = run_status
    assert_equal 0, code, out
  end

  def test_run_served_feed_utc_date_one_day_ahead_of_local_is_ok
    # An evening episode re-expressed in UTC carries the next day's date
    # (20:53 -0600 on the 10th = 02:53 +0000 on the 11th).
    make_pod("alpha", dates: fresh_dates, extra: BASE_URL)
    File.write(File.join(@plist_dir, "com.podcastagent.alpha.plist"), "<plist/>") # scheduled: a lag would WARN
    make_episodes("alpha", %w[alpha-2026-10-09 alpha-2026-10-10])
    @feed_fetcher = ->(_url) { feed_xml("Sun, 11 Oct 2026 02:53:27 +0000") }
    out, code = run_status
    assert_equal 0, code, out
    refute_includes out, "served feed"
  end

  def test_run_served_feed_ignores_future_dated_local_episodes
    make_pod("alpha", dates: fresh_dates, extra: BASE_URL)
    make_episodes("alpha", %w[alpha-2026-10-10 alpha-2026-10-13])
    @feed_fetcher = ->(_url) { feed_xml("Sat, 10 Oct 2026 06:00:00 +0200") }
    out, code = run_status
    assert_equal 0, code, out
  end

  def test_run_served_feed_compares_primary_language_only
    make_pod("alpha", dates: fresh_dates, extra: BASE_URL + "- language:\n  - en\n  - es\n")
    make_episodes("alpha", %w[alpha-2026-10-05 alpha-2026-10-10-es])
    @feed_fetcher = ->(_url) { feed_xml("Mon, 05 Oct 2026 06:00:00 +0200") }
    out, code = run_status
    assert_equal 0, code, out
  end

  # --- translated feeds (Q-127, P20-3) ---

  def es_feeds = BASE_URL + "- language:\n  - en\n  - es\n"

  def test_run_translated_feed_five_days_behind_reports_warn_naming_it
    make_pod("alpha", dates: fresh_dates, extra: es_feeds)
    File.write(File.join(@plist_dir, "com.podcastagent.alpha.plist"), "<plist/>")
    make_episodes("alpha", %w[alpha-2026-10-10 alpha-2026-10-05-es alpha-2026-10-10-es])
    seen = []
    @feed_fetcher = ->(url) {
      seen << url
      feed_xml(url.end_with?("/feed-es.xml") ? "Mon, 05 Oct 2026 06:00:00 +0200" : "Sat, 10 Oct 2026 06:00:00 +0200")
    }
    out, code = run_status
    assert_equal 1, code
    assert_equal %w[https://media.example.com/alpha/feed.xml https://media.example.com/alpha/feed-es.xml], seen
    assert_match(/alpha\s+WARN\s+served feed-es\.xml behind local by 5d \(served 2026-10-05, local 2026-10-10\)$/, out)
  end

  def test_run_every_translated_feed_current_is_ok
    make_pod("alpha", dates: fresh_dates, extra: es_feeds + "  - it\n")
    File.write(File.join(@plist_dir, "com.podcastagent.alpha.plist"), "<plist/>")
    make_episodes("alpha", %w[alpha-2026-10-10 alpha-2026-10-10-es alpha-2026-10-09-it])
    seen = []
    @feed_fetcher = ->(url) { (seen << url) && feed_xml("Fri, 09 Oct 2026 16:31:00 +0200") }
    out, code = run_status
    assert_equal 0, code, out
    assert_equal 3, seen.size
  end

  def test_run_translated_feed_fetch_failure_names_the_feed
    make_pod("alpha", dates: fresh_dates, extra: es_feeds)
    make_episodes("alpha", %w[alpha-2026-10-10 alpha-2026-10-10-es])
    @feed_fetcher = ->(url) {
      raise ServedFeed::StatusError, "HTTP 404" if url.end_with?("/feed-es.xml")
      feed_xml("Sat, 10 Oct 2026 06:00:00 +0200")
    }
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+served feed-es\.xml fetch failed: HTTP 404$/, out)
  end

  def test_run_unpublished_show_skips_translated_feeds
    make_pod("alpha", dates: fresh_dates, extra: es_feeds)
    make_episodes("alpha", %w[alpha-2026-10-10 alpha-2026-10-10-es])
    seen = []
    @feed_fetcher = ->(url) {
      seen << url
      raise ServedFeed::StatusError, "HTTP 404"
    }
    out, code = run_status
    assert_equal 0, code, out
    assert_equal ["https://media.example.com/alpha/feed.xml"], seen
    assert_match(/alpha\s+UNPUBLISHED\s+/, out)
  end

  def test_run_offline_flag_skips_served_feed_check
    make_pod("alpha", dates: fresh_dates, extra: BASE_URL)
    make_episodes("alpha", %w[alpha-2026-10-05 alpha-2026-10-10])
    out, code = run_status("--offline")
    assert_equal 0, code, out
  end

  def test_run_without_base_url_skips_served_feed_check
    make_pod("alpha", dates: fresh_dates)
    make_episodes("alpha", %w[alpha-2026-10-05 alpha-2026-10-10])
    out, code = run_status
    assert_equal 0, code, out
  end

  # --- dormant shows and configured cadence (P3-4) ---

  def test_run_single_day_show_long_ago_reports_dormant_with_exit_zero
    # ruby_world shape: four episodes on one date, months old.
    make_pod("alpha", dates: %w[2026-02-19 2026-02-19 2026-02-19 2026-02-19])
    out, code = run_status
    assert_equal 0, code, out
    assert_match(/alpha\s+DORMANT\s+newest 2026-02-19 \(234d old; dormant — no cadence\)/, out)
  end

  # Q-155 (P20-2): lahko_noc shape — a daily history (inferred cadence ~1d)
  # whose newest episode is months old and no cadence_days key: dormant, not
  # a failure (today: red OLD, exit 1).
  def test_run_inferred_cadence_show_silent_over_sixty_days_reports_dormant_exit_zero
    make_pod("lahko_noc", dates: %w[2026-03-17 2026-03-18 2026-03-19 2026-03-20 2026-03-21])
    out, code = run_status
    assert_equal 0, code, out
    assert_match(/lahko_noc\s+DORMANT\s+newest 2026-03-21 \(204d old; dormant — no cadence\)$/, out)
    refute_includes out, "OLD"
  end

  # Q-164(30): lahko_noc shape — no cadence key, 237 d silent, its last run
  # log (March) carries a Warning line and the LingQ ledger group was never
  # written: findings as old as the dormancy are notes after the verdict text.
  def test_run_dormant_show_stale_log_and_upload_findings_are_notes_exit_zero
    lahko_noc_pod
    out, code = run_status
    assert_equal 0, code, out
    assert_match(/lahko_noc\s+DORMANT\s+newest 2026-02-16 \(237d old; dormant — no cadence\); /, out)
    assert_includes out, "; lahko-2026-03-01.log: Warning: Already processed: 2026-02-16 episode"
    assert_includes out, "; lingq uploads never made (newest episode 2026-02-16)"
  end

  # P37-7: a fresh voice/render/translate log is no generate run; the old
  # generate log's findings stay notes of the dormant show.
  def test_dormant_show_with_fresh_non_generate_log_stays_dormant
    lahko_noc_pod
    write_log("lahko_noc", "lahko_noc-2026-10-10-voice.log", ["[2026-10-10 06:00:05] Voiced 1, skipped 0, failed 0"],
      mtime: Time.new(2026, 10, 10, 6), start: false)
    out, code = run_status
    assert_equal 0, code, out
    assert_match(/lahko_noc\s+DORMANT\s+newest 2026-02-16 \(237d old; dormant — no cadence\); /, out)
    assert_includes out, "; lahko-2026-03-01.log: Warning: Already processed: 2026-02-16 episode"
  end

  def test_run_dormant_show_served_feed_404_with_publish_record_still_warns
    lahko_noc_pod(extra: "- base_url: https://media.example.com/lahko_noc\n")
    @feed_fetcher = ->(_url) { raise ServedFeed::StatusError, "HTTP 404" }
    out, code = run_status
    assert_equal 1, code
    assert_match(/lahko_noc\s+WARN\s+.*served feed fetch failed: HTTP 404/, out)
  end

  def test_run_inferred_cadence_show_silent_sixty_days_is_still_old
    make_pod("alpha", dates: %w[2026-08-09 2026-08-10 2026-08-11 2026-08-12])
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+OLD\s+.*2026-08-12 is 60 days old/, out)
  end

  def test_run_configured_cadence_show_silent_for_months_stays_old
    make_pod("alpha", dates: %w[2026-03-20 2026-03-21], extra: "- cadence_days: 1\n")
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+OLD\s+.*newest episode 2026-03-21 is 204 days old \(cadence 1d configured/, out)
  end

  def test_run_configured_cadence_show_late_by_a_day_stays_old
    make_pod("alpha", dates: %w[2026-10-07 2026-10-08], extra: "- cadence_days: 1\n")
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+OLD\s+.*newest episode 2026-10-08 is 3 days old \(cadence 1d configured, threshold 2d\)/, out)
  end

  def test_run_dormant_show_with_failed_last_run_still_warns
    make_pod("alpha", dates: %w[2026-03-20 2026-03-21])
    write_log("alpha", "a-2026-10-10.log", ["[2026-10-10 06:00:09] RUN-OUTCOME status=error warnings=0 errors=1 first=boom"],
      mtime: Time.new(2026, 10, 10, 6))
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+a-2026-10-10\.log: run failed: boom/, out)
  end

  def test_run_single_day_show_yesterday_reports_plain_ok
    make_pod("alpha", dates: %w[2026-10-10])
    out, code = run_status
    assert_equal 0, code, out
    assert_match(/alpha\s+OK\s+newest 2026-10-10 \(1d old\)$/, out)
  end

  def test_run_configured_cadence_reports_old
    make_pod("alpha", dates: %w[2026-10-01], extra: "- cadence_days: 2\n")
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+OLD\s+.*newest episode 2026-10-01 is 10 days old \(cadence 2d configured, threshold 4d\)/, out)
  end

  def test_run_invalid_cadence_days_is_ignored
    make_pod("alpha", dates: %w[2026-10-01], extra: "- cadence_days: often\n")
    out, code = run_status
    assert_equal 0, code, out
    assert_match(/alpha\s+OK\s+newest 2026-10-01 \(10d old\)$/, out)
  end

  def test_run_json_dormant_show_keeps_key_set
    make_pod("alpha", dates: %w[2026-02-19])
    rows = JSON.parse(run_status("--json").first)
    assert_equal JSON_KEYS, rows.first.keys.sort
    assert_includes rows.first["reasons"], "newest 2026-02-19 (234d old; dormant — no cadence)"
  end

  # --- pre-generated episodes (freshness_lead_days) ---

  def test_run_newest_one_day_ahead_reports_ok_scheduled
    make_pod("alpha", dates: %w[2026-10-09 2026-10-10 2026-10-11 2026-10-12])
    out, code = run_status
    assert_equal 0, code, out
    assert_match(/alpha\s+OK\s+newest 2026-10-12 \(scheduled \+1d\)/, out)
  end

  def test_run_newest_ten_days_ahead_reports_warn
    make_pod("alpha", dates: %w[2026-10-19 2026-10-20 2026-10-21])
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+.*2026-10-21 is dated in the future \(10 days ahead\)/, out)
  end

  def test_run_lead_days_zero_warns_on_one_day_ahead
    make_pod("alpha", dates: %w[2026-10-10 2026-10-11 2026-10-12], extra: "- freshness_lead_days: 0\n")
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+.*dated in the future \(1 days ahead\)/, out)
  end

  def test_run_json_scheduled_episode_keeps_key_set
    make_pod("alpha", dates: %w[2026-10-10 2026-10-11 2026-10-12])
    rows = JSON.parse(run_status("--json").first)
    assert_equal JSON_KEYS, rows.first.keys.sort
    assert_equal "OK", rows.first["verdict"]
    assert_equal(-1, rows.first["age_days"])
  end

  def test_run_missing_history_reports_warn
    make_pod("alpha", dates: nil)
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+no history/, out)
  end

  def test_run_missing_history_with_episodes_on_disk_names_the_count
    make_pod("alpha", dates: nil)
    episodes = File.join(@tmpdir, "output", "alpha", "episodes")
    FileUtils.mkdir_p(episodes)
    %w[alpha-2026-10-10 alpha-2026-10-11].each { |b| FileUtils.touch(File.join(episodes, "#{b}.mp3")) }
    out, code = run_status
    assert_equal 1, code
    assert_match(/alpha\s+WARN\s+history\.yml missing — 2 episodes on disk/, out)
    refute_includes out, "no episodes yet"
  end

  # --- ordering, scheduling, hint ---

  def test_run_scheduled_podcasts_listed_first
    make_pod("alpha", dates: fresh_dates)
    make_pod("zeta", dates: fresh_dates)
    File.write(File.join(@plist_dir, "com.podcastagent.zeta.plist"), "<plist/>")
    out, = run_status
    assert_operator out.index("zeta"), :<, out.index("alpha")
  end

  def test_run_prints_install_hint_when_status_check_not_scheduled
    make_pod("alpha", dates: fresh_dates)
    out, = run_status
    assert_includes out, "schedule --status-check"
  end

  def test_run_omits_install_hint_when_status_check_scheduled
    make_pod("alpha", dates: fresh_dates)
    File.write(File.join(@plist_dir, "com.podcastagent.status.plist"), "<plist/>")
    out, = run_status
    refute_includes out, "schedule --status-check"
  end

  def test_run_install_hint_flag_prints_only_the_command
    make_pod("alpha", dates: fresh_dates)
    out, code = run_status("--install-hint")
    assert_equal 0, code
    assert_equal 1, out.lines.size
    assert_match(%r{bin/podgen schedule --status-check}, out)
  end

  # --- installed schedules in UTC (P25-1) ---

  def write_schedule_plist(name, hour, minute, note: nil)
    File.write(File.join(@plist_dir, "com.podcastagent.#{name}.plist"),
      "#{note && ProductionRun.schedule_note(*note)}\n" \
      "<key>Hour</key><integer>#{hour}</integer><key>Minute</key><integer>#{minute}</integer>\n")
  end

  def with_tz(zone)
    saved = ENV["TZ"]
    ENV["TZ"] = zone
    yield
  ensure
    ENV["TZ"] = saved
  end

  def test_run_prints_each_schedule_in_utc
    make_pod("alpha", dates: fresh_dates)
    write_schedule_plist("alpha", 9, 15, note: ["07:15", "+02:00"])
    out, code = with_tz("Etc/GMT-2") { run_status }

    assert_equal 0, code
    assert_includes out, "schedule alpha: 07:15 UTC"
    refute_includes out, "WARN schedule"
  end

  def test_run_warns_when_device_zone_differs_from_the_plists
    make_pod("alpha", dates: fresh_dates)
    write_schedule_plist("alpha", 9, 15, note: ["08:15", "+01:00"])
    write_schedule_plist("uploads", 3, 0)
    out, = with_tz("Etc/GMT-2") { run_status }

    assert_includes out,
      "WARN schedule alpha: fires 07:15 UTC, written for 08:15 UTC — re-install: the device zone changed"
    assert_includes out, "WARN schedule uploads: no UTC time recorded"
  end

  # --- --changes-since: only new, changed and cleared findings ---

  def state_file = File.join(@tmpdir, "output", "status_last.json")

  def test_changes_since_reports_only_new_findings
    make_pod("alpha", dates: fresh_dates)
    make_pod("beta", dates: %w[2026-09-01 2026-09-02 2026-09-03 2026-09-04])
    out, code = run_status("--changes-since", state_file)
    assert_equal 1, code
    assert_equal 1, out.lines.size, out
    assert_match(/\ANEW beta: OLD — newest episode 2026-09-04 is 37 days old.* → next: podgen generate beta$/, out)

    out, code = run_status("--changes-since", state_file)
    assert_equal 0, code
    assert_equal "", out

    write_log("alpha", "a-2026-10-10.log", ["[2026-10-10 06:00:01] Warning: cover missing",
      "[2026-10-10 06:00:09] END done"], mtime: Time.new(2026, 10, 10, 6))
    out, code = run_status("--changes-since", state_file)
    assert_equal 1, code
    assert_equal ["NEW alpha: WARN a-2026-10-10.log: Warning: cover missing → next: read the run log in " \
      "logs/alpha/, fix the cause, then podgen generate alpha"], out.lines.map(&:chomp)
  end

  def test_changes_since_digits_alone_do_not_make_a_new_finding
    make_pod("beta", dates: %w[2026-09-01 2026-09-02 2026-09-03 2026-09-04])
    run_status("--changes-since", state_file)
    @today = TODAY + 1
    out, code = run_status("--changes-since", state_file)
    assert_equal 0, code
    assert_equal "", out
  end

  def test_changes_since_reports_cleared_finding_with_exit_zero
    make_pod("beta", dates: %w[2026-09-01 2026-09-02 2026-09-03 2026-09-04])
    run_status("--changes-since", state_file)
    make_pod("beta", dates: fresh_dates)
    out, code = run_status("--changes-since", state_file)
    assert_equal 0, code
    assert_match(/\ACLEARED beta: OLD — newest episode 2026-09-04 is 37 days old/, out)
    assert_equal 1, out.lines.size
  end

  def test_changes_since_reports_changed_level
    make_pod("beta", dates: %w[2026-09-01 2026-09-02 2026-09-03 2026-09-04])
    run_status("--changes-since", state_file)
    state = JSON.parse(File.read(state_file))
    state["findings"].each { it["level"] = "WARN" }
    File.write(state_file, JSON.generate(state))
    out, code = run_status("--changes-since", state_file)
    assert_equal 1, code
    assert_match(/\ACHANGED beta: \(was WARN\) OLD — newest episode 2026-09-04/, out)
  end

  def test_changes_since_unreadable_state_reads_as_empty
    make_pod("beta", dates: %w[2026-09-01 2026-09-02 2026-09-03 2026-09-04])
    FileUtils.mkdir_p(File.dirname(state_file))
    File.write(state_file, "not json")
    out, code = run_status("--changes-since", state_file)
    assert_equal 1, code
    assert_match(/\ANEW beta: OLD/, out)
    assert_equal 1, JSON.parse(File.read(state_file))["findings"].size
  end

  # Review fix: the reason is clipped upstream, so a count that grows by a
  # digit shifts the clipped tail; the key reads only the start of the text.
  def test_change_key_survives_a_digit_run_growing_inside_a_clipped_reason
    cmd = status_command(["--changes-since", state_file])
    long = ->(n) { cmd.send(:clip, "a-2026-10-10.log: Warning: the source answered late after #{n} attempts and the run went on with what it had so far") }
    refute_equal long.call(9).gsub(/\d+/, "#"), long.call(10).gsub(/\d+/, "#"), "the clipped texts differ"

    assert_equal cmd.send(:change_key, "alpha", long.call(9)), cmd.send(:change_key, "alpha", long.call(10))
    refute_equal cmd.send(:change_key, "alpha", "x.log: Warning: cover missing"), cmd.send(:change_key, "alpha", "x.log: Warning: feed missing")
  end

  # Review fix: findings that differ only late in the text stay two findings,
  # also when the text was cut in the middle.
  def test_change_key_keeps_two_publish_warnings_of_one_show_apart
    cmd = status_command(["--changes-since", state_file])
    finding = ->(raw) { "publish warning in last 3 publishes (since 2026-10-08): #{cmd.send(:clip_middle, raw)}" }
    twitter = finding.call("Warning: Twitter post failed: 402 Payment Required, the account has no credits left for this billing period at all")
    bucket = finding.call("Warning: bucket sync failed: the remote answered 503 on 12 of 240 objects and the sync stopped before the feed was sent")

    refute_equal cmd.send(:change_key, "alpha", twitter), cmd.send(:change_key, "alpha", bucket)
    grown = finding.call("Warning: bucket sync failed: the remote answered 503 on 112 of 1240 objects and the sync stopped before the feed was sent")
    assert_equal cmd.send(:change_key, "alpha", bucket), cmd.send(:change_key, "alpha", grown)
    assert_equal "alpha|short text #", cmd.send(:change_key, "alpha", "short text 12")
  end

  # Review fix: a state entry without the written fields is dropped, not a crash.
  def test_changes_since_state_entry_without_fields_reads_as_absent
    make_pod("beta", dates: %w[2026-09-01 2026-09-02 2026-09-03 2026-09-04])
    FileUtils.mkdir_p(File.dirname(state_file))
    File.write(state_file, JSON.generate({findings: [{key: "x|y"}]}))

    out, code = run_status("--changes-since", state_file)

    assert_equal 1, code
    assert_match(/\ANEW beta: OLD/, out)
    assert_equal 1, out.lines.size
  end

  def test_changes_since_shared_consent_is_one_finding
    make_pod("alpha", dates: fresh_dates, sections: YOUTUBE)
    make_pod("beta", dates: fresh_dates, sections: YOUTUBE)
    File.write(@token_file, "{}\n")
    YouTubeConsent.record!(@token_file, Time.new(2026, 10, 5, 10, 30))
    out, code = run_status("--changes-since", state_file)
    assert_equal 1, code
    assert_equal 1, out.lines.size, out
    assert_includes out, "NEW all shows: WARN #{CONSENT_WARN} → next: "
  end

  def test_run_without_changes_since_writes_no_state_file
    make_pod("beta", dates: %w[2026-09-01 2026-09-02 2026-09-03 2026-09-04])
    run_status
    refute File.exist?(state_file)
  end

  def test_changes_since_refuses_json_and_a_podcast_argument
    assert_raises(OptionParser::ParseError) { status_command(["--changes-since", state_file, "--json"]) }
    assert_raises(OptionParser::ParseError) { status_command(["--changes-since", state_file, "alpha"]) }
  end

  # --- shared conditions in the footer, "→ next:" hints ---

  def test_shared_consent_finding_printed_once_in_footer
    make_pod("alpha", dates: fresh_dates, sections: YOUTUBE)
    make_pod("beta", dates: fresh_dates, sections: YOUTUBE)
    File.write(@token_file, "{}\n")
    YouTubeConsent.record!(@token_file, Time.new(2026, 10, 5, 10, 30))
    out, code = run_status
    assert_equal 1, code
    assert_match(/^alpha\s+WARN\s+youtube consent: see below$/, out)
    assert_match(/^beta\s+WARN\s+youtube consent: see below$/, out)
    assert_equal 1, out.scan(CONSENT_WARN).size, out
    assert_operator out.index(CONSENT_WARN), :>, out.index("beta")
    assert_includes out, "→ next: from a terminal: podgen youtube-auth"
  end

  def test_board_old_row_names_generate_as_next
    make_pod("beta", dates: %w[2026-09-01 2026-09-02 2026-09-03 2026-09-04])
    out, = run_status
    assert_match(/^beta\s+OLD\s+.*\n\s+→ next: podgen generate beta$/, out)
  end

  def test_board_old_language_row_names_ask_trim_as_next
    make_pod("beta", dates: %w[2026-09-01 2026-09-02 2026-09-03 2026-09-04], extra: "- type: language\n")
    out, = run_status
    assert_includes out, "→ next: podgen generate beta --ask-trim"
  end

  def test_board_twitter_publish_warning_names_credits_as_next
    make_pod("alpha", dates: fresh_dates, sections: TWITTER)
    write_publish_log(publishes(%w[2026-10-08 2026-10-09 2026-10-10], CREDITS))
    out, = run_status
    assert_includes out, "→ next: top up the X API credits, or remove ## Twitter from guidelines.md"
  end

  def test_board_ok_row_has_no_next_line
    make_pod("alpha", dates: fresh_dates)
    out, = run_status
    refute_includes out, "→ next:"
  end

  def test_run_json_next_key_lists_hints
    make_pod("alpha", dates: fresh_dates)
    make_pod("beta", dates: %w[2026-09-01 2026-09-02 2026-09-03 2026-09-04])
    rows = JSON.parse(run_status("--json").first)
    assert_equal [], rows.find { it["podcast"] == "alpha" }["next"]
    assert_equal ["podgen generate beta"], rows.find { it["podcast"] == "beta" }["next"]
  end

  # --- --json (frozen shape, CLAUDE.md rule 5) ---

  def test_run_json_key_set_is_pinned
    make_pod("alpha", dates: fresh_dates)
    make_pod("beta", dates: %w[2026-01-01 2026-01-02 2026-01-03], extra: "- cadence_days: 1\n") # keyed: OLD, not dormant
    out, code = run_status("--json")
    rows = JSON.parse(out)
    assert_equal 1, code
    assert_equal 2, rows.size
    rows.each { |r| assert_equal JSON_KEYS, r.keys.sort }
    ok = rows.find { |r| r["podcast"] == "alpha" }
    assert_equal "OK", ok["verdict"]
    assert_equal "2026-10-10", ok["newest"]
    assert_equal 1, ok["age_days"]
    assert_kind_of Array, ok["reasons"]
    assert_equal "OLD", rows.find { |r| r["podcast"] == "beta" }["verdict"]
  end

  def test_run_json_with_unknown_age_uses_nulls
    make_pod("alpha", dates: nil)
    rows = JSON.parse(run_status("--json").first)
    assert_nil rows.first["newest"]
    assert_nil rows.first["age_days"]
  end

  def test_run_single_podcast_argument_limits_output
    make_pod("alpha", dates: fresh_dates)
    make_pod("beta", dates: fresh_dates)
    rows = JSON.parse(run_status("--json", "beta").first)
    assert_equal ["beta"], rows.map { |r| r["podcast"] }
  end

  def test_run_unknown_podcast_exits_two
    make_pod("alpha", dates: fresh_dates)
    code = nil
    capture_io { code = status_command(["nope"]).run }
    assert_equal 2, code
  end

  def test_run_never_writes_under_plist_dir
    make_pod("alpha", dates: fresh_dates)
    run_status
    assert_empty Dir.children(@plist_dir)
  end

  def test_commands_registers_status
    assert PodgenCLI::COMMANDS.key?("status")
    refute PodgenCLI.owner_action?("status", [], {})
  end

  private

  # lahko_noc as found 2026-11-13: daily history ending 237 d before TODAY,
  # no cadence_days key, LingQ configured but no lingq group in uploads.yml
  # (its YouTube group is the publish record), a March generate log with a
  # Warning line.
  def lahko_noc_pod(extra: "")
    dates = %w[2026-02-13 2026-02-14 2026-02-15 2026-02-16]
    make_pod("lahko_noc", dates: dates, extra: extra, sections: LINGQ)
    make_episodes("lahko_noc", dates.map { |d| "lahko_noc-#{d}" })
    write_uploads("lahko_noc", "youtube" => {"default" => {"lahko_noc-2026-02-16" => "v1"}})
    write_log("lahko_noc", "lahko-2026-03-01.log", ["[2026-03-01 06:00:05] Warning: Already processed: 2026-02-16 episode"],
      mtime: Time.new(2026, 3, 1, 6))
  end

  def fresh_dates = %w[2026-10-07 2026-10-08 2026-10-09 2026-10-10]

  # The served-feed fetcher is always a fake: no status test touches the network.
  def status_command(args, **extra)
    fetcher = @feed_fetcher || ->(url) { flunk "unexpected served-feed fetch: #{url}" }
    served_feed = ServedFeed.new(fetcher: fetcher)
    served_feed.define_singleton_method(:sleep) { |_| nil } # retry backoff
    PodgenCLI::StatusCommand.new(args, {}, plist_dir: @plist_dir, today: @today || TODAY, served_feed: served_feed,
      youtube_token_file: @token_file, now: @now || Time.new(2026, 10, 11, 7), **extra)
  end

  def publish_entries = status_command([]).send(:publish_entries)

  def run_status(*args)
    code = nil
    out, = capture_io { code = status_command(args).run }
    [out, code]
  end

  def make_pod(name, dates:, freshness_off: false, extra: "", sections: "")
    dir = File.join(@tmpdir, "podcasts", name)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "guidelines.md"),
      "## Podcast\n- name: #{name}\n#{"- freshness: off\n" if freshness_off}#{extra}\n## Topics\n- x\n#{sections}")
    return unless dates

    out = File.join(@tmpdir, "output", name)
    FileUtils.mkdir_p(out)
    File.write(File.join(out, "history.yml"),
      dates.map { |d| {"date" => d, "title" => "t", "topics" => []} }.to_yaml)
  end

  TWITTER = "\n## Twitter\n- since: 5\n- languages: en\n"
  CREDITS = "Warning: Twitter posting failed: RuntimeError: Twitter post failed after 3 attempts: " \
    "Payment Required: credits depleted (non-fatal)"

  def rclone_line(date) = "#{date.tr("-", "/")} 16:52:04 NOTICE: Config file \"/x/rclone.conf\" not found - using defaults"

  # Shared launchd stderr (scripts/run.sh output): one rclone line per publish.
  def write_publish_log(lines)
    FileUtils.mkdir_p(File.join(@tmpdir, "logs"))
    File.write(File.join(@tmpdir, "logs", "launchd_stderr.log"), lines.join("\n") + "\n")
  end

  def publishes(dates, warning)
    dates.flat_map { |d| [rclone_line(d), *warning] }
  end

  # scripts/run.sh brackets each publish with dated begin/end markers.
  def marked_publish(name, date, warning)
    stamp = "#{date.tr("-", "/")} 16:52:00"
    ["#{stamp} podgen publish #{name} begin", rclone_line(date), *warning,
      "#{stamp.sub("16:52:00", "16:53:00")} podgen publish #{name} end exit=0"]
  end

  def make_episodes(pod, basenames)
    dir = File.join(@tmpdir, "output", pod, "episodes")
    FileUtils.mkdir_p(dir)
    basenames.each do |b|
      File.write(File.join(dir, "#{b}.mp3"), "")
      File.write(File.join(dir, "#{b}_script.md"), "# t\n")
    end
  end

  def write_tracker(pod, basenames)
    dir = File.join(@tmpdir, "output", pod)
    FileUtils.mkdir_p(dir)
    posts = basenames.to_h { |b| [b, "id-#{b}"] }
    File.write(File.join(dir, "uploads.yml"), {"twitter" => {"posts" => posts}}.to_yaml)
  end

  BASE_URL = "- base_url: https://media.example.com/alpha\n"

  def feed_xml(pub_date)
    "<?xml version=\"1.0\"?><rss version=\"2.0\"><channel><title>t</title>" \
      "<item><title>x</title><pubDate>#{pub_date}</pubDate></item></channel></rss>"
  end

  YOUTUBE = "\n## YouTube\n- playlist: PL1\n"
  LINGQ = "\n## LingQ\n- collection: 123\n"

  def write_uploads(pod, data)
    dir = File.join(@tmpdir, "output", pod)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "uploads.yml"), data.to_yaml)
  end

  # Shared stderr of the scheduled upload batch (scripts/run_upl*.sh), which
  # brackets each batch with dated begin/end markers. marked: false writes
  # the lines raw (a log from before the markers existed).
  def write_uploads_log(lines, mtime: Time.new(2026, 10, 10, 17), marked: true)
    FileUtils.mkdir_p(File.join(@tmpdir, "logs"))
    path = File.join(@tmpdir, "logs", "uploads_stderr.log")
    lines = upload_batch(mtime.strftime("%Y/%m/%d"), lines) if marked
    File.write(path, lines.join("\n") + "\n")
    File.utime(mtime, mtime, path)
  end

  # An outcome-era show whose newest generate log (10-10 06:00) has a start
  # line and no RUN-OUTCOME.
  def unfinished_run_logs
    make_pod("alpha", dates: fresh_dates)
    write_log("alpha", "a-2026-10-09.log", ["[2026-10-09 06:00:09] RUN-OUTCOME status=ok warnings=0 errors=0"],
      mtime: Time.new(2026, 10, 9, 6))
    write_log("alpha", "a-2026-10-10.log", ["[2026-10-10 06:00:06] START Research"],
      mtime: Time.new(2026, 10, 10, 6))
  end

  # A tick refused by the lock in the stderr: exit 3 since the skip line
  # existed, exit 1 before (the refusal line is printed by both).
  def refused_tick(stamp, exit:)
    ["#{stamp} podgen uploads alpha,beta begin",
      "uploads: another uploads batch is running (lockfile: /x/output/uploads.lock)",
      "#{stamp.sub(/:00\z/, ":01")} podgen uploads alpha,beta end exit=#{exit}"]
  end

  def upload_batch(date, lines)
    ["#{date} 17:00:00 podgen uploads alpha,beta begin", *lines, "#{date} 17:20:00 podgen uploads alpha,beta end exit=0"]
  end

  # Episodes 09-20..10-10 with YouTube tracked only up to 09-21: newest-vs-
  # newest reads stalled; 4 eligible episodes are untracked.
  def catching_up_pod
    make_pod("alpha", dates: fresh_dates, sections: YOUTUBE)
    make_episodes("alpha", %w[alpha-2026-09-20 alpha-2026-09-21 alpha-2026-09-22 alpha-2026-10-08 alpha-2026-10-09
      alpha-2026-10-10])
    write_uploads("alpha", "youtube" => {"PL1" => {"alpha-2026-09-20" => "v1", "alpha-2026-09-21" => "v2"}})
  end

  # YouTube tracked up to the newest episode: not stalled.
  def current_youtube_pod
    make_pod("alpha", dates: fresh_dates, sections: YOUTUBE)
    make_episodes("alpha", %w[alpha-2026-10-09 alpha-2026-10-10])
    write_uploads("alpha", "youtube" => {"PL1" => {"alpha-2026-10-09" => "v1", "alpha-2026-10-10" => "v2"}})
  end

  # Both logs of the scheduled batch: the stderr carries the dated begin/end
  # markers, the stdout one undated block per batch (UploadsCommand output).
  # batches: [[marker date, summary lines, stderr lines]]; legacy: a stdout
  # block from before the markers existed (pairs with no marker). By default
  # the stdout carries scripts/run_uploads.sh's dated begin marker before
  # each block (production shape); stdout_markers: false writes the legacy
  # shape. A nil summary is a batch that died before its "uploads:" line.
  def write_upload_batches(batches, legacy: nil, stdout_markers: true)
    blocks = legacy ? upload_block(legacy) : []
    batches.each do |date, summary, _|
      blocks << "#{date} 17:00:00 podgen uploads alpha,beta begin" if stdout_markers
      blocks.concat(upload_block(summary)) if summary
    end
    FileUtils.mkdir_p(File.join(@tmpdir, "logs"))
    File.write(File.join(@tmpdir, "logs", "uploads_stdout.log"), blocks.join("\n") + "\n")
    write_uploads_log(batches.flat_map { |date, _, err| upload_batch(date, err) }, marked: false)
  end

  def upload_block(summary)
    ["uploads: priority mode across alpha, beta", "─── alpha ───", "─── summary ───", *summary,
      "uploads: total YT uploaded 0"]
  end

  # A generate run log opens with its start line (GenerateCommand#run);
  # start: false writes another command's log (render/voice/translate).
  def write_log(pod, file, lines, mtime:, start: true)
    dir = File.join(@tmpdir, "logs", pod)
    FileUtils.mkdir_p(dir)
    path = File.join(dir, file)
    lines = ["#{mtime.strftime("[%Y-%m-%d %H:%M:%S]")} Podcast Agent started for '#{pod}'", *lines] if start
    File.write(path, lines.join("\n") + "\n")
    File.utime(mtime, mtime, path)
  end
end
