# frozen_string_literal: true

require_relative "../test_helper"
require "open3"
require "cli/status_command"

# P10-6 (I-10): the launchd wrappers hold the Mac awake (caffeinate -is)
# for the job's lifetime, and run plainly where caffeinate is absent. The
# scripts run from a copy in a tmp project dir with stub `bundle` and
# `caffeinate` on a PATH of stubs only: no real podgen, no .env, no HOME.
class TestWrapperScripts < Minitest::Test
  ROOT = File.expand_path("../..", __dir__)

  def setup
    @dir = Dir.mktmpdir("podgen_wrappers")
    FileUtils.mkdir_p(File.join(@dir, "scripts"))
    %w[run.sh run_uploads.sh run_status.sh].each { |s| FileUtils.cp(File.join(ROOT, "scripts", s), File.join(@dir, "scripts", s)) }
    @bin = File.join(@dir, "stubbin")
    FileUtils.mkdir_p(@bin)
    %w[dirname date mkdir mv].each { |tool| File.symlink(`/usr/bin/which #{tool}`.strip, File.join(@bin, tool)) }
    @log = File.join(@dir, "calls.log")
    stub("bundle", %(echo "bundle $* awake=${STUB_AWAKE:-none}" >> "#{@log}"\nexit "${STUB_EXIT:-0}"))
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def test_run_sh_generate_runs_under_caffeinate
    stub_caffeinate
    _out, _err, status = run_script("run.sh", "fiabe")

    assert status.success?
    assert_equal ["bundle exec ruby bin/podgen --quiet generate fiabe awake=-is"], calls
  end

  def test_run_sh_publish_runs_under_caffeinate_too
    stub_caffeinate
    run_script("run.sh", "fiabe", "--publish")

    assert_equal ["bundle exec ruby bin/podgen --quiet generate fiabe awake=-is",
      "bundle exec ruby bin/podgen publish fiabe awake=-is"], calls
  end

  def test_run_sh_without_caffeinate_still_runs
    _out, _err, status = run_script("run.sh", "fiabe")

    assert status.success?
    assert_equal ["bundle exec ruby bin/podgen --quiet generate fiabe awake=none"], calls
  end

  def test_run_sh_keeps_the_generate_exit_code
    stub_caffeinate
    _out, err, status = run_script("run.sh", "fiabe", "--publish", env: {"STUB_EXIT" => "3"})

    assert_equal 3, status.exitstatus
    assert_includes err, "Generate failed with exit code 3"
    assert_equal 1, calls.size, "no publish after a failed generate"
  end

  # P31-1: a generate that exits 0 after losing a language ends its log with
  # an error outcome; the wrapper alerts and still publishes what was built.
  def test_run_sh_alerts_on_an_error_outcome_of_a_run_that_exited_zero
    stub("curl", %(echo "curl $*" >> "#{@log}"))
    write_run_log("myshow", "[2026-01-02 07:00:00] RUN-OUTCOME status=error warnings=1 errors=1 first=No episode for es: model m is not served")

    _out, _err, status = run_script("run.sh", "myshow", "--publish", "--telegram",
      env: {"TELEGRAM_BOT_TOKEN" => "t", "TELEGRAM_CHAT_ID" => "c"})

    assert status.success?
    alert = calls.grep(/\Acurl /)
    assert_equal 1, alert.size
    assert_includes alert.first, "text=⚠️ podgen generate for myshow: No episode for es: model m is not served"
    assert_equal 2, calls.grep(/\Abundle /).size, "generate, then publish"
  end

  # The outcome text is the run's own words: sent url-encoded as plain text,
  # so an ampersand cannot split the form and a backtick cannot break parsing.
  def test_run_sh_outcome_alert_is_plain_text_and_url_encoded
    stub("curl", %({ printf 'curl'; printf ' [%s]' "$@"; echo; } >> "#{@log}"))
    write_run_log("myshow", "[2026-01-02 07:00:00] RUN-OUTCOME status=error warnings=1 errors=1 first=Language es failed: GET https://x.test/a?b=1&c=2 the model `m` is gone")

    run_script("run.sh", "myshow", "--telegram", env: {"TELEGRAM_BOT_TOKEN" => "t", "TELEGRAM_CHAT_ID" => "c"})

    alert = File.readlines(@log, chomp: true).grep(/\Acurl/).first
    assert_includes alert, "[--data-urlencode] [text=⚠️ podgen generate for myshow: Language es failed: GET https://x.test/a?b=1&c=2 the model `m` is gone]"
    refute_includes alert, "parse_mode"
  end

  def test_run_sh_sends_no_alert_for_a_warn_outcome
    stub("curl", %(echo "curl $*" >> "#{@log}"))
    write_run_log("myshow", "[2026-01-02 07:00:00] RUN-OUTCOME status=warn warnings=1 errors=0 first=a remark")

    run_script("run.sh", "myshow", "--telegram", env: {"TELEGRAM_BOT_TOKEN" => "t", "TELEGRAM_CHAT_ID" => "c"})

    assert_empty calls.grep(/\Acurl /)
  end

  # P34-9: the wrapper holds output/<pod>/job.lock over generate AND publish
  # (the probe is ProductionRun's own, run from the stub while it is called)
  # and lets go of it when the job ends.
  def test_run_sh_holds_the_job_lock_over_generate_and_publish
    stub_ruby
    stub("bundle", %(#{probe_job_lock("myshow")}\necho "bundle $* locked=$LOCKED" >> "#{@log}"))

    _out, err, status = run_script("run.sh", "myshow", "--publish")

    assert status.success?, err
    assert_equal ["bundle exec ruby bin/podgen --quiet generate myshow locked=yes",
      "bundle exec ruby bin/podgen publish myshow locked=yes"], calls
    assert_equal [], ProductionRun.scheduled_jobs(output_root: File.join(@dir, "output")), "released at exit"
  end

  def test_run_sh_failed_generate_releases_the_job_lock
    stub_ruby
    _out, _err, status = run_script("run.sh", "myshow", "--publish", env: {"STUB_EXIT" => "3"})

    assert_equal 3, status.exitstatus
    assert File.exist?(File.join(@dir, "output", "myshow", ProductionRun::JOB_LOCK))
    assert_equal [], ProductionRun.scheduled_jobs(output_root: File.join(@dir, "output"))
  end

  # A job lock held elsewhere (a leftover process of an earlier run) is a
  # warning, not a wait: the job runs at once and keeps its exit code.
  def test_run_sh_runs_the_job_at_once_when_the_job_lock_is_held_elsewhere
    stub_ruby
    lock = File.join(@dir, "output", "myshow", ProductionRun::JOB_LOCK)
    FileUtils.mkdir_p(File.dirname(lock))
    File.open(lock, File::RDWR | File::CREAT) do |held|
      held.flock(File::LOCK_EX)
      _out, err, status = run_script_bounded(15, "run.sh", "myshow", env: {"STUB_EXIT" => "3"})

      refute_nil status, "the wrapper waited on the held lock"
      assert_equal 3, status.exitstatus
      assert_includes err, "job lock"
      assert_equal 1, calls.size
    end
  end

  # A yield probe takes the lock for an instant to test it; the wrapper's
  # take retries briefly so a probe landing then does not cost the job its
  # lock.
  def test_run_sh_takes_the_job_lock_released_shortly_after_its_first_try
    stub_ruby
    stub("bundle", %(#{probe_job_lock("myshow")}\necho "bundle $* locked=$LOCKED" >> "#{@log}"))
    lock = File.join(@dir, "output", "myshow", ProductionRun::JOB_LOCK)
    FileUtils.mkdir_p(File.dirname(lock))
    held = File.open(lock, File::RDWR | File::CREAT)
    held.flock(File::LOCK_EX)
    releaser = Thread.new do
      sleep 0.3
      held.close
    end

    _out, err, status = run_script_bounded(15, "run.sh", "myshow")

    assert status&.success?, err
    refute_includes err, "job lock"
    assert_equal ["bundle exec ruby bin/podgen --quiet generate myshow locked=yes"], calls
  ensure
    releaser&.join
  end

  def test_run_sh_held_job_lock_adds_under_three_seconds_before_the_job_runs
    stub_ruby
    lock = File.join(@dir, "output", "myshow", ProductionRun::JOB_LOCK)
    FileUtils.mkdir_p(File.dirname(lock))
    File.open(lock, File::RDWR | File::CREAT) do |held|
      held.flock(File::LOCK_EX)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      _out, err, status = run_script_bounded(15, "run.sh", "myshow")
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

      assert status&.success?, err
      assert_includes err, "job lock"
      assert_equal 1, calls.size
      assert_operator elapsed, :<, 3
    end
  end

  # Children do not inherit the lock's descriptor: a background process the
  # job leaves behind does not keep the lock once the wrapper has exited.
  def test_run_sh_releases_the_job_lock_when_a_child_outlives_it
    stub_ruby
    pid_file = File.join(@dir, "child.pid")
    stub("bundle", %(/bin/sleep 30 > /dev/null 2>&1 < /dev/null &\necho $! > "#{pid_file}"\necho "bundle $*" >> "#{@log}"))

    _out, err, status = run_script_bounded(15, "run.sh", "myshow")

    assert status&.success?, err
    assert_equal [], ProductionRun.scheduled_jobs(output_root: File.join(@dir, "output"))
  ensure
    child = File.exist?(pid_file.to_s) && File.read(pid_file).to_i
    begin
      Process.kill("TERM", child) if child && child > 0
    rescue Errno::ESRCH
      nil
    end
  end

  # A lock that cannot be taken (no ruby on PATH here) never stops the job.
  def test_run_sh_runs_the_job_when_the_lock_cannot_be_taken
    _out, err, status = run_script("run.sh", "myshow", "--publish")

    assert status.success?
    assert_equal 2, calls.size
    assert_includes err, "job lock"
  end

  # P34-9: the wrapper no longer exports .env lines: bin/podgen's
  # Dotenv.load never overrides a set variable, so an exported raw line kept
  # its quotes and comment. The child loads .env with dotenv itself, as an
  # interactive run does.
  def test_run_sh_child_sees_unquoted_value
    File.write(File.join(@dir, ".env"), %(KEY="a b"\nOTHER=x y # a note\n))
    stub("bundle", <<~SH)
      #{dotenv_child_ruby} -rdotenv -e 'Dotenv.load(".env"); puts "KEY=[\#{ENV["KEY"]}] OTHER=[\#{ENV["OTHER"]}]"' >> "#{@log}"
    SH

    run_script("run.sh", "myshow")

    assert_equal ["KEY=[a b] OTHER=[x y]"], calls
  end

  # The Telegram keys the shell alerts use are read the way dotenv reads
  # them: quotes dropped, a comment cut; the podcast's .env wins.
  def test_run_sh_alert_reads_quoted_and_commented_telegram_keys
    stub("curl", %({ printf 'curl'; printf ' [%s]' "$@"; echo; } >> "#{@log}"))
    File.write(File.join(@dir, ".env"), %(TELEGRAM_BOT_TOKEN="tok1" # the bot\nexport TELEGRAM_CHAT_ID='c 1'\n))
    FileUtils.mkdir_p(File.join(@dir, "podcasts", "myshow"))
    File.write(File.join(@dir, "podcasts", "myshow", ".env"), "TELEGRAM_CHAT_ID=c2   # this show\n")

    run_script("run.sh", "myshow", "--telegram", env: {"STUB_EXIT" => "1"})

    alert = calls.grep(/\Acurl/).first.to_s
    assert_includes alert, "[https://api.telegram.org/bottok1/sendMessage]"
    assert_includes alert, "[chat_id=c2]"
  end

  def test_run_status_sh_alert_reads_quoted_telegram_keys_and_exports_nothing
    stub_status_run
    File.write(board_stamp, "#{Time.now.to_i}\n")
    File.write(File.join(@dir, ".env"), %(TELEGRAM_BOT_TOKEN='tok1'\nTELEGRAM_CHAT_ID="c1" # chat\nKEY="a b"\n))
    stub("curl", %({ printf 'curl'; printf ' [%s]' "$@"; echo "KEY=${KEY-unset}"; } >> "#{@log}"))

    run_script("run_status.sh", env: {"STUB_CHANGES" => "NEW myshow: WARN x", "STUB_EXIT" => "1"})

    alert = calls.grep(/\Acurl/).first.to_s
    assert_includes alert, "[https://api.telegram.org/bottok1/sendMessage]"
    assert_includes alert, "[chat_id=c1]"
    assert_includes calls.join("\n"), "KEY=unset"
  end

  def test_run_status_sh_alert_cuts_an_unquoted_telegram_key_at_its_comment
    stub_status_run
    File.write(board_stamp, "#{Time.now.to_i}\n")
    File.write(File.join(@dir, ".env"), %(TELEGRAM_BOT_TOKEN=tok2 # the bot\nTELEGRAM_CHAT_ID=c2   # chat\n))
    stub("curl", %({ printf 'curl'; printf ' [%s]' "$@"; echo; } >> "#{@log}"))

    run_script("run_status.sh", env: {"STUB_CHANGES" => "NEW myshow: WARN x", "STUB_EXIT" => "1"})

    alert = calls.grep(/\Acurl/).first.to_s
    assert_includes alert, "[https://api.telegram.org/bottok2/sendMessage]"
    assert_includes alert, "[chat_id=c2]"
  end

  def test_run_uploads_sh_runs_under_caffeinate_and_keeps_exit_code
    stub_caffeinate
    _out, _err, status = run_script("run_uploads.sh", "bajke,fiabe", "--max", "6", env: {"STUB_EXIT" => "2"})

    assert_equal 2, status.exitstatus
    assert_equal ["bundle exec ruby bin/podgen --quiet uploads bajke,fiabe --max 6 awake=-is"], calls
  end

  def test_run_uploads_sh_without_caffeinate_still_runs
    _out, _err, status = run_script("run_uploads.sh", "bajke")

    assert status.success?
    assert_equal ["bundle exec ruby bin/podgen --quiet uploads bajke awake=none"], calls
  end

  def test_run_uploads_sh_begin_marker_on_stdout_matches_the_status_reader
    out, err, = run_script("run_uploads.sh", "bajke,fiabe")

    marker = out.lines.first.to_s.chomp
    assert_match PodgenCLI::StatusCommand::UPLOAD_MARKER_RE, marker
    assert_includes marker, "podgen uploads bajke,fiabe begin"
    assert_match PodgenCLI::StatusCommand::UPLOAD_MARKER_RE, err.lines.first.to_s, "stderr keeps its marker"
  end

  # P37-3: a launchd log past 5 MB is rolled to <log>.1 before the job
  # appends to it, and the job writes into the fresh file.
  def test_run_sh_rolls_its_stdout_log_past_5_mb_before_appending
    stub_ruby
    stub("bundle", %(echo "out $*"))
    big = "x" * (LOG_ROLL_BYTES + 1)
    out_log = write_launchd_log("launchd_stdout.log", big)
    err_log = write_launchd_log("launchd_stderr.log", "old err\n")

    status = run_script_into_logs("run.sh", "myshow", "--publish", out: out_log, err: err_log)

    assert status.success?
    assert_equal big, File.read("#{out_log}.1")
    assert_equal "out exec ruby bin/podgen --quiet generate myshow\nout exec ruby bin/podgen publish myshow\n", File.read(out_log)
    refute File.exist?("#{err_log}.1"), "a log under the limit stays"
    assert_match(/\Aold err\n.*podgen publish myshow begin/m, File.read(err_log))
  end

  def test_run_sh_rolls_its_stderr_log_and_writes_the_markers_to_the_fresh_one
    stub_ruby
    out_log = write_launchd_log("launchd_stdout.log", "")
    err_log = write_launchd_log("launchd_stderr.log", "y" * (LOG_ROLL_BYTES + 1))

    run_script_into_logs("run.sh", "myshow", "--publish", out: out_log, err: err_log)

    assert_equal LOG_ROLL_BYTES + 1, File.size("#{err_log}.1")
    assert_match(/\A\S+ \S+ podgen publish myshow begin\n\S+ \S+ podgen publish myshow end exit=0\n\z/, File.read(err_log))
  end

  def test_run_sh_leaves_a_log_at_exactly_5_mb
    stub_ruby
    out_log = write_launchd_log("launchd_stdout.log", "x" * LOG_ROLL_BYTES)
    err_log = write_launchd_log("launchd_stderr.log", "")

    run_script_into_logs("run.sh", "myshow", out: out_log, err: err_log)

    refute File.exist?("#{out_log}.1")
    assert_equal LOG_ROLL_BYTES, File.size(out_log)
  end

  # A run whose streams are not the log (a terminal, a pipe) rolls nothing.
  def test_run_sh_does_not_roll_a_log_it_is_not_writing_to
    stub_ruby
    out_log = write_launchd_log("launchd_stdout.log", "x" * (LOG_ROLL_BYTES + 1))

    _out, _err, status = run_script("run.sh", "myshow")

    assert status.success?
    refute File.exist?("#{out_log}.1")
  end

  def test_run_uploads_sh_rolls_its_logs_past_5_mb_before_appending
    stub_ruby
    out_log = write_launchd_log("uploads_stdout.log", "x" * (LOG_ROLL_BYTES + 1))
    err_log = write_launchd_log("uploads_stderr.log", "y" * (LOG_ROLL_BYTES + 1))

    status = run_script_into_logs("run_uploads.sh", "myshow", out: out_log, err: err_log)

    assert status.success?
    assert_equal LOG_ROLL_BYTES + 1, File.size("#{out_log}.1")
    assert_equal LOG_ROLL_BYTES + 1, File.size("#{err_log}.1")
    assert_match PodgenCLI::StatusCommand::UPLOAD_MARKER_RE, File.read(out_log).lines.first.to_s
    assert_match PodgenCLI::StatusCommand::UPLOAD_MARKER_RE, File.read(err_log).lines.first.to_s
  end

  # P31-2: run_status.sh sends the --changes-since lines, the full board
  # once a week (dated by output/status_board_sent), and nothing otherwise.
  def stub_status_run
    FileUtils.mkdir_p(File.join(@dir, "output"))
    stub("bundle", <<~SH)
      echo "bundle $*" >> "#{@log}"
      case "$*" in
        *--changes-since*) echo NEWSTATE > output/status_last.json; [ -n "$STUB_CHANGES" ] && echo "$STUB_CHANGES"; exit "${STUB_EXIT:-0}" ;;
        *) echo "myshow  OK  newest 2026-10-10 (1d old)"; exit 0 ;;
      esac
    SH
    stub("curl", %(echo "curl $*" >> "#{@log}"\nexit "${STUB_CURL_EXIT:-0}"))
  end

  def board_stamp = File.join(@dir, "output", "status_board_sent")

  def status_env(extra = {})
    {"TELEGRAM_BOT_TOKEN" => "t", "TELEGRAM_CHAT_ID" => "c"}.merge(extra)
  end

  def test_run_status_sh_sends_only_the_changes
    stub_status_run
    File.write(board_stamp, "#{Time.now.to_i}\n")
    _out, _err, status = run_script("run_status.sh",
      env: status_env("STUB_CHANGES" => "NEW myshow: WARN x", "STUB_EXIT" => "1"))

    assert_equal 1, status.exitstatus
    assert_equal "bundle exec ruby bin/podgen --quiet status --changes-since output/status_last.json", calls.first
    sent = calls.grep(/\Acurl /)
    assert_equal 1, sent.size, calls.inspect
    assert_includes calls.join("\n"), "NEW myshow: WARN x"
  end

  # Review fix: the check saves its findings before anything is sent; when
  # the send fails they are put back, so the finding is new again next time.
  def test_run_status_sh_puts_the_saved_findings_back_when_the_send_fails
    stub_status_run
    File.write(board_stamp, "#{Time.now.to_i}\n")
    state = File.join(@dir, "output", "status_last.json")
    File.write(state, "OLDSTATE\n")

    run_script("run_status.sh", env: status_env("STUB_CHANGES" => "NEW myshow: WARN x", "STUB_EXIT" => "1", "STUB_CURL_EXIT" => "22"))
    assert_equal "OLDSTATE\n", File.read(state)

    run_script("run_status.sh", env: status_env("STUB_CHANGES" => "NEW myshow: WARN x", "STUB_EXIT" => "1"))
    assert_equal "NEWSTATE\n", File.read(state), "a delivered change keeps the new findings"
  end

  def test_run_status_sh_without_an_earlier_state_leaves_an_empty_one_when_the_send_fails
    stub_status_run
    File.write(board_stamp, "#{Time.now.to_i}\n")

    run_script("run_status.sh", env: status_env("STUB_CHANGES" => "NEW myshow: WARN x", "STUB_EXIT" => "1", "STUB_CURL_EXIT" => "22"))

    assert_equal %({"findings":[]}\n), File.read(File.join(@dir, "output", "status_last.json"))
  end

  def test_run_status_sh_sends_long_changes_in_parts
    stub_status_run
    File.write(board_stamp, "#{Time.now.to_i}\n")

    run_script("run_status.sh", env: status_env("STUB_CHANGES" => "NEW myshow: WARN #{"x" * 8000}", "STUB_EXIT" => "1"))

    assert_equal 3, calls.grep(/\Acurl /).size
  end

  def test_run_status_sh_sends_nothing_when_nothing_changed
    stub_status_run
    File.write(board_stamp, "#{Time.now.to_i}\n")
    _out, _err, status = run_script("run_status.sh", env: status_env)

    assert status.success?
    assert_empty calls.grep(/\Acurl /), calls.inspect
  end

  def test_run_status_sh_sends_the_full_board_once_a_week
    stub_status_run
    File.write(board_stamp, "#{Time.now.to_i - 8 * 86_400}\n")
    run_script("run_status.sh", env: status_env)

    assert_includes calls, "bundle exec ruby bin/podgen --quiet status"
    assert_equal 1, calls.grep(/\Acurl /).size, calls.inspect
    assert_includes calls.join("\n"), "myshow  OK"
    assert_in_delta Time.now.to_i, File.read(board_stamp).to_i, 60

    File.write(@log, "")
    run_script("run_status.sh", env: status_env)
    assert_empty calls.grep(/\Acurl /), "the board goes out once a week"
  end

  def test_run_status_sh_failed_check_without_output_still_alerts
    stub_status_run
    File.write(board_stamp, "#{Time.now.to_i}\n")
    _out, _err, status = run_script("run_status.sh", env: status_env("STUB_EXIT" => "2"))

    assert_equal 2, status.exitstatus
    assert_equal 1, calls.grep(/\Acurl /).size, calls.inspect
    assert_includes calls.join("\n"), "exit 2"
  end

  private

  def stub(name, body)
    path = File.join(@bin, name)
    File.write(path, "#!/bin/bash\n#{body}\n")
    File.chmod(0o755, path)
  end

  def write_run_log(show, last_line)
    FileUtils.mkdir_p(File.join(@dir, "logs", show))
    File.write(File.join(@dir, "logs", show, "#{show}-2026-01-02.log"), "[2026-01-02 06:59:00] started\n#{last_line}\n")
  end

  def stub_caffeinate
    stub("caffeinate", %(export STUB_AWAKE="$1"\nshift\nexec "$@"))
  end

  # The real interpreter as `ruby` on the stub PATH (the wrapper takes the
  # job lock with it).
  def stub_ruby
    File.symlink(RbConfig.ruby, File.join(@bin, "ruby"))
  end

  # Shell lines setting LOCKED=yes|no from ProductionRun's own probe.
  def probe_job_lock(pod)
    %(#{RbConfig.ruby} -I#{File.join(ROOT, "lib")} -rproduction_run -e 'exit(ProductionRun.scheduled_jobs(output_root: "output") == ["#{pod}"] ? 0 : 1)' && LOCKED=yes || LOCKED=no)
  end

  # A ruby that can require dotenv without bundler (the stub env is bare).
  def dotenv_child_ruby
    "#{RbConfig.ruby} -I#{File.join(Gem.loaded_specs.fetch("dotenv").full_gem_path, "lib")}"
  end

  def run_script(script, *args, env: {})
    full_env = {"PATH" => @bin, "HOME" => @dir}.merge(env)
    Open3.capture3(full_env, "/bin/bash", File.join(@dir, "scripts", script), *args, unsetenv_others: true)
  end

  # run_script with a deadline: [out, err, status], status nil when the
  # script was still running after `seconds` (it is killed then).
  def run_script_bounded(seconds, script, *args, env: {})
    full_env = {"PATH" => @bin, "HOME" => @dir}.merge(env)
    Open3.popen3(full_env, "/bin/bash", File.join(@dir, "scripts", script), *args,
      unsetenv_others: true, pgroup: true) do |stdin, out, err, thread|
      stdin.close
      readers = [out, err].map { |io| Thread.new { io.read } }
      unless thread.join(seconds)
        begin
          Process.kill("KILL", -thread.pid)
        rescue Errno::ESRCH
          nil
        end
        thread.join
        return [readers[0].value, readers[1].value, nil]
      end
      [readers[0].value, readers[1].value, thread.value]
    end
  end

  LOG_ROLL_BYTES = 5 * 1024 * 1024

  def write_launchd_log(name, content)
    path = File.join(@dir, "logs", name)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
    path
  end

  # The script with its stdout/stderr opened on the given files in append
  # mode, the way launchd opens StandardOutPath/StandardErrorPath.
  def run_script_into_logs(script, *args, out:, err:, env: {})
    full_env = {"PATH" => @bin, "HOME" => @dir}.merge(env)
    pid = Process.spawn(full_env, "/bin/bash", File.join(@dir, "scripts", script), *args,
      unsetenv_others: true, in: File::NULL, out: [out, "a"], err: [err, "a"])
    Process.wait2(pid).last
  end

  def calls
    File.exist?(@log) ? File.readlines(@log, chomp: true) : []
  end
end
