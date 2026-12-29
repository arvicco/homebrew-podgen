# frozen_string_literal: true

require "fileutils"
require "json"
require_relative "timestamp_persister"
require_relative "atomic_writer"

# Generates SRT subtitle files from persisted timestamp data.
# SRT is the standard format accepted by YouTube for caption uploads.
module SubtitleGenerator
  MAX_LINE_LENGTH = 80

  # Generate an SRT file from a timestamps JSON file.
  # Returns the output path, or nil if timestamps file is missing.
  def self.generate_srt(timestamps_path, output_path)
    return nil unless File.exist?(timestamps_path)

    data = TimestampPersister.load(timestamps_path)
    segments = data["segments"] || []

    entries = []
    segments.each do |seg|
      sub_segments = split_segment(seg)
      entries.concat(sub_segments.reject { |e| e[:text].empty? })
    end

    srt = entries.each_with_index.map do |entry, i|
      "#{i + 1}\n#{format_srt_time(entry[:start])} --> #{format_srt_time(entry[:end])}\n#{entry[:text]}"
    end.join("\n\n")

    # Temp name, then rename (P37-9): the direct callers (regen, the video
    # path) never leave a cut-off file under the .srt name either.
    AtomicWriter.write(output_path, srt.empty? ? "" : "#{srt}\n")
    output_path
  end

  # Writes <base>.srt for every episode in episodes_dir that has an mp3 and
  # a timing file but no .srt yet; an existing .srt is left as it is.
  # Only a reconciled timing file with segments is used: raw engine text or
  # an empty caption file would ship and never be rewritten.
  # A timing file that fails to load is skipped with a warning, so one bad
  # file never stops the feed rebuild. Returns the number written.
  def self.write_missing(episodes_dir)
    Dir.glob(File.join(episodes_dir, "*_timestamps.json")).sort.count do |ts_path|
      base = File.basename(ts_path, "_timestamps.json")
      srt_path = File.join(episodes_dir, "#{base}.srt")
      next false if File.exist?(srt_path) || !File.exist?(File.join(episodes_dir, "#{base}.mp3"))

      next false unless publishable?(ts_path)

      # Temp name, then rename: a cut-off file never sits under the .srt name.
      tmp = "#{srt_path}.tmp.#{Process.pid}"
      begin
        generate_srt(ts_path, tmp)
        File.rename(tmp, srt_path)
      ensure
        FileUtils.rm_f(tmp)
      end
      true
    rescue => e # skippable: the episode keeps its HTML transcript only
      $stderr.puts "Warning: srt not written for #{base}: #{e.class}: #{e.message}"
      false
    end
  end

  def self.publishable?(timestamps_path)
    data = TimestampPersister.load(timestamps_path)
    data.is_a?(Hash) && data["reconciled"] == true &&
      Array(data["segments"]).any? { it.is_a?(Hash) && !it["text"].to_s.strip.empty? }
  end

  # Format seconds as SRT timestamp: HH:MM:SS,mmm
  def self.format_srt_time(seconds)
    total_ms = (seconds.to_f * 1000).round
    millis = total_ms % 1000
    total_secs = total_ms / 1000
    secs = total_secs % 60
    minutes = (total_secs / 60) % 60
    hours = total_secs / 3600

    format("%02d:%02d:%02d,%03d", hours, minutes, secs, millis)
  end

  # Split a segment into sub-segments if text exceeds MAX_LINE_LENGTH.
  # Time is distributed proportionally by character count.
  def self.split_segment(segment)
    text = segment["text"].to_s.strip
    start_time = segment["start"].to_f
    end_time = segment["end"].to_f

    return [{ start: start_time, end: end_time, text: text }] if text.length <= MAX_LINE_LENGTH

    parts = split_text(text)
    return [{ start: start_time, end: end_time, text: text }] if parts.length <= 1

    total_chars = parts.sum(&:length)
    duration = end_time - start_time
    current = start_time

    parts.map do |part|
      ratio = part.length.to_f / total_chars
      part_duration = duration * ratio
      part_end = current + part_duration
      entry = { start: current, end: part_end, text: part }
      current = part_end
      entry
    end
  end

  # Split text at sentence or comma boundaries, keeping parts under MAX_LINE_LENGTH.
  def self.split_text(text)
    # Try sentence boundaries first
    sentences = text.scan(/[^.!?]+[.!?]+/).map(&:strip)
    tail = text[/[^.!?]*\z/].strip
    sentences << tail unless tail.empty?

    return recombine(sentences.compact.reject(&:empty?)) if sentences.length > 1

    # Fall back to comma boundaries
    clauses = text.split(/,\s*/).map(&:strip)
    return recombine(clauses.reject(&:empty?)) if clauses.length > 1

    # Last resort: split at word boundaries near midpoint
    words = text.split
    mid = words.length / 2
    [words[0...mid].join(" "), words[mid..].join(" ")]
  end

  # Recombine fragments so each chunk stays under MAX_LINE_LENGTH.
  def self.recombine(fragments)
    result = []
    current = +""

    fragments.each do |frag|
      candidate = current.empty? ? frag : "#{current} #{frag}"
      if candidate.length > MAX_LINE_LENGTH && !current.empty?
        result << current
        current = frag
      else
        current = candidate
      end
    end
    result << current unless current.empty?
    result
  end

  private_class_method :split_text, :recombine
end
