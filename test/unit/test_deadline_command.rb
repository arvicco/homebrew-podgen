# frozen_string_literal: true

require_relative "../test_helper"
require "deadline_command"

# P37-9: an external command run with a deadline, the child killed on expiry.
class TestDeadlineCommand < Minitest::Test
  def setup
    @tmpdir = Dir.mktmpdir("podgen_deadline")
  end

  def teardown
    system("pkill", "-KILL", "-f", @tmpdir, err: File::NULL)
    FileUtils.rm_rf(@tmpdir)
  end

  def test_capture3_returns_output_and_status_in_time
    out, err, status = DeadlineCommand.capture3("sh", "-c", "echo out; echo err >&2; exit 3", timeout: 5)

    assert_equal "out\n", out
    assert_equal "err\n", err
    assert_equal 3, status.exitstatus
  end

  def test_capture3_kills_the_child_and_returns_nil_on_expiry
    pid_path = File.join(@tmpdir, "pid")

    result = DeadlineCommand.capture3("sh", "-c", 'echo $$ > "$0"; exec sleep 60', pid_path, timeout: 0.5)

    assert_nil result
    refute process_alive?(Integer(File.read(pid_path))), "the stuck child must be gone"
  end

  # A command that leaves a grandchild holding its output pipes: killing the
  # direct child alone left the readers waiting on the grandchild.
  def test_capture3_kills_a_grandchild_and_returns_at_the_bound
    started = now

    result = call_in_time(stuck_script("sleeper &\nwait\n"), timeout: 0.5)

    assert_nil result
    assert_operator now - started, :<, 0.5 + DeadlineCommand::KILL_GRACE + 2, "must return at the bound"
    assert_none_left
  end

  # The child dies on TERM, its grandchild ignores TERM and keeps the pipes:
  # the group is killed when the readers are not done within the grace.
  def test_capture3_kills_a_grandchild_that_ignores_term
    script = stuck_script("trap '' TERM\nsleeper &\ntrap - TERM\nwait\n")
    started = now

    assert_nil call_in_time(script, timeout: 0.5)
    assert_operator now - started, :<, 0.5 + DeadlineCommand::KILL_GRACE + 2, "must return after the grace"
    assert_none_left
  end

  def test_capture3_kills_the_group_when_interrupted
    script = stuck_script("sleeper &\nwait\n")
    runner = Thread.new { DeadlineCommand.capture3(script, timeout: 60) }
    runner.report_on_exception = false
    up_by = now + 10
    sleep 0.05 until system("pgrep", "-f", File.join(@tmpdir, "sleep"), out: File::NULL) || now > up_by
    started = now
    runner.raise(Interrupt)

    assert_raises(Interrupt) { bounded_value(runner) }
    assert_operator now - started, :<, DeadlineCommand::KILL_GRACE + 2, "must not wait for the child"
    assert_none_left
  end

  private

  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  # A shell script in the test's own temp directory whose grandchild is a
  # sleep linked into the same directory, so every process of the command
  # carries the directory in its command line.
  def stuck_script(body)
    File.symlink("/bin/sleep", File.join(@tmpdir, "sleep"))
    script = File.join(@tmpdir, "stuck")
    sleeper = %("#{File.join(@tmpdir, "sleep")}" 60)
    File.write(script, "#!/bin/sh\n#{body.gsub("sleeper", sleeper)}")
    File.chmod(0o755, script)
    script
  end

  # The call in a thread, given up on (and reported) well past any bound.
  def call_in_time(*cmd, timeout:)
    bounded_value(Thread.new { DeadlineCommand.capture3(*cmd, timeout: timeout) })
  end

  def bounded_value(thread)
    flunk "the call did not return" unless thread.join(timeout_cap)
    thread.value
  end

  def timeout_cap = 15

  # Meaningful whether or not the command had started: nothing of it remains.
  def assert_none_left
    deadline = now + 3
    sleep 0.05 while left? && now < deadline
    refute left?, "a process of the command outlived the call"
  end

  def left? = system("pgrep", "-f", @tmpdir, out: File::NULL)


  def process_alive?(pid)
    Process.kill(0, pid)
    true
  rescue Errno::ESRCH
    false
  end
end
