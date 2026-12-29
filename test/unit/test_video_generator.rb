# frozen_string_literal: true

require_relative "../test_helper"
require "video_generator"
require "video_builder"
require "minitest/mock"

class TestVideoGenerator < Minitest::Test
  def setup
    @tmpdir = Dir.mktmpdir("podgen_video_test")
    @generator = VideoGenerator.new
  end

  def teardown
    if @stuck_dir
      system("pkill", "-KILL", "-f", @stuck_dir, err: File::NULL)
      FileUtils.rm_rf(@stuck_dir)
    end
    FileUtils.rm_rf(@tmpdir)
  end

  # --- ffmpeg_command ---

  def test_ffmpeg_command_includes_all_inputs
    cmd = @generator.send(:ffmpeg_command, "/tmp/cover.jpg", "/tmp/audio.mp3", "/tmp/output.mp4")

    assert_includes cmd, "-loop"
    assert_includes cmd, "/tmp/cover.jpg"
    assert_includes cmd, "/tmp/audio.mp3"
    assert_includes cmd, "/tmp/output.mp4"
  end

  def test_ffmpeg_command_uses_h264_aac
    cmd = @generator.send(:ffmpeg_command, "img.jpg", "audio.mp3", "out.mp4")

    assert_includes cmd, "libx264"
    assert_includes cmd, "aac"
  end

  # ffmpeg's native AAC encoder can stop advancing on some mono speech at
  # 192k; at 128k the same input encodes.
  def test_audio_is_encoded_at_a_rate_the_encoder_converges_on
    cmd = @generator.send(:ffmpeg_command, "img.jpg", "audio.mp3", "out.mp4")

    assert_equal ["-c:a", "aac", "-b:a", "128k"], cmd[cmd.index("-c:a"), 4]
  end

  def test_ffmpeg_command_includes_youtube_optimizations
    cmd = @generator.send(:ffmpeg_command, "img.jpg", "audio.mp3", "out.mp4")

    assert_includes cmd, "stillimage"
    assert_includes cmd, "+faststart"
    assert_includes cmd, "yuv420p"
  end

  def test_ffmpeg_command_scales_to_1920x1080
    cmd = @generator.send(:ffmpeg_command, "img.jpg", "audio.mp3", "out.mp4")

    assert cmd.any? { |arg| arg.include?("1920") && arg.include?("1080") },
      "Command should scale to 1920x1080"
  end

  # --- generate (integration, requires ffmpeg) ---

  def test_generate_creates_mp4_file
    skip "ffmpeg not available" unless ffmpeg_available?

    audio_path = create_test_audio
    image_path = create_test_image
    output_path = File.join(@tmpdir, "episode.mp4")

    @generator.generate(audio_path, image_path, output_path)

    assert File.exist?(output_path), "MP4 file should be created"
    assert File.size(output_path) > 0, "MP4 file should not be empty"
  end

  def test_generate_failed_ffmpeg_leaves_no_mp4
    output_path = File.join(@tmpdir, "episode.mp4")
    mp3_path = File.join(@tmpdir, "episode.mp3")
    File.write(mp3_path, "audio")
    partial_write = ->(_image, _audio, part_path, _seconds) {
      ["sh", "-c", 'echo partial > "$0"; echo "Conversion failed!" >&2; exit 1', part_path]
    }

    error = @generator.stub :ffmpeg_command, partial_write do
      assert_raises(RuntimeError) { @generator.generate(mp3_path, "cover.jpg", output_path) }
    end

    assert_match(/exit 1\): Conversion failed!/, error.message)
    refute File.exist?(output_path), "a failed render must not leave an mp4"
    refute VideoBuilder.reusable?(mp3_path: mp3_path, video_path: output_path)
    assert_equal ["episode.mp3"], Dir.children(@tmpdir), "no part leftovers"
  end

  def test_generate_kills_ffmpeg_and_raises_when_it_exceeds_the_time_limit
    output_path = File.join(@tmpdir, "episode.mp4")
    generator = VideoGenerator.new(timeout: 0.5)
    started = now

    error = generator.stub :ffmpeg_command, stuck_command do
      assert_raises(VideoGenerator::TimedOut) { generator.generate("audio.mp3", "cover.jpg", output_path) }
    end

    assert_operator now - started, :<, 0.5 + DeadlineCommand::KILL_GRACE + 2, "must end at the bound"
    assert_kind_of RuntimeError, error, "the caller reports it as this episode's failure"
    assert_match(/0\.5s/, error.message)
    assert_none_left
    assert_empty Dir.children(@tmpdir), "no mp4 and no part leftovers"
  end

  def test_generate_kills_ffmpeg_when_interrupted
    output_path = File.join(@tmpdir, "episode.mp4")
    command = stuck_command
    runner = Thread.new do
      @generator.stub :ffmpeg_command, command do
        @generator.generate("audio.mp3", "cover.jpg", output_path)
      end
    end
    runner.report_on_exception = false
    deadline = now + 10
    sleep 0.05 until stuck_sleep_up? || !runner.alive? || now > deadline
    assert stuck_sleep_up?, "the fake command never started"

    started = now
    runner.raise(Interrupt)

    assert_raises(Interrupt) { runner.value }
    assert_operator now - started, :<, 10, "must not wait for the child to finish"
    assert_none_left
    assert_empty Dir.children(@tmpdir)
  end

  def test_default_time_limit_is_bounded
    assert_operator VideoGenerator::ENCODE_TIMEOUT, :<=, 3600
  end

  # A looped still at one frame a second with -shortest alone ran the video
  # stream well past the audio (a 10 s audio gave a 30 s video stream).
  def test_generate_video_ends_with_the_audio
    skip "ffmpeg not available" unless ffmpeg_available?

    audio_path = create_test_audio(seconds: 10)
    output_path = File.join(@tmpdir, "episode.mp4")

    @generator.generate(audio_path, create_test_image, output_path)

    video = stream_duration(output_path, "v:0")
    audio = stream_duration(output_path, "a:0")
    assert_in_delta audio, video, 1.0, "video stream #{video}s vs audio stream #{audio}s"
    assert_in_delta 10.0, audio, 1.0
  end

  def test_ffmpeg_command_caps_the_output_at_the_audio_length
    cmd = @generator.send(:ffmpeg_command, "img.jpg", "audio.mp3", "out.mp4", 284.5)

    assert_equal ["-t", "284.500"], cmd[cmd.index("-t"), 2]
    assert_equal "out.mp4", cmd.last
    refute_includes cmd, "-shortest", "with -t it clips the audio's tail to the last whole frame"
  end

  def test_ffmpeg_command_without_a_known_length_relies_on_shortest
    cmd = @generator.send(:ffmpeg_command, "img.jpg", "audio.mp3", "out.mp4", nil)

    refute_includes cmd, "-t"
    assert_includes cmd, "-shortest"
  end

  def test_generate_success_leaves_only_the_mp4
    skip "ffmpeg not available" unless ffmpeg_available?

    audio_path = create_test_audio
    image_path = create_test_image
    output_path = File.join(@tmpdir, "episode.mp4")

    @generator.generate(audio_path, image_path, output_path)

    assert_equal ["episode.mp4", "test.jpg", "test.mp3"], Dir.children(@tmpdir).sort
  end

  private

  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  # A command that leaves a part file and never finishes. Its shell and the
  # sleep it waits on both carry a unique directory in their command lines,
  # so the tests can tell whether anything of it remains, started or not.
  def stuck_command
    @stuck_dir = Dir.mktmpdir("podgen_video_stuck")
    sleep_path = File.join(@stuck_dir, "sleep")
    File.symlink("/bin/sleep", sleep_path)
    ->(_image, _audio, part_path, _seconds) {
      ["sh", "-c", 'echo partial > "$1"; "$0" 60', sleep_path, part_path]
    }
  end

  def stuck_sleep_up? = system("pgrep", "-f", File.join(@stuck_dir, "sleep"), out: File::NULL)

  def assert_none_left
    deadline = now + 3
    sleep 0.05 while stuck_left? && now < deadline
    refute stuck_left?, "a process of the stuck command outlived the call"
  end

  def stuck_left? = system("pgrep", "-f", @stuck_dir, out: File::NULL)

  def ffmpeg_available?
    system("ffmpeg", "-version", out: File::NULL, err: File::NULL)
  end

  def stream_duration(path, stream)
    out, = Open3.capture2("ffprobe", "-v", "error", "-select_streams", stream,
      "-show_entries", "stream=duration", "-of", "csv=p=0", path)
    Float(out.strip)
  end

  def create_test_audio(seconds: 1)
    path = File.join(@tmpdir, "test.mp3")
    system("ffmpeg", "-f", "lavfi", "-i", "sine=frequency=440:duration=#{seconds}",
      "-c:a", "libmp3lame", "-b:a", "128k", path,
      out: File::NULL, err: File::NULL)
    path
  end

  def create_test_image
    path = File.join(@tmpdir, "test.jpg")
    system("ffmpeg", "-f", "lavfi", "-i", "color=c=blue:s=640x480:d=1",
      "-frames:v", "1", path,
      out: File::NULL, err: File::NULL)
    path
  end
end
