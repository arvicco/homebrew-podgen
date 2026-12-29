# frozen_string_literal: true

require_relative "../test_helper"
require "yaml"
require "json"
require "episode_history"
require "history_maps"

class TestEpisodeHistory < Minitest::Test
  def setup
    @tmpdir = Dir.mktmpdir("podgen_history_test")
    @history_path = File.join(@tmpdir, "history.yml")
    @history = EpisodeHistory.new(@history_path)
  end

  def teardown
    FileUtils.rm_rf(@tmpdir)
  end

  def test_record_appends_entry
    @history.record!(date: Date.today, title: "Ep 1", topics: ["AI"], urls: ["https://example.com"])

    entries = YAML.load_file(@history_path)
    assert_equal 1, entries.length
    assert_equal "Ep 1", entries[0]["title"]
    assert_equal ["AI"], entries[0]["topics"]
  end

  def test_record_refuses_existing_empty_history
    File.write(@history_path, "")

    err = assert_raises(RuntimeError) do
      @history.record!(date: Date.today, title: "Ep 1", topics: ["AI"], urls: [])
    end

    assert_includes err.message, @history_path
    assert_equal "", File.read(@history_path), "an emptied history is never rewritten as a fresh one"
  end

  def test_record_multiple_entries
    @history.record!(date: Date.today, title: "Ep 1", topics: ["AI"], urls: [])
    @history.record!(date: Date.today, title: "Ep 2", topics: ["Ruby"], urls: [])

    entries = YAML.load_file(@history_path)
    assert_equal 2, entries.length
  end

  def test_recent_episodes_filters_by_lookback
    old_date = Date.today - 10  # older than 7-day lookback
    recent_date = Date.today - 1

    @history.record!(date: old_date, title: "Old", topics: ["old"], urls: [])
    @history.record!(date: recent_date, title: "Recent", topics: ["new"], urls: [])

    history = EpisodeHistory.new(@history_path)
    recent = history.recent_episodes
    assert_equal 1, recent.length
    assert_equal "Recent", recent[0]["title"]
  end

  def test_recent_urls_returns_set
    @history.record!(
      date: Date.today,
      title: "Ep 1",
      topics: ["AI"],
      urls: ["https://a.com", "https://b.com"]
    )
    @history.record!(
      date: Date.today,
      title: "Ep 2",
      topics: ["Ruby"],
      urls: ["https://b.com", "https://c.com"]
    )

    urls = @history.recent_urls
    assert_kind_of Set, urls
    assert_includes urls, "https://a.com"
    assert_includes urls, "https://b.com"
    assert_includes urls, "https://c.com"
  end

  def test_recent_topics_summary_format
    @history.record!(date: Date.today, title: "Ep 1", topics: ["AI", "Ruby"], urls: [])

    summary = @history.recent_topics_summary
    refute_nil summary
    assert_includes summary, "AI; Ruby"
    assert_includes summary, Date.today.to_s
  end

  def test_recent_topics_summary_nil_when_empty
    history = EpisodeHistory.new(@history_path)
    assert_nil history.recent_topics_summary
  end

  # --- recent_scripts ---

  def write_script_json(dir, basename, title:, segments:)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "#{basename}_script.json"),
      JSON.generate({ title: title, segments: segments.map { |n, t| { name: n, text: t } }, sources: [] }))
  end

  def test_recent_scripts_reads_titles_segments_and_closing_first_sentence
    dir = File.join(@tmpdir, "episodes")
    @history.record!(date: "2026-12-23", title: "Ep A", topics: [], urls: [], basename: "show-2026-12-23")
    write_script_json(dir, "show-2026-12-23", title: "Ep A",
      segments: [["Brief", "Hello."], ["Closing", "One prediction: fees  stay\nlow. Then more. And more."]])

    recent = @history.recent_scripts(dir, "show")

    assert_equal [{ date: "2026-12-23", title: "Ep A", segments: %w[Brief Closing],
                    closing: "One prediction: fees stay low." }], recent
  end

  def test_recent_scripts_keeps_last_five_oldest_first
    dir = File.join(@tmpdir, "episodes")
    (1..7).each do |d|
      date = format("2026-12-%02d", d)
      @history.record!(date: date, title: "Ep #{d}", topics: [], urls: [])
      write_script_json(dir, "show-#{date}", title: "Ep #{d}", segments: [["Closing", "Bye #{d}."]])
    end

    recent = @history.recent_scripts(dir, "show")

    assert_equal ["Ep 3", "Ep 4", "Ep 5", "Ep 6", "Ep 7"], recent.map { |r| r[:title] }
  end

  def test_recent_scripts_skips_missing_and_unreadable_files
    dir = File.join(@tmpdir, "episodes")
    @history.record!(date: "2026-12-21", title: "Ok", topics: [], urls: [])
    write_script_json(dir, "show-2026-12-21", title: "Ok", segments: [["Closing", "Fine."]])
    @history.record!(date: "2026-12-22", title: "Missing", topics: [], urls: [])
    @history.record!(date: "2026-12-23", title: "Broken", topics: [], urls: [])
    File.write(File.join(dir, "show-2026-12-23_script.json"), "{not json")
    @history.record!(date: "2026-12-24", title: "Odd", topics: [], urls: [])
    File.write(File.join(dir, "show-2026-12-24_script.json"), JSON.generate({ title: "Odd", segments: [nil, 3] }))

    recent = @history.recent_scripts(dir, "show")

    assert_equal [{ date: "2026-12-21", title: "Ok", segments: ["Closing"], closing: "Fine." }], recent
  end

  def test_recent_scripts_empty_without_history
    assert_equal [], @history.recent_scripts(File.join(@tmpdir, "episodes"), "show")
  end

  def test_remove_by_date_removes_specific_entry
    @history.record!(date: "2026-03-01", title: "Ep 1", topics: ["a"], urls: [])
    @history.record!(date: "2026-03-02", title: "Ep 2", topics: ["b"], urls: [])
    @history.record!(date: "2026-03-03", title: "Ep 3", topics: ["c"], urls: [])

    removed = @history.remove_by_date!("2026-03-02", 0)
    assert_equal "Ep 2", removed["title"]

    entries = YAML.load_file(@history_path)
    assert_equal 2, entries.length
    assert_equal "Ep 1", entries[0]["title"]
    assert_equal "Ep 3", entries[1]["title"]
  end

  def test_remove_by_date_with_suffix_index_removes_correct_entry
    @history.record!(date: "2026-03-01", title: "Ep 1a", topics: ["a"], urls: [])
    @history.record!(date: "2026-03-01", title: "Ep 1b", topics: ["b"], urls: [])
    @history.record!(date: "2026-03-01", title: "Ep 1c", topics: ["c"], urls: [])

    # suffix_index 1 = second entry for that date (the "a" suffix)
    removed = @history.remove_by_date!("2026-03-01", 1)
    assert_equal "Ep 1b", removed["title"]

    entries = YAML.load_file(@history_path)
    assert_equal 2, entries.length
    assert_equal "Ep 1a", entries[0]["title"]
    assert_equal "Ep 1c", entries[1]["title"]
  end

  def test_remove_by_date_returns_nil_for_missing_date
    @history.record!(date: "2026-03-01", title: "Ep 1", topics: ["a"], urls: [])
    assert_nil @history.remove_by_date!("2026-03-15", 0)
  end

  def test_remove_by_date_returns_nil_for_out_of_range_suffix
    @history.record!(date: "2026-03-01", title: "Ep 1", topics: ["a"], urls: [])
    assert_nil @history.remove_by_date!("2026-03-01", 5)
  end

  def test_record_preserves_all_entries
    old_date = Date.today - 10
    @history.record!(date: old_date, title: "Old", topics: ["old"], urls: ["https://old.com"])
    @history.record!(date: Date.today, title: "New", topics: ["new"], urls: ["https://new.com"])

    entries = YAML.load_file(@history_path)
    assert_equal 2, entries.length
    assert_equal "Old", entries[0]["title"]
    assert_equal "New", entries[1]["title"]
  end

  def test_all_urls_returns_all_entries
    old_date = Date.today - 10
    @history.record!(date: old_date, title: "Old", topics: ["old"], urls: ["https://old.com"])
    @history.record!(date: Date.today, title: "New", topics: ["new"], urls: ["https://new.com"])

    urls = @history.all_urls
    assert_kind_of Set, urls
    assert_includes urls, "https://old.com"
    assert_includes urls, "https://new.com"
  end

  def test_recent_urls_excludes_old_entries
    old_date = Date.today - 10
    @history.record!(date: old_date, title: "Old", topics: ["old"], urls: ["https://old.com"])
    @history.record!(date: Date.today, title: "New", topics: ["new"], urls: ["https://new.com"])

    urls = @history.recent_urls
    refute_includes urls, "https://old.com"
    assert_includes urls, "https://new.com"
  end

  def test_record_stores_duration_and_timestamp
    ts = "2026-03-02T10:30:00+00:00"
    @history.record!(date: Date.today, title: "Ep 1", topics: ["AI"], urls: [],
                     duration: 123.45, timestamp: ts)

    entries = YAML.load_file(@history_path)
    assert_equal 1, entries.length
    assert_equal 123.45, entries[0]["duration"]
    assert_equal ts, entries[0]["timestamp"]
  end

  # --- basename support ---

  def test_record_stores_basename
    @history.record!(date: Date.today, title: "Ep 1", topics: ["AI"], urls: [],
                     basename: "mypod-2026-03-01a")

    entries = YAML.load_file(@history_path)
    assert_equal "mypod-2026-03-01a", entries[0]["basename"]
  end

  # --- excluded URLs merging ---

  def test_all_urls_includes_excluded_urls
    @history.record!(date: Date.today, title: "Ep", topics: [], urls: ["https://a.com"])
    excluded_path = File.join(@tmpdir, "excluded_urls.yml")
    File.write(excluded_path, ["https://b.com"].to_yaml)

    history = EpisodeHistory.new(@history_path, excluded_urls_path: excluded_path)
    urls = history.all_urls

    assert_includes urls, "https://a.com"
    assert_includes urls, "https://b.com"
  end

  def test_recent_urls_includes_excluded_urls
    @history.record!(date: Date.today, title: "Ep", topics: [], urls: ["https://a.com"])
    excluded_path = File.join(@tmpdir, "excluded_urls.yml")
    File.write(excluded_path, ["https://b.com"].to_yaml)

    history = EpisodeHistory.new(@history_path, excluded_urls_path: excluded_path)
    urls = history.recent_urls

    assert_includes urls, "https://a.com"
    assert_includes urls, "https://b.com"
  end

  def test_all_urls_works_without_excluded_path
    @history.record!(date: Date.today, title: "Ep", topics: [], urls: ["https://a.com"])

    urls = @history.all_urls
    assert_includes urls, "https://a.com"
  end

  def test_record_omits_nil_basename
    @history.record!(date: Date.today, title: "Ep 1", topics: ["AI"], urls: [])

    entries = YAML.load_file(@history_path)
    refute entries[0].key?("basename")
  end

  def test_remove_by_basename_finds_and_removes
    @history.record!(date: "2026-03-01", title: "Ep A", topics: [], urls: [], basename: "pod-2026-03-01")
    @history.record!(date: "2026-03-01", title: "Ep B", topics: [], urls: [], basename: "pod-2026-03-01a")
    @history.record!(date: "2026-03-01", title: "Ep C", topics: [], urls: [], basename: "pod-2026-03-01b")

    removed = @history.remove_by_basename!("pod-2026-03-01a")
    assert_equal "Ep B", removed["title"]

    entries = YAML.load_file(@history_path)
    assert_equal 2, entries.length
    assert_equal "Ep A", entries[0]["title"]
    assert_equal "Ep C", entries[1]["title"]
  end

  def test_remove_by_basename_returns_nil_when_not_found
    @history.record!(date: "2026-03-01", title: "Ep A", topics: [], urls: [], basename: "pod-2026-03-01")

    assert_nil @history.remove_by_basename!("pod-2026-03-99")
  end

  # --- per-language history ---

  def test_record_with_languages_stores_per_language_metadata
    @history.record!(
      date: Date.today,
      title: "Ep",
      topics: ["t"],
      urls: [],
      basename: "pod-2026-04-26",
      languages: {
        "en" => { "duration" => 1234.5, "voiced_at" => "2026-04-26T17:32:00Z" },
        "jp" => { "duration" => 1456.0, "voiced_at" => "2026-04-26T17:45:00Z" }
      }
    )

    entry = YAML.load_file(@history_path).first
    assert_equal 1234.5, entry["languages"]["en"]["duration"]
    assert_equal "2026-04-26T17:45:00Z", entry["languages"]["jp"]["voiced_at"]
  end

  def test_record_omits_languages_when_nil_or_empty
    @history.record!(date: Date.today, title: "Ep", topics: [], urls: [], basename: "b")
    entry = YAML.load_file(@history_path).first
    refute entry.key?("languages")

    @history.record!(date: Date.today, title: "Ep2", topics: [], urls: [], basename: "b2", languages: {})
    entry = YAML.load_file(@history_path).last
    refute entry.key?("languages")
  end

  def test_record_language_updates_existing_entry
    @history.record!(date: Date.today, title: "Ep", topics: [], urls: [], basename: "pod-2026-04-26",
                     languages: { "en" => { "duration" => 1234.5 } })

    @history.record_language!(
      basename: "pod-2026-04-26",
      language_code: "jp",
      duration: 1456.0,
      voiced_at: "2026-04-26T17:45:00Z"
    )

    entry = YAML.load_file(@history_path).first
    assert_equal 1234.5, entry["languages"]["en"]["duration"]
    assert_equal 1456.0, entry["languages"]["jp"]["duration"]
    assert_equal "2026-04-26T17:45:00Z", entry["languages"]["jp"]["voiced_at"]
  end

  def test_record_language_creates_languages_field_if_missing
    @history.record!(date: Date.today, title: "Ep", topics: [], urls: [], basename: "pod-2026-04-26")

    @history.record_language!(basename: "pod-2026-04-26", language_code: "en", duration: 100.0)

    entry = YAML.load_file(@history_path).first
    assert_equal 100.0, entry["languages"]["en"]["duration"]
  end

  # Q-123 (P18-2): the feed reads the top-level duration for the primary
  # mp3, so re-voicing the primary refreshes it too.
  def test_record_language_primary_updates_top_level_duration
    @history.record!(date: Date.today, title: "Ep", topics: [], urls: [], duration: 300.0, basename: "pod-2026-04-26",
                     languages: { "en" => { "duration" => 300.0 } })

    @history.record_language!(basename: "pod-2026-04-26", language_code: "en", duration: 250.0, primary: true)

    entry = YAML.load_file(@history_path).first
    assert_equal 250.0, entry["duration"]
    assert_equal 250.0, entry["languages"]["en"]["duration"]
    assert_equal %w[date title topics urls duration basename languages], entry.keys
  end

  def test_record_language_non_primary_leaves_top_level_duration
    @history.record!(date: Date.today, title: "Ep", topics: [], urls: [], duration: 300.0, basename: "pod-2026-04-26")

    @history.record_language!(basename: "pod-2026-04-26", language_code: "it", duration: 250.0)

    assert_equal 300.0, YAML.load_file(@history_path).first["duration"]
  end

  # Key order is the frozen contract: a missing top-level duration is not
  # appended after "languages".
  def test_record_language_primary_without_top_level_duration_adds_no_key
    @history.record!(date: Date.today, title: "Ep", topics: [], urls: [], basename: "pod-2026-04-26")

    @history.record_language!(basename: "pod-2026-04-26", language_code: "en", duration: 250.0, primary: true)

    entry = YAML.load_file(@history_path).first
    assert_equal %w[date title topics urls basename languages], entry.keys
  end

  # P34-10: older history files hold entries without a basename, addressed
  # by their position within the day (the mapping rename! resolves). The
  # language lands on the entry at that position; no basename is written.
  def test_record_language_positional_entries_records_on_the_entry_at_that_position
    entries = [
      {"date" => "2026-03-01", "title" => "Other day", "topics" => [], "urls" => []},
      {"date" => "2026-03-02", "title" => "First", "topics" => [], "urls" => []},
      {"date" => "2026-03-02", "title" => "Second", "topics" => [], "urls" => []},
      {"date" => "2026-03-02", "title" => "Third", "topics" => [], "urls" => []}
    ]
    File.write(@history_path, entries.to_yaml)

    {"pod-2026-03-02" => "en", "pod-2026-03-02a" => "it", "pod-2026-03-02b" => "es"}.each do |base, code|
      @history.record_language!(basename: base, language_code: code, duration: 10.0)
    end

    saved = YAML.load_file(@history_path)
    assert_equal [nil, {"en" => {"duration" => 10.0}}, {"it" => {"duration" => 10.0}}, {"es" => {"duration" => 10.0}}],
      saved.map { |e| e["languages"] }
    assert(saved.none? { |e| e.key?("basename") }, "no basename is written into an old entry")
    assert_equal %w[date title topics urls languages], saved[1].keys
  end

  # P35-4, P37-9: when two entries map to one name (an explicit basename and
  # a later same-day position), the three writers address the same entry —
  # the last, the one the feed (HistoryMaps) shows — so what
  # record_language! writes stays with the entry rename! moves and
  # remove_by_basename! removes, and that is the episode the feed lists.
  def test_writers_two_entries_mapping_to_one_name_address_the_one_the_feed_shows
    entries = [
      {"date" => "2026-03-02", "title" => "Named", "topics" => [], "urls" => [], "basename" => "pod-2026-03-02a"},
      {"date" => "2026-03-02", "title" => "Second", "topics" => [], "urls" => []}
    ]
    File.write(@history_path, entries.to_yaml)
    title_map, = HistoryMaps.build(history_path: @history_path, podcast_name: "pod", episodes_dir: @tmpdir)
    assert_equal "Second", title_map["pod-2026-03-02a.mp3"], "precondition: the feed shows the second entry"

    @history.record_language!(basename: "pod-2026-03-02a", language_code: "en", duration: 10.0)
    languages = YAML.load_file(@history_path).to_h { [it["title"], it["languages"]] }

    File.write(@history_path, entries.to_yaml)
    renamed = @history.rename!("pod-2026-03-02a", new_basename: "pod-2026-03-05", new_date: Date.new(2026, 3, 5))

    File.write(@history_path, entries.to_yaml)
    removed = @history.remove_by_basename!("pod-2026-03-02a")

    assert_equal({"Named" => nil, "Second" => {"en" => {"duration" => 10.0}}}, languages)
    assert_equal "Second", renamed["title"]
    assert_equal "Second", removed["title"]
  end

  # P37-9: the same when both entries carry the name explicitly.
  def test_writers_two_explicit_entries_with_one_name_address_the_last
    entries = [
      {"date" => "2026-03-02", "title" => "Old", "topics" => [], "urls" => [], "basename" => "pod-2026-03-02"},
      {"date" => "2026-03-02", "title" => "New", "topics" => [], "urls" => [], "basename" => "pod-2026-03-02"}
    ]
    File.write(@history_path, entries.to_yaml)
    title_map, = HistoryMaps.build(history_path: @history_path, podcast_name: "pod", episodes_dir: @tmpdir)
    assert_equal "New", title_map["pod-2026-03-02.mp3"], "precondition: the feed shows the second entry"

    @history.record_language!(basename: "pod-2026-03-02", language_code: "en", duration: 10.0)
    languages = YAML.load_file(@history_path).to_h { [it["title"], it["languages"]] }
    File.write(@history_path, entries.to_yaml)
    renamed = @history.rename!("pod-2026-03-02", new_basename: "pod-2026-03-05", new_date: Date.new(2026, 3, 5))
    File.write(@history_path, entries.to_yaml)
    removed = @history.remove_by_basename!("pod-2026-03-02")

    assert_equal({"Old" => nil, "New" => {"en" => {"duration" => 10.0}}}, languages)
    assert_equal "New", renamed["title"]
    assert_equal "New", removed["title"]
  end

  def test_record_language_positional_slot_past_the_day_raises
    File.write(@history_path, [{"date" => "2026-03-02", "title" => "Only", "topics" => [], "urls" => []}].to_yaml)

    err = assert_raises(RuntimeError) { @history.record_language!(basename: "pod-2026-03-02a", language_code: "en") }
    assert_includes err.message, "No history entry"
  end

  def test_record_language_raises_when_basename_missing
    err = assert_raises(RuntimeError) {
      @history.record_language!(basename: "nonexistent", language_code: "jp")
    }
    assert_includes err.message, "No history entry"
  end

  def test_record_omits_nil_duration_and_timestamp
    @history.record!(date: Date.today, title: "Ep 1", topics: ["AI"], urls: [])

    entries = YAML.load_file(@history_path)
    assert_equal 1, entries.length
    refute entries[0].key?("duration")
    refute entries[0].key?("timestamp")
  end

  # P19-3 (Q-124): a row without an explicit basename is found by its
  # same-day position and gains the new basename; its siblings are pinned.
  def test_rename_positional_row_gains_basename_and_pins_same_day_siblings
    File.write(@history_path, YAML.dump([
      { "date" => "2026-01-01", "title" => "A" },
      { "date" => "2026-01-01", "title" => "B" }
    ]))

    renamed = @history.rename!("pod-2026-01-01", new_basename: "pod-2026-01-09", new_date: Date.new(2026, 1, 9))

    assert_equal "A", renamed["title"]
    assert_equal [
      { "date" => "2026-01-09", "title" => "A", "basename" => "pod-2026-01-09" },
      { "date" => "2026-01-01", "title" => "B", "basename" => "pod-2026-01-01a" }
    ], YAML.load_file(@history_path)
  end

  def test_rename_unmatched_basename_returns_nil_and_leaves_file
    original = YAML.dump([{ "date" => "2026-01-01", "title" => "A" }])
    File.write(@history_path, original)

    assert_nil @history.rename!("pod-2026-01-01a", new_basename: "pod-2026-01-09", new_date: Date.new(2026, 1, 9))
    assert_equal original, File.read(@history_path)
  end

  # Q-108: a corrupt hand-edited history is never rewritten from an empty default.
  CORRUPT_HISTORY = "- date: \"2026-01-01\"\n  title: x\n- date: [[[\n"

  def test_record_corrupt_file_raises_and_leaves_bytes_unchanged
    File.write(@history_path, CORRUPT_HISTORY)
    assert_raises(RuntimeError) { @history.record!(date: Date.today, title: "Ep", topics: [], urls: []) }
    assert_equal CORRUPT_HISTORY, File.read(@history_path)
  end

  def test_rename_corrupt_file_raises_and_leaves_bytes_unchanged
    File.write(@history_path, CORRUPT_HISTORY)
    assert_raises(RuntimeError) { @history.rename!("a", new_basename: "b", new_date: Date.today) }
    assert_equal CORRUPT_HISTORY, File.read(@history_path)
  end

  def test_record_language_wrong_top_level_type_raises_and_leaves_bytes_unchanged
    File.write(@history_path, "pod-2026-01-01: {}\n")
    err = assert_raises(RuntimeError) { @history.record_language!(basename: "pod-2026-01-01", language_code: "en") }
    assert_includes err.message, @history_path
    assert_equal "pod-2026-01-01: {}\n", File.read(@history_path)
  end

  def test_all_episodes_corrupt_file_returns_default
    File.write(@history_path, CORRUPT_HISTORY)
    assert_equal [], @history.all_episodes
  end
end
