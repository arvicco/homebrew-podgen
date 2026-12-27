# frozen_string_literal: true

require "open3"
require_relative "loggable"
require_relative "audio_assembler"

# Creates an MP4 video from a static cover image and audio file.
# Output is YouTube-optimized: 1920x1080 HD, H.264 + AAC, faststart.
class VideoGenerator
  include Loggable

  # Raised when ffmpeg is still running at the deadline. A RuntimeError, so
  # callers treat it like any other failed render of one episode.
  class TimedOut < RuntimeError; end

  # A render takes seconds (one frame a second, ultrafast preset); an
  # encoder that stops advancing would otherwise hold the caller, and any
  # lock it has, without end.
  ENCODE_TIMEOUT = 900
  KILL_GRACE = 2

  def initialize(logger: nil, timeout: ENCODE_TIMEOUT)
    @logger = logger
    @timeout = timeout
  end

  # Generate an MP4 video from an image and audio file.
  # Returns the output path.
  # ffmpeg writes a part file renamed only on success, so a failed run
  # leaves no partial mp4 for the next batch to reuse.
  def generate(audio_path, image_path, output_path)
    part_path = "#{output_path}.part.mp4"
    cmd = ffmpeg_command(image_path, audio_path, part_path, AudioAssembler.probe_duration(audio_path))
    log("Generating video: #{output_path}")

    stderr, status = run_with_deadline(cmd)
    unless status.success?
      raise "ffmpeg video generation failed (exit #{status.exitstatus}): #{stderr.lines.last(3).join}"
    end
    File.rename(part_path, output_path)

    log("Video created: #{output_path} (#{format_size(File.size(output_path))})")
    output_path
  ensure
    File.delete(part_path) if part_path && File.exist?(part_path)
  end

  private

  # Runs the command and returns [stderr, status]. The child is killed when
  # the deadline passes (TimedOut) and when this thread is unwound by
  # anything else, an interrupt included, so it never outlives the call.
  def run_with_deadline(cmd)
    Open3.popen3(*cmd) do |stdin, stdout, stderr, waiter|
      stdin.close
      readers = [stdout, stderr].map { |io| Thread.new { io.read } }
      begin
        unless waiter.join(@timeout)
          raise TimedOut, "ffmpeg video generation did not finish within #{@timeout}s and was killed"
        end
        [readers.last.value, waiter.value]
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

  # -shortest alone lets the looped still run well past the audio (the
  # muxer buffers seconds of one-frame-a-second video before it sees the
  # audio end), so the output is cut at the probed audio length; -shortest
  # is the fallback when the probe fails (together with -t it clips the
  # audio's last fraction of a second to the last whole video frame).
  def ffmpeg_command(image_path, audio_path, output_path, audio_seconds = nil)
    [
      "ffmpeg", "-y",
      "-loop", "1", "-framerate", "1", "-i", image_path,
      "-i", audio_path,
      "-c:v", "libx264", "-tune", "stillimage", "-preset", "ultrafast",
      "-r", "1",
      "-c:a", "aac", "-b:a", "128k",
      "-vf", "scale=1920:1080:force_original_aspect_ratio=decrease,pad=1920:1080:(ow-iw)/2:(oh-ih)/2:black",
      "-pix_fmt", "yuv420p",
      *(audio_seconds ? ["-t", format("%.3f", audio_seconds)] : ["-shortest"]),
      "-movflags", "+faststart",
      output_path
    ]
  end

  def format_size(bytes)
    mb = bytes / (1024.0 * 1024)
    "#{mb.round(1)} MB"
  end
end
