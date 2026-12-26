# frozen_string_literal: true

require "open3"
require "json"
require "fileutils"
require "tmpdir"
require_relative "loggable"

class AudioAssembler
  include Loggable
  SAMPLE_RATE = 44_100
  BITRATE = "192k" # the language pipeline, and the default
  NEWS_BITRATE = "128k" # the news pipeline (Voicer); its TTS voices arrive at 128 kbps
  TARGET_LUFS = -16
  TRUE_PEAK = -1.5
  LRA = 11
  INTRO_FADE_OUT = 3 # seconds
  OUTRO_FADE_IN = 2  # seconds

  # Returns the duration of an audio file in seconds via ffprobe.
  # Two deliberate contracts (P1-4, Q-01): this class method returns nil on any
  # failure (callers chain fallbacks: rss_generator, stats, groq/tts agents);
  # the instance method below raises, because inside assembly a probe failure
  # is fatal, and memoizes per file identity.
  # Standalone class method — no instance needed, no verify_ffmpeg! side effect.
  # Returns nil if ffprobe fails or isn't installed.
  def self.probe_duration(path)
    stdout, _stderr, status = Open3.capture3(
      "ffprobe", "-v", "quiet",
      "-show_entries", "format=duration",
      "-of", "csv=p=0",
      path
    )
    return nil unless status.success?

    duration = stdout.strip.to_f
    duration > 0 ? duration : nil
  rescue Errno::ENOENT
    nil
  end

  def initialize(logger: nil, bitrate: BITRATE)
    @logger = logger
    @bitrate = bitrate
    @root = File.expand_path("..", __dir__)
    @duration_cache = {}
    verify_ffmpeg!
  end

  # Input: segment_paths (array of MP3 paths), output_path (final MP3 path)
  # Optional: intro_path, outro_path (skipped if nil or file doesn't exist)
  # Optional: metadata hash (e.g. { title: "...", artist: "..." }) — sets ID3 tags on output
  def assemble(segment_paths, output_path, intro_path: nil, outro_path: nil, metadata: {}, segment_pause: 0)
    intro_path = nil unless intro_path && File.exist?(intro_path)
    outro_path = nil unless outro_path && File.exist?(outro_path)

    all_inputs = []
    all_inputs << intro_path if intro_path
    all_inputs.concat(segment_paths)
    all_inputs << outro_path if outro_path

    if all_inputs.empty?
      log("No audio inputs provided")
      return nil
    end

    FileUtils.mkdir_p(File.dirname(output_path))

    # Step 1: Concatenate all inputs with resampling and crossfades
    concat_path = output_path.sub(/\.mp3$/, "_concat.mp3")
    # The final pass writes a part file renamed only on success, so a failed
    # run leaves no partial episode mp3. ".mp3.part" matches no *.mp3 glob.
    part_path = "#{output_path}.part"
    begin
      log("Concatenating #{all_inputs.length} audio files...")
      concatenate(all_inputs, concat_path, intro: intro_path, outro: outro_path,
                  segment_pause: segment_pause)

      # Step 2: Two-pass loudness normalization
      log("Normalizing loudness to #{TARGET_LUFS} LUFS...")
      measurements = loudnorm_analyze(concat_path)
      loudnorm_apply(concat_path, part_path, measurements, metadata: metadata)
      File.rename(part_path, output_path)
    ensure
      # Clean up intermediate files (and the part file of a failed run)
      File.delete(concat_path) if File.exist?(concat_path)
      File.delete(part_path) if File.exist?(part_path)
    end

    duration = probe_duration(output_path)
    size_mb = (File.size(output_path) / (1024.0 * 1024)).round(2)
    log("Output: #{output_path} (#{duration.round(1)}s, #{size_mb} MB)")

    output_path
  end

  # Trims input audio to a target duration with a fade-out at the end.
  # Resamples to mono 44100 Hz to match assembler standard.
  def trim_to_duration(input_path, output_path, duration_seconds)
    fade_duration = 2
    fade_start = [duration_seconds - fade_duration, 0].max

    args = [
      "-i", input_path,
      "-t", duration_seconds.to_s,
      "-af", "afade=t=out:st=#{fade_start}:d=#{fade_duration},aresample=#{SAMPLE_RATE},aformat=sample_fmts=fltp:channel_layouts=mono",
      "-c:a", "libmp3lame", "-b:a", @bitrate,
      "-ar", SAMPLE_RATE.to_s,
      "-y", output_path
    ]

    log("Trimming #{input_path} to #{duration_seconds}s with fade-out")
    run_ffmpeg(args, "trim")
    output_path
  end

  EDGE_FADE = 0.15

  # A short fade-in at the start and/or fade-out at the end (P26-2: an
  # automatic story cut that found no pause at that edge). Resamples to
  # mono 44100 Hz like the other trim steps.
  def fade_edges(input_path, output_path, fade_in:, fade_out:)
    fades = []
    fades << "afade=t=in:st=0:d=#{EDGE_FADE}" if fade_in
    fades << "afade=t=out:st=#{[probe_duration(input_path) - EDGE_FADE, 0].max.round(3)}:d=#{EDGE_FADE}" if fade_out
    args = [
      "-i", input_path,
      "-af", [*fades, "aresample=#{SAMPLE_RATE}", "aformat=sample_fmts=fltp:channel_layouts=mono"].join(","),
      "-map_metadata", "-1",
      "-c:a", "libmp3lame", "-b:a", @bitrate,
      "-ar", SAMPLE_RATE.to_s,
      "-y", output_path
    ]
    log("Fading #{[("in" if fade_in), ("out" if fade_out)].compact.join(" and ")} (#{EDGE_FADE}s)")
    run_ffmpeg(args, "fade")
    output_path
  end

  # Removes interior segments from audio via atrim + concat filter_complex.
  # keep_segments: array of SnipInterval::Interval (or anything responding to .from/.to)
  # Each segment defines a time range to KEEP from the original audio.
  def snip_segments(input_path, output_path, keep_segments)
    filter_parts = []
    labels = []

    keep_segments.each_with_index do |seg, i|
      label = "[s#{i}]"
      filter_parts << "[0:a]atrim=#{seg.from.round(6)}:#{seg.to.round(6)},asetpts=PTS-STARTPTS,aresample=#{SAMPLE_RATE},aformat=sample_fmts=fltp:channel_layouts=mono#{label}"
      labels << label
    end

    n = keep_segments.length
    filter_parts << "#{labels.join}concat=n=#{n}:v=0:a=1[out]"
    filter_complex = filter_parts.join(";")

    args = [
      "-i", input_path,
      "-filter_complex", filter_complex,
      "-map", "[out]",
      "-map_metadata", "-1",
      "-c:a", "libmp3lame", "-b:a", @bitrate,
      "-ar", SAMPLE_RATE.to_s,
      "-y", output_path
    ]

    log("Snipping audio: keeping #{keep_segments.length} segment(s)")
    run_ffmpeg(args, "snip")
    output_path
  end

  # Extracts a time range from an audio file. Resamples to mono 44100 Hz.
  def extract_segment(input_path, output_path, start_time, end_time)
    extract_speech(input_path, output_path, start_time, end_time)
    output_path
  end

  # Returns the duration of an audio file in seconds (cached).
  def probe_duration(path)
    key = duration_cache_key(path)
    return @duration_cache[key] if @duration_cache.key?(key)

    stdout, stderr, status = Open3.capture3(
      "ffprobe", "-v", "quiet",
      "-show_entries", "format=duration",
      "-of", "csv=p=0",
      path
    )

    unless status.success?
      text = stderr.scrub # truncated multibyte tags (see loudnorm_analyze)
      raise "ffprobe failed for #{path}: #{text}"
    end

    @duration_cache[key] = stdout.strip.to_f
  end

  # Memo keyed by (path, mtime, size): a re-voiced or trimmed file is re-probed.
  def duration_cache_key(path)
    stat = File.stat(path)
    [path, stat.mtime.to_f, stat.size]
  rescue Errno::ENOENT
    [path, nil, nil]
  end

  private

  def concatenate(inputs, output_path, intro: nil, outro: nil, segment_pause: 0)
    filter_parts = []
    stream_labels = []
    silence_count = 0

    inputs.each_with_index do |input, i|
      # Insert silence pad between content segments (not after intro or before outro)
      if segment_pause > 0 && i > 0 && input != outro && inputs[i - 1] != intro
        silence_label = "[silence#{silence_count}]"
        filter_parts << "anullsrc=r=#{SAMPLE_RATE}:cl=mono,atrim=0:#{segment_pause},aformat=sample_fmts=fltp#{silence_label}"
        stream_labels << silence_label
        silence_count += 1
      end

      # Resample all inputs to consistent format
      label = "[a#{i}]"
      filter = "[#{i}:a]aresample=#{SAMPLE_RATE},aformat=sample_fmts=fltp:channel_layouts=mono"

      # Apply fade-out on intro
      if input == intro
        dur = probe_duration(input)
        fade_start = [dur - INTRO_FADE_OUT, 0].max
        filter += ",afade=t=out:st=#{fade_start.round(3)}:d=#{INTRO_FADE_OUT}"
      end

      # Apply fade-in on outro
      if input == outro
        filter += ",afade=t=in:d=#{OUTRO_FADE_IN}"
      end

      filter += label
      filter_parts << filter
      stream_labels << label
    end

    n = stream_labels.length
    concat_filter = "#{stream_labels.join}concat=n=#{n}:v=0:a=1[out]"
    filter_parts << concat_filter

    filter_complex = filter_parts.join(";")

    args = inputs.flat_map { |p| ["-i", p] }
    args += [
      "-filter_complex", filter_complex,
      "-map", "[out]",
      "-map_metadata", "-1",
      "-c:a", "libmp3lame", "-b:a", @bitrate,
      "-ar", SAMPLE_RATE.to_s,
      "-y", output_path
    ]

    run_ffmpeg(args, "concatenate")
  end

  def loudnorm_analyze(input_path)
    args = [
      "-i", input_path,
      "-af", "loudnorm=I=#{TARGET_LUFS}:TP=#{TRUE_PEAK}:LRA=#{LRA}:print_format=json",
      "-f", "null", "/dev/null"
    ]

    _stdout, stderr, status = run_ffmpeg_raw(args)
    # ffmpeg's metadata dump cuts tag values at 255 bytes, splitting
    # multibyte UTF-8 characters: stderr can be invalid UTF-8.
    text = stderr.scrub
    unless status.success?
      raise "Loudnorm analysis failed: #{text}"
    end

    # Extract JSON from ffmpeg stderr (it's printed at the end)
    json_match = text.match(/\{[^}]*"input_i"[^}]*\}/m)
    raise "Could not parse loudnorm measurements from ffmpeg output" unless json_match

    JSON.parse(json_match[0])
  end

  def loudnorm_apply(input_path, output_path, measurements, metadata: {})
    params = [
      "I=#{TARGET_LUFS}",
      "TP=#{TRUE_PEAK}",
      "LRA=#{LRA}",
      "measured_I=#{measurements['input_i']}",
      "measured_TP=#{measurements['input_tp']}",
      "measured_LRA=#{measurements['input_lra']}",
      "measured_thresh=#{measurements['input_thresh']}",
      "offset=#{measurements['target_offset']}",
      "linear=true"
    ]
    loudnorm_filter = "loudnorm=#{params.join(':')}"

    args = [
      "-i", input_path,
      "-af", loudnorm_filter,
      "-ar", SAMPLE_RATE.to_s,
      "-c:a", "libmp3lame", "-b:a", @bitrate,
      "-map_metadata", "-1"
    ]
    metadata.each { |key, value| args.push("-metadata", "#{key}=#{value}") }
    # -f: the output may be a ".part" file, whose extension names no format
    args.push("-f", "mp3", "-y", output_path)

    run_ffmpeg(args, "loudnorm apply")
  end

  def run_ffmpeg(args, step_name)
    _stdout, stderr, status = run_ffmpeg_raw(args)
    unless status.success?
      text = stderr.scrub # truncated multibyte tags (see loudnorm_analyze)
      raise "ffmpeg #{step_name} failed (exit #{status.exitstatus}): #{text.split("\n").last(5).join("\n")}"
    end
  end

  def run_ffmpeg_raw(args)
    cmd = ["ffmpeg"] + args
    log("  Running: ffmpeg #{args.join(' ')}")
    Open3.capture3(*cmd)
  end

  def extract_speech(input_path, output_path, start_time, end_time)
    duration = end_time - start_time

    args = [
      "-ss", start_time.to_s,
      "-i", input_path,
      "-t", duration.to_s,
      "-af", "aresample=#{SAMPLE_RATE},aformat=sample_fmts=fltp:channel_layouts=mono",
      "-c:a", "libmp3lame", "-b:a", @bitrate,
      "-ar", SAMPLE_RATE.to_s,
      "-y", output_path
    ]

    run_ffmpeg(args, "extract speech")
  end

  def verify_ffmpeg!
    _out, _err, status = Open3.capture3("ffmpeg", "-version")
    return if status.success?

    raise "ffmpeg is not installed or not on $PATH. Install with: brew install ffmpeg"
  rescue Errno::ENOENT
    raise "ffmpeg is not installed or not on $PATH. Install with: brew install ffmpeg"
  end
end
