# frozen_string_literal: true

require_relative "../test_helper"
require "youtube_downloader"

class TestYouTubeDownloader < Minitest::Test
  # --- strip_srt_timestamps ---

  def test_strip_srt_basic
    srt = <<~SRT
      1
      00:00:01,000 --> 00:00:04,000
      Hello world

      2
      00:00:05,000 --> 00:00:08,000
      This is a test
    SRT

    result = build_downloader.send(:strip_srt_timestamps, srt)
    assert_equal "Hello world This is a test", result
  end

  def test_strip_srt_deduplicates_whitespace
    srt = <<~SRT
      1
      00:00:01,000 --> 00:00:04,000
      Hello   world

      2
      00:00:05,000 --> 00:00:08,000
      More    text    here
    SRT

    result = build_downloader.send(:strip_srt_timestamps, srt)
    assert_equal "Hello world More text here", result
  end

  def test_strip_srt_handles_empty
    result = build_downloader.send(:strip_srt_timestamps, "")
    assert_equal "", result
  end

  def test_strip_srt_handles_only_timestamps
    srt = <<~SRT
      1
      00:00:01,000 --> 00:00:04,000

      2
      00:00:05,000 --> 00:00:08,000
    SRT

    result = build_downloader.send(:strip_srt_timestamps, srt)
    assert_equal "", result
  end

  def test_strip_srt_with_multiline_subtitles
    srt = <<~SRT
      1
      00:00:01,000 --> 00:00:04,000
      First line
      Second line

      2
      00:00:05,000 --> 00:00:08,000
      Third line
    SRT

    result = build_downloader.send(:strip_srt_timestamps, srt)
    assert_equal "First line Second line Third line", result
  end

  def test_strip_srt_with_comma_milliseconds
    srt = "1\n00:01:23,456 --> 00:01:25,789\nText here\n"
    result = build_downloader.send(:strip_srt_timestamps, srt)
    assert_equal "Text here", result
  end

  def test_strip_srt_with_period_milliseconds
    srt = "1\n00:01:23.456 --> 00:01:25.789\nText here\n"
    result = build_downloader.send(:strip_srt_timestamps, srt)
    assert_equal "Text here", result
  end

  # --- cookies_args ---

  def test_cookies_args_default
    dl = build_downloader
    assert_equal ["--cookies-from-browser", "chrome"], dl.send(:cookies_args)
  end

  def test_cookies_args_from_env
    original = ENV["YOUTUBE_BROWSER"]
    ENV["YOUTUBE_BROWSER"] = "firefox"
    dl = YouTubeDownloader.new
    assert_equal ["--cookies-from-browser", "firefox"], dl.send(:cookies_args)
  ensure
    if original
      ENV["YOUTUBE_BROWSER"] = original
    else
      ENV.delete("YOUTUBE_BROWSER")
    end
  end

  # --- P18-6 (Q-137): temp names carry a random suffix, not the pid alone ---

  YtStatus = Struct.new(:success?)

  # Fake yt-dlp: writes the file its -o template names, with the given ext.
  def fake_yt_dlp(ext, written)
    ->(*args, timeout:) {
      path = args[args.index("-o") + 1].sub("%(ext)s", ext)
      File.write(path, "x")
      written << path
      ["", "", YtStatus.new(true)]
    }
  end

  def test_download_audio_two_calls_get_distinct_random_suffixed_paths
    written = []
    dl = build_downloader
    paths = dl.stub(:capture, fake_yt_dlp("mp3", written)) do
      [dl.download_audio("https://youtu.be/a"), dl.download_audio("https://youtu.be/b")]
    end

    paths.each { |p| assert_match(/podgen_yt_#{Process.pid}_\h{8}\.mp3\z/, p) }
    refute_equal paths[0], paths[1]
  ensure
    written&.each { |p| FileUtils.rm_f(p) }
  end

  def test_download_thumbnail_random_suffixed_path_found
    written = []
    dl = build_downloader
    path = dl.stub(:capture, fake_yt_dlp("jpg", written)) do
      dl.download_thumbnail("https://youtu.be/a")
    end

    assert_match(/podgen_thumb_#{Process.pid}_\h{8}\.jpg\z/, path)
  ensure
    written&.each { |p| FileUtils.rm_f(p) }
  end

  # --- P37-6: every yt-dlp run ends within a bound ---

  # A yt-dlp on PATH that never answers in time: it records its own pid and
  # its child's, then waits on the child.
  def with_stuck_yt_dlp
    Dir.mktmpdir("podgen_stuck_ytdlp") do |dir|
      pids = File.join(dir, "pids")
      script = File.join(dir, "yt-dlp")
      File.write(script, "#!/bin/sh\necho $$ >> \"#{pids}\"\nsleep 6 &\necho $! >> \"#{pids}\"\nwait\n")
      File.chmod(0o755, script)
      saved = ENV["PATH"]
      ENV["PATH"] = "#{dir}:#{saved}"
      yield -> { File.exist?(pids) ? File.readlines(pids).map { Integer(it) } : [] }
    ensure
      ENV["PATH"] = saved
    end
  end

  def bounded_downloader
    dl = build_downloader
    dl.instance_variable_set(:@query_timeout, 1.0)
    dl.instance_variable_set(:@download_timeout, 1.0)
    dl
  end

  def process_alive?(pid)
    Process.kill(0, pid)
    true
  rescue Errno::ESRCH
    false
  end

  def assert_all_gone(pids)
    refute_empty pids, "the fake yt-dlp never started"
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
    Thread.pass while pids.any? { process_alive?(it) } && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
    pids.each { refute process_alive?(it), "yt-dlp process #{it} outlived the call" }
  end

  def test_fetch_metadata_kills_a_stuck_yt_dlp_and_its_children_at_the_deadline
    with_stuck_yt_dlp do |pids|
      err = assert_raises(YouTubeDownloader::TimedOut) { bounded_downloader.fetch_metadata("https://youtu.be/a") }
      assert_kind_of RuntimeError, err
      assert_match(/1\.0s/, err.message)
      assert_all_gone(pids.call)
    end
  end

  def test_download_audio_kills_a_stuck_yt_dlp_at_the_deadline
    with_stuck_yt_dlp do |pids|
      assert_raises(YouTubeDownloader::TimedOut) { bounded_downloader.download_audio("https://youtu.be/a") }
      assert_all_gone(pids.call)
    end
  end

  def test_thumbnail_and_captions_give_up_at_the_deadline_non_fatally
    with_stuck_yt_dlp do |pids|
      dl = bounded_downloader
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      assert_nil dl.download_thumbnail("https://youtu.be/a")
      assert_nil dl.fetch_captions("https://youtu.be/a", language: "sl")
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 2.5, "both calls must end at the bound"
      assert_all_gone(pids.call)
    end
  end

  def test_default_bounds_are_set
    dl = YouTubeDownloader.new
    assert_equal YouTubeDownloader::QUERY_TIMEOUT, dl.instance_variable_get(:@query_timeout)
    assert_equal YouTubeDownloader::DOWNLOAD_TIMEOUT, dl.instance_variable_get(:@download_timeout)
    assert_operator YouTubeDownloader::DOWNLOAD_TIMEOUT, :<=, 3600
  end

  private

  def build_downloader
    # Skip yt-dlp verification
    dl = YouTubeDownloader.allocate
    dl.instance_variable_set(:@verified, true)
    dl.instance_variable_set(:@logger, nil)
    dl.instance_variable_set(:@browser, "chrome")
    dl
  end
end
