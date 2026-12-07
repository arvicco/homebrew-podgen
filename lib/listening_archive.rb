# frozen_string_literal: true

require "fileutils"
require "time"
require_relative "atomic_writer"
require_relative "yaml_loader"

# Listening archive (P11-0): writes what the owner's interactive
# listening decided, as labelled examples for later automation.
#   kept:     <root>/<basename>.source<ext> + <root>/<basename>.trim.yml
#   rejected: <root>/rejected/<date>-<slug><ext> + a row in <root>/rejected.yml
# Owner data: --ask-trim offers a kept pair's skip/cut for reuse when the
# same episode comes round again, and `stats --trim-replay` (TrimReplay)
# reads the kept pairs to measure automatic trimming, `status` counts the
# trim records' method (TrimFeedProfile); nothing in the feed or site
# reads it. Files are copied, never moved
# — the caller's file (a temp download or the owner's own local file)
# stays where it was.
class ListeningArchive
  def initialize(root:, clock: -> { Time.now })
    @root = root
    @clock = clock
  end

  # Copies the untrimmed source, then writes the sidecar: the pair is
  # complete exactly when both exist.
  def keep(source_path, basename:, record:)
    FileUtils.mkdir_p(@root)
    set_aside_other_pair(basename, record[:audio_url])
    ext = File.extname(source_path)
    Dir.glob(File.join(@root, "#{basename}.source.*")).each { |f| File.delete(f) unless File.extname(f) == ext }
    FileUtils.cp(source_path, File.join(@root, "#{basename}.source#{File.extname(source_path)}"))
    AtomicWriter.write_yaml(File.join(@root, "#{basename}.trim.yml"), stamp(record))
  end

  # The kept pair's sidecar (string keys) when one exists for +basename+
  # and was recorded for +audio_url+; nil otherwise.
  def recorded(basename, audio_url:)
    record = YamlLoader.load(File.join(@root, "#{basename}.trim.yml"), default: {})
    record if record["audio_url"] && record["audio_url"] == audio_url
  end

  # Copies the rejected download (when there is one) and appends a row.
  def reject(source_path, date:, record:)
    path = File.join(@root, "rejected.yml")
    # A file that does not parse as a list is never replaced: raise, so
    # the earlier rows survive and the caller counts a warning. Read
    # before the copy, so a refusal leaves no download without its row.
    rows = YamlLoader.load(path, raise_on_error: true) || []
    raise "#{path} is not a list; left untouched" unless rows.is_a?(Array)
    file = nil
    if source_path && File.exist?(source_path)
      file = free_name(date, record[:title], File.extname(source_path))
      FileUtils.mkdir_p(File.join(@root, "rejected"))
      FileUtils.cp(source_path, File.join(@root, file))
    end
    rows << stamp(record.merge(file: file))
    AtomicWriter.write_yaml(path, rows)
  end

  private

  # A pair an earlier run left for another candidate (its episode never
  # committed, so the day slot was handed out again) moves to the first
  # free <basename>.<n> instead of being overwritten or mixed.
  def set_aside_other_pair(basename, audio_url)
    yml = File.join(@root, "#{basename}.trim.yml")
    return unless File.exist?(yml)
    return if YamlLoader.load(yml, default: {})["audio_url"] == audio_url

    n = 1
    n += 1 while Dir.glob(File.join(@root, "#{basename}.#{n}.{trim.yml,source.*}")).any?
    Dir.glob(File.join(@root, "#{basename}.source.*")).each do |f|
      File.rename(f, File.join(@root, "#{basename}.#{n}.source#{File.extname(f)}"))
    end
    File.rename(yml, File.join(@root, "#{basename}.#{n}.trim.yml"))
  end

  def stamp(record)
    record.to_h { |k, v| [k.to_s, v] }.merge("recorded_at" => @clock.call.iso8601)
  end

  def free_name(date, title, ext)
    base = "rejected/#{date.strftime("%Y-%m-%d")}-#{slug(title)}"
    candidate = "#{base}#{ext}"
    n = 1
    candidate = "#{base}-#{n += 1}#{ext}" while File.exist?(File.join(@root, candidate))
    candidate
  end

  def slug(title)
    s = title.to_s.unicode_normalize(:nfkd).gsub(/\p{Mn}/, "").downcase
      .gsub(/[^a-z0-9]+/, "-").delete_prefix("-").delete_suffix("-")[0, 60].to_s.delete_suffix("-")
    s.empty? ? "episode" : s
  end
end
