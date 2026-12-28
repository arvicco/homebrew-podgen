# frozen_string_literal: true

require_relative "../test_helper"
require "deadline_command"

# P37-9: an external command run with a deadline, the child killed on expiry.
class TestDeadlineCommand < Minitest::Test
  def setup
    @tmpdir = Dir.mktmpdir("podgen_deadline")
  end

  def teardown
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

  private

  def process_alive?(pid)
    Process.kill(0, pid)
    true
  rescue Errno::ESRCH
    false
  end
end
