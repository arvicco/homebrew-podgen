# frozen_string_literal: true

require "open3"
require "json"
require "tmpdir"
require "securerandom"
require_relative "loggable"
require_relative "subtitle_parser"

class YouTubeDownloader
  include Loggable
  DEFAULT_BROWSER = "chrome"

  # Raised when yt-dlp is still running at its deadline. A RuntimeError, so
  # callers treat it like any other failed yt-dlp run.
  class TimedOut < RuntimeError; end

  # Bounds on one yt-dlp run (P37-6): `--cookies-from-browser` can block on
  # a keychain prompt, and a run without end would hold the caller and any
  # lock it has. Queries (version, metadata, thumbnail, captions) take
  # seconds; an audio download is bounded more loosely.
  QUERY_TIMEOUT = 120
  DOWNLOAD_TIMEOUT = 1800
  KILL_GRACE = 2

  def initialize(logger: nil)
    @logger = logger
    @verified = false
    @browser = ENV.fetch("YOUTUBE_BROWSER", DEFAULT_BROWSER)
    @query_timeout = QUERY_TIMEOUT
    @download_timeout = DOWNLOAD_TIMEOUT
  end

  # Returns { id:, title:, description:, duration:, url:, uploader:, thumbnail: }
  def fetch_metadata(url)
    verify_yt_dlp!
    log("Fetching metadata: #{url}")
    stdout, stderr, status = capture(
      "yt-dlp", *cookies_args, "--dump-json", "--no-playlist", url, timeout: @query_timeout
    )
    raise "yt-dlp metadata failed: #{stderr.strip}" unless status.success?

    data = JSON.parse(stdout)
    canonical_url = data["webpage_url"] || url

    {
      id: data["id"],
      title: data["title"],
      description: data["description"].to_s[0, 2000],
      duration: data["duration"],
      url: canonical_url,
      uploader: data["uploader"],
      thumbnail: data["thumbnail"]
    }
  end

  # Downloads the video thumbnail. Returns temp file path or nil on failure.
  def download_thumbnail(url)
    verify_yt_dlp!
    stem = File.join(Dir.tmpdir, "podgen_thumb_#{Process.pid}_#{SecureRandom.hex(4)}")
    path = "#{stem}.%(ext)s"

    log("Downloading thumbnail: #{url}")
    _stdout, stderr, status = capture(
      "yt-dlp", *cookies_args,
      "--write-thumbnail", "--skip-download",
      "--convert-thumbnails", "jpg",
      "--no-playlist",
      "-o", path,
      url,
      timeout: @query_timeout
    )

    unless status.success?
      log("Thumbnail download failed (non-fatal): #{stderr.strip}")
      return nil
    end

    # yt-dlp writes thumbnail as the output path with image extension
    thumb = Dir.glob("#{stem}.{jpg,webp,png}").first
    unless thumb && File.exist?(thumb) && File.size(thumb) > 0
      log("Thumbnail file not found after download (non-fatal)")
      return nil
    end

    log("Downloaded thumbnail: #{(File.size(thumb) / 1024.0).round(1)} KB")
    thumb
  rescue => e # skippable: the episode proceeds without a thumbnail
    log("Thumbnail download error (non-fatal): #{e.class}: #{e.message}")
    nil
  end

  # Downloads audio as MP3, returns temp file path
  def download_audio(url)
    stem = File.join(Dir.tmpdir, "podgen_yt_#{Process.pid}_#{SecureRandom.hex(4)}")
    output_template = "#{stem}.%(ext)s"
    expected_path = "#{stem}.mp3"

    log("Downloading audio: #{url}")
    _stdout, stderr, status = capture(
      "yt-dlp", *cookies_args,
      "-x", "--audio-format", "mp3",
      "--no-playlist",
      "-o", output_template,
      url,
      timeout: @download_timeout
    )
    raise "yt-dlp download failed: #{stderr.strip}" unless status.success?
    raise "Downloaded file not found: #{expected_path}" unless File.exist?(expected_path)
    raise "Downloaded file is empty" unless File.size(expected_path) > 0

    log("Downloaded: #{(File.size(expected_path) / (1024.0 * 1024)).round(2)} MB")
    expected_path
  end

  # Fetches auto-captions or manual subs for the given language.
  # Returns plain text (SRT timestamps stripped) or nil on any error.
  def fetch_captions(url, language:)
    Dir.mktmpdir("podgen_subs") do |dir|
      output_template = File.join(dir, "subs")

      _stdout, _stderr, status = capture(
        "yt-dlp", *cookies_args,
        "--write-auto-subs", "--write-subs",
        "--sub-lang", language,
        "--sub-format", "srt",
        "--skip-download",
        "--no-playlist",
        "-o", output_template,
        url,
        timeout: @query_timeout
      )

      unless status.success?
        log("Caption fetch failed (non-fatal)")
        return nil
      end

      # Find the downloaded subtitle file
      sub_file = Dir.glob(File.join(dir, "subs*.srt")).first
      unless sub_file
        log("No captions found for language '#{language}'")
        return nil
      end

      srt_content = File.read(sub_file, encoding: "UTF-8")
      text = SubtitleParser.parse_srt(srt_content)

      if text.empty?
        log("Captions file was empty")
        return nil
      end

      log("Fetched captions: #{text.length} chars (#{language})")
      text
    end
  rescue => e # skippable: transcription proceeds without captions
    log("Caption fetch error (non-fatal): #{e.class}: #{e.message}")
    nil
  end

  private

  def cookies_args
    ["--cookies-from-browser", @browser]
  end

  # Runs cmd and returns [stdout, stderr, status], as Open3.capture3 does,
  # within timeout seconds (P37-6). As VideoGenerator does for ffmpeg, the
  # child is killed at the deadline (TimedOut) and when this thread is
  # unwound by anything else; it runs in its own process group so the
  # ffmpeg yt-dlp starts for a conversion goes with it.
  def capture(*cmd, timeout:)
    Open3.popen3(*cmd, pgroup: true) do |stdin, stdout, stderr, waiter|
      stdin.close
      readers = [stdout, stderr].map { |io| Thread.new { io.read } }
      begin
        unless waiter.join(timeout)
          raise TimedOut, "#{cmd.first} did not finish within #{timeout}s and was killed"
        end
        [readers.first.value, readers.last.value, waiter.value]
      ensure
        stop_group(waiter)
        readers.each(&:join)
      end
    end
  end

  # TERM, then KILL after KILL_GRACE, to the child's whole process group.
  def stop_group(waiter)
    return unless waiter.alive?

    Process.kill("TERM", -waiter.pid)
    Process.kill("KILL", -waiter.pid) unless waiter.join(KILL_GRACE)
    waiter.join
  rescue Errno::ESRCH
    # already gone
  end

  # Delegated to SubtitleParser for backward compatibility with tests.
  def strip_srt_timestamps(srt)
    SubtitleParser.parse_srt(srt)
  end

  def verify_yt_dlp!
    return if @verified

    _out, _err, status = capture("yt-dlp", "--version", timeout: @query_timeout)
    unless status.success?
      raise "yt-dlp is not working correctly. Install with: brew install yt-dlp"
    end
    @verified = true
  rescue Errno::ENOENT
    raise "yt-dlp is not installed or not on $PATH. Install with: brew install yt-dlp"
  end
end
