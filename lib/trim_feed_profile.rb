# frozen_string_literal: true

require "yaml"
require_relative "trim_examples"

# A feed's own trim history (P26-4), read from the listening archive's
# <basename>.trim.yml records (ListeningArchive). Read only; the archive
# directory is injected.
#
#   reader = TrimFeedProfile.new(archive_dir:)
#   reader.records   # [{ basename:, record: }] readable records, oldest first
#   reader.unreadable # count of files that did not parse to a Hash
#   reader.profile(feed_key, exclude: nil)
#   # => { feed_key:, records:, skipped:, auto:,
#   #      start: { min:, max:, median: } | nil,  kept start (s)
#   #      tail:  { min:, max:, median: } | nil,  duration - kept end (s)
#   #      stable_start: }
#
# Only human-checked cuts are references (HUMAN_METHODS: method absent —
# records older than the automatic trim — manual, reviewed or corrected);
# method auto records are counted as auto: and used for nothing else. A
# human-checked record counts when it has a positive source_duration and
# kept_segments as a list of [from, to] pairs (an empty list keeps the
# whole source); other records of the feed are skipped and counted. stable_start is true
# with MIN_RECORDS or more records whose middle MIDDLE_SHARE of starts lie
# within STABLE_SPREAD seconds. exclude (a basename or a list) leaves
# records out — leave-one-out replays exclude the episode under test.
class TrimFeedProfile
  MIN_RECORDS = 5
  STABLE_SPREAD = 4.0
  MIDDLE_SHARE = 0.8r # exact, so 10 records drop exactly one at each end
  HUMAN_METHODS = [nil, "manual", "reviewed", "corrected"].freeze

  # The story-trim anchors ({ starts_after:, ends_with: }, only the keys
  # given) of the RSS entry an episode came from, or nil. +feeds+ are the
  # show's RSS entries (PodcastConfig#sources["rss"]: URL strings or option
  # hashes). The entry matches by its URL when feed_url is known, else by
  # EpisodeSource.feed_key of its URL; with no match and a single
  # configured entry, that entry. A feed whose audio is served from another
  # host than its RSS matches only through feed_url or the single-entry rule.
  def self.anchors_for(feeds, feed_key:, feed_url: nil)
    require_relative "episode_source"
    entries = Array(feeds)
    entry = (feed_url && entries.find { url_of(it) == feed_url }) ||
      (feed_key && entries.find { EpisodeSource.feed_key(url_of(it)) == feed_key }) ||
      ((entries.length == 1) ? entries.first : nil)
    anchors = entry.is_a?(Hash) ? entry.slice(:starts_after, :ends_with) : {}
    anchors unless anchors.empty?
  end

  def self.url_of(entry) = entry.is_a?(Hash) ? entry[:url] : entry

  FEED_LABEL_MAX = 40

  # A feed_key for display: whole up to FEED_LABEL_MAX characters, else
  # host + the first two path segments.
  def self.feed_label(key)
    key = key.to_s
    return "(no feed)" if key.empty?

    (key.length <= FEED_LABEL_MAX) ? key : key.split("/").first(3).join("/")
  end

  def initialize(archive_dir:)
    @archive_dir = archive_dir
    @unreadable = 0
    @records = nil
  end

  # Readable records ordered by recorded_at, then basename (a record with
  # no recorded_at sorts first).
  def records
    @records ||= begin
      @unreadable = 0
      Dir.glob(File.join(@archive_dir, "*.trim.yml")).filter_map do |path|
        record = begin
          YAML.load_file(path)
        rescue => e # skippable: an unreadable record is counted, the others still read
          e
        end
        unless record.is_a?(Hash)
          @unreadable += 1
          next
        end

        {basename: File.basename(path, ".trim.yml"), record: record}
      end.sort_by { [it[:record]["recorded_at"].to_s, it[:basename]] }
    end
  end

  def unreadable
    records
    @unreadable
  end

  # Records of one feed, minus the excluded basenames.
  def feed_records(feed_key, exclude: nil)
    excluded = Array(exclude)
    records.select { it[:record]["feed_key"] == feed_key && !excluded.include?(it[:basename]) }
  end

  def profile(feed_key, exclude: nil)
    all = feed_records(feed_key, exclude: exclude).map { it[:record] }
    auto = all.count { it["method"] == "auto" }
    kept = all.select { human_checked?(it) }.filter_map { kept_edges(it) }
    starts = kept.map(&:first)
    {feed_key: feed_key, records: kept.length, skipped: all.length - auto - kept.length, auto: auto,
     start: spread(starts), tail: spread(kept.map(&:last)), stable_start: stable?(starts)}
  end

  # Up to +limit+ marker examples from the feed's human-checked records,
  # newest first (TrimExamples).
  def examples(feed_key, exclude: nil, limit: TrimExamples::LIMIT)
    checked = feed_records(feed_key, exclude: exclude).map { it[:record] }.select { human_checked?(it) }
    TrimExamples.build(checked, limit: limit)
  end

  # A cut a human made or checked: no method (records older than the
  # automatic trim), manual, reviewed or corrected. An auto cut is no
  # reference for another.
  def human_checked?(record) = HUMAN_METHODS.include?(record["method"])

  # The feed history an automatic story trim of one episode takes:
  # { profile: (for TrimRating.feed_inputs), examples: (for
  # StoryBoundaryAgent#mark) }. exclude leaves the episode's own record out.
  def inputs(feed_key, exclude: nil)
    {profile: profile(feed_key, exclude: exclude), examples: examples(feed_key, exclude: exclude)}
  end

  private

  # [kept start, tail length] or nil when the record cannot say.
  def kept_edges(record)
    duration = record["source_duration"]
    segments = record["kept_segments"]
    return nil unless duration.is_a?(Numeric) && duration.positive? && segments.is_a?(Array)
    return [0.0, 0.0] if segments.empty?
    return nil unless segments.all? { it.is_a?(Array) && it.length == 2 && it.all?(Numeric) }

    [segments.first[0].to_f, (duration - segments.last[1]).to_f.round(3)]
  end

  def spread(values)
    return nil if values.empty?

    sorted = values.sort
    mid = sorted.length / 2
    median = sorted.length.odd? ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2.0
    {min: sorted.first, max: sorted.last, median: median}
  end

  def stable?(starts)
    return false if starts.length < MIN_RECORDS

    drop = (starts.length * (1 - MIDDLE_SHARE) / 2).floor
    middle = starts.sort[drop...(starts.length - drop)]
    middle.last - middle.first <= STABLE_SPREAD + 1e-9
  end
end
