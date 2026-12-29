# frozen_string_literal: true

require_relative "../test_helper"
require "claude_models"
require "vocabulary_annotator"
require "tell/espeak"

class TestVocabularyAnnotator < Minitest::Test
  def setup
    @annotator = VocabularyAnnotator.new("test-key", model: "claude-sonnet-4-6")
  end

  # --- CRPR W1 (P1-13): direct client sites carry the bounded timeout ---

  def test_client_is_built_with_the_bounded_request_timeout
    captured = nil
    Anthropic::Client.stub(:new, ->(**kw) {
      captured = kw
      Object.new
    }) do
      VocabularyAnnotator.new("test-key", model: "m")
    end
    assert_equal AnthropicClient::REQUEST_TIMEOUT, captured[:timeout]
  end

  # --- model resolution ---

  def test_default_model_is_sonnet_when_no_env_set
    ENV.delete("CLAUDE_VOCAB_MODEL")
    annotator = VocabularyAnnotator.new("test-key")
    assert_equal ClaudeModels.for(:vocab), annotator.instance_variable_get(:@model)
  end

  def test_claude_vocab_model_env_overrides_default
    ENV["CLAUDE_VOCAB_MODEL"] = "claude-opus-4-7"
    annotator = VocabularyAnnotator.new("test-key")
    assert_equal "claude-opus-4-7", annotator.instance_variable_get(:@model)
  ensure
    ENV.delete("CLAUDE_VOCAB_MODEL")
  end

  def test_explicit_model_arg_takes_precedence_over_env
    ENV["CLAUDE_VOCAB_MODEL"] = "claude-opus-4-7"
    annotator = VocabularyAnnotator.new("test-key", model: "claude-haiku-4-5-20251001")
    assert_equal "claude-haiku-4-5-20251001", annotator.instance_variable_get(:@model)
  ensure
    ENV.delete("CLAUDE_VOCAB_MODEL")
  end

  # --- CEFR level validation ---

  def test_rejects_invalid_cefr_level
    assert_raises(ArgumentError) do
      @annotator.annotate("some text", language: "Slovenian", cutoff: "X1")
    end
  end

  def test_accepts_lowercase_cutoff
    # Should normalize to uppercase — won't reach API since we stub nothing,
    # but validates the argument check passes
    stub_classify_empty do
      marked, vocab = @annotator.annotate("hello", language: "English", cutoff: "b1")
      assert_equal "hello", marked
      assert_equal "", vocab
    end
  end

  def test_annotate_require_classified_raises_on_a_failed_classify
    @annotator.stub(:classify_words, nil) do
      assert_raises(VocabularyAnnotator::EmptyClassification) do
        @annotator.annotate("hello", language: "English", cutoff: "B1", require_classified: true)
      end
    end
  end

  def test_annotate_require_classified_accepts_a_parsed_empty_classify
    stub_classify_empty do
      assert_equal ["hello", ""], @annotator.annotate("hello", language: "English", cutoff: "B1", require_classified: true)
    end
  end

  def test_annotate_failed_classify_without_require_classified_is_an_empty_section
    @annotator.stub(:classify_words, nil) do
      assert_equal ["hello", ""], @annotator.annotate("hello", language: "English", cutoff: "B1")
    end
  end

  def test_annotate_require_classified_passes_when_entries_are_later_filtered
    entries = [{ word: "hello", lemma: "hello", level: "B2", pos: "noun" }]
    @annotator.stub(:classify_words, entries) do
      marked, vocab = @annotator.annotate("hello", language: "English", cutoff: "B1",
        known_lemmas: Set["hello"], require_classified: true)
      assert_equal ["hello", ""], [marked, vocab]
    end
  end

  # --- P25-2: a language without an installed dictionary is a counted warning ---

  def test_annotate_without_dictionary_for_the_language_logs_a_counted_warning
    warnings = []
    logger = Object.new
    logger.define_singleton_method(:log) { |_m| nil }
    logger.define_singleton_method(:warning) { |m| warnings << m }
    annotator = VocabularyAnnotator.new("test-key", model: "m", logger: logger)
    Dir.mktmpdir do |dir|
      Tell::Hunspell.stub(:dict_dirs, [dir]) do
        Tell::Hunspell.stub(:supports?, false) do
          annotator.stub(:classify_words, []) { annotator.annotate("hola", language: "es", cutoff: "B1") }
        end
      end
    end

    assert_equal ["[VocabularyAnnotator] Warning: no hunspell dictionary for 'es' (es_ES): inflections are not expanded " \
      "— run scripts/install_hunspell_dicts.rb es"], warnings
  end

  def test_annotate_with_dictionary_installed_logs_no_dictionary_warning
    warnings = []
    logger = Object.new
    logger.define_singleton_method(:log) { |_m| nil }
    logger.define_singleton_method(:warning) { |m| warnings << m }
    annotator = VocabularyAnnotator.new("test-key", model: "m", logger: logger)
    Dir.mktmpdir do |dir|
      %w[es_ES.dic es_ES.aff].each { File.write(File.join(dir, it), "") }
      Tell::Hunspell.stub(:dict_dirs, [dir]) do
        Tell::Hunspell.stub(:available?, true) do
          annotator.stub(:classify_words, []) { annotator.annotate("hola", language: "es", cutoff: "B1") }
        end
      end
    end

    assert_empty warnings
  end

  # --- mark_words ---

  def test_mark_words_bolds_all_occurrences
    entries = [{ word: "razglasil", lemma: "razglasiti", level: "C1", pos: "v.", words: ["razglasil"] }]
    result = @annotator.send(:mark_words, "On je razglasil novico. Potem je razglasil še drugo.", entries)

    assert_includes result, "**razglasil**"
    assert_equal 2, result.scan("**razglasil**").length
  end

  def test_mark_words_bolds_all_known_forms
    entries = [{ word: "balo", lemma: "bala", level: "B2", pos: "noun", words: ["balo"] }]
    result = @annotator.send(:mark_words, "To je bala za carsko nevesto. Vzeli so balo.", entries)

    assert_includes result, "**bala**"
    assert_includes result, "**balo**"
  end

  def test_mark_words_bolds_merged_forms
    entries = [{ word: "skomignil", lemma: "skomigniti", level: "C1", pos: "verb",
                 words: ["skomignil", "skomignila"] }]
    result = @annotator.send(:mark_words, "On je skomignil. Ona je skomignila.", entries)

    assert_includes result, "**skomignil**"
    assert_includes result, "**skomignila**"
  end

  def test_mark_words_case_insensitive
    entries = [{ word: "Zavod", lemma: "zavod", level: "B2", pos: "n.", words: ["Zavod"] }]
    result = @annotator.send(:mark_words, "Zavod je odprt. Pridi v zavod.", entries)

    assert_includes result, "**Zavod**"
    assert_includes result, "**zavod**"
    assert_equal 2, result.scan(/\*\*[Zz]avod\*\*/).length
  end

  # --- dedup_by_lemma ---

  def test_dedup_by_lemma_merges_same_lemma
    entries = [
      { word: "skomignil", lemma: "skomigniti", level: "C1", pos: "verb", translation: "shrugged", definition: "To raise shoulders." },
      { word: "skomignila", lemma: "skomigniti", level: "C1", pos: "verb", translation: "shrugged", definition: "To raise shoulders." }
    ]
    result = @annotator.send(:dedup_by_lemma, entries)

    assert_equal 1, result.length
    assert_equal "skomigniti", result[0][:lemma]
    assert_includes result[0][:words], "skomignil"
    assert_includes result[0][:words], "skomignila"
  end

  # P33-4: the classifier listed the diminutive's plural as its own entry
  # and as a form of the diminutive (one story, two entries for one word).
  def test_dedup_by_lemma_merges_an_entry_whose_lemma_is_another_entrys_form
    entries = [
      { word: "jetrca", lemma: "jetrca", level: "B2", pos: "noun" },
      { word: "jetrca", lemma: "jetrce", level: "C1", pos: "noun" }
    ]
    result = @annotator.send(:dedup_by_lemma, entries)

    assert_equal ["jetrce"], result.map { it[:lemma] }
    assert_equal "C1", result.first[:level]
    assert_equal ["jetrca"], result.first[:words]
  end

  def test_dedup_by_lemma_keeps_a_lemma_that_is_a_form_of_another_part_of_speech
    entries = [
      { word: "vozilo", lemma: "vozilo", level: "B1", pos: "noun" },
      { word: "vozilo", lemma: "voziti", level: "A2", pos: "verb" }
    ]
    result = @annotator.send(:dedup_by_lemma, entries)

    assert_equal %w[vozilo voziti], result.map { it[:lemma] }
  end

  def test_dedup_by_lemma_keeps_a_lemma_another_entrys_prefixed_lemma_ends_with
    entries = [
      { word: "zwykły", lemma: "zwykły", level: "A2", pos: "adj" },
      { word: "zwykły", lemma: "niezwykły", level: "B1", pos: "adj" }
    ]
    result = @annotator.send(:dedup_by_lemma, entries)

    assert_equal %w[zwykły niezwykły], result.map { it[:lemma] }
  end

  def test_dedup_by_lemma_keeps_distinct_lemmas
    entries = [
      { word: "skomignil", lemma: "skomigniti", level: "C1", pos: "verb", translation: "shrugged", definition: "A." },
      { word: "balo", lemma: "bala", level: "B2", pos: "noun", translation: "dowry", definition: "B." }
    ]
    result = @annotator.send(:dedup_by_lemma, entries)

    assert_equal 2, result.length
  end

  def test_build_vocabulary_section_lists_multiple_forms
    entries = [
      { word: "skomignil", lemma: "skomigniti", level: "C1", pos: "verb",
        words: ["skomignil", "skomignila"],
        translation: "shrugged", definition: "To raise shoulders." }
    ]
    result = @annotator.send(:build_vocabulary_section, entries)

    assert_includes result, "*skomignil, skomignila*"
    # Only one entry, not two
    assert_equal 1, result.scan("**skomigniti**").length
  end

  def test_mark_words_does_not_double_bold
    entries = [{ word: "test", lemma: "test", level: "B1", pos: "n.", words: ["test"] }]
    result = @annotator.send(:mark_words, "This is a **test** already.", entries)

    # Should not create ***test*** — the already-bolded word should be left alone
    refute_includes result, "***"
  end

  # --- build_vocabulary_section ---

  def test_build_vocabulary_section_alphabetical
    entries = [
      { word: "oddaja", lemma: "oddaja", level: "B2", pos: "n.f.", translation: "broadcast", definition: "A radio or TV show." },
      { word: "razglasil", lemma: "razglasiti", level: "C1", pos: "v.", translation: "to announce", definition: "To declare publicly." },
      { word: "zavod", lemma: "zavod", level: "B2", pos: "n.m.", translation: "institute", definition: "An organization." }
    ]
    result = @annotator.send(:build_vocabulary_section, entries)

    # Flat alphabetical list, no level headers
    refute_includes result, "**C1**\n"
    refute_includes result, "**B2**\n"

    oddaja_pos = result.index("oddaja")
    razglasiti_pos = result.index("razglasiti")
    zavod_pos = result.index("zavod")
    assert oddaja_pos < razglasiti_pos, "oddaja before razglasiti"
    assert razglasiti_pos < zavod_pos, "razglasiti before zavod"
  end

  def test_build_vocabulary_section_level_in_pos
    entries = [
      { word: "razglasil", lemma: "razglasiti", level: "C1", pos: "v.", translation: "to announce", definition: "To declare publicly." }
    ]
    result = @annotator.send(:build_vocabulary_section, entries)

    assert_includes result, "(C1 v.)"
  end

  def test_build_vocabulary_section_includes_original_when_different
    entries = [
      { word: "razglasil", lemma: "razglasiti", level: "C1", pos: "v.", translation: "to announce", definition: "To declare publicly." }
    ]
    result = @annotator.send(:build_vocabulary_section, entries)

    assert_includes result, "**razglasiti**"
    assert_includes result, "*razglasil*"
    refute_includes result, "_Original:"
  end

  def test_build_vocabulary_section_omits_original_when_same
    entries = [
      { word: "zavod", lemma: "zavod", level: "B2", pos: "n.m.", translation: "institute", definition: "An organization." }
    ]
    result = @annotator.send(:build_vocabulary_section, entries)

    # No standalone *original* marker (word == lemma)
    refute_match(/\)\s+\*zavod\*/, result)
  end

  # --- filter_cognates ---

  def test_filter_cognates_removes_english_cognate
    entries = [
      { lemma: "profesor", translation: "professor", level: "B1", pos: "noun" },
      { lemma: "prepričati", translation: "to convince", level: "C1", pos: "verb" }
    ]
    result = @annotator.send(:filter_cognates, entries, ["English"])
    assert_equal 1, result.length
    assert_equal "prepričati", result[0][:lemma]
  end

  def test_filter_cognates_removes_russian_cognate_via_translation
    entries = [
      { lemma: "študentka", similar_translations: { "Russian" => "студентка" }, level: "B1", pos: "noun", translation: "student" },
      { lemma: "prepričati", similar_translations: { "Russian" => "убедить" }, level: "C1", pos: "verb", translation: "to convince" }
    ]
    result = @annotator.send(:filter_cognates, entries, ["Russian"])
    assert_equal 1, result.length
    assert_equal "prepričati", result[0][:lemma]
  end

  def test_filter_cognates_removes_when_any_similar_language_matches
    entries = [
      { lemma: "soldat", translation: "soldier", similar_translations: { "Russian" => "солдат" }, level: "B1", pos: "noun" }
    ]
    result = @annotator.send(:filter_cognates, entries, ["Russian", "English"])
    assert_equal 0, result.length
  end

  def test_filter_cognates_keeps_short_non_identical_words
    # "dan" (Slovenian: day) vs "day" (English) — too short, must be identical to filter
    entries = [
      { lemma: "dan", translation: "day", level: "A1", pos: "noun" }
    ]
    result = @annotator.send(:filter_cognates, entries, ["English"])
    assert_equal 1, result.length
  end

  def test_filter_cognates_removes_short_identical_words
    # "gol" (Slovenian) vs "гол" (Russian) — identical after transliteration
    entries = [
      { lemma: "gol", translation: "goal", similar_translations: { "Russian" => "гол" }, level: "B1", pos: "noun" }
    ]
    result = @annotator.send(:filter_cognates, entries, ["Russian"])
    assert_equal 0, result.length
  end

  # --- normalize_for_comparison ---

  def test_normalize_ascii_passthrough
    assert_equal "hello", @annotator.send(:normalize_for_comparison, "hello")
  end

  def test_normalize_strips_diacritics
    result = @annotator.send(:normalize_for_comparison, "študentka")
    assert_equal "studentka", result
  end

  def test_normalize_cyrillic_to_latin
    result = @annotator.send(:normalize_for_comparison, "студентка")
    assert_equal "studentka", result
  end

  def test_normalize_downcases
    assert_equal "hello", @annotator.send(:normalize_for_comparison, "HELLO")
  end

  def test_normalize_empty_string
    assert_equal "", @annotator.send(:normalize_for_comparison, "")
  end

  # --- cognate? ---

  def test_cognate_detects_similar_long_words
    assert @annotator.send(:cognate?, "klokotanje", "klokotanie")
  end

  def test_cognate_rejects_dissimilar_words
    refute @annotator.send(:cognate?, "prepricati", "ubediti")
  end

  def test_cognate_short_word_requires_exact_match
    refute @annotator.send(:cognate?, "dan", "day")
    assert @annotator.send(:cognate?, "gol", "gol")
  end

  def test_filter_cognates_noop_when_no_similar_languages
    entries = [
      { lemma: "profesor", translation: "professor", level: "B1", pos: "noun" }
    ]
    result = @annotator.send(:filter_cognates, entries, [])
    assert_equal 1, result.length
  end

  def test_filter_cognates_handles_multi_word_translation
    entries = [
      { lemma: "soldat", translation: "soldier, fighter", level: "B1", pos: "noun" }
    ]
    result = @annotator.send(:filter_cognates, entries, ["English"])
    assert_equal 0, result.length
  end

  # --- IPA pronunciation ---

  def test_build_vocabulary_section_includes_espeak_ipa
    entries = [
      { word: "zavod", lemma: "zavod", level: "B2", pos: "n.", translation: "institute", definition: "An org.", ipa: "/zaˈʋɔːt/" }
    ]
    result = @annotator.send(:build_vocabulary_section, entries)
    assert_includes result, "**zavod** /zaˈʋɔːt/ (B2 n.)"
  end

  def test_build_vocabulary_section_omits_ipa_when_nil
    entries = [
      { word: "zavod", lemma: "zavod", level: "B2", pos: "n.", translation: "institute", definition: "An org." }
    ]
    result = @annotator.send(:build_vocabulary_section, entries)
    assert_includes result, "**zavod** (B2 n.)"
    refute_includes result, "//"
  end

  def test_annotate_adds_espeak_ipa_for_supported_language
    entries = [
      { word: "zavod", lemma: "zavod", level: "B2", pos: "n.", translation: "institute", definition: "An org." }
    ]
    stub_classify(entries) do
      Tell::Espeak.stub(:supports?, true) do
        Tell::Espeak.stub(:ipa, "/zaˈʋɔːt/") do
          _marked, vocab = @annotator.annotate("zavod", language: "sl", cutoff: "B1")
          assert_includes vocab, "/zaˈʋɔːt/"
        end
      end
    end
  end

  def test_annotate_uses_llm_ipa_when_espeak_unsupported
    entries = [
      { word: "猫", lemma: "猫", level: "B2", pos: "n.", translation: "cat", definition: "A feline.", pronunciation: "/maʊ/" }
    ]
    stub_classify(entries) do
      Tell::Espeak.stub(:supports?, false) do
        _marked, vocab = @annotator.annotate("猫", language: "zh", cutoff: "B1")
        assert_includes vocab, "/maʊ/"
      end
    end
  end

  def test_annotate_espeak_failure_falls_back_gracefully
    entries = [
      { word: "zavod", lemma: "zavod", level: "B2", pos: "n.", translation: "institute", definition: "An org." }
    ]
    stub_classify(entries) do
      Tell::Espeak.stub(:supports?, true) do
        Tell::Espeak.stub(:ipa, nil) do
          _marked, vocab = @annotator.annotate("zavod", language: "sl", cutoff: "B1")
          # Should still generate vocab, just without IPA
          assert_includes vocab, "**zavod** (B2 n.)"
          refute_includes vocab, "//"
        end
      end
    end
  end

  # --- max cap ---

  def test_annotate_max_caps_entries_keeping_hardest
    entries = [
      { word: "easy", lemma: "easy", level: "B2", pos: "adj", translation: "easy", definition: "Not hard." },
      { word: "hard", lemma: "hard", level: "C2", pos: "adj", translation: "hard", definition: "Difficult." },
      { word: "medium", lemma: "medium", level: "C1", pos: "adj", translation: "medium", definition: "In between." }
    ]
    stub_classify(entries) do
      Tell::Espeak.stub(:supports?, false) do
        _marked, vocab = @annotator.annotate("easy hard medium", language: "sl", cutoff: "B2", max: 2,
                                             filters: { priority: "hardest" })
        assert_includes vocab, "hard"
        assert_includes vocab, "medium"
        refute_includes vocab, "**easy**"
      end
    end
  end

  # --- filter lines ---

  def test_build_filter_lines_frequency_rare
    result = @annotator.send(:build_filter_lines, { frequency: "rare" })
    assert_includes result, "rare"
    assert_includes result, "low-frequency"
  end

  def test_build_filter_lines_frequency_literary
    result = @annotator.send(:build_filter_lines, { frequency: "literary" })
    assert_includes result, "literary"
    assert_includes result, "formal"
  end

  def test_build_filter_lines_frequency_archaic
    result = @annotator.send(:build_filter_lines, { frequency: "archaic" })
    assert_includes result, "archaic"
  end

  def test_build_filter_lines_frequency_uncommon
    result = @annotator.send(:build_filter_lines, { frequency: "uncommon" })
    assert_includes result, "uncommon"
  end

  def test_build_filter_lines_no_similar_language_prompt
    # similar filter is handled by code-level filter_cognates, not prompt
    result = @annotator.send(:build_filter_lines, { similar: "Russian" })
    assert_equal "", result
  end

  def test_build_filter_lines_custom_filter
    result = @annotator.send(:build_filter_lines, { filter: "Skip food words" })
    assert_includes result, "Skip food words"
  end

  def test_build_filter_lines_empty_when_no_filters
    result = @annotator.send(:build_filter_lines, {})
    assert_equal "", result
  end

  def test_build_filter_lines_combined
    result = @annotator.send(:build_filter_lines, {
      frequency: "rare", similar: "Russian", filter: "Focus on verbs"
    })
    assert_includes result, "rare"
    assert_includes result, "Focus on verbs"
    # similar is NOT in prompt — handled by code-level filter
    refute_includes result, "Russian"
  end

  # --- salvage_truncated_json ---

  def test_salvage_truncated_json_recovers_complete_entries
    truncated = '[{"word":"one","lemma":"one","level":"B2","pos":"n."},{"word":"two","lemma":"tw'
    result = @annotator.send(:salvage_truncated_json, truncated)
    assert result
    parsed = JSON.parse(result, symbolize_names: true)
    assert_equal 1, parsed.length
    assert_equal "one", parsed[0][:word]
  end

  def test_salvage_truncated_json_with_code_fence
    truncated = "```json\n[{\"word\":\"a\",\"lemma\":\"a\",\"level\":\"B2\"},{\"word\":\"b\",\"lem"
    result = @annotator.send(:salvage_truncated_json, truncated)
    assert result
    parsed = JSON.parse(result, symbolize_names: true)
    assert_equal 1, parsed.length
  end

  def test_classify_single_salvages_when_regex_matches_preamble_brackets
    # Simulates: LLM writes preamble with [A1/A2/B1/B2/C1/C2] before the JSON array,
    # then the response is truncated at max_tokens. The regex /\[.*\]/m matches the
    # preamble brackets, not the JSON. Salvage must still recover the real entries.
    # Stage 1 classify returns lightweight entries (word/lemma/level/pos only).
    truncated_response = <<~RAW
      Here are the words at level [A1/A2/B1/B2/C1/C2] or above:

      ```json
      [{"word":"razglasil","lemma":"razglasiti","level":"C1","pos":"verb"},{"word":"trunc
    RAW

    text_block = Struct.new(:type, :text).new("text", truncated_response)
    usage = Struct.new(:input_tokens, :output_tokens, :cache_creation_input_tokens, :cache_read_input_tokens)
      .new(100, 16384, 0, 0)
    message = Struct.new(:content, :stop_reason, :model, :usage)
      .new([text_block], "max_tokens", "test", usage)

    fake_messages = Object.new
    fake_messages.define_singleton_method(:create) { |**_| message }
    client = @annotator.instance_variable_get(:@client)
    client.stub(:messages, fake_messages) do
      entries = @annotator.send(:classify_single, "some text", "sl", "B1")
      assert_equal 1, entries.length, "Expected salvage to recover 1 entry from truncated response with preamble brackets"
      assert_equal "razglasiti", entries[0][:lemma]
    end
  end

  def test_salvage_truncated_json_returns_nil_for_no_bracket
    assert_nil @annotator.send(:salvage_truncated_json, "no json here")
  end

  def test_salvage_truncated_json_returns_nil_for_no_complete_object
    assert_nil @annotator.send(:salvage_truncated_json, '[{"word":"incomplete')
  end

  def test_salvage_truncated_json_skips_brace_inside_truncated_string
    # Truncation lands after a } inside a string value of the INCOMPLETE entry.
    # The salvage must skip that } and find the real object delimiter.
    truncated = '[{"word":"a","lemma":"a","level":"B2","pos":"n."},{"word":"b","definition":"has {braces} trun'
    result = @annotator.send(:salvage_truncated_json, truncated)
    assert result
    parsed = JSON.parse(result, symbolize_names: true)
    assert_equal 1, parsed.length
    assert_equal "a", parsed[0][:word]
  end

  # --- split_into_chunks ---

  def test_split_into_chunks_splits_at_paragraph_boundary
    text = "Para one.\n\nPara two.\n\nPara three.\n\nPara four."
    chunks = @annotator.send(:split_into_chunks, text)

    assert_equal 2, chunks.length
    assert_includes chunks[0], "Para one."
    assert_includes chunks[0], "Para two."
    assert_includes chunks[1], "Para three."
    assert_includes chunks[1], "Para four."
  end

  def test_split_into_chunks_handles_odd_paragraph_count
    text = "One.\n\nTwo.\n\nThree."
    chunks = @annotator.send(:split_into_chunks, text)

    assert_equal 2, chunks.length
    assert_includes chunks[0], "One."
    assert_includes chunks[1], "Two."
    assert_includes chunks[1], "Three."
  end

  def test_split_into_chunks_single_paragraph_returns_one_chunk
    text = "Just one paragraph with no breaks."
    chunks = @annotator.send(:split_into_chunks, text)

    assert_equal 1, chunks.length
  end

  # --- classify_prompt (stage 1: lightweight) ---

  def test_classify_prompt_requests_only_four_fields
    prompt = @annotator.send(:classify_prompt, "sl", "B1")
    assert_includes prompt, "word"
    assert_includes prompt, "lemma"
    assert_includes prompt, "level"
    assert_includes prompt, "pos"
    # Prompt mentions "translation" only to say "Do NOT include" it
    assert_includes prompt, "Do NOT include translation"
    refute_includes prompt, "- translation:"
    refute_includes prompt, "- definition:"
    refute_includes prompt, "- pronunciation:"
  end

  def test_classify_prompt_includes_frequency_filter
    prompt = @annotator.send(:classify_prompt, "sl", "B1", { frequency: "rare" })
    assert_includes prompt, "rare"
  end

  # P18-8 (7): the pipeline passes the code; the prompt names the language.
  def test_classify_prompt_names_language_from_code
    prompt = @annotator.send(:classify_prompt, "sl", "B1")
    assert_includes prompt, "Given this Slovenian text"
  end

  def test_classify_prompt_keeps_a_language_name
    prompt = @annotator.send(:classify_prompt, "Slovenian", "B1")
    assert_includes prompt, "Given this Slovenian text"
  end

  def test_enrich_prompt_names_language_from_code
    prompt = @annotator.send(:enrich_prompt, "sl", "English")
    assert_includes prompt, "For each Slovenian word below"
  end

  # --- enrich_prompt (stage 3: targeted) ---

  def test_enrich_prompt_requests_translations
    prompt = @annotator.send(:enrich_prompt, "sl", "English")
    assert_includes prompt, "translation"
    assert_includes prompt, "definition"
    assert_includes prompt, "English"
  end

  def test_enrich_prompt_uses_target_language
    prompt = @annotator.send(:enrich_prompt, "sl", "Polish")
    assert_includes prompt, "Polish translation"
    assert_includes prompt, "definition"
    refute_includes prompt, "English translation"
  end

  def test_enrich_prompt_includes_pronunciation_when_espeak_unsupported
    Tell::Espeak.stub(:supports?, false) do
      prompt = @annotator.send(:enrich_prompt, "zh", "English")
      assert_includes prompt, "pronunciation"
    end
  end

  def test_enrich_prompt_excludes_pronunciation_when_espeak_supported
    Tell::Espeak.stub(:supports?, true) do
      prompt = @annotator.send(:enrich_prompt, "sl", "English")
      refute_includes prompt, "pronunciation"
    end
  end

  def test_enrich_prompt_similar_excludes_target_language
    prompt = @annotator.send(:enrich_prompt, "sl", "Polish", { similar: "Polish, Russian" })
    assert_includes prompt, "Russian"
    refute_match(/similar_translations.*Polish/, prompt)
  end

  # --- P1-12 (Q-24): one malformed object must not discard the whole enrichment ---

  def test_enrich_prompt_pins_english_key_names_regardless_of_target_language
    prompt = @annotator.send(:enrich_prompt, "sl", "Russian")

    assert_match(/exactly these JSON keys/i, prompt)
    assert_match(/lemma, translation, definition/, prompt)
    assert_match(/never translate (the )?key names/i, prompt)
  end

  def test_call_enrich_api_salvages_entries_before_a_malformed_object
    good = ->(i) { %({"lemma":"w#{i}","translation":"t#{i}","definition":"d#{i}"}) }
    objects = (1..80).map { |i| (i == 40) ? %({лемма: "w40", "translation":"t40","definition":"d40"}) : good.call(i) }
    raw = "[\n" + objects.join(",\n") + "\n]"

    text_block = Struct.new(:type, :text).new("text", raw)
    usage = Struct.new(:input_tokens, :output_tokens, :cache_creation_input_tokens, :cache_read_input_tokens).new(100, 5000, 0, 0)
    message = Struct.new(:content, :stop_reason, :model, :usage).new([text_block], "end_turn", "test", usage)
    fake_messages = Object.new
    fake_messages.define_singleton_method(:create) { |**_| message }
    logs = []
    logger = Object.new
    logger.define_singleton_method(:log) { |m| logs << m }
    annotator = VocabularyAnnotator.new("test-key", model: "m", logger: logger)
    annotator.instance_variable_get(:@client).stub(:messages, fake_messages) do
      entries = (1..80).map { |i| { lemma: "w#{i}" } }
      result = annotator.send(:call_enrich_api, entries, language: "sl", target_language: "Russian", filters: {})

      assert_equal 39, result.length, "entries before the malformed object survive"
      assert_equal "w39", result.last[:lemma]
    end
    assert logs.any? { |m| m.include?("Warning: Enrichment response malformed") && m.include?("39") },
      "expected one warning naming the salvage count, got: #{logs.inspect}"
  end

  # Q-117: a response that yields no glosses at all is one counted
  # warning (the no-JSON path logged nothing; the truncated path a plain line).
  def test_unusable_responses_are_each_one_counted_warning
    usage = Struct.new(:input_tokens, :output_tokens, :cache_creation_input_tokens, :cache_read_input_tokens).new(1, 1, 0, 0)
    msg = ->(text, stop) { Struct.new(:content, :stop_reason, :model, :usage).new([Struct.new(:type, :text).new("text", text)], stop, "m", usage) }
    replies = [msg.call("Sorry, no list.", "end_turn"), msg.call("[{\"lemma\": \"w", "max_tokens"),
      msg.call("Sorry, no list.", "end_turn"), msg.call("[{\"lemma\": \"w", "max_tokens")]
    fake_messages = Object.new
    fake_messages.define_singleton_method(:create) { |**_| replies.shift }
    warnings = []
    logger = Object.new
    logger.define_singleton_method(:log) { |_m| nil }
    logger.define_singleton_method(:warning) { |m| warnings << m }
    annotator = VocabularyAnnotator.new("test-key", model: "m", logger: logger)
    annotator.instance_variable_get(:@client).stub(:messages, fake_messages) do
      2.times { assert_equal [], annotator.send(:call_enrich_api, [{ lemma: "w" }], language: "sl", target_language: "Russian", filters: {}) }
      2.times { assert_nil annotator.send(:classify_single, "Besedilo.", "sl", "B1") }
    end

    assert_equal 4, warnings.size, warnings.inspect
    assert_match(/\[VocabularyAnnotator\] Warning: Enrichment response held no JSON array/, warnings[0])
    assert_match(/\[VocabularyAnnotator\] Warning: Enrichment truncated and salvage failed/, warnings[1])
    assert_match(/\[VocabularyAnnotator\] Warning: Classification response held no JSON array/, warnings[2])
    assert_match(/\[VocabularyAnnotator\] Warning: Response truncated at max_tokens and salvage failed/, warnings[3])
  end

  # --- P36-4: per-language enrichment calls run in parallel ---

  # A client whose reply is chosen by the target language named in the
  # system prompt; replies: { "English" => [hash, ...] | Exception }.
  # before_reply: called with the language before the reply is built.
  def enrich_annotator(replies, logs, before_reply: nil)
    usage = Struct.new(:input_tokens, :output_tokens, :cache_creation_input_tokens, :cache_read_input_tokens).new(10, 20, 0, 0)
    calls = Queue.new
    fake_messages = Object.new
    fake_messages.define_singleton_method(:create) do |system:, **_|
      lang = system[/- translation: (\w+) translation/, 1]
      calls << lang
      before_reply&.call(lang)
      reply = replies.fetch(lang)
      raise reply if reply.is_a?(Exception)

      text = Struct.new(:type, :text).new("text", JSON.generate(reply))
      Struct.new(:content, :stop_reason, :model, :usage).new([text], "end_turn", "m", usage)
    end
    logger = Object.new
    logger.define_singleton_method(:log) { |m| logs << m }
    annotator = VocabularyAnnotator.new("test-key", model: "m", logger: logger)
    annotator.instance_variable_get(:@client).define_singleton_method(:messages) { fake_messages }
    [annotator, calls]
  end

  def enrich_replies
    {
      "English" => [{ lemma: "hiša", translation: "house", definition: "a building", pronunciation: "/en/",
                      similar_translations: { "Russian" => "дом" } }],
      "Russian" => [
        { lemma: "hiša", translation: "дом", definition: "здание", pronunciation: "/ru/" },
        { lemma: "gozd", translation: "лес", definition: "много деревьев" }
      ]
    }
  end

  def test_enrich_multi_language_calls_overlap_and_merge_in_order
    sequential = [{ lemma: "hiša" }, { lemma: "gozd" }]
    annotator, = enrich_annotator(enrich_replies, [])
    annotator.send(:enrich_multi_language!, sequential, language: "sl", target_languages: %w[English Russian], filters: {})

    # Both calls must be in flight before either returns; English (the
    # first language) answers last, so merge order is not arrival order.
    lock = Mutex.new
    arrived = ConditionVariable.new
    in_flight = 0
    saw_other = []
    latch = lambda do |lang|
      lock.synchronize do
        in_flight += 1
        arrived.broadcast
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1
        while in_flight < 2 && (left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)) > 0
          arrived.wait(lock, left)
        end
        saw_other << (in_flight >= 2)
      end
      sleep 0.05 if lang == "English"
    end
    entries = [{ lemma: "hiša" }, { lemma: "gozd" }]
    annotator, calls = enrich_annotator(enrich_replies, [], before_reply: latch)
    annotator.send(:enrich_multi_language!, entries, language: "sl", target_languages: %w[English Russian], filters: {})

    assert_equal [true, true], saw_other, "both enrichment calls should be in flight before either returns"
    assert_equal 2, calls.size
    assert_equal sequential, entries
    assert_equal "/en/", entries.first[:pronunciation], "first language's fields win, as in sequence"
    assert_equal({ "English" => "house", "Russian" => "дом" }, entries.first[:translations])
  end

  # Characterises the failure path: the second language's error propagates
  # unchanged, after the first language's enrichments were merged.
  def test_enrich_multi_language_second_language_error_propagates_after_first_merged
    replies = enrich_replies.merge("Russian" => RuntimeError.new("boom"))
    annotator, calls = enrich_annotator(replies, [])
    entries = [{ lemma: "hiša" }, { lemma: "gozd" }]

    error = nil
    assert_output("", "") do
      error = assert_raises(RuntimeError) do
        annotator.send(:enrich_multi_language!, entries, language: "sl", target_languages: %w[English Russian], filters: {})
      end
    end

    assert_equal "boom", error.message
    assert_equal 2, calls.size
    assert_equal({ "English" => "house" }, entries.first[:translations])
  end

  # A failing first language must not leave the other call running: its
  # log lines would land in a later phase of the run.
  def test_enrich_multi_language_first_language_error_waits_for_the_other_call
    logs = []
    replies = enrich_replies.merge("English" => RuntimeError.new("boom"))
    annotator, = enrich_annotator(replies, logs, before_reply: ->(lang) { sleep 0.2 if lang == "Russian" })

    error = assert_raises(RuntimeError) do
      annotator.send(:enrich_multi_language!, [{ lemma: "hiša" }], language: "sl", target_languages: %w[English Russian], filters: {})
    end

    assert_equal "boom", error.message
    assert(logs.any? { it.include?("Vocabulary enriched (Russian) in ") }, "the Russian call was still running at the raise")
  end

  def test_enrich_multi_language_logs_name_the_language_and_stay_contiguous
    logs = []
    annotator, = enrich_annotator(enrich_replies, logs)
    annotator.send(:enrich_multi_language!, [{ lemma: "hiša" }], language: "sl", target_languages: %w[English Russian], filters: {})

    %w[English Russian].each do |lang|
      i = logs.index { it.include?("Vocabulary enriched (#{lang}) in ") }
      refute_nil i, logs.inspect
      assert_match(/Input: 10 tokens/, logs[i + 1])
    end
  end

  def test_enrich_multi_language_drops_similar_translations_when_every_similar_language_is_a_target
    prompts = enrich_prompts(%w[Russian English], { similar: "Russian, English" })

    assert_equal 2, prompts.size
    prompts.each_value { refute_includes it, "similar_translations" }
  end

  # P37-9: language names compare without case, as in the prompt line.
  def test_enrich_multi_language_drops_similar_translations_when_targets_differ_only_in_case
    prompts = enrich_prompts(%w[Russian English], { similar: "russian, ENGLISH" })

    assert_equal 2, prompts.size
    prompts.each_value { refute_includes it, "similar_translations" }
  end

  def test_enrich_multi_language_keeps_similar_translations_for_a_similar_language_not_a_target
    prompts = enrich_prompts(%w[Russian English], { similar: "Russian, Polish" })

    assert_match(/similar_translations: .*Include: Polish$/, prompts.fetch("Russian"))
    assert_match(/similar_translations: .*Include: Russian, Polish$/, prompts.fetch("English"))
  end

  # System prompt per target language of one enrich_multi_language! run.
  def enrich_prompts(targets, filters)
    prompts = {}
    fake_messages = Object.new
    fake_messages.define_singleton_method(:create) do |system:, **_|
      prompts[system[/- translation: (\w+) translation/, 1]] = system
      usage = Struct.new(:input_tokens, :output_tokens, :cache_creation_input_tokens, :cache_read_input_tokens).new(1, 1, 0, 0)
      Struct.new(:content, :stop_reason, :model, :usage).new([Struct.new(:type, :text).new("text", "[]")], "end_turn", "m", usage)
    end
    @annotator.instance_variable_get(:@client).define_singleton_method(:messages) { fake_messages }
    @annotator.send(:enrich_multi_language!, [{ lemma: "hiša" }], language: "sl", target_languages: targets, filters: filters)
    prompts
  end

  # The cognate verdicts read each target's own translation first, so the
  # trimmed prompt (no similar_translations) yields the same drops.
  def test_cognate_verdicts_unchanged_without_similar_translations
    with_similar = [
      { lemma: "telefon", translations: { "Russian" => "телефон", "English" => "phone" }, similar_translations: { "English" => "phone" } },
      { lemma: "hiša", translations: { "Russian" => "дом", "English" => "house" }, similar_translations: { "English" => "house" } },
      { lemma: "minuta", translations: { "Russian" => "минута", "English" => "minute" }, similar_translations: { "English" => "minute" } }
    ]
    without = with_similar.map { it.except(:similar_translations) }
    similar = %w[Russian English]

    kept_with = @annotator.send(:filter_cognates, with_similar, similar, "Russian").map { it[:lemma] }
    kept_without = @annotator.send(:filter_cognates, without, similar, "Russian").map { it[:lemma] }

    assert_equal ["hiša"], kept_with
    assert_equal kept_with, kept_without
  end

  # --- refused classification (P26-5) ---

  def test_classify_words_chunk_refused_twice_keeps_other_chunk_with_one_warning
    annotator, warnings, calls = refusal_annotator { |text, _model| text.include?("PRVI") ? :refuse : "drugi" }

    entries = nil
    assert_output("", "") { entries = annotator.send(:classify_words, two_chunk_text, "sl", "B1") }

    assert_equal ["drugi"], entries.map { it[:lemma] }
    assert_equal 1, warnings.size, warnings.inspect
    assert_match(/vocabulary classification refused for chunk 1 of 2; its words are missing from the section/, warnings.first)
    assert_equal 3, calls.size
  end

  def test_classify_words_chunk_refused_then_retry_model_answers_keeps_both
    stronger = ClaudeModels.line_id(:opus)
    annotator, warnings, calls = refusal_annotator do |text, model|
      if text.include?("PRVI")
        (model == stronger) ? "prvi" : :refuse
      else
        "drugi"
      end
    end

    entries = annotator.send(:classify_words, two_chunk_text, "sl", "B1")

    assert_equal %w[drugi prvi], entries.map { it[:lemma] }.sort
    assert_empty warnings
    retried = calls.select { |text, _| text.include?("PRVI") }.map(&:last)
    assert_equal ["claude-sonnet-4-6", stronger], retried
    refute_equal "claude-sonnet-4-6", stronger
  end

  def test_classify_words_single_text_refused_twice_returns_nil_with_warning
    annotator, warnings, calls = refusal_annotator { |_text, _model| :refuse }

    assert_nil annotator.send(:classify_words, "Kratko besedilo.", "sl", "B1")

    assert_equal 2, calls.size
    assert_equal 1, warnings.size, warnings.inspect
    assert_match(/vocabulary classification refused/, warnings.first)
    refute_match(/Error/, warnings.first)
  end

  # --- enrich_entries (merge logic) ---

  def test_enrich_entries_merges_translation_into_entries
    entries = [
      { word: "razglasil", lemma: "razglasiti", level: "C1", pos: "verb" }
    ]
    enrichments = [
      { lemma: "razglasiti", translation: "to announce", definition: "To declare publicly." }
    ]

    @annotator.stub(:call_enrich_api, enrichments) do
      result = @annotator.send(:enrich_entries, entries, language: "sl", target_language: "English", filters: {})
      assert_equal "to announce", result.first[:translation]
      assert_equal "To declare publicly.", result.first[:definition]
    end
  end

  def test_enrich_entries_preserves_unmatched_entries
    entries = [
      { word: "test", lemma: "test", level: "B1", pos: "noun" }
    ]
    # API returns nothing for this lemma
    @annotator.stub(:call_enrich_api, []) do
      result = @annotator.send(:enrich_entries, entries, language: "sl", target_language: "English", filters: {})
      assert_equal 1, result.length
      assert_nil result.first[:translation]
    end
  end

  def test_enrich_entries_returns_unchanged_when_empty
    result = @annotator.send(:enrich_entries, [], language: "sl", target_language: "English", filters: {})
    assert_empty result
  end

  def test_cognate_in_language_uses_translation_for_target_language
    entry = { lemma: "telefon", translation: "telefon", similar_translations: { "Russian" => "телефон" } }
    # When target is Polish, cognate check on "Polish" should use the translation field
    assert @annotator.send(:cognate_in_language?, entry, "Polish", "Polish")
  end

  def test_cognate_in_language_uses_similar_translations_for_non_target
    entry = { lemma: "telefon", translation: "telephone", similar_translations: { "Russian" => "телефон" } }
    assert @annotator.send(:cognate_in_language?, entry, "Russian", "English")
  end

  # --- valid_entry? ---

  def test_valid_entry_filters_below_cutoff
    refute @annotator.send(:valid_entry?, { word: "hi", lemma: "hi", level: "A1" }, "B1")
    refute @annotator.send(:valid_entry?, { word: "hi", lemma: "hi", level: "A2" }, "B1")
    assert @annotator.send(:valid_entry?, { word: "hi", lemma: "hi", level: "B1" }, "B1")
    assert @annotator.send(:valid_entry?, { word: "hi", lemma: "hi", level: "C2" }, "B1")
  end

  def test_valid_entry_rejects_missing_fields
    refute @annotator.send(:valid_entry?, { word: "hi", lemma: "hi" }, "B1")
    refute @annotator.send(:valid_entry?, { word: "hi", level: "B1" }, "B1")
    refute @annotator.send(:valid_entry?, {}, "B1")
  end

  def test_valid_entry_rejects_invalid_level
    refute @annotator.send(:valid_entry?, { word: "hi", lemma: "hi", level: "X1" }, "B1")
  end

  # --- annotate integration (with stubbed API) ---

  def test_annotate_returns_unchanged_when_no_words
    stub_classify_empty do
      marked, vocab = @annotator.annotate("Hello world", language: "English", cutoff: "C1")
      assert_equal "Hello world", marked
      assert_equal "", vocab
    end
  end

  def test_annotate_returns_marked_text_and_vocab_section
    entries = [
      { word: "razglasil", lemma: "razglasiti", level: "C1", pos: "v.", translation: "to announce", definition: "To declare publicly." }
    ]
    stub_classify(entries) do
      marked, vocab = @annotator.annotate("On je razglasil novico.", language: "Slovenian", cutoff: "B1")
      assert_includes marked, "**razglasil**"
      assert_includes vocab, "## Vocabulary"
      assert_includes vocab, "razglasiti"
    end
  end

  # --- known_lemmas filtering ---

  def test_annotate_excludes_known_lemmas
    entries = [
      { word: "razglasil", lemma: "razglasiti", level: "C1", pos: "v.", translation: "to announce", definition: "To declare." },
      { word: "zavod", lemma: "zavod", level: "B2", pos: "n.", translation: "institute", definition: "An org." }
    ]
    stub_classify(entries) do
      marked, vocab = @annotator.annotate("razglasil zavod", language: "sl", cutoff: "B1",
                                          known_lemmas: Set.new(["razglasiti"]))
      refute_includes vocab, "razglasiti"
      assert_includes vocab, "zavod"
      refute_includes marked, "**razglasil**"
      assert_includes marked, "**zavod**"
    end
  end

  def test_annotate_known_lemmas_case_insensitive
    entries = [
      { word: "Beseda", lemma: "Beseda", level: "B2", pos: "n.", translation: "word", definition: "A unit." }
    ]
    stub_classify(entries) do
      _marked, vocab = @annotator.annotate("Beseda", language: "sl", cutoff: "B1",
                                           known_lemmas: Set.new(["beseda"]))
      assert_equal "", vocab
    end
  end

  # Q-160 point 9: known words compare as the ledger's keys — the reflexive
  # particle is not part of a Slovenian lemma's identity, either side.
  def test_annotate_known_lemmas_compare_without_reflexive_particle
    entries = [
      { word: "bojim", lemma: "bati se", level: "B2", pos: "v.", translation: "to fear", definition: "D." },
      { word: "smejal", lemma: "smejati", level: "B2", pos: "v.", translation: "to laugh", definition: "D." },
      { word: "zavod", lemma: "zavod", level: "B2", pos: "n.", translation: "institute", definition: "An org." }
    ]
    [nil, VocabLedger.new(language: "sl")].each do |ledger|
      stub_classify(entries) do
        _marked, vocab = @annotator.annotate("bojim smejal zavod", language: "sl", cutoff: "B1",
          known_lemmas: Set.new(["bati", "smejati se"]), ledger: ledger)
        refute_includes vocab, "bati", "ledger=#{ledger.inspect}"
        refute_includes vocab, "smejati", "ledger=#{ledger.inspect}"
        assert_includes vocab, "zavod"
      end
    end
  end

  def test_annotate_known_lemmas_empty_set_no_effect
    entries = [
      { word: "zavod", lemma: "zavod", level: "B2", pos: "n.", translation: "institute", definition: "An org." }
    ]
    stub_classify(entries) do
      _marked, vocab = @annotator.annotate("zavod", language: "sl", cutoff: "B1",
                                           known_lemmas: Set.new)
      assert_includes vocab, "zavod"
    end
  end

  def test_annotate_known_lemmas_filters_all_returns_empty
    entries = [
      { word: "zavod", lemma: "zavod", level: "B2", pos: "n.", translation: "institute", definition: "An org." }
    ]
    stub_classify(entries) do
      marked, vocab = @annotator.annotate("zavod je tu", language: "sl", cutoff: "B1",
                                          known_lemmas: Set.new(["zavod"]))
      assert_equal "zavod je tu", marked
      assert_equal "", vocab
    end
  end

  # --- include_words protection ---

  def test_annotate_include_words_survives_known_lemmas
    entries = [
      { word: "zavod", lemma: "zavod", level: "B2", pos: "n.", translation: "institute", definition: "An org." }
    ]
    stub_classify(entries) do
      Tell::Espeak.stub(:supports?, false) do
        _marked, vocab = @annotator.annotate("zavod", language: "sl", cutoff: "B1",
                                             known_lemmas: Set.new(["zavod"]),
                                             include_words: Set.new(["zavod"]))
        assert_includes vocab, "zavod", "include_words should protect from known_lemmas filtering"
      end
    end
  end

  # --- count_occurrences + frequency sorting ---

  def test_count_occurrences_counts_all_forms
    entries = [{ word: "lupini", lemma: "lupina", level: "B2", pos: "noun",
                 words: ["lupini"] }]
    text = "lupini in lupina in lupino"

    Tell::Hunspell.stub(:supports?, false) do
      @annotator.send(:count_occurrences, text, entries, "sl")
      # Without hunspell: only "lupini" + "lupina" match (2)
      assert_equal 2, entries.first[:frequency]
    end
  end

  def test_count_occurrences_with_hunspell_expansion
    entries = [{ word: "lupini", lemma: "lupina", level: "B2", pos: "noun",
                 words: ["lupini"] }]
    text = "lupini in lupina in lupino"

    Tell::Hunspell.stub(:supports?, true) do
      Tell::Hunspell.stub(:expand, %w[lupin lupina lupine lupini lupino]) do
        @annotator.send(:count_occurrences, text, entries, "sl")
        # With hunspell: "lupini" + "lupina" + "lupino" match (3)
        assert_equal 3, entries.first[:frequency]
      end
    end
  end

  # --- priority sorting ---

  # P9-4 re-pin: "hardest" is a band preset [0.25, 0.40, 0.35], not "C2
  # first" — a single slot goes to the heaviest band, one level above.
  def test_priority_hardest_prefers_the_band_above_the_cutoff
    entries = [
      { word: "easy", lemma: "easy", level: "A2", pos: "adj", translation: "easy", definition: "Not hard." },
      { word: "hard", lemma: "hard", level: "C2", pos: "adj", translation: "hard", definition: "Difficult." },
      { word: "medium", lemma: "medium", level: "B1", pos: "adj", translation: "medium", definition: "In between." }
    ]
    stub_classify(entries) do
      Tell::Espeak.stub(:supports?, false) do
        _marked, vocab = @annotator.annotate("easy hard medium", language: "sl", cutoff: "A2", max: 1,
                                             filters: { priority: "hardest" })
        assert_includes vocab, "**medium**"
        refute_includes vocab, "**easy**"
        refute_includes vocab, "**hard**"
      end
    end
  end

  def test_priority_frequent_keeps_most_common
    entries = [
      { word: "rare", lemma: "rare", level: "C2", pos: "adj", translation: "rare", definition: "Rare." },
      { word: "common", lemma: "common", level: "A2", pos: "adj", translation: "common", definition: "Common." }
    ]
    # "common" appears 5 times, "rare" only once
    text = "common common common common common rare"

    stub_classify(entries) do
      Tell::Hunspell.stub(:supports?, false) do
        _marked, vocab = @annotator.annotate(text, language: "sl", cutoff: "A2", max: 1,
                                             filters: { priority: "frequent" })
        assert_includes vocab, "common", "should keep the more frequent word"
        refute_includes vocab, "**rare**", "should drop the less frequent word"
      end
    end
  end

  def test_priority_balanced_prefers_words_near_cutoff
    entries = [
      { word: "basic", lemma: "basic", level: "A2", pos: "adj", translation: "basic", definition: "Basic." },
      { word: "obscure", lemma: "obscure", level: "C2", pos: "adj", translation: "obscure", definition: "Obscure." },
      { word: "middle", lemma: "middle", level: "B1", pos: "adj", translation: "middle", definition: "Middle." }
    ]
    # All appear once; balanced should prefer A2/B1 (near cutoff A2) over C2
    text = "basic obscure middle"

    stub_classify(entries) do
      Tell::Hunspell.stub(:supports?, false) do
        _marked, vocab = @annotator.annotate(text, language: "sl", cutoff: "A2", max: 2,
                                             filters: { priority: "balanced" })
        assert_includes vocab, "basic"
        assert_includes vocab, "middle"
        refute_includes vocab, "**obscure**"
      end
    end
  end

  def test_priority_defaults_to_balanced
    entries = [
      { word: "basic", lemma: "basic", level: "A2", pos: "adj", translation: "basic", definition: "Basic." },
      { word: "obscure", lemma: "obscure", level: "C2", pos: "adj", translation: "obscure", definition: "Obscure." }
    ]
    text = "basic obscure"

    stub_classify(entries) do
      Tell::Hunspell.stub(:supports?, false) do
        _marked, vocab = @annotator.annotate(text, language: "sl", cutoff: "A2", max: 1)
        # Default is balanced — A2 should win over C2
        assert_includes vocab, "basic"
        refute_includes vocab, "**obscure**"
      end
    end
  end

  def test_max_cap_prefers_more_frequent_words_at_same_level
    entries = [
      { word: "redek", lemma: "redek", level: "B2", pos: "adj", translation: "rare", definition: "Rare." },
      { word: "pogost", lemma: "pogost", level: "B2", pos: "adj", translation: "frequent", definition: "Frequent." }
    ]
    # "pogost" appears 3 times, "redek" only once
    text = "pogost pogost pogost redek"

    stub_classify(entries) do
      Tell::Hunspell.stub(:supports?, false) do
        _marked, vocab = @annotator.annotate(text, language: "sl", cutoff: "B2", max: 1)
        assert_includes vocab, "pogost", "should keep the more frequent word"
        refute_includes vocab, "redek", "should drop the less frequent word"
      end
    end
  end

  # --- mark_words with hunspell expansion ---

  def test_mark_words_bolds_hunspell_expanded_forms
    entries = [{ word: "lupini", lemma: "lupina", level: "B2", pos: "noun",
                 words: ["lupini"] }]
    text = "Na orehovo lupino in lupini."

    Tell::Hunspell.stub(:supports?, true) do
      Tell::Hunspell.stub(:expand, %w[lupin lupina lupine lupini lupino]) do
        result = @annotator.send(:mark_words, text, entries, "sl")
        assert_includes result, "**lupino**"
        assert_includes result, "**lupini**"
        assert_includes entries.first[:words], "lupino"
        refute_includes entries.first[:words], "lupine"
      end
    end
  end

  def test_mark_words_works_without_hunspell
    entries = [{ word: "lupini", lemma: "lupina", level: "B2", pos: "noun",
                 words: ["lupini"] }]
    text = "Na orehovo lupino in lupini."

    Tell::Hunspell.stub(:supports?, false) do
      result = @annotator.send(:mark_words, text, entries, "sl")
      assert_includes result, "**lupini**"
      refute_includes result, "**lupino**"
    end
  end

  def test_mark_words_works_without_language
    entries = [{ word: "lupini", lemma: "lupina", level: "B2", pos: "noun",
                 words: ["lupini"] }]
    text = "Lupina je trdna in lupini."

    result = @annotator.send(:mark_words, text, entries)
    assert_includes result, "**lupini**"
    assert_includes result, "**Lupina**"
  end

  # --- sanitize_script ---

  def test_sanitize_script_replaces_cyrillic_homoglyphs
    entries = [{ word: "ištevanк\u0430", lemma: "ištevan\u043A\u0430",
                 level: "C1", pos: "noun" }]
    result = @annotator.send(:sanitize_script, entries, "Slovenian")
    assert_equal "ištevanka", result.first[:lemma]
    refute result.first[:word].match?(/\p{Cyrillic}/)
  end

  def test_sanitize_script_preserves_cyrillic_for_cyrillic_language
    entries = [{ word: "студентка", lemma: "студентка", level: "B1", pos: "noun" }]
    result = @annotator.send(:sanitize_script, entries, "Russian")
    assert_equal "студентка", result.first[:lemma]
  end

  # P17-5 (Q-115): the pipeline passes the transcription language CODE.
  def test_sanitize_script_preserves_cyrillic_for_cyrillic_language_code
    entries = [{ word: "собака", lemma: "собака", level: "B1", pos: "noun" }]
    result = @annotator.send(:sanitize_script, entries, "ru")
    assert_equal "собака", result.first[:lemma]
    assert_equal "собака", result.first[:word]
  end

  def test_sanitize_script_replaces_cyrillic_homoglyphs_for_latin_language_code
    entries = [{ word: "ištevanка", lemma: "ištevanка", level: "C1", pos: "noun" }]
    result = @annotator.send(:sanitize_script, entries, "sl")
    assert_equal "ištevanka", result.first[:lemma]
  end

  def test_sanitize_script_leaves_clean_latin_unchanged
    entries = [{ word: "ištevanka", lemma: "ištevanka", level: "C1", pos: "noun" }]
    result = @annotator.send(:sanitize_script, entries, "Slovenian")
    assert_equal "ištevanka", result.first[:lemma]
  end

  # --- partition_forms ---

  def test_partition_forms_single_word_lemma_returns_all_as_head
    entry = { word: "razglasil", lemma: "razglasiti", words: ["razglasil"] }
    head, particles = @annotator.send(:partition_forms, entry)
    assert_includes head, "razglasil"
    assert_includes head, "razglasiti"
    assert_empty particles
  end

  def test_partition_forms_multi_word_lemma_separates_particle
    # Claude typically returns only the verb form, not "se" separately
    entry = { word: "izvila", lemma: "izviti se", words: ["izvila"] }
    head, particles = @annotator.send(:partition_forms, entry)
    assert_includes head, "izvila"
    assert_includes head, "izviti se"
    refute_includes head, "se"
    assert_equal ["se"], particles
  end

  def test_partition_forms_multi_word_lemma_with_particle_in_words
    # When Claude returns "se" as a separate entry that gets deduped
    entry = { word: "izvila", lemma: "izviti se", words: ["izvila", "se"] }
    head, particles = @annotator.send(:partition_forms, entry)
    assert_includes head, "izvila"
    assert_includes head, "izviti se"
    assert_equal ["se"], particles
  end

  # --- multi-language build_vocabulary_section ---

  def test_build_vocabulary_section_multi_language_heading
    entries = [
      { word: "abbracciare", lemma: "abbracciare", level: "B1", pos: "verb",
        words: ["abbracciò"],
        translations: { "English" => "to hug", "Russian" => "обнимать" },
        definitions: { "English" => "To hold someone closely.", "Russian" => "Крепко держать кого-либо." } }
    ]
    result = @annotator.send(:build_vocabulary_section, entries, ["English", "Russian"])
    assert_includes result, "## Vocabulary (English, Russian)"
  end

  def test_build_vocabulary_section_multi_language_indented_definitions
    entries = [
      { word: "abbracciò", lemma: "abbracciare", level: "B1", pos: "verb",
        words: ["abbracciò"],
        translations: { "English" => "to hug", "Russian" => "обнимать" },
        definitions: { "English" => "To hold someone closely.", "Russian" => "Крепко держать кого-либо." } }
    ]
    result = @annotator.send(:build_vocabulary_section, entries, ["English", "Russian"])

    # Should NOT have single-line format with —
    refute_includes result, "— to hug"
    # Should have indented definition lines
    assert_includes result, "  - to hug. To hold someone closely."
    assert_includes result, "  - обнимать. Крепко держать кого-либо."
  end

  def test_build_vocabulary_section_multi_language_no_dash_on_header_line
    entries = [
      { word: "gatto", lemma: "gatto", level: "A2", pos: "noun",
        translations: { "English" => "cat", "Russian" => "кот" },
        definitions: { "English" => "A feline.", "Russian" => "Домашнее животное." } }
    ]
    result = @annotator.send(:build_vocabulary_section, entries, ["English", "Russian"])

    # Header line has no — or translation
    header_line = result.lines.find { |l| l.include?("**gatto**") }
    refute_includes header_line, "—"
    refute_includes header_line, "cat"
  end

  def test_build_vocabulary_section_single_language_array_unchanged
    entries = [
      { word: "zavod", lemma: "zavod", level: "B2", pos: "n.",
        translation: "institute", definition: "An organization." }
    ]
    result = @annotator.send(:build_vocabulary_section, entries, ["English"])
    # Single language uses the old single-line format
    assert_includes result, "## Vocabulary"
    refute_includes result, "## Vocabulary ("
    assert_includes result, "— institute. An organization."
  end

  # --- multi-language annotate integration ---

  def test_annotate_multi_language_produces_multi_line_format
    entries = [
      { word: "gatto", lemma: "gatto", level: "A2", pos: "noun" }
    ]
    per_lang = {
      "English" => [{ lemma: "gatto", translation: "cat", definition: "A feline." }],
      "Russian" => [{ lemma: "gatto", translation: "кот", definition: "Домашнее животное." }]
    }
    stub_classify_multi(entries, per_lang) do
      Tell::Espeak.stub(:supports?, false) do
        _marked, vocab = @annotator.annotate("gatto", language: "Italian", cutoff: "A2",
                                             target_languages: ["English", "Russian"])
        assert_includes vocab, "## Vocabulary (English, Russian)"
        assert_includes vocab, "  - cat. A feline."
        assert_includes vocab, "  - кот. Домашнее животное."
      end
    end
  end

  def test_annotate_multi_language_still_marks_words
    entries = [
      { word: "gatto", lemma: "gatto", level: "A2", pos: "noun" }
    ]
    per_lang = {
      "English" => [{ lemma: "gatto", translation: "cat", definition: "A feline." }],
      "Russian" => [{ lemma: "gatto", translation: "кот", definition: "Домашнее животное." }]
    }
    stub_classify_multi(entries, per_lang) do
      Tell::Espeak.stub(:supports?, false) do
        marked, _vocab = @annotator.annotate("Il gatto dorme.", language: "Italian", cutoff: "A2",
                                              target_languages: ["English", "Russian"])
        assert_includes marked, "**gatto**"
      end
    end
  end

  def test_annotate_single_target_language_backward_compat
    # When target_languages is a single-element array, output is identical to target_language: string
    entries = [
      { word: "zavod", lemma: "zavod", level: "B2", pos: "n.", translation: "institute", definition: "An org." }
    ]
    stub_classify(entries) do
      Tell::Espeak.stub(:supports?, false) do
        _marked, vocab = @annotator.annotate("zavod", language: "sl", cutoff: "B1",
                                             target_languages: ["English"])
        assert_includes vocab, "## Vocabulary"
        refute_includes vocab, "## Vocabulary ("
        assert_includes vocab, "— institute"
      end
    end
  end

  # --- cognate filter with multi-language translations hash ---

  def test_cognate_in_language_checks_translations_hash
    entry = { lemma: "telefon",
              translations: { "English" => "telephone", "Russian" => "телефон" },
              similar_translations: {} }
    # "English" is a target language, translation is a cognate
    assert @annotator.send(:cognate_in_language?, entry, "English", "English")
  end

  def test_cognate_in_language_checks_translations_hash_non_target
    entry = { lemma: "telefon",
              translations: { "English" => "telephone", "Russian" => "телефон" },
              similar_translations: {} }
    # "Russian" is a target language, translation is a cognate (телефон → telefon)
    assert @annotator.send(:cognate_in_language?, entry, "Russian", "English")
  end

  # --- mark_words with reflexive particles ---

  def test_mark_words_does_not_bold_particle_in_different_phrase
    entries = [{ word: "izvila", lemma: "izviti se", level: "C1", pos: "verb",
                 words: ["izvila"] }]
    text = "Ana se je smejala. Vrvica se je izvila."

    Tell::Hunspell.stub(:supports?, false) do
      result = @annotator.send(:mark_words, text, entries, "sl")
      # "se" in first sentence (no vocab verb) should NOT be bolded
      assert_includes result, "Ana se je smejala."
      # "se" in second sentence near "izvila" should be bolded
      assert_includes result, "**se**"
      assert_includes result, "**izvila**"
    end
  end

  def test_mark_words_bolds_particle_in_same_phrase
    entries = [{ word: "izvila", lemma: "izviti se", level: "C1", pos: "verb",
                 words: ["izvila"] }]
    text = "Vrvica se je izvila iz škatle."

    Tell::Hunspell.stub(:supports?, false) do
      result = @annotator.send(:mark_words, text, entries, "sl")
      assert_includes result, "**se**"
      assert_includes result, "**izvila**"
    end
  end

  def test_mark_words_bolds_one_particle_per_verb_per_phrase
    entries = [{ word: "izvila", lemma: "izviti se", level: "C1", pos: "verb",
                 words: ["izvila"] }]
    # Two "se" in same phrase but only one vocab verb
    text = "Vrvica se je izvila in se ovila."

    Tell::Hunspell.stub(:supports?, false) do
      result = @annotator.send(:mark_words, text, entries, "sl")
      assert_equal 1, result.scan("**se**").length, "should bold only one 'se' per phrase"
      assert_includes result, "**izvila**"
    end
  end

  def test_mark_words_comma_separates_phrases
    entries = [{ word: "izvila", lemma: "izviti se", level: "C1", pos: "verb",
                 words: ["izvila"] }]
    text = "Ana se je smejala, vrvica se je izvila"

    Tell::Hunspell.stub(:supports?, false) do
      result = @annotator.send(:mark_words, text, entries, "sl")
      # First "se" is in a different phrase (before comma)
      assert_match(/Ana se je smejala,/, result)
      # Second "se" is in same phrase as "izvila"
      assert_includes result, "**se**"
      assert_includes result, "**izvila**"
      assert_equal 1, result.scan("**se**").length
    end
  end

  def test_mark_words_single_word_lemma_unchanged_with_particles
    # Regression: single-word lemmas must still bold all occurrences
    entries = [{ word: "razglasil", lemma: "razglasiti", level: "C1", pos: "verb",
                 words: ["razglasil"] }]
    result = @annotator.send(:mark_words, "On je razglasil. Potem razglasil.", entries)
    assert_equal 2, result.scan("**razglasil**").length
  end

  # --- count_occurrences with particles ---

  def test_count_occurrences_excludes_particle_from_frequency
    entries = [{ word: "izvila", lemma: "izviti se", level: "C1", pos: "verb",
                 words: ["izvila"] }]
    text = "Ana se je smejala. Potem se je smejala. Vrvica se je izvila."

    Tell::Hunspell.stub(:supports?, false) do
      @annotator.send(:count_occurrences, text, entries, "sl")
      # Only "izvila" counted (1), NOT "se" (3)
      assert_equal 1, entries.first[:frequency]
    end
  end

  # --- build_vocabulary_section with particles ---

  def test_build_vocabulary_section_excludes_particle_from_forms
    entries = [{ word: "izvila", lemma: "izviti se", level: "C1", pos: "verb",
                 words: ["izvila", "se"], translation: "to twist", definition: "To wind." }]
    result = @annotator.send(:build_vocabulary_section, entries)
    assert_includes result, "*izvila*"
    refute_includes result, "*se*"
    refute_includes result, "izvila, se"
  end

  def test_build_vocabulary_section_excludes_particle_without_se_in_words
    # Realistic case: Claude didn't return "se" as a word, it's only in the lemma
    entries = [{ word: "izvila", lemma: "izviti se", level: "C1", pos: "verb",
                 words: ["izvila"], translation: "to twist", definition: "To wind." }]
    result = @annotator.send(:build_vocabulary_section, entries)
    assert_includes result, "*izvila*"
    assert_includes result, "**izviti se**"
  end

  # --- annotate integration with reflexive verb ---
  #
  # Claude's classification of reflexive verbs is non-deterministic:
  # sometimes it returns "se" as a separate word form, sometimes it doesn't.
  # The output must be identical regardless. These tests run the SAME assertions
  # against both variants to guard against regressions from Claude behavior changes.

  REFLEXIVE_TEXT = "Danes se je Ana odločila. Potem se je vrvica izvila iz škatle."

  def assert_reflexive_marking(marked, vocab)
    # "izvila" bolded
    assert_includes marked, "**izvila**"
    # "se" near "izvila" (second sentence) bolded
    assert_includes marked, "**se** je vrvica **izvila**"
    # "se" in first sentence NOT bolded (no vocab verb there)
    assert_includes marked, "Danes se je Ana"
    # Vocab section shows "izvila" form, not "se"
    assert_includes vocab, "*izvila*"
    refute_match(/\bse\b/, vocab.split("## Vocabulary").last.to_s.gsub(/\*\*.*?\*\*/, ""))
  end

  def test_annotate_reflexive_verb_claude_returns_se_as_word_form
    # Claude returns two entries: verb form + particle separately
    entries = [
      { word: "izvila", lemma: "izviti se", level: "C1", pos: "verb",
        translation: "to twist", definition: "To wind around." },
      { word: "se", lemma: "izviti se", level: "C1", pos: "verb",
        translation: "to twist", definition: "To wind around." }
    ]

    stub_classify(entries) do
      Tell::Espeak.stub(:supports?, false) do
        Tell::Hunspell.stub(:supports?, false) do
          marked, vocab = @annotator.annotate(REFLEXIVE_TEXT, language: "sl", cutoff: "B1")
          assert_reflexive_marking(marked, vocab)
        end
      end
    end
  end

  def test_annotate_reflexive_verb_claude_omits_se_from_word_forms
    # Claude returns only the verb form, no separate "se" entry
    entries = [
      { word: "izvila", lemma: "izviti se", level: "C1", pos: "verb",
        translation: "to twist", definition: "To wind around." }
    ]

    stub_classify(entries) do
      Tell::Espeak.stub(:supports?, false) do
        Tell::Hunspell.stub(:supports?, false) do
          marked, vocab = @annotator.annotate(REFLEXIVE_TEXT, language: "sl", cutoff: "B1")
          assert_reflexive_marking(marked, vocab)
        end
      end
    end
  end

  def test_annotate_reflexive_verb_with_hunspell_returning_se
    # Claude returns only verb form, but hunspell expands "izviti se" → ["se"]
    entries = [
      { word: "izvila", lemma: "izviti se", level: "C1", pos: "verb",
        translation: "to twist", definition: "To wind around." }
    ]

    stub_classify(entries) do
      Tell::Espeak.stub(:supports?, false) do
        Tell::Hunspell.stub(:supports?, true) do
          Tell::Hunspell.stub(:expand, ["se"]) do
            marked, vocab = @annotator.annotate(REFLEXIVE_TEXT, language: "sl", cutoff: "B1")
            assert_reflexive_marking(marked, vocab)
          end
        end
      end
    end
  end

  def test_annotate_multiple_reflexive_verbs_independent_particles
    # Two reflexive verbs — each "se" should only be bolded near its own verb
    entries = [
      { word: "izvila", lemma: "izviti se", level: "C1", pos: "verb",
        translation: "to twist", definition: "To twist." },
      { word: "oglasila", lemma: "oglasiti se", level: "B2", pos: "verb",
        translation: "to speak up", definition: "To speak up." }
    ]
    text = "Ana se je smejala. Vrvica se je izvila. Nato se je oglasila Ana."

    stub_classify(entries) do
      Tell::Espeak.stub(:supports?, false) do
        Tell::Hunspell.stub(:supports?, false) do
          marked, _vocab = @annotator.annotate(text, language: "sl", cutoff: "B1")
          # First "se" (smejala) — NOT bolded
          assert_includes marked, "Ana se je smejala."
          # Second "se" (izvila) — bolded
          assert_includes marked, "**se** je **izvila**"
          # Third "se" (oglasila) — bolded
          assert_includes marked, "**se** je **oglasila**"
          assert_equal 2, marked.scan("**se**").length
        end
      end
    end
  end

  # A 401/400 never heals on a retry: one call, the SDK class intact for
  # the caller that logs class + message (P16-3).
  def test_classify_single_authentication_error_not_retried_class_kept
    calls = fail_client(@annotator, anthropic_auth_error)

    assert_raises(Anthropic::Errors::AuthenticationError) do
      @annotator.send(:classify_single, "Ana je doma.", "Slovenian", "B1")
    end
    assert_equal 1, calls.call
  end

  def test_call_enrich_api_authentication_error_not_retried_class_kept
    calls = fail_client(@annotator, anthropic_auth_error)

    assert_raises(Anthropic::Errors::AuthenticationError) do
      @annotator.send(:call_enrich_api, [{lemma: "dom"}], language: "Slovenian",
        target_language: "English", filters: {})
    end
    assert_equal 1, calls.call
  end

  def test_classify_single_overloaded_given_up_keeps_class
    error = Anthropic::Errors::InternalServerError.new(url: URI("https://api.anthropic.com/v1/messages"),
      status: 529, headers: {}, body: nil, request: nil, response: nil, message: "overloaded")
    calls = fail_client(@annotator, error)

    assert_raises(Anthropic::Errors::InternalServerError) do
      @annotator.send(:classify_single, "Ana je doma.", "Slovenian", "B1")
    end
    assert_equal 4, calls.call
  end

  # --- P33-2: malformed classify answers, include words, stress marks, form case ---

  def test_classify_malformed_second_object_keeps_first_entry_and_warns
    raw = %([{"word":"razglasil","lemma":"razglasiti","level":"C1","pos":"verb"},\n) +
      %({word: "zavod", "lemma":"zavod","level":"B2","pos":"noun"},\n) +
      %({"word":"oddaja","lemma":"oddaja","level":"B2","pos":"noun"}])
    annotator, warnings, _requests = scripted_annotator { |_system, _content| raw }

    entries = annotator.send(:classify_single, "On je razglasil novico.", "sl", "B1")

    assert_equal ["razglasiti"], entries.map { it[:lemma] }
    assert_equal 1, warnings.size, warnings.inspect
    assert_match(/Classification response malformed/, warnings.first)
    assert_match(/kept 1, lost about 2/, warnings.first)
  end

  def test_classify_answer_opening_with_wait_prose_keeps_entries
    raw = "Wait, the level of one word [B1] needs a second look.\n\n" +
      %([{"word":"razglasil","lemma":"razglasiti","level":"C1","pos":"verb"},) +
      %({"word":"zavod","lemma":"zavod","level":"B2","pos":"noun"}])
    annotator, warnings, _requests = scripted_annotator { |_system, _content| raw }

    entries = annotator.send(:classify_single, "On je razglasil zavod.", "sl", "B1")

    assert_equal %w[razglasiti zavod], entries.map { it[:lemma] }
    assert_equal 1, warnings.size, warnings.inspect
    assert_match(/kept 2, lost about 0/, warnings.first)
  end

  def test_classify_answer_with_trailing_wait_prose_keeps_entries
    raw = %([{"word":"razglasil","lemma":"razglasiti","level":"C1","pos":"verb"},) +
      %({"word":"zavod","lemma":"zavod","level":"B2","pos":"noun"}]\n\n) +
      "Wait—I listed [zavod] at B2; it may be B1."
    annotator, warnings, _requests = scripted_annotator { |_system, _content| raw }

    entries = annotator.send(:classify_single, "On je razglasil zavod.", "sl", "B1")

    assert_equal %w[razglasiti zavod], entries.map { it[:lemma] }
    assert_equal 1, warnings.size, warnings.inspect
  end

  def test_classify_words_malformed_chunk_keeps_the_other_chunk
    good = ->(lemma) { %([{"word":"#{lemma}","lemma":"#{lemma}","level":"C1","pos":"noun"}]) }
    annotator, warnings, _requests = scripted_annotator do |_system, content|
      content.include?("PRVI") ? %([{"word":"prvi","lemma":"prvi","level":"C1","pos":"noun"},{bad}]) : good.call("drugi")
    end

    entries = annotator.send(:classify_words, two_chunk_text, "sl", "B1")

    assert_equal %w[drugi prvi], entries.map { it[:lemma] }.sort
    assert_equal 1, warnings.size, warnings.inspect
  end

  def test_include_word_below_cutoff_is_listed
    classify = %([{"word":"miza","lemma":"miza","level":"A1","pos":"noun"},) +
      %({"word":"razglasil","lemma":"razglasiti","level":"C1","pos":"verb"}])
    enrich = %([{"lemma":"miza","translation":"table","definition":"A piece of furniture."},) +
      %({"lemma":"razglasiti","translation":"to announce","definition":"To declare."}])
    annotator, _warnings, requests = scripted_annotator do |system, _content|
      system.include?("identify all unique words") ? classify : enrich
    end

    _marked, vocab = Tell::Hunspell.stub(:supports?, false) do
      Tell::Espeak.stub(:supports?, false) do
        annotator.annotate("Na mizi. On je razglasil novico.", language: "sl", cutoff: "B1",
          include_words: Set.new(["miza"]))
      end
    end

    assert_match(/^- \*\*miza\*\* \(A1 noun\)/, vocab)
    assert_match(/miza/, requests.first[:system], "the classify prompt names the include word")
  end

  def test_classify_accented_slovenian_lemma_is_stored_plain
    entries = [
      { word: "nezoran", lemma: "nezorán", level: "C1", pos: "adj" },
      { word: "odmeval", lemma: "odmeváti", level: "C1", pos: "verb" },
      { word: "ȃvto", lemma: "ȃvto", level: "B2", pos: "noun" },
      { word: "čûšžćđ", lemma: "čûšžćđ", level: "B2", pos: "noun" },
      # SSKJ close-mid ẹ/ọ (dot below) and a tilde.
      { word: "lep", lemma: "lẹ́p", level: "A1", pos: "adj" },
      { word: "mož", lemma: "mọ̑ž", level: "A1", pos: "noun" },
      { word: "roka", lemma: "rõka", level: "A1", pos: "noun" }
    ]

    result = @annotator.send(:sanitize_script, entries, "sl")

    assert_equal %w[nezoran odmevati avto čušžćđ lep mož roka], result.map { it[:lemma] }
  end

  def test_classify_accented_croatian_lemma_by_name_is_stored_plain
    entries = [{ word: "kuća", lemma: "kȕća", level: "B2", pos: "noun" }]

    result = @annotator.send(:sanitize_script, entries, "Croatian")

    assert_equal ["kuća"], result.map { it[:lemma] }
  end

  def test_classify_accented_lemma_of_other_language_is_kept
    es = @annotator.send(:sanitize_script, [{ word: "canción", lemma: "canción", level: "B2", pos: "noun" }], "es")
    pl = @annotator.send(:sanitize_script, [{ word: "ołówek", lemma: "ołówek", level: "B2", pos: "noun" }], "pl")
    it_entries = @annotator.send(:sanitize_script, [{ word: "caffè", lemma: "caffè", level: "B2", pos: "noun" }], "it")

    assert_equal "canción", es.first[:lemma]
    assert_equal "ołówek", pl.first[:lemma]
    assert_equal "caffè", it_entries.first[:lemma]
  end

  def test_forms_line_lowercases_form_when_lemma_is_lowercase
    entries = [{ word: "Mišice", lemma: "mišica", level: "B2", pos: "noun", words: ["Mišice", "mišic"],
                 translation: "muscle", definition: "A body tissue." }]

    section = @annotator.send(:build_vocabulary_section, entries)

    assert_includes section, "- **mišica** (B2 noun) *mišice, mišic* — muscle. A body tissue."
  end

  def test_forms_line_keeps_case_when_lemma_is_capitalised
    entries = [{ word: "Häuser", lemma: "Haus", level: "A2", pos: "noun", words: ["Häuser"],
                 translation: "house", definition: "A building." }]

    section = @annotator.send(:build_vocabulary_section, entries)

    assert_includes section, "- **Haus** (A2 noun) *Häuser* — house. A building."
  end

  def test_forms_line_drops_a_form_equal_to_the_lemma_after_lowercasing
    entries = [{ word: "Mišica", lemma: "mišica", level: "B2", pos: "noun", words: ["Mišica"],
                 translation: "muscle", definition: "A body tissue." }]

    section = @annotator.send(:build_vocabulary_section, entries)

    assert_includes section, "- **mišica** (B2 noun) — muscle. A body tissue."
  end

  # --- P33-3: glosses asked for with the story's sentence ---

  def test_enrich_prompt_carries_first_occurrence_sentence_per_lemma
    classify = %([{"word":"jedmi","lemma":"jed","level":"B2","pos":"noun"},) +
      %({"word":"razglasil","lemma":"razglasiti","level":"C1","pos":"verb"}])
    enrich = %([{"lemma":"jed","translation":"food, dish","definition":"Something eaten."},) +
      %({"lemma":"razglasiti","translation":"to announce","definition":"To declare."}])
    annotator, _warnings, requests = scripted_annotator do |system, _content|
      system.include?("identify all unique words") ? classify : enrich
    end
    text = "Pes je lajal.\n\nPotem je razglasil novico! Dali so mu za večerjo z jedmi polno skledo. Nato je spal."

    _marked, vocab = Tell::Hunspell.stub(:supports?, false) do
      Tell::Espeak.stub(:supports?, false) do
        annotator.annotate(text, language: "sl", cutoff: "B1")
      end
    end

    enrich_request = requests.last
    assert_equal ["razglasiti — Potem je razglasil novico!", "jed — Dali so mu za večerjo z jedmi polno skledo."].sort,
      enrich_request[:content].lines.map(&:chomp).sort
    assert_match(/sense .*used in (that|its) sentence/i, enrich_request[:system])
    assert_includes vocab, "- **jed** (B2 noun) *jedmi* — food, dish. Something eaten."
    assert_includes vocab, "- **razglasiti** (C1 verb) *razglasil* — to announce. To declare."
  end

  def test_enrich_lemma_without_a_found_sentence_is_sent_bare
    annotator, _warnings, requests = scripted_annotator do |_system, _content|
      %([{"lemma":"zavod","translation":"institute","definition":"An organization."}])
    end
    entries = [{ word: "zavod", lemma: "zavod", level: "B2", pos: "noun", words: ["zavod"] }]

    annotator.send(:enrich_entries, entries, language: "sl", target_language: "English", filters: {})

    assert_equal "zavod", requests.last[:content]
    assert_equal "institute", entries.first[:translation]
  end

  def test_sentence_context_does_not_leak_into_entries
    classify = %([{"word":"jedmi","lemma":"jed","level":"B2","pos":"noun"}])
    enrich = %([{"lemma":"jed","translation":"food","definition":"Something eaten."}])
    annotator, _warnings, _requests = scripted_annotator do |system, _content|
      system.include?("identify all unique words") ? classify : enrich
    end
    stored = []
    cache_obj = Object.new
    cache_obj.define_singleton_method(:fetch) { |*_a, **_k| nil }
    cache_obj.define_singleton_method(:store) { |lemma, **kw| stored << [lemma, kw] }
    cache_obj.define_singleton_method(:save) { nil }

    Tell::Hunspell.stub(:supports?, false) do
      Tell::Espeak.stub(:supports?, false) do
        annotator.annotate("Dali so mu jedmi.", language: "sl", cutoff: "B1", cache: cache_obj, episode: "e1")
      end
    end

    assert_equal 1, stored.size
    refute stored.first[1].values.any? { it.to_s.include?("Dali so mu") }, stored.inspect
  end

  # --- review fixes on P33-2 / P33-3 / P33-4 ---

  def test_include_word_listed_as_another_entrys_form_keeps_its_own_entry
    classify = %([{"word":"señor","lemma":"señor","level":"B1","pos":"noun"},) +
      %({"word":"señora","lemma":"señor","level":"B1","pos":"noun"},) +
      %({"word":"señora","lemma":"señora","level":"B1","pos":"noun"}])
    enrich = %([{"lemma":"señora","translation":"lady","definition":"A woman."},) +
      %({"lemma":"señor","translation":"sir","definition":"A man."}])
    annotator, _warnings, _requests = scripted_annotator do |system, _content|
      system.include?("identify all unique words") ? classify : enrich
    end

    _marked, vocab = Tell::Hunspell.stub(:supports?, false) do
      Tell::Espeak.stub(:supports?, false) do
        annotator.annotate("El señor y la señora.", language: "es", cutoff: "B1", max: 1,
          include_words: Set.new(["señora"]))
      end
    end

    assert_match(/^- \*\*señora\*\* \(B1 noun\)/, vocab)
  end

  def test_dedup_by_lemma_keeps_both_lemmas_that_list_each_other
    entries = [
      { word: "šal", lemma: "šal", level: "B2", pos: "noun" },
      { word: "šala", lemma: "šal", level: "B2", pos: "noun" },
      { word: "šala", lemma: "šala", level: "B2", pos: "noun" },
      { word: "šal", lemma: "šala", level: "B2", pos: "noun" }
    ]
    result = @annotator.send(:dedup_by_lemma, entries)

    assert_equal %w[šal šala], result.map { it[:lemma] }
  end

  # The outcome must not depend on the order the classifier listed the
  # entries in, and a pair that list each other stays out of every merge.
  def test_dedup_by_lemma_gives_one_outcome_for_every_entry_order
    homographs = [
      { word: "šal", lemma: "šal", level: "B2", pos: "noun" },
      { word: "šala", lemma: "šal", level: "B2", pos: "noun" },
      { word: "šala", lemma: "šala", level: "B2", pos: "noun" },
      { word: "šal", lemma: "šala", level: "B2", pos: "noun" },
      { word: "ruta", lemma: "ruta", level: "B2", pos: "noun" },
      { word: "šal", lemma: "ruta", level: "B2", pos: "noun" }
    ]
    cycle = %w[a b c].each_cons(2).to_a.push(%w[c a]).flat_map do |lemma, form|
      [{ word: lemma, lemma: lemma, level: "B1", pos: "noun" }, { word: form, lemma: lemma, level: "B1", pos: "noun" }]
    end
    chain = [
      { word: "mucek", lemma: "mucek", level: "B1", pos: "noun" },
      { word: "muc", lemma: "muc", level: "B1", pos: "noun" },
      { word: "mucek", lemma: "muc", level: "B1", pos: "noun" },
      { word: "mačka", lemma: "mačka", level: "A1", pos: "noun" },
      { word: "muc", lemma: "mačka", level: "A1", pos: "noun" }
    ]

    row = ->(word, lemma, pos = "noun") { { word: word, lemma: lemma, level: "B1", pos: pos } }
    # x is a form of y, y a form of the prefixed "niex": x must not reach it.
    prefixed = [row["x", "x"], row["y", "y"], row["x", "y"], row["niex", "niex"], row["y", "niex"]]
    # a noun, an entry without a part of speech, an adjective.
    bridge = [row["a", "a"], row["b", "b", nil], row["a", "b", nil], row["c", "c", "adjective"], row["b", "c", "adjective"]]
    two_hosts = [row["x", "x"], row["p", "p"], row["x", "p"], row["q", "q"], row["x", "q"]]

    {
      homographs => %w[ruta šal šala], cycle => %w[a b c], chain => %w[mačka mucek],
      prefixed => %w[niex x], bridge => %w[a c], two_hosts => %w[p q x]
    }.each do |entries, expected|
      outcomes = entries.each_slice(1).to_a.permutation.first(720).map do |order|
        @annotator.send(:dedup_by_lemma, order.flatten.map(&:dup)).map { it[:lemma] }.sort
      end.uniq

      assert_equal [expected], outcomes
    end
  end

  def test_dedup_by_lemma_does_not_merge_verbs
    entries = [
      { word: "wychodzić", lemma: "wychodzić", level: "B1", pos: "verb" },
      { word: "wyszedł", lemma: "wyjść", level: "A2", pos: "verb" },
      { word: "wychodzić", lemma: "wyjść", level: "A2", pos: "verb" }
    ]
    result = @annotator.send(:dedup_by_lemma, entries)

    assert_equal %w[wychodzić wyjść], result.map { it[:lemma] }
  end

  def test_dedup_by_lemma_keeps_a_lemma_a_hyphenated_compound_starts_with
    entries = [
      { word: "črn", lemma: "črn", level: "A2", pos: "adj" },
      { word: "črno-modrikast", lemma: "črno-modrikast", level: "C1", pos: "adj" },
      { word: "črn", lemma: "črno-modrikast", level: "C1", pos: "adj" }
    ]
    result = @annotator.send(:dedup_by_lemma, entries)

    assert_equal %w[črn črno-modrikast], result.map { it[:lemma] }
  end

  def test_annotate_classify_answer_with_nothing_salvaged_raises
    annotator, _warnings, _requests = scripted_annotator { |_system, _content| "[{bad}]" }

    Tell::Hunspell.stub(:supports?, false) do
      assert_raises(JSON::ParserError) do
        annotator.annotate("On je razglasil novico.", language: "sl", cutoff: "B1")
      end
    end
  end

  def test_classify_words_chunk_with_nothing_salvaged_is_a_warning_beside_a_good_chunk
    annotator, warnings, _requests = scripted_annotator do |_system, content|
      content.include?("PRVI") ? "[{bad}]" : %([{"word":"drugi","lemma":"drugi","level":"C1","pos":"noun"}])
    end

    entries = annotator.send(:classify_words, two_chunk_text, "sl", "B1")

    assert_equal ["drugi"], entries.map { it[:lemma] }
    assert_equal 1, warnings.size, warnings.inspect
    assert_match(/chunk 1 of 2/, warnings.first)
  end

  # A failed chunk beside a parsed empty one leaves half the text
  # unclassified: a failure, not an empty result.
  def test_classify_words_refused_chunk_beside_an_empty_chunk_returns_nil
    annotator, _warnings, _calls = refusal_annotator_with_raw do |text, _model|
      text.include?("PRVI") ? :refuse : "[]"
    end

    assert_nil annotator.send(:classify_words, two_chunk_text, "sl", "B1")
  end

  def test_classify_words_parse_error_chunk_beside_an_empty_chunk_raises
    annotator, _warnings, _requests = scripted_annotator do |_system, content|
      content.include?("PRVI") ? "[{bad}]" : "[]"
    end

    assert_raises(JSON::ParserError) do
      annotator.send(:classify_words, two_chunk_text, "sl", "B1")
    end
  end

  def test_classify_words_failed_chunk_beside_entries_returns_the_entries_with_a_warning
    annotator, warnings, _requests = scripted_annotator do |_system, content|
      content.include?("PRVI") ? "[{bad}]" : %([{"word":"zavod","lemma":"zavod","level":"C1","pos":"noun"}])
    end

    result = annotator.send(:classify_words, two_chunk_text, "sl", "B1")

    assert_equal ["zavod"], result.map { it[:lemma] }
    assert_equal 1, warnings.size, warnings.inspect
    assert_match(/chunk 1 of 2/, warnings.first)
  end

  def test_classify_words_empty_chunk_beside_empty_chunk_returns_an_empty_array
    annotator, warnings, _requests = scripted_annotator do |_system, content|
      content.include?("PRVI") ? "[]" : "  []  "
    end

    assert_equal [], annotator.send(:classify_words, two_chunk_text, "sl", "B1")
    assert_empty warnings
  end

  # A non-empty array in which no entry has a valid shape is a broken
  # answer; well-formed entries all filtered out are a real empty result.
  def test_classify_single_non_empty_array_with_no_well_formed_entry_returns_nil
    [
      '[{"word":"miza","lemma":"miza","pos":"noun"}]',
      '[{"word":"miza","lemma":"miza","level":"b2","pos":"noun"}]',
      '[{"word":"miza","lemma":"miza","level":"X9","pos":"noun"}]',
      '["miza", "zavod"]'
    ].each do |answer|
      annotator, _warnings, _requests = scripted_annotator { |_system, _content| answer }

      assert_nil annotator.send(:classify_words, "Miza.", "sl", "B1"), answer
    end
  end

  def test_classify_single_well_formed_entries_all_below_cutoff_return_an_empty_array
    annotator, _warnings, _requests = scripted_annotator do |_system, _content|
      '[{"word":"miza","lemma":"miza","level":"A1","pos":"noun"}, "stray"]'
    end

    assert_equal [], annotator.send(:classify_words, "Miza.", "sl", "B1")
  end

  def test_classify_single_empty_array_returns_an_empty_array
    annotator, _warnings, _requests = scripted_annotator { |_system, _content| "[]" }

    assert_equal [], annotator.send(:classify_words, "Miza.", "sl", "B1")
  end

  def test_classify_words_every_chunk_without_an_array_returns_nil
    annotator, _warnings, _requests = scripted_annotator { |_system, _content| "No list." }

    assert_nil annotator.send(:classify_words, two_chunk_text, "sl", "B1")
  end

  def test_classify_words_every_chunk_parsed_empty_returns_an_empty_array
    annotator, _warnings, _requests = scripted_annotator { |_system, _content| "[]" }

    assert_equal [], annotator.send(:classify_words, two_chunk_text, "sl", "B1")
  end

  def test_classify_words_every_chunk_with_nothing_salvaged_raises
    annotator, _warnings, _requests = scripted_annotator { |_system, _content| "[{bad}]" }

    assert_raises(JSON::ParserError) do
      annotator.send(:classify_words, two_chunk_text, "sl", "B1")
    end
  end

  def test_enrichment_answer_with_nothing_salvaged_is_a_warning
    annotator, warnings, _requests = scripted_annotator { |_system, _content| "[{bad}]" }
    entries = [{ word: "zavod", lemma: "zavod", level: "B2", pos: "noun", words: ["zavod"] }]

    result = annotator.send(:call_enrich_api, entries, language: "sl", target_language: "English", filters: {})

    assert_equal [], result
    assert_equal 1, warnings.size, warnings.inspect
  end

  def test_malformed_answer_lost_count_ignores_nested_objects_and_string_braces
    good = ->(i) { %({"lemma":"w#{i}","translation":"t#{i}","definition":"a {brace} #{i}","similar_translations":{"Russian":"r#{i}"}}) }
    objects = [good.call(1), good.call(2), %({лемма: "w3", "translation":"t3"}), good.call(4), good.call(5)]
    annotator, warnings, _requests = scripted_annotator { |_system, _content| "[\n#{objects.join(",\n")}\n]" }
    entries = (1..5).map { |i| { lemma: "w#{i}" } }

    result = annotator.send(:call_enrich_api, entries, language: "sl", target_language: "English", filters: {})

    assert_equal %w[w1 w2], result.map { it[:lemma] }
    assert_equal 1, warnings.size, warnings.inspect
    assert_match(/kept 2, lost about 3\z/, warnings.first)
  end

  def test_first_sentence_long_sentence_keeps_a_late_occurrence
    text = "Uvod. " + ("beseda " * 100) + "je razglasil novico in " + ("potem " * 20) + "konec."
    entry = { word: "razglasil", lemma: "razglasiti", words: ["razglasil"] }

    sentence = @annotator.send(:first_sentence, entry, text)

    assert_includes sentence, "razglasil"
    assert_operator sentence.length, :<=, 300
    assert_match(/\A\p{L}/, sentence)
    assert_match(/\p{L}\.?\z/, sentence)
  end

  def test_first_sentence_strips_a_leading_closing_quote
    entry = { word: "razglasil", lemma: "razglasiti", words: ["razglasil"] }

    curly = @annotator.send(:first_sentence, entry, "„Pridi!” je rekel in razglasil novico.")
    straight = @annotator.send(:first_sentence, entry, %(Rekel je "Pridi!" in razglasil novico.))

    assert_equal "je rekel in razglasil novico.", curly
    assert_equal "in razglasil novico.", straight
  end

  def test_first_sentence_keeps_an_opening_quote
    entry = { word: "razglasil", lemma: "razglasiti", words: ["razglasil"] }

    sentence = @annotator.send(:first_sentence, entry, "Rekel je. »Pridi,« je razglasil.")

    assert_equal "»Pridi,« je razglasil.", sentence
  end

  def test_enrich_answer_echoing_the_sentence_in_the_lemma_still_glosses
    annotator, _warnings, _requests = scripted_annotator do |_system, _content|
      %([{"lemma":"šal — Nosila je šal.","translation":"scarf","definition":"A piece of cloth."}])
    end
    entries = [{ word: "šal", lemma: "šal", level: "B2", pos: "noun", words: ["šal"], _sentence: "Nosila je šal." }]

    annotator.send(:enrich_entries, entries, language: "sl", target_language: "English", filters: {})

    assert_equal "scarf", entries.first[:translation]
  end

  def test_classify_prompt_keeps_include_words_even_as_proper_nouns
    annotator, _warnings, requests = scripted_annotator do |_system, _content|
      %([{"word":"razglasil","lemma":"razglasiti","level":"C1","pos":"verb"}])
    end

    Tell::Hunspell.stub(:supports?, false) do
      annotator.annotate("Na mizi. On je razglasil novico.", language: "sl", cutoff: "B1",
        include_words: Set.new(["miza"]))
    end

    system = requests.first[:system]
    assert_match(/even if they are proper nouns: miza\./, system)
    refute_match(/unless they are proper nouns: miza/, system)
  end

  private

  # Fake client: the block maps (system prompt, user content) to the
  # answer text. Returns [annotator, warnings, requests].
  def scripted_annotator(&reply)
    usage = Struct.new(:input_tokens, :output_tokens, :cache_creation_input_tokens, :cache_read_input_tokens).new(1, 1, 0, 0)
    message = Struct.new(:content, :stop_reason, :model, :usage)
    requests = []
    lock = Mutex.new
    fake_messages = Object.new
    fake_messages.define_singleton_method(:create) do |model:, system:, messages:, **|
      content = messages.first[:content]
      lock.synchronize { requests << { system: system, content: content } }
      message.new([Struct.new(:type, :text).new("text", reply.call(system, content))], "end_turn", model, usage)
    end
    warnings = []
    logger = Object.new
    logger.define_singleton_method(:log) { |_m| nil }
    logger.define_singleton_method(:warning) { |m| warnings << m }
    annotator = VocabularyAnnotator.new("test-key", model: "claude-sonnet-4-6", logger: logger)
    annotator.instance_variable_set(:@client, Struct.new(:messages).new(fake_messages))
    [annotator, warnings, requests]
  end

  # Fake classifier: the block maps (user text, model) to :refuse or a lemma.
  def refusal_annotator(&reply)
    usage = Struct.new(:input_tokens, :output_tokens, :cache_creation_input_tokens, :cache_read_input_tokens).new(1, 1, 0, 0)
    message = Struct.new(:content, :stop_reason, :model, :usage)
    calls = []
    lock = Mutex.new
    fake_messages = Object.new
    fake_messages.define_singleton_method(:create) do |model:, messages:, **|
      text = messages.first[:content]
      lock.synchronize { calls << [text, model] }
      answer = reply.call(text, model)
      next message.new([], "refusal", model, usage) if answer == :refuse

      json = JSON.generate([{word: answer, lemma: answer, level: "C1", pos: "noun"}])
      message.new([Struct.new(:type, :text).new("text", json)], "end_turn", model, usage)
    end
    warnings = []
    logger = Object.new
    logger.define_singleton_method(:log) { |_m| nil }
    logger.define_singleton_method(:warning) { |m| warnings << m }
    annotator = VocabularyAnnotator.new("test-key", model: "claude-sonnet-4-6", logger: logger)
    annotator.instance_variable_set(:@client, Struct.new(:messages).new(fake_messages))
    [annotator, warnings, calls]
  end

  # Fake classifier: the block maps (user text, model) to :refuse or the
  # raw answer text.
  def refusal_annotator_with_raw(&reply)
    annotator, warnings, _requests = scripted_annotator { |_system, _content| "" }
    usage = Struct.new(:input_tokens, :output_tokens, :cache_creation_input_tokens, :cache_read_input_tokens).new(1, 1, 0, 0)
    message = Struct.new(:content, :stop_reason, :model, :usage)
    calls = []
    lock = Mutex.new
    fake_messages = Object.new
    fake_messages.define_singleton_method(:create) do |model:, messages:, **|
      text = messages.first[:content]
      lock.synchronize { calls << [text, model] }
      answer = reply.call(text, model)
      next message.new([], "refusal", model, usage) if answer == :refuse

      message.new([Struct.new(:type, :text).new("text", answer)], "end_turn", model, usage)
    end
    annotator.instance_variable_set(:@client, Struct.new(:messages).new(fake_messages))
    [annotator, warnings, calls]
  end

  def two_chunk_text
    para = "Beseda " * 400
    "PRVI #{para}\n\nDRUGI #{para}"
  end

  def anthropic_auth_error
    Anthropic::Errors::AuthenticationError.new(url: URI("https://api.anthropic.com/v1/messages"),
      status: 401, headers: {}, body: nil, request: nil, response: nil, message: "invalid x-api-key")
  end

  # Fake client raising +error+ on every create; sleeps stubbed. Returns a
  # lambda reading the call count.
  def fail_client(target, error)
    target.define_singleton_method(:sleep) { |_| }
    calls = 0
    client = Object.new
    client.define_singleton_method(:messages) { self }
    client.define_singleton_method(:create) { |**| (calls += 1) && raise(error) }
    target.instance_variable_set(:@client, client)
    -> { calls }
  end

  def stub_classify_empty(&block)
    stub_classify([], &block)
  end

  def stub_classify(entries)
    # Build enrichment lookup from test entries (keyed by lowercase lemma)
    enrichment_map = {}
    entries.each do |e|
      enrichment_map[e[:lemma].to_s.downcase] = e.slice(:translation, :definition, :pronunciation, :similar_translations).compact
    end

    # enrich_entries receives the current (filtered) entries and merges enrichment data
    enrich_passthrough = lambda do |current_entries, **_kwargs|
      current_entries.each do |e|
        data = enrichment_map[e[:lemma].to_s.downcase]
        data&.each { |k, v| e[k] ||= v }
      end
      current_entries
    end

    @annotator.stub(:classify_words, entries) do
      @annotator.stub(:enrich_entries, enrich_passthrough) do
        yield
      end
    end
  end

  # Stub for multi-language tests. per_lang_enrichments maps target language →
  # array of enrichment hashes (same format as call_enrich_api return value).
  def stub_classify_multi(entries, per_lang_enrichments)
    call_enrich_stub = lambda do |_entries, language:, target_language:, filters:|
      per_lang_enrichments[target_language] || []
    end

    @annotator.stub(:classify_words, entries) do
      @annotator.stub(:call_enrich_api, call_enrich_stub) do
        yield
      end
    end
  end
end
