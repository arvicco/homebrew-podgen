# frozen_string_literal: true

require "date"
require "set"
require_relative "atomic_writer"
require_relative "yaml_loader"
require_relative "episode_naming"
require_relative "script_artifact"

class EpisodeHistory
  LOOKBACK_DAYS = 7
  RECENT_SCRIPTS = 5 # episodes the news script prompt lists
  CLOSING_MAX_CHARS = 200

  def initialize(history_path, excluded_urls_path: nil)
    @path = history_path
    @excluded_urls_path = excluded_urls_path
  end

  # Returns all episode hashes
  def all_episodes
    YamlLoader.load(@path, default: [])
  end

  # Returns array of recent episode hashes (within lookback window)
  def recent_episodes
    cutoff = (Date.today - LOOKBACK_DAYS).to_s
    all_episodes.select { |e| e["date"] >= cutoff }
  end

  # Returns Set of all URLs from recent episodes + excluded URLs
  def recent_urls
    urls = recent_episodes.flat_map { |e| e["urls"] || [] }.to_set
    urls.merge(excluded_urls)
  end

  # Returns Set of all URLs ever recorded + excluded URLs
  def all_urls
    urls = all_episodes.flat_map { |e| e["urls"] || [] }.to_set
    urls.merge(excluded_urls)
  end

  # Returns array of excluded URLs from the separate file
  def excluded_urls
    return [] unless @excluded_urls_path
    YamlLoader.load(@excluded_urls_path, default: [])
  end

  # Returns formatted string of recent topics for the topic agent prompt
  def recent_topics_summary
    summary = recent_episodes.map { |e|
      "- #{e['date']}: #{(e['topics'] || []).join('; ')}"
    }.join("\n")
    summary.empty? ? nil : summary
  end

  # The last `count` episodes whose <basename>_script.json in `episodes_dir`
  # reads, oldest first: [{ date:, title:, segments: [name, ...], closing: }]
  # with closing the first sentence of the last segment (nil when empty).
  # A missing, unparseable or malformed file skips its row.
  def recent_scripts(episodes_dir, podcast_name, count: RECENT_SCRIPTS)
    rows = EpisodeNaming.each_history_basename(all_episodes, podcast_name).to_a
    rows = rows.each_with_index.sort_by { |(entry, _), i| [entry["date"].to_s, i] }.map(&:first)
    rows.reverse_each.lazy.filter_map { |entry, basename| script_summary(entry, episodes_dir, basename) }
      .first(count).reverse
  end

  # Remove a specific entry by date and suffix index (0-based slot: "" → 0,
  # "a" → 1, ...). The slot resolves through the same mapping HistoryMaps
  # uses (explicit basename wins, else same-day position — P4-9, Q-44).
  # Returns the removed entry, or nil if not found.
  def remove_by_date!(date, suffix_index)
    entries = YamlLoader.load(@path, default: [], raise_on_error: true, empty: :raise)

    global_index = EpisodeNaming.history_entry_index(entries, date, EpisodeNaming.suffix_for(suffix_index))
    return nil unless global_index

    removed = entries.delete_at(global_index)
    write_entries!(entries)
    removed
  end

  # Remove a specific entry by basename. Returns the removed entry, or nil if not found.
  def remove_by_basename!(basename)
    entries = YamlLoader.load(@path, default: [], raise_on_error: true, empty: :raise)
    idx = entry_index(entries, basename)
    return nil unless idx

    removed = entries.delete_at(idx)
    write_entries!(entries)
    removed
  end

  # Rename an entry's basename and date. Used by `podgen move`. Returns the
  # updated entry, or nil if no entry maps to `old_basename`. An entry without
  # an explicit basename is found by its same-day position (the HistoryMaps
  # mapping); every positional entry on the old and new dates first gains the
  # basename it maps to today, so moving one does not shift its siblings
  # (P19-3, Q-124).
  def rename!(old_basename, new_basename:, new_date:)
    entries = YamlLoader.load(@path, default: [], raise_on_error: true, empty: :raise)
    idx = entry_index(entries, old_basename)
    parsed = EpisodeNaming.parse(old_basename)
    return nil unless idx

    pin_positional_basenames!(entries, parsed[:podcast], [parsed[:date], new_date.to_s]) if parsed
    entries[idx]["basename"] = new_basename
    entries[idx]["date"] = new_date.to_s
    write_entries!(entries)
    entries[idx]
  end

  # Append a new episode entry.
  # Uses atomic write (temp file + rename) to prevent corruption from interrupted writes.
  # `languages:` is an optional Hash mapping language code to per-language metadata
  # (e.g. { "en" => { "duration" => 1234.5, "voiced_at" => "2026-04-26T17:32:00Z" } })
  def record!(date:, title:, topics:, urls:, duration: nil, timestamp: nil, basename: nil, languages: nil)
    entries = YamlLoader.load(@path, default: [], raise_on_error: true, empty: :raise)
    entry = {
      "date" => date.to_s,
      "title" => title,
      "topics" => topics,
      "urls" => urls
    }
    entry["duration"] = duration if duration
    entry["timestamp"] = timestamp if timestamp
    entry["basename"] = basename if basename
    entry["languages"] = stringify_language_keys(languages) if languages && !languages.empty?

    entries << entry
    write_entries!(entries)
  end

  # Record (or update) per-language voicing metadata on an existing episode.
  # Looks up the entry by basename, else by the same-day position an entry
  # without one maps to (P34-10; no basename is written). Raises if no
  # matching entry exists.
  # Used by `podgen voice` to mark a language as voiced after a successful run.
  # `primary: true` also refreshes an existing top-level "duration" (the one
  # the feed reads for the suffix-less mp3; Q-123). A missing key is not
  # added: it would land after "languages" and break the frozen key order.
  def record_language!(basename:, language_code:, duration: nil, voiced_at: nil, primary: false)
    entries = YamlLoader.load(@path, default: [], raise_on_error: true, empty: :raise)
    idx = entry_index(entries, basename)
    raise "No history entry for basename #{basename.inspect}" unless idx

    entry = entries[idx]
    entry["duration"] = duration if primary && duration && entry.key?("duration")
    entry["languages"] ||= {}
    lang_meta = entry["languages"][language_code.to_s] ||= {}
    lang_meta["duration"] = duration if duration
    lang_meta["voiced_at"] = voiced_at if voiced_at

    entries[idx] = entry
    write_entries!(entries)
  end

  private

  def script_summary(entry, episodes_dir, basename)
    script = ScriptArtifact.read(File.join(episodes_dir, "#{basename}_script.json"))
    segments = Array(script && script[:segments]).select { |s| s.is_a?(Hash) && s[:name].is_a?(String) }
    return nil if segments.empty?

    {date: entry["date"].to_s, title: script[:title].to_s,
     segments: segments.map { |s| s[:name] }, closing: first_sentence(segments.last[:text])}
  rescue SystemCallError, IOError # skippable: an unreadable file costs its row only
    nil
  end

  def first_sentence(text)
    flat = text.to_s.split.join(" ")
    return nil if flat.empty?

    (flat[/\A.+?[.!?](?=\s|\z)/] || flat)[0, CLOSING_MAX_CHARS]
  end

  def stringify_language_keys(languages)
    languages.each_with_object({}) { |(k, v), h| h[k.to_s] = v }
  end

  # Index of the entry `basename` maps to under the HistoryMaps mapping
  # (EpisodeNaming.each_history_basename: an explicit basename, else the
  # same-day position), or nil. When several entries map to the name, the
  # LAST wins, as in the feed (HistoryMaps), so the three writers address
  # the entry the feed shows (P35-4, P37-9). An undated entry, which the
  # mapping skips, is found by its explicit basename (the last again).
  def entry_index(entries, basename)
    parsed = EpisodeNaming.parse(basename)
    if parsed
      found, = EpisodeNaming.each_history_basename(entries, parsed[:podcast]).to_a.reverse.find { |_, mapped| mapped == basename }
      return entries.index { |e| e.equal?(found) } if found
    end
    entries.rindex { |e| e["basename"] == basename }
  end

  # Gives each entry dated in `dates` that lacks an explicit basename the one
  # it maps to now (EpisodeNaming.each_history_basename).
  def pin_positional_basenames!(entries, podcast, dates)
    EpisodeNaming.each_history_basename(entries, podcast) do |entry, basename|
      entry["basename"] ||= basename if dates.include?(entry["date"].to_s)
    end
  end

  def write_entries!(entries)
    AtomicWriter.write_yaml(@path, entries)
  end
end
