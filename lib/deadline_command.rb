# frozen_string_literal: true

require "open3"

# Runs an external command with a deadline (P37-9; first written for the
# video render). The command runs in its own process group, and the whole
# group is killed when the deadline passes and when the calling thread is
# unwound by anything else, an interrupt included, so nothing it started
# outlives the call or holds its output pipes open.
module DeadlineCommand
  KILL_GRACE = 2

  module_function

  # [stdout, stderr, status] like Open3.capture3, or nil when the command
  # (or a process it started that holds its output) was still running after
  # timeout seconds; the group is killed then.
  def capture3(*cmd, timeout:)
    Open3.popen3(*cmd, pgroup: true) do |stdin, stdout, stderr, waiter|
      stdin.close
      readers = [stdout, stderr].map { |io| Thread.new { io.read } }
      deadline = now + timeout
      finished = false
      begin
        return nil unless waiter.join(timeout) && joined?(readers, deadline)

        finished = true
        [readers.first.value, readers.last.value, waiter.value]
      ensure
        stop(waiter, readers) unless finished
      end
    end
  end

  # TERM to the command's group, then KILL when the child or a reader (a
  # group member holding the pipes) is not done within KILL_GRACE.
  def stop(waiter, readers)
    signal_group("TERM", waiter.pid)
    signal_group("KILL", waiter.pid) unless waiter.join(KILL_GRACE) && joined?(readers, now + KILL_GRACE)
    waiter.join
    readers.each(&:join)
  end

  def joined?(threads, deadline)
    threads.all? { it.join([deadline - now, 0].max) }
  end

  def signal_group(signal, pgid)
    Process.kill(signal, -pgid)
  rescue Errno::ESRCH, Errno::EPERM
    # the group is already empty
  end

  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
end
