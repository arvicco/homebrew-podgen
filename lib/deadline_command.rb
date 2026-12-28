# frozen_string_literal: true

require "open3"

# Runs an external command with a deadline (P37-9; first written for the
# video render). The child is killed when the deadline passes and when the
# calling thread is unwound by anything else, an interrupt included, so it
# never outlives the call.
module DeadlineCommand
  KILL_GRACE = 2

  module_function

  # [stdout, stderr, status] like Open3.capture3, or nil when the command
  # was still running after timeout seconds (it is killed).
  def capture3(*cmd, timeout:)
    Open3.popen3(*cmd) do |stdin, stdout, stderr, waiter|
      stdin.close
      readers = [stdout, stderr].map { |io| Thread.new { io.read } }
      begin
        return nil unless waiter.join(timeout)

        [readers.first.value, readers.last.value, waiter.value]
      ensure
        stop(waiter)
        readers.each(&:join)
      end
    end
  end

  def stop(waiter)
    return unless waiter.alive?

    Process.kill("TERM", waiter.pid)
    Process.kill("KILL", waiter.pid) unless waiter.join(KILL_GRACE)
    waiter.join
  rescue Errno::ESRCH
    # already gone
  end
end
