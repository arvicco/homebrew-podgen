# frozen_string_literal: true

require_relative "../test_helper"
require "vocab_cache"
require "vocabulary_annotator"

# P9-1 (Q-92): per-show enrichment cache — loop call 3.
class TestVocabCache < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("vocab_cache")
    @path = File.join(@dir, "vocab_cache.yml")
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  # --- VocabCache ---

  def test_fetch_missing_file_returns_nil_and_size_zero
    cache = VocabCache.new(@path)
    assert_nil cache.fetch("gatto")
    assert_equal 0, cache.size
    assert_equal [], cache.lemmas
  end

  def test_store_save_reload_round_trips_the_schema
    cache = VocabCache.new(@path)
    cache.store("Gatto", translations: {"English" => "cat"}, definitions: {"English" => "A feline."},
      pronunciation: "/ˈɡatto/", similar_translations: nil, first_seen: "fiabe-2026-10-01")
    cache.save

    reloaded = VocabCache.new(@path)
    entry = reloaded.fetch("gatto")
    assert_equal({"English" => "cat"}, entry["translations"])
    assert_equal({"English" => "A feline."}, entry["definitions"])
    assert_equal "/ˈɡatto/", entry["pronunciation"]
    assert_nil entry["similar_translations"]
    assert_equal "fiabe-2026-10-01", entry["first_seen"]
    assert_equal ["gatto"], reloaded.lemmas
  end

  # P29-7: a scrapped episode is no longer named as a lemma's first episode.
  def test_forget_episode_clears_only_that_episodes_first_seen_labels
    cache = VocabCache.new(@path)
    cache.store("gatto", translations: {"English" => "cat"}, first_seen: "fiabe-2026-10-01")
    cache.store("cane", translations: {"English" => "dog"}, first_seen: "fiabe-2026-10-02")
    cache.save

    reloaded = VocabCache.new(@path)
    assert_equal 1, reloaded.forget_episode("fiabe-2026-10-01")
    reloaded.save

    final = VocabCache.new(@path)
    assert_nil final.fetch("gatto")["first_seen"]
    assert_equal({"English" => "cat"}, final.fetch("gatto")["translations"])
    assert_equal "fiabe-2026-10-02", final.fetch("cane")["first_seen"]
    assert_equal 0, final.forget_episode("fiabe-2026-10-01")
  end

  def test_store_merges_languages_and_keeps_first_seen
    cache = VocabCache.new(@path)
    cache.store("gatto", translations: {"English" => "cat"}, definitions: {"English" => "A feline."},
      first_seen: "ep-1")
    cache.store("gatto", translations: {"Russian" => "кот"}, definitions: {"Russian" => "Животное."},
      first_seen: "ep-2")
    entry = cache.fetch("gatto")
    assert_equal({"English" => "cat", "Russian" => "кот"}, entry["translations"])
    assert_equal "ep-1", entry["first_seen"]
  end

  def test_set_overwrites_one_language
    cache = VocabCache.new(@path)
    cache.store("gatto", translations: {"English" => "cat", "Russian" => "кот"},
      definitions: {"English" => "A feline.", "Russian" => "Животное."})
    cache.set("gatto", "English", translation: "tomcat", definition: "A male cat.")
    entry = cache.fetch("gatto")
    assert_equal "tomcat", entry["translations"]["English"]
    assert_equal "A male cat.", entry["definitions"]["English"]
    assert_equal "кот", entry["translations"]["Russian"]
  end

  def test_set_on_empty_cache_creates_the_lemma
    cache = VocabCache.new(@path)
    cache.set("asino", "English", translation: "donkey")
    assert_equal({"English" => "donkey"}, cache.fetch("asino")["translations"])
    assert_equal({}, cache.fetch("asino")["definitions"])
  end

  # --- P36-7: hand-edited marker and clearing ---

  def test_set_with_source_marks_the_entry
    cache = VocabCache.new(@path)
    cache.set("lupo", "English", translation: "wolf", source: VocabCache::HAND_EDITED)
    cache.save
    assert_equal "owner", VocabCache.new(@path).fetch("lupo")["source"]
  end

  def test_clear_keeps_owner_marked_entries_and_writes_dated_copy
    cache = VocabCache.new(@path)
    cache.store("gatto", translations: {"English" => "cat"}, first_seen: "ep-1")
    cache.store("cane", translations: {"English" => "dog"}, first_seen: "ep-1")
    cache.set("lupo", "English", translation: "wolf", source: VocabCache::HAND_EDITED)
    cache.save
    before = File.read(@path)

    counts = VocabCache.new(@path).clear_machine_entries!(date: "2026-12-27")

    assert_equal({total: 3, cleared: 2, kept: 1, copy: File.join(@dir, "vocab_cache-2026-12-27.yml"), copy_written: true}, counts)
    assert_equal before, File.read(counts[:copy])
    assert_equal ["lupo"], VocabCache.new(@path).lemmas

    # Same day again: the dated copy keeps the file as it was before the first clear.
    again = VocabCache.new(@path).clear_machine_entries!(date: "2026-12-27")
    assert_equal({total: 1, cleared: 0, kept: 1, copy: counts[:copy], copy_written: false}, again)
    assert_equal before, File.read(counts[:copy])
  end

  def test_clear_interrupted_during_the_copy_leaves_no_dated_copy_and_the_cache_whole
    cache = VocabCache.new(@path)
    cache.store("gatto", translations: {"English" => "cat"})
    cache.save
    before = File.read(@path)
    dated = File.join(@dir, "vocab_cache-2026-12-27.yml")
    partial_copy = lambda do |_src, dest|
      File.write(dest, "---\ngat")
      raise IOError, "disk gone"
    end

    FileUtils.stub(:cp, partial_copy) do
      assert_raises(IOError) { VocabCache.new(@path).clear_machine_entries!(date: "2026-12-27") }
    end

    refute File.exist?(dated), "a cut-off file under the dated name would pass for the copy on the next run"
    assert_equal before, File.read(@path)
    counts = VocabCache.new(@path).clear_machine_entries!(date: "2026-12-27")
    assert counts[:copy_written]
    assert_equal before, File.read(dated)
  end

  def test_store_leaves_a_hand_edited_entry_and_its_marker
    cache = VocabCache.new(@path)
    cache.store("lepo", pos: "adv", translations: {"English" => "nicely"})
    cache.set("lepo", "English", translation: "beautifully", source: VocabCache::HAND_EDITED)

    # Another part of speech: nothing of it enters the hand-edited entry.
    cache.store("lepo", pos: "adj", translations: {"English" => "beautiful", "Russian" => "красивый"})

    entry = cache.fetch("lepo", pos: "adv")
    assert_equal VocabCache::HAND_EDITED, entry["source"]
    assert_equal({"English" => "beautifully"}, entry["translations"])
    assert_nil cache.fetch("lepo", pos: "adj")

    # The same part of speech: a language the entry lacks is added, its own gloss stays.
    cache.store("lepo", pos: "adv", translations: {"English" => "well", "Russian" => "красиво"})
    assert_equal({"English" => "beautifully", "Russian" => "красиво"}, cache.fetch("lepo", pos: "adv")["translations"])
  end

  def test_for_config_sits_next_to_the_episodes_dir
    config = Struct.new(:episodes_dir).new(File.join(@dir, "episodes"))
    assert_equal File.join(@dir, "vocab_cache.yml"), VocabCache.for_config(config).path
  end

  def test_save_without_changes_writes_nothing
    VocabCache.new(@path).save
    refute File.exist?(@path)
  end

  # --- P17-4 (Q-114): part of speech ---

  def test_fetch_part_of_speech_mismatch_is_a_miss
    cache = VocabCache.new(@path)
    cache.store("pesar", pos: "verb", translations: {"English" => "to weigh"})
    assert_equal "to weigh", cache.fetch("pesar", pos: "verb")["translations"]["English"]
    assert_nil cache.fetch("pesar", pos: "noun")
  end

  def test_fetch_legacy_entry_without_pos_matches_any_pos
    legacy = {"translations" => {"English" => "to weigh"}, "definitions" => {},
              "pronunciation" => nil, "similar_translations" => nil, "first_seen" => nil}
    File.write(@path, {"pesar" => legacy}.to_yaml)
    cache = VocabCache.new(@path)
    assert_equal "to weigh", cache.fetch("pesar", pos: "noun")["translations"]["English"]
  end

  def test_store_different_pos_replaces_the_entry
    cache = VocabCache.new(@path)
    cache.store("pesar", pos: "verb", translations: {"English" => "to weigh", "Russian" => "весить"},
      first_seen: "ep-1")
    cache.store("pesar", pos: "noun", translations: {"English" => "sorrow"}, first_seen: "ep-2")
    cache.save
    entry = VocabCache.new(@path).fetch("pesar", pos: "noun")
    assert_equal({"English" => "sorrow"}, entry["translations"])
    assert_equal "noun", entry["pos"]
    assert_equal "ep-2", entry["first_seen"]
  end

  def test_annotate_cached_lemma_with_other_pos_is_enriched_again
    cache = VocabCache.new(@path)
    cache.store("gatto", pos: "verb", translations: {"English" => "to cat"}, definitions: {"English" => "Wrong."})
    calls = []
    enrich = lambda do |entries, **|
      calls << entries.map { |e| e[:lemma] }
      entries.map { |e| {lemma: e[:lemma], translation: "cat", definition: "A feline."} }
    end
    annotate_with(enrich, cache: cache) do |_marked, vocab|
      assert_includes vocab, "**gatto** (B1 noun) — cat. A feline."
    end
    assert_equal [["gatto"]], calls
    assert_equal "noun", VocabCache.new(@path).fetch("gatto")["pos"]
  end

  # --- P17-4 (Q-114): blank glosses ---

  def test_annotate_blank_cached_translation_is_a_miss
    cache = VocabCache.new(@path)
    cache.store("gatto", translations: {"English" => ""}, definitions: {"English" => ""})
    calls = 0
    enrich = lambda do |entries, **|
      calls += 1
      entries.map { |e| {lemma: e[:lemma], translation: "cat", definition: "A feline."} }
    end
    annotate_with(enrich, cache: cache) do |_marked, vocab|
      assert_includes vocab, "— cat. A feline."
    end
    assert_equal 1, calls
  end

  def test_annotate_blank_enrichment_is_not_cached
    enrich = ->(entries, **) { entries.map { |e| {lemma: e[:lemma], translation: " ", definition: ""} } }
    cache = VocabCache.new(@path)
    annotate_with(enrich, cache: cache) { |*| }
    assert_nil VocabCache.new(@path).fetch("gatto")
  end

  def test_annotate_blank_language_is_not_cached_in_multi_language
    enrich = lambda do |entries, target_language:, **|
      translation = (target_language == "English") ? "cat" : ""
      entries.map { |e| {lemma: e[:lemma], translation: translation, definition: ""} }
    end
    cache = VocabCache.new(@path)
    annotate_with(enrich, cache: cache, target_languages: %w[English Russian]) { |*| }
    entry = VocabCache.new(@path).fetch("gatto")
    assert_equal({"English" => "cat"}, entry["translations"])
    assert_equal({}, entry["definitions"])
  end

  # --- VocabularyAnnotator#annotate(cache:) ---

  def test_annotate_second_run_uses_cache_and_makes_no_enrichment_call
    calls = []
    enrich = lambda do |entries, language:, target_language:, filters:|
      calls << [target_language, entries.map { |e| e[:lemma] }]
      entries.map { |e| {lemma: e[:lemma], translation: "cat", definition: "A feline."} }
    end
    cache = VocabCache.new(@path)

    2.times do
      annotate_with(enrich, cache: cache) do |_marked, vocab|
        assert_includes vocab, "**gatto** (B1 noun) — cat. A feline."
      end
    end

    assert_equal [["English", ["gatto"]]], calls, "second run must not call enrichment"
    assert_equal "cat", VocabCache.new(@path).fetch("gatto")["translations"]["English"],
      "cache saved to disk after the first run"
  end

  def test_annotate_partial_hit_enriches_only_missing_language
    cache = VocabCache.new(@path)
    cache.store("gatto", translations: {"English" => "cat"}, definitions: {"English" => "A feline."})
    calls = []
    enrich = lambda do |entries, language:, target_language:, filters:|
      calls << [target_language, entries.map { |e| e[:lemma] }]
      entries.map { |e| {lemma: e[:lemma], translation: "кот", definition: "Животное."} }
    end

    annotate_with(enrich, cache: cache, target_languages: %w[English Russian]) do |_marked, vocab|
      assert_includes vocab, "  - cat. A feline."
      assert_includes vocab, "  - кот. Животное."
    end

    assert_equal [["Russian", ["gatto"]]], calls
    assert_equal({"English" => "cat", "Russian" => "кот"}, VocabCache.new(@path).fetch("gatto")["translations"])
  end

  def test_annotate_cache_records_first_seen_episode
    enrich = ->(entries, **) { entries.map { |e| {lemma: e[:lemma], translation: "cat", definition: "A feline."} } }
    cache = VocabCache.new(@path)
    annotate_with(enrich, cache: cache, episode: "fiabe-2026-10-28") { |*| }
    assert_equal "fiabe-2026-10-28", VocabCache.new(@path).fetch("gatto")["first_seen"]
  end

  def test_annotate_logs_hits_and_misses
    logs = []
    logger = Object.new
    logger.define_singleton_method(:log) { |m| logs << m }
    @annotator = VocabularyAnnotator.new("test-key", model: "m", logger: logger)
    cache = VocabCache.new(@path)
    cache.store("gatto", translations: {"English" => "cat"}, definitions: {"English" => "A feline."})
    enrich = ->(entries, **) { entries.map { |e| {lemma: e[:lemma], translation: "dog", definition: "A canine."} } }
    entries = [{word: "gatto", lemma: "gatto", level: "B1", pos: "noun"},
      {word: "cane", lemma: "cane", level: "B1", pos: "noun"}]

    annotate_with(enrich, cache: cache, entries: entries, text: "Il gatto e il cane.") { |*| }
    assert logs.any? { |m| m.end_with?("Enrichment cache: 1 hits, 1 misses") }, logs.inspect
  end

  # --- CRPR round 1 W2: cache hits together with the similar: cognate filter ---
  # Croatian is the similar (non-target) language, so the cognate decision
  # rests on similar_translations alone (the English glosses are not cognates).

  SIMILAR_ENTRIES = [{word: "profesor", lemma: "profesor", level: "B1", pos: "noun"},
    {word: "zavod", lemma: "zavod", level: "B1", pos: "noun"}].freeze
  SIMILAR_TEXT = "Il profesor e il zavod."
  CROATIAN = {"profesor" => "profesor", "zavod" => "ustanova"}.freeze
  ENGLISH = {"profesor" => "teacher", "zavod" => "institute"}.freeze

  def test_annotate_similar_filter_reenriches_cached_lemma_lacking_similar_translations
    cache = VocabCache.new(@path)
    ENGLISH.each { |l, t| cache.store(l, translations: {"English" => t}, definitions: {"English" => "d"}) }
    calls = []
    enrich = lambda do |entries, target_language:, **|
      calls << [target_language, entries.map { |e| e[:lemma] }.sort]
      entries.map do |e|
        {lemma: e[:lemma], translation: ENGLISH[e[:lemma]], definition: "d",
         similar_translations: {Croatian: CROATIAN[e[:lemma]]}}
      end
    end

    annotate_with(enrich, cache: cache, entries: SIMILAR_ENTRIES, text: SIMILAR_TEXT,
      filters: {similar: "Croatian, English"}) do |_marked, vocab|
      refute_includes vocab, "**profesor**", "cognate via Croatian is filtered"
      assert_includes vocab, "**zavod**"
    end

    assert_equal [["English", %w[profesor zavod]]], calls, "exactly one enrichment round"
    stored = VocabCache.new(@path).fetch("profesor")
    assert_equal({"Croatian" => "profesor"}, stored["similar_translations"])
  end

  def test_annotate_similar_filter_pure_hit_uses_cached_similar_translations
    cache = VocabCache.new(@path)
    ENGLISH.each do |l, t|
      cache.store(l, translations: {"English" => t}, definitions: {"English" => "d"},
        similar_translations: {"Croatian" => CROATIAN[l]})
    end
    cache.save
    calls = 0
    enrich = ->(entries, **) { calls += 1 and [] }

    annotate_with(enrich, cache: VocabCache.new(@path), entries: SIMILAR_ENTRIES, text: SIMILAR_TEXT,
      filters: {similar: "Croatian, English"}) do |_marked, vocab|
      refute_includes vocab, "**profesor**", "cached similar_translations reach filter_cognates"
      assert_includes vocab, "**zavod** (B1 noun) — institute. d"
    end
    assert_equal 0, calls
  end

  def test_annotate_without_similar_filter_hit_lacking_similar_translations_is_pure
    cache = VocabCache.new(@path)
    ENGLISH.each { |l, t| cache.store(l, translations: {"English" => t}, definitions: {"English" => "d"}) }
    calls = 0
    enrich = ->(entries, **) { calls += 1 and [] }

    annotate_with(enrich, cache: cache, entries: SIMILAR_ENTRIES, text: SIMILAR_TEXT) do |_marked, vocab|
      assert_includes vocab, "**profesor** (B1 noun) — teacher. d"
    end
    assert_equal 0, calls
  end

  def test_annotate_similar_languages_all_targets_is_pure_hit
    cache = VocabCache.new(@path)
    cache.store("zavod", translations: {"English" => "institute", "Croatian" => "ustanova"},
      definitions: {"English" => "d", "Croatian" => "d"})
    calls = 0
    enrich = ->(entries, **) { calls += 1 and [] }

    annotate_with(enrich, cache: cache, entries: [SIMILAR_ENTRIES.last], text: SIMILAR_TEXT,
      target_languages: %w[English Croatian], filters: {similar: "Croatian, English"}) do |_marked, vocab|
      assert_includes vocab, "  - ustanova. d"
    end
    assert_equal 0, calls, "targets cover every similar language: translations suffice"
  end

  def test_annotate_without_cache_is_unchanged
    calls = 0
    enrich = lambda do |entries, **|
      calls += 1
      entries.map { |e| {lemma: e[:lemma], translation: "cat", definition: "A feline."} }
    end
    2.times { annotate_with(enrich) { |_m, vocab| assert_includes vocab, "— cat. A feline." } }
    assert_equal 2, calls
  end

  private

  def annotate_with(enrich, entries: nil, text: "Il gatto dorme.", **kwargs)
    entries ||= [{word: "gatto", lemma: "gatto", level: "B1", pos: "noun"}]
    @annotator ||= VocabularyAnnotator.new("test-key", model: "m")
    # Fresh copies per run: classify returns new hashes each time in production.
    @annotator.stub(:classify_words, ->(*) { entries.map(&:dup) }) do
      @annotator.stub(:call_enrich_api, enrich) do
        Tell::Espeak.stub(:supports?, false) do
          Tell::Hunspell.stub(:supports?, false) do
            yield @annotator.annotate(text, language: "Italian", cutoff: "B1", **kwargs)
          end
        end
      end
    end
  end
end
