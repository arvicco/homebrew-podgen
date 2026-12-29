# frozen_string_literal: true

require "anthropic"
require_relative "anthropic_client"
require_relative "claude_models"
require "json"
require "set"
require_relative "loggable"
require_relative "retryable"
require_relative "usage_logger"
require "did_you_mean"
require_relative "tell/espeak"
require_relative "tell/hunspell"
require_relative "tell/icu_phonetic"
require_relative "key_terms"
require_relative "transcript_renderer"
require_relative "language_names"

class VocabularyAnnotator
  include Loggable
  include Retryable
  include UsageLogger

  CEFR_LEVELS = %w[A1 A2 B1 B2 C1 C2].freeze
  MAX_PARTICLE_LENGTH = 3
  # Re-exposed lemmas may fill at most this share of the emitted entries (ceil).
  REEXPOSURE_SHARE = 0.25
  PHRASE_BOUNDARY = /(?<=[.!?,;:—–\n])/

  # Raised by annotate(require_classified: true) when the classify step
  # failed (an answer without an array or without one well-formed entry,
  # nothing salvaged, or a second refusal; chunked: a failed chunk and no
  # chunk with entries), so a caller holding a stored section keeps it. A parsed empty array is a result, not a failure.
  class EmptyClassification < RuntimeError; end

  def initialize(api_key, model: nil, logger: nil)
    @logger = logger
    @client = Anthropic::Client.new(api_key: api_key, timeout: AnthropicClient::REQUEST_TIMEOUT)
    @model = model || ClaudeModels.for(:vocab)
    @usage_log_lock = Mutex.new
  end

  # Returns [marked_body, vocabulary_md]
  # marked_body: transcript with all occurrences of vocab words bolded
  # vocabulary_md: markdown vocabulary section (empty string if no words found)
  # cache: a VocabCache — cached lemmas skip the enrichment call (per target
  # language); new enrichments are stored and the cache saved once.
  # episode: the basename recorded as a new cache entry's first_seen.
  # require_classified: a failed classify raises EmptyClassification instead
  # of returning an empty section.
  # ledger: a VocabLedger — lemmas it does not allow (spaced re-exposure) are
  # dropped, except include_words.
  def annotate(text, language:, cutoff:, known_lemmas: Set.new, max: nil, filters: {}, include_words: Set.new, target_language: "English", target_languages: nil,
    cache: nil, episode: nil, ledger: nil, require_classified: false)
    cutoff = cutoff.upcase
    unless CEFR_LEVELS.include?(cutoff)
      raise ArgumentError, "Invalid CEFR level: #{cutoff}. Must be one of: #{CEFR_LEVELS.join(', ')}"
    end

    target_languages ||= [target_language]
    log("Annotating vocabulary (#{language}, #{cutoff}+ cutoff, definitions in #{target_languages.join(', ')})")
    # Without the language's dictionary, inflected forms are neither bolded
    # nor counted: a counted warning, never a quiet mode.
    unless language.nil? || Tell::Hunspell.supports?(language)
      problem = Tell::Hunspell.expansion_problem(language)
      log_warning(problem) if problem
    end

    # Stage 0: story-critical candidates, named to the classifier (loop call 4).
    # They need a ledger with ≥ 1 earlier episode: without document
    # frequencies the top tokens are function words.
    if ledger&.episodes.to_i > 0
      key_terms = KeyTerms.candidates(text, ledger: ledger)
      log("Key-term candidates: #{key_terms.join(", ")}") unless key_terms.empty?
    else
      key_terms = []
      log("Key terms skipped: no earlier episodes")
    end

    # Stage 1: Lightweight classification — word/lemma/level/pos only.
    # Include words are named and exempt from the cutoff like key terms.
    includes = include_words.map { it.to_s.downcase }
    exempt_words = (key_terms + includes).uniq
    entries = classify_words(text, language, cutoff, filters, exempt_words, includes: includes)
    if entries.nil?
      raise EmptyClassification, "vocabulary classification failed; no words" if require_classified

      entries = []
    end
    entries = sanitize_script(entries, language)
    entries = dedup_by_lemma(entries, exempt_words.to_set)
    mark_key_entries!(entries, key_terms)
    drop_far_below_key_entries!(entries, cutoff, includes)
    # Key entries and include_words bypass the ledger, the cap and the
    # cognate filter; only known words beat key entries.
    pinned = ->(e) { e[:key] || include_words.include?(e[:lemma].to_s.downcase) }

    # Stage 2: Filter and cap before enrichment to minimize API work
    unless known_lemmas.empty?
      before = entries.length
      # Compared as the ledger's keys (reflexive particle stripped), like
      # the vocab review report.
      keys = ledger || VocabLedger.new(language: language)
      known = known_lemmas.map { keys.lemma_key(it) }.to_set
      entries.reject! { |e| known.include?(keys.lemma_key(e[:lemma])) && !include_words.include?(e[:lemma].to_s.downcase) }
      filtered = before - entries.length
      log("Filtered #{filtered} known words") if filtered > 0
    end
    apply_ledger!(entries, ledger, pinned) if ledger

    if entries.empty?
      log("No vocabulary words found at #{cutoff}+ level")
      return [text, ""]
    end

    count_occurrences(text, entries, language)
    priority = filters[:priority] || "balanced"

    # Over-select to leave room for cognate filtering after enrichment
    has_cognate_filter = filters[:similar] && !filters[:similar].empty?
    enrich_cap = max ? (has_cognate_filter ? max * 2 : max) : nil
    unselected = []
    if enrich_cap && entries.length > enrich_cap
      included, rest = entries.partition(&pinned)
      selected = select_by_bands(rest, [enrich_cap - included.length, 0].max, priority, cutoff, ledger)
      unselected = rest.reject { |e| selected.any? { |s| s.equal?(e) } }
      entries = included + selected
      log("Pre-enrichment cap: #{entries.length} entries (from #{included.length + rest.length})")
    end
    # Capped before enrichment so cut re-exposures are never paid for.
    entries = cap_reexposures(entries, unselected, ledger, pinned, priority, cutoff) if ledger && max

    # Stage 3: Enrich selected entries with translations/definitions
    # (cache hits are filled in place; only the misses reach the API)
    misses = cache ? apply_cache!(entries, target_languages, filters, cache) : nil
    # Each lemma is glossed in the sense of its first sentence in the story.
    entries.each { |e| e[:_sentence] = first_sentence(e, text) }
    if target_languages.length == 1
      pending = misses ? misses[target_languages.first] : entries
      enrich_entries(pending, language: language, target_language: target_languages.first, filters: filters)
    else
      enrich_multi_language!(entries, language: language, target_languages: target_languages, filters: filters, pending: misses)
    end
    entries.each { it.delete(:_sentence) }
    store_in_cache!(misses, target_languages, cache, episode) if cache

    # Stage 4: Post-enrichment filtering
    if has_cognate_filter
      similar_langs = filters[:similar].split(/,\s*/)
      before = entries.length
      entries = filter_cognates(entries, similar_langs, target_languages.first).concat(
        entries.select(&pinned)
      ).uniq { |e| e[:lemma].to_s.downcase }
      filtered_cognates = before - entries.length
      log("Filtered #{filtered_cognates} cognates") if filtered_cognates > 0
    end

    if entries.empty?
      log("No vocabulary words remaining after filtering")
      return [text, ""]
    end

    # Final cap to max
    unselected = []
    if max && entries.length > max
      included, rest = entries.partition(&pinned)
      selected = select_by_bands(rest, [max - included.length, 0].max, priority, cutoff, ledger)
      unselected = rest.reject { |e| selected.any? { |s| s.equal?(e) } }
      entries = included + selected
      log("Capped to #{max} entries (priority: #{priority})")
    end
    # Again on what is emitted: the cognate filter may have shrunk it.
    entries = cap_reexposures(entries, unselected, ledger, pinned, priority, cutoff) if ledger && max
    log_reexposed(entries, ledger, pinned, priority) if ledger

    log("Found #{entries.length} vocabulary words at #{cutoff}+ level")
    add_ipa(entries, language)
    marked_body = mark_words(text, entries, language)
    vocabulary_md = build_vocabulary_section(entries, target_languages, text)

    [marked_body, vocabulary_md]
  end

  private

  # Split threshold: texts longer than this (in chars) get chunked to avoid
  # hitting max_tokens on the response. ~4000 chars ≈ ~1000 tokens input.
  CHUNK_THRESHOLD = 4000

  # Returns the entries, or nil when classification failed (no answer to
  # parse) — distinct from a parsed answer with no entries ([]).
  def classify_words(text, language, cutoff, filters = {}, key_terms = [], includes: [])
    if text.length > CHUNK_THRESHOLD
      return classify_chunked(text, language, cutoff, filters, key_terms, includes: includes)
    end

    classify_or_skip(text, language, cutoff, filters, key_terms, includes: includes)
  end

  # A refused classification is retried once on the stronger model line; a
  # second refusal costs only this text's words (one counted warning), so
  # the other chunks' entries survive.
  def classify_or_skip(text, language, cutoff, filters, key_terms, part = nil, includes: [])
    classify_single(text, language, cutoff, filters, key_terms, includes: includes)
  rescue AnthropicClient::RefusalError
    stronger = ClaudeModels.line_id(:opus)
    log("Classification refused#{" " + part if part} on #{@model}; retrying on #{stronger}")
    begin
      classify_single(text, language, cutoff, filters, key_terms, model: stronger, includes: includes)
    rescue AnthropicClient::RefusalError
      log_warning("vocabulary classification refused#{" " + part if part}; " \
        "its words are missing from the section")
      nil
    end
  end

  # A failed chunk is a counted warning only beside a chunk that returned
  # entries. With a failed chunk and no entries at all the result is a
  # failure: a parse error is raised, else nil. [] only when every chunk
  # parsed.
  def classify_chunked(text, language, cutoff, filters, key_terms = [], includes: [])
    chunks = split_into_chunks(text)
    return classify_or_skip(text, language, cutoff, filters, key_terms, includes: includes) if chunks.length < 2

    log("Splitting into #{chunks.length} chunks for classification")
    threads = chunks.each_with_index.map do |chunk, i|
      Thread.new do
        classify_or_skip(chunk, language, cutoff, filters, key_terms, "for chunk #{i + 1} of #{chunks.length}", includes: includes)
      rescue JSON::ParserError => e
        e
      end
    end
    results = threads.map(&:value)
    failed = results.each_index.select { results[it].is_a?(JSON::ParserError) }
    if results.none? { it.is_a?(Array) && !it.empty? }
      return [] if results.all?(Array)
      raise results[failed.first] if failed.any?

      return nil
    end

    failed.each do |i|
      log_warning("Classification response malformed for chunk #{i + 1} of #{chunks.length} " \
        "(#{results[i].message[0, 80]}); its words are missing from the section")
    end
    results.flat_map { it.is_a?(Array) ? it : [] }
  end

  def split_into_chunks(text)
    paragraphs = text.split(/\n{2,}/)
    return [text] if paragraphs.length < 2

    mid = paragraphs.length / 2
    [
      paragraphs[0...mid].join("\n\n"),
      paragraphs[mid..].join("\n\n")
    ]
  end

  def classify_single(text, language, cutoff, filters = {}, key_terms = [], model: @model, includes: [])
    with_retries(max: 3, on: AnthropicClient::ANTHROPIC_RETRIABLE, reraise: true) do
      message, elapsed = measure_time do
        @client.messages.create(
          model: model,
          max_tokens: 16384,
          system: classify_prompt(language, cutoff, filters, key_terms, includes),
          messages: [
            { role: "user", content: text }
          ],
          **AnthropicClient.effort_params(:vocab)
        )
      end

      log_api_usage("Vocabulary classified", message, elapsed)

      raw = AnthropicClient.text_of(message).strip

      # When response is truncated, go straight to salvage — the regex often
      # matches garbage brackets in preamble text, bypassing recovery.
      if message.stop_reason == "max_tokens"
        json_str = salvage_truncated_json(raw)
        if json_str
          log("Salvaged partial JSON from truncated response")
        else
          log_warning("Response truncated at max_tokens and salvage failed")
        end
      else
        # Extract JSON array from response (may be wrapped in ```json ... ```)
        json_str = raw[/\[.*\]/m]
        log_warning("Classification response held no JSON array; no vocabulary for this text") unless json_str
      end

      return nil unless json_str

      entries = parse_salvaging(json_str, raw, "Classification", raise_if_empty: true)

      # A non-empty answer with no well-formed entry is broken, not empty.
      if entries.any? && entries.none? { well_formed_entry?(it) }
        log_warning("Classification response held no well-formed entry; no vocabulary for this text")
        return nil
      end

      # Validate and normalize entries
      entries.select { |e| valid_entry?(e, cutoff, key_terms) }
    end
  end

  CYRILLIC_LANGUAGES = Set.new(%w[russian ukrainian bulgarian serbian macedonian belarusian]).freeze

  # language: a name ("Russian") or, as the pipeline passes it, a code ("ru").
  def language_name(language)
    LANGUAGE_NAMES.fetch(language.to_s.downcase, language.to_s)
  end

  def sanitize_script(entries, language)
    name = language_name(language)
    return entries if CYRILLIC_LANGUAGES.include?(name.downcase)

    stressed = STRESS_MARKED_LANGUAGES.include?(name.downcase)
    entries.each do |entry|
      %i[word lemma].each do |field|
        next unless entry[field]
        entry[field] = replace_cyrillic(entry[field]) if entry[field].match?(/\p{Cyrillic}/)
      end
      entry[:lemma] = strip_stress_marks(entry[:lemma]) if stressed && entry[:lemma].is_a?(String)
    end
    entries
  end

  # Slovenian and Croatian lemmas come back with the stress (tonemic)
  # accents of pronouncing dictionaries, which no spelling uses ("nezorán").
  # Other languages' accents are spelling (Polish ó, Spanish á, Italian è).
  STRESS_MARKED_LANGUAGES = Set.new(%w[slovenian croatian]).freeze
  # Acute, grave, circumflex, macron, breve, double grave, inverted breve,
  # dot below (SSKJ close-mid ẹ/ọ), tilde.
  STRESS_MARKS = /[̀́̂̄̆̏̑\u0323\u0303]/
  # ć is c + acute in NFD: a letter, not a stress mark.
  STRESS_MARK_RE = /(?<![cC])#{STRESS_MARKS}|(?<=[cC])[̀̂̄̆̏̑\u0323\u0303]/

  # č š ž (caron) and đ (no decomposition) are kept.
  def strip_stress_marks(lemma)
    lemma.unicode_normalize(:nfd).gsub(STRESS_MARK_RE, "").unicode_normalize(:nfc)
  end

  CYRILLIC_LATIN_MAP = {
    "а" => "a", "б" => "b", "в" => "v", "г" => "g", "д" => "d",
    "е" => "e", "ж" => "zh", "з" => "z", "и" => "i", "й" => "j",
    "к" => "k", "л" => "l", "м" => "m", "н" => "n", "о" => "o",
    "п" => "p", "р" => "r", "с" => "s", "т" => "t", "у" => "u",
    "ф" => "f", "х" => "h", "ц" => "c", "ч" => "ch", "ш" => "sh",
    "щ" => "shch", "ъ" => "", "ы" => "y", "ь" => "", "э" => "e",
    "ю" => "yu", "я" => "ya",
    "А" => "A", "Б" => "B", "В" => "V", "Г" => "G", "Д" => "D",
    "Е" => "E", "Ж" => "Zh", "З" => "Z", "И" => "I", "Й" => "J",
    "К" => "K", "Л" => "L", "М" => "M", "Н" => "N", "О" => "O",
    "П" => "P", "Р" => "R", "С" => "S", "Т" => "T", "У" => "U",
    "Ф" => "F", "Х" => "H", "Ц" => "C", "Ч" => "Ch", "Ш" => "Sh",
    "Щ" => "Shch", "Ъ" => "", "Ы" => "Y", "Ь" => "", "Э" => "E",
    "Ю" => "Yu", "Я" => "Ya"
  }.freeze

  def replace_cyrillic(text)
    if defined?(Tell::IcuPhonetic) && Tell::IcuPhonetic.available?
      result = icu_transliterate(text, "Cyrillic-Latin")
      return result if result
    end
    text.gsub(/\p{Cyrillic}/) { |ch| CYRILLIC_LATIN_MAP[ch] || ch }
  end

  def add_ipa(entries, language)
    if Tell::Espeak.supports?(language)
      entries.each do |entry|
        ipa = Tell::Espeak.ipa(entry[:lemma], lang: language)
        entry[:ipa] = ipa if ipa
      end
    else
      # LLM fallback: use pronunciation field from API response
      entries.each do |entry|
        entry[:ipa] = entry[:pronunciation] if entry[:pronunciation]
      end
    end
  end

  # Attempt to recover entries from a truncated JSON response.
  # Tries each [ position (there may be brackets in preamble text) paired with
  # each } position backward, until a valid JSON array is found.
  def salvage_truncated_json(raw)
    # Collect all [ positions
    starts = []
    idx = 0
    while (found = raw.index("[", idx))
      starts << found
      idx = found + 1
    end
    return nil if starts.empty?

    # Try each [ (last first — the real JSON array is likely near the end)
    starts.reverse_each do |start|
      pos = raw.length
      while pos > start
        pos = raw.rindex("}", pos - 1)
        break unless pos && pos > start

        begin
          candidate = raw[start..pos] + "]"
          parsed = JSON.parse(candidate)
          return candidate if parsed.is_a?(Array) && !parsed.empty?
        rescue JSON::ParserError
          next
        end
      end
    end
    nil
  end

  # Stage 1 prompt: lightweight classification only (word/lemma/level/pos).
  # includes: the --include words among key_terms, kept even as proper nouns.
  def classify_prompt(language, cutoff, filters = {}, key_terms = [], includes = [])
    filter_lines = build_filter_lines(filters)
    [[key_terms - includes, "unless"], [includes, "even if"]].each do |words, proper|
      next if words.empty?

      filter_lines += "\n      Also include these words wherever they occur in the text, regardless of their CEFR level " \
        "or frequency, with their true level, #{proper} they are proper nouns: #{words.join(", ")}."
    end

    <<~PROMPT
      Given this #{language_name(language)} text, identify all unique words at CEFR level #{cutoff} or above.
      For each word, provide ONLY these fields:
      - word: the word as it appears in text
      - lemma: dictionary form (infinitive for verbs, positive nominative singular masculine for adjectives — never comparative/superlative, nominative singular for nouns)
      - level: CEFR level (A1/A2/B1/B2/C1/C2)
      - pos: part of speech (noun, verb, adj, adv, etc.)

      Do NOT include translations, definitions, or any other fields.
      Return a JSON array. Only include words at #{cutoff} or above.
      Do not include proper nouns, numbers, or punctuation.
      If a word appears in multiple forms, include the most representative occurrence.
      Merge diminutives with their base word under the base lemma (e.g. peharček → pehar).#{filter_lines}
      Return ONLY the JSON array, no other text.
    PROMPT
  end

  # Stage 3 prompt: enrich selected lemmas with translations and definitions.
  def enrich_prompt(language, target_language, filters = {})
    ipa_line = unless Tell::Espeak.supports?(language)
      "\n      - pronunciation: IPA transcription of the lemma (e.g. /word/)"
    end

    similar_line = if filters[:similar]
      langs = filters[:similar].split(/,\s*/).reject { |l| l.casecmp(target_language).zero? }
      unless langs.empty?
        "\n      - similar_translations: object mapping language name to translation (e.g. {\"Russian\": \"слово\"}). Include: #{langs.join(', ')}"
      end
    end

    keys = %w[lemma translation definition]
    keys << "pronunciation" if ipa_line
    keys << "similar_translations" if similar_line

    <<~PROMPT
      Each line below is a word, usually followed by " — " and the sentence of the story it occurs in.
      Gloss the sense the word has as used in that sentence, not its first dictionary sense.
      For each #{language_name(language)} word below, provide:
      - lemma: the word (as given, without the sentence)
      - translation: #{target_language} translation of the word in that sense (not inflected forms)
      - definition: brief dictionary-style definition in #{target_language} of that sense (1 sentence max)#{ipa_line}#{similar_line}

      Use exactly these JSON keys, in English, regardless of the target language:
      #{keys.join(', ')}. Never translate the key names.
      Return a JSON array matching the order of input words.
      Return ONLY the JSON array, no other text.
    PROMPT
  end

  PRIORITY_MODES = %w[hardest frequent balanced].freeze

  # Level-band selection (loop call 5): band = levels above the cutoff
  # (0, 1, 2+); each priority preset weights the bands.
  BAND_WEIGHTS = {
    "balanced" => [0.50, 0.35, 0.15],
    "hardest" => [0.25, 0.40, 0.35],
    "frequent" => [0.50, 0.35, 0.15]
  }.freeze

  # Picks up to max entries: quota = max × weight per band (largest
  # remainder rounding), filled by in-episode frequency × idf (ledger df;
  # tf alone without a ledger; raw tf for "frequent"); a band's unfilled
  # quota spills to the next band down, then up.
  def select_by_bands(entries, max, priority, cutoff, ledger)
    return entries.dup if entries.length <= max

    weights = BAND_WEIGHTS.fetch(priority, BAND_WEIGHTS["balanced"])
    cutoff_idx = CEFR_LEVELS.index(cutoff)
    bands = Array.new(weights.length) { [] }
    entries.each do |e|
      band = (CEFR_LEVELS.index(e[:level]) - cutoff_idx).clamp(0, weights.length - 1)
      bands[band] << e
    end
    bands.each do |band|
      band.sort_by! { |e| [-band_score(e, priority, ledger), -(e[:frequency] || 0), e[:lemma].to_s.downcase] }
    end

    quotas = band_quotas(weights, max)
    taken = quotas.each_with_index.map { |q, i| [q, bands[i].length].min }
    (weights.length - 1).downto(0) do |b|
      leftover = quotas[b] - taken[b]
      ((b - 1).downto(0).to_a + ((b + 1)...weights.length).to_a).each do |t|
        break if leftover <= 0
        add = [leftover, bands[t].length - taken[t]].min
        taken[t] += add
        leftover -= add
      end
    end

    bands.each_with_index.flat_map { |band, i| band.first(taken[i]) }
  end

  def band_quotas(weights, max)
    raw = weights.map { |w| max * w }
    quotas = raw.map(&:floor)
    order = raw.each_index.sort_by { |i| [-(raw[i] - quotas[i]), i] }
    (max - quotas.sum).times { |k| quotas[order[k]] += 1 }
    quotas
  end

  def band_score(entry, priority, ledger)
    tf = entry[:frequency] || 0
    return tf if priority == "frequent" || ledger.nil?

    df = all_forms_for(entry).flat_map { |f| VocabLedger.tokens(f) }.map { |t| ledger.df(t) }.max || 0
    tf * Math.log((ledger.episodes + 1.0) / (df + 1))
  end

  # Stage 3: enrich pre-selected entries with translations/definitions via API.
  def enrich_entries(entries, language:, target_language:, filters:)
    return entries if entries.empty?

    enrichments = call_enrich_api(entries, language: language, target_language: target_language, filters: filters)
    merge_enrichments(entries, enrichments)
  end

  # Stage 3 (multi-language): enrich entries for each target language separately.
  # Stores results in entry[:translations] and entry[:definitions] hashes.
  # pending: { lang => entries } — only those entries are enriched for lang.
  # The per-language calls run in threads and are merged in language order;
  # a failed call raises after the languages before it were merged.
  def enrich_multi_language!(entries, language:, target_languages:, filters:, pending: nil)
    return entries if entries.empty?

    # When every similar language is a target, each target's own call
    # returns that translation: the prompt does not ask for it again.
    similar = filters[:similar]&.split(/,\s*/)
    call_filters = (similar&.all? { |l| target_languages.any? { it.casecmp?(l) } }) ? filters.except(:similar) : filters
    calls = target_languages.filter_map do |tl|
      subset = pending ? pending[tl] : entries
      next if subset.empty?

      thread = Thread.new do
        call_enrich_api(subset, language: language, target_language: tl, filters: call_filters)
      rescue => e # fatal: re-raised below, in language order
        e
      end
      [tl, thread]
    end

    # Every call is joined before anything is raised: no call outlives this method.
    calls.map { |tl, thread| [tl, thread.value] }.each do |tl, enrichments|
      raise enrichments if enrichments.is_a?(StandardError)

      by_lemma = enrichments_by_lemma(enrichments)

      entries.each do |entry|
        enrichment = by_lemma[entry[:lemma].to_s.downcase]
        next unless enrichment

        entry[:translations] ||= {}
        entry[:definitions] ||= {}
        entry[:translations][tl] = enrichment[:translation]
        entry[:definitions][tl] = enrichment[:definition]
        entry[:pronunciation] ||= enrichment[:pronunciation]
        entry[:similar_translations] ||= enrichment[:similar_translations]
      end
    end
    entries
  end

  # Drops entries the ledger does not allow yet (or ever); exempt entries
  # (include_words, key terms) bypass it. Re-exposed lemmas are named in the
  # log (the entry line format is a parsed contract, so no marker goes into
  # the markdown).
  def apply_ledger!(entries, ledger, exempt)
    before = entries.length
    entries.reject! { |e| !exempt.call(e) && !ledger.allowed?(e[:lemma]) }
    dropped = before - entries.length
    log("Ledger: dropped #{dropped} already-explained lemma(s)") if dropped > 0
  end

  # Re-exposures (lemmas the ledger has seen explained) may be at most
  # REEXPOSURE_SHARE (ceil) of the entries emitted; the ones explained
  # longest ago win (among the unselected too), then band score, then
  # lemma. The freed slots are refilled from unselected's new words by band
  # selection; without enough new words the section shrinks until the share
  # holds. Exempt (pinned) entries count in the total but are never
  # re-exposures nor cut. Returns the capped entries.
  def cap_reexposures(entries, unselected, ledger, exempt, priority, cutoff)
    reexposed = ranked_reexposures(entries, ledger, exempt, priority)
    allowed = (entries.length * REEXPOSURE_SHARE).ceil
    return entries if reexposed.length <= allowed

    fresh = unselected.reject { |e| exempt.call(e) || ledger.exposures(e[:lemma]) > 0 }
    refill = select_by_bands(fresh, reexposed.length - allowed, priority, cutoff, ledger)
    keep = ranked_reexposures(entries + unselected, ledger, exempt, priority).first(allowed)
    others = entries.length - reexposed.length + refill.length
    keep.pop while keep.length > ((others + keep.length) * REEXPOSURE_SHARE).ceil
    capped = entries.reject { |e| reexposed.any? { |r| r.equal?(e) } } + keep + refill
    log("Ledger: re-exposure cap #{(capped.length * REEXPOSURE_SHARE).ceil} of #{capped.length} entries (× #{REEXPOSURE_SHARE}): " \
        "kept #{keep.length} of #{reexposed.length} re-exposures, refilled #{refill.length} new")
    capped
  end

  def ranked_reexposures(entries, ledger, exempt, priority)
    entries.reject(&exempt).select { |e| ledger.exposures(e[:lemma]) > 0 }.sort_by do |e|
      [-(ledger.episodes_since(e[:lemma]) || Float::INFINITY), -band_score(e, priority, ledger), e[:lemma].to_s.downcase]
    end
  end

  def log_reexposed(entries, ledger, exempt, priority)
    reexposed = ranked_reexposures(entries, ledger, exempt, priority)
    log("Ledger: re-exposing #{reexposed.map { |e| e[:lemma] }.join(", ")}") unless reexposed.empty?
  end

  # key: true on entries whose lemma or any word form is a key-term candidate.
  def mark_key_entries!(entries, key_terms)
    return if key_terms.empty?

    keys = Set.new(key_terms)
    entries.each do |e|
      forms = [e[:lemma], *(e[:words] || [e[:word]])].compact.map { |f| f.to_s.downcase }
      e[:key] = true if forms.any? { |f| keys.include?(f) }
    end
  end

  # P36-3: a key entry more than KeyTerms::MAX_LEVELS_BELOW levels below the
  # cutoff (A1 on a B1 show) is not listed; an --include word always is.
  # Only a key entry can be below the cutoff here (valid_entry?).
  def drop_far_below_key_entries!(entries, cutoff, includes)
    floor = CEFR_LEVELS.index(cutoff) - KeyTerms::MAX_LEVELS_BELOW
    dropped = entries.select do |e|
      e[:key] && CEFR_LEVELS.index(e[:level]) < floor && !includes.include?(e[:lemma].to_s.downcase)
    end
    return if dropped.empty?

    entries.reject! { |e| dropped.any? { |d| d.equal?(e) } }
    log("Dropped #{dropped.length} key word(s) below #{CEFR_LEVELS[floor]}: #{dropped.map { it[:lemma] }.join(", ")}")
  end

  # Fills entries from the cache in place and returns { lang => entries still
  # missing that language }. A lemma is a hit when every target language has
  # a non-blank cached translation for the entry's part of speech (and
  # similar-language translations when the cognate filter needs them).
  def apply_cache!(entries, target_languages, filters, cache)
    multi = target_languages.length > 1
    needs_similar = filters[:similar]&.split(/,\s*/)&.any? { |l| target_languages.none? { |tl| tl.casecmp?(l) } }
    misses = target_languages.to_h { |tl| [tl, []] }
    hits = 0

    entries.each do |entry|
      cached = cache.fetch(entry[:lemma], pos: entry[:pos])
      missing = target_languages.reject { |tl| present?(cached&.dig("translations", tl)) }
      missing = [target_languages.first] if missing.empty? && needs_similar && cached["similar_translations"].nil?
      missing.empty? ? hits += 1 : missing.each { |tl| misses[tl] << entry }
      next unless cached

      (target_languages - missing).each do |tl|
        translation = cached["translations"][tl]
        definition = cached.dig("definitions", tl)
        if multi
          (entry[:translations] ||= {})[tl] = translation
          (entry[:definitions] ||= {})[tl] = definition
        else
          entry[:translation] ||= translation
          entry[:definition] ||= definition
        end
      end
      entry[:pronunciation] ||= cached["pronunciation"]
      entry[:similar_translations] ||= cached["similar_translations"]
    end

    log("Enrichment cache: #{hits} hits, #{entries.length - hits} misses")
    misses
  end

  # Stores every freshly enriched entry (per language that came back with a
  # non-blank translation) and writes the cache once.
  def store_in_cache!(misses, target_languages, cache, episode)
    misses.values.flatten.uniq(&:object_id).each do |entry|
      translations = if target_languages.length > 1
        (entry[:translations] || {}).select { |_, v| present?(v) }
      else
        present?(entry[:translation]) ? { target_languages.first => entry[:translation] } : {}
      end
      next if translations.empty?

      definitions = if target_languages.length > 1
        (entry[:definitions] || {}).select { |_, v| present?(v) }.slice(*translations.keys)
      else
        present?(entry[:definition]) ? { target_languages.first => entry[:definition] } : {}
      end
      cache.store(entry[:lemma], pos: entry[:pos], translations: translations, definitions: definitions,
        pronunciation: entry[:pronunciation],
        similar_translations: entry[:similar_translations], first_seen: episode)
    end
    cache.save
  end

  def present?(value)
    !value.to_s.strip.empty?
  end

  # One input line per lemma: "lemma — sentence" (the sentence it first
  # occurs in), or the bare lemma when no sentence was found. The answer is
  # keyed on the lemma alone.
  def call_enrich_api(entries, language:, target_language:, filters:)
    lines = entries.uniq { |e| e[:lemma] }.map do |e|
      sentence = e[:_sentence].to_s
      sentence.empty? ? e[:lemma] : "#{e[:lemma]} — #{sentence}"
    end
    prompt = enrich_prompt(language, target_language, filters)

    with_retries(max: 3, on: AnthropicClient::ANTHROPIC_RETRIABLE, reraise: true) do
      message, elapsed = measure_time do
        @client.messages.create(
          model: @model,
          max_tokens: 16384,
          system: prompt,
          messages: [{ role: "user", content: lines.join("\n") }],
          **AnthropicClient.effort_params(:vocab)
        )
      end

      # Named and kept together: the per-language calls run side by side.
      @usage_log_lock.synchronize { log_api_usage("Vocabulary enriched (#{target_language})", message, elapsed) }

      raw = AnthropicClient.text_of(message).strip
      json_str = if message.stop_reason == "max_tokens"
        salvage_truncated_json(raw).tap do |r|
          r ? log("Salvaged partial enrichment") : log_warning("Enrichment truncated and salvage failed")
        end
      else
        raw[/\[.*\]/m].tap do |r|
          log_warning("Enrichment response held no JSON array; no glosses for #{target_language}") unless r
        end
      end

      return [] unless json_str

      parse_salvaging(json_str, raw, "Enrichment")
    end
  end

  # A non-truncated response can still be unparsable (2026-10-09: the model
  # emitted an unquoted Cyrillic key mid-array; classify answers have opened
  # with "Wait" prose or ended with it). Salvage the entries that precede
  # the bad object (around any prose) instead of discarding all of them,
  # with one counted warning. No retry: the prompt pins the key names, and a
  # retry would double the cost of the call (P1-12 ruling).
  # raise_if_empty: nothing salvaged re-raises the parse error (a classify
  # answer: the caller must not mistake it for a text without vocabulary).
  def parse_salvaging(json_str, raw, label, raise_if_empty: false)
    parsed = JSON.parse(json_str, symbolize_names: true)
    parsed.is_a?(Array) ? parsed : []
  rescue JSON::ParserError => e
    salvaged = salvage_truncated_json(raw)
    entries = salvaged ? JSON.parse(salvaged, symbolize_names: true) : []
    raise if raise_if_empty && entries.empty?

    lost = [count_array_objects(raw) - entries.length, 0].max
    log_warning("#{label} response malformed (#{e.message[0, 80]}); " \
        "kept #{entries.length}, lost about #{lost}")
    entries
  end

  # Objects at the top level of the answer's JSON array (from the first
  # "[{" to its closing "]"), skipping nested objects and braces inside
  # strings. Best effort on malformed text.
  def count_array_objects(raw)
    start = raw =~ /\[\s*\{/
    return 0 unless start

    count = 0
    depth = 0
    in_string = false
    escaped = false
    raw[(start + 1)..].each_char do |ch|
      if in_string
        if escaped then escaped = false
        elsif ch == "\\" then escaped = true
        elsif ch == '"' then in_string = false
        end
        next
      end

      case ch
      when '"' then in_string = true
      when "{", "["
        count += 1 if ch == "{" && depth.zero?
        depth += 1
      when "}", "]"
        break if depth.zero?

        depth -= 1
      end
    end
    count
  end

  # Keyed on the lemma; an answer that echoed "lemma — sentence" back in
  # the lemma field is keyed on the text before " — ".
  def enrichments_by_lemma(enrichments)
    enrichments.each_with_object({}) do |e, by_lemma|
      by_lemma[e[:lemma].to_s.split(" — ", 2).first.strip.downcase] = e if e[:lemma]
    end
  end

  def merge_enrichments(entries, enrichments)
    by_lemma = enrichments_by_lemma(enrichments)

    entries.each do |entry|
      enrichment = by_lemma[entry[:lemma].to_s.downcase]
      next unless enrichment

      entry[:translation] ||= enrichment[:translation]
      entry[:definition] ||= enrichment[:definition]
      entry[:pronunciation] ||= enrichment[:pronunciation]
      entry[:similar_translations] ||= enrichment[:similar_translations]
    end

    entries
  end

  FREQUENCY_PROMPTS = {
    "common" => "Include all words regardless of frequency, including common everyday words.",
    "uncommon" => "Skip the most common high-frequency words. Include moderately uncommon words and above.",
    "rare" => "Only include rare or low-frequency words. Skip common everyday words even if they meet the CEFR level threshold.",
    "literary" => "Only include literary, formal, or elevated-register words. Skip colloquial and everyday vocabulary.",
    "archaic" => "Only include archaic, obsolete, or very rarely used words that most native speakers would not use in modern speech."
  }.freeze

  def build_filter_lines(filters)
    lines = []

    if (prompt = FREQUENCY_PROMPTS[filters[:frequency]])
      lines << prompt
    end

    # similar-language filtering is handled by code-level filter_cognates, not prompt

    lines << filters[:filter] if filters[:filter]

    lines.empty? ? "" : "\n      " + lines.join("\n      ")
  end

  # key_terms: candidates (loop call 4) bypass the cutoff.
  def well_formed_entry?(entry)
    entry.is_a?(Hash) && entry[:word] && entry[:lemma] && CEFR_LEVELS.include?(entry[:level])
  end

  def valid_entry?(entry, cutoff, key_terms = [])
    return false unless well_formed_entry?(entry)
    return true if key_terms.include?(entry[:word].to_s.downcase) || key_terms.include?(entry[:lemma].to_s.downcase)

    cutoff_idx = CEFR_LEVELS.index(cutoff)
    entry_idx = CEFR_LEVELS.index(entry[:level])
    entry_idx >= cutoff_idx
  end

  # Merge entries with the same lemma, collecting all distinct word forms.
  # Keeps the first entry's metadata (level, pos, translation, definition).
  # exempt: lemmas (include words, key terms) never absorbed into another.
  def dedup_by_lemma(entries, exempt = Set.new)
    by_lemma = {}
    entries.each do |entry|
      key = entry[:lemma].to_s.downcase
      if by_lemma[key]
        existing = by_lemma[key]
        existing[:words] << entry[:word] unless existing[:words].any? { |w| w.downcase == entry[:word].downcase }
      else
        by_lemma[key] = entry.merge(words: [entry[:word]])
      end
    end
    merge_lemmas_listed_as_forms(by_lemma.values, exempt)
  end

  # An entry whose lemma another entry of the same part of speech lists as
  # one of its forms is that entry's word (a diminutive's plural classified
  # as its own lemma: "jetrca" beside "jetrce" *jetrca*): its forms join
  # that entry, whose level and part of speech are kept. No merge when the
  # host is a prefixed or compound word of its own (its lemma ends with the
  # lemma, or its first hyphenated part starts with it: "niezwykły",
  # "pretrd", "črno-modrikast"), when each lists the other (homographs: "šal",
  # scarf / "šala", joke), for verbs (aspect pairs are separate lemmas:
  # "wyjść" / "wychodzić"), or when the lemma is exempt.
  #
  # Every merge is decided on the forms as classified, before any merge, so
  # the outcome does not depend on the order of the entries. When in doubt
  # the entry is kept: it merges only into its one possible host, and only
  # when that host is not itself another entry's form, so nothing travels
  # along a chain past the checks above, and a ring is kept whole.
  def merge_lemmas_listed_as_forms(entries, exempt = Set.new)
    lemma_of = entries.to_h { [it.object_id, it[:lemma].to_s.downcase] }
    listed = entries.to_h { |e| [e.object_id, e[:words].map { it.to_s.downcase }] }
    lists = ->(host, entry) { listed[host.object_id].include?(lemma_of[entry.object_id]) }
    mergeable = entries.reject do |entry|
      verb?(entry) || entries.any? { !it.equal?(entry) && lists.call(it, entry) && lists.call(entry, it) }
    end

    host_of = {}
    mergeable.each do |entry|
      lemma = lemma_of[entry.object_id]
      next if exempt.include?(lemma)

      hosts = mergeable.select do |other|
        !other.equal?(entry) && same_pos?(entry, other) &&
          !compound_of?(lemma_of[other.object_id], lemma) && lists.call(other, entry)
      end
      host_of[entry.object_id] = hosts.first if hosts.one?
    end

    absorbed = Set.new
    entries.each do |entry|
      host = host_of[entry.object_id]
      next if host.nil? || host_of[host.object_id]

      entry[:words].each { |w| host[:words] << w unless host[:words].any? { |h| h.to_s.downcase == w.to_s.downcase } }
      absorbed << entry.object_id
    end
    entries.reject { absorbed.include?(it.object_id) }
  end

  def compound_of?(host_lemma, lemma)
    host_lemma.end_with?(lemma) || (host_lemma.include?("-") && host_lemma.split("-").first.start_with?(lemma))
  end

  def verb?(entry)
    entry[:pos].to_s.strip.match?(/\Av(erb\b|\.|\z)/i)
  end

  def same_pos?(a, b)
    a[:pos].nil? || b[:pos].nil? || a[:pos].to_s.strip.casecmp?(b[:pos].to_s.strip)
  end

  # Deterministic cognate filter: compare lemma against translations in similar
  # languages using transliteration + Levenshtein distance.
  def filter_cognates(entries, similar_langs, target_language = "English")
    return entries if similar_langs.empty?

    entries.reject do |entry|
      similar_langs.any? { |lang| cognate_in_language?(entry, lang, target_language) }
    end
  end

  def cognate_in_language?(entry, lang, target_language = "English")
    lemma_ascii = normalize_for_comparison(entry[:lemma].to_s)

    if lang.casecmp(target_language).zero?
      # Multi-lang: check translations hash; single-lang: check translation field
      translation = entry.dig(:translations, lang) || entry[:translation].to_s
      translation.to_s.split(/[,;\/]\s*/).any? do |word|
        word = word.strip.sub(/\Ato /, "")
        cognate?(lemma_ascii, normalize_for_comparison(word))
      end
    else
      # Check translations hash first (multi-lang), then similar_translations
      word = entry.dig(:translations, lang)
      unless word
        translations = entry[:similar_translations]
        return false unless translations.is_a?(Hash)
        word = translations[lang] || translations[lang.to_sym]
      end
      return false unless word

      cognate?(lemma_ascii, normalize_for_comparison(word.to_s))
    end
  end

  def cognate?(a, b)
    return false if a.empty? || b.empty?

    max_len = [a.length, b.length].max
    distance = DidYouMean::Levenshtein.distance(a, b)
    ratio = 1.0 - (distance.to_f / max_len)

    if max_len <= 3
      ratio >= 1.0
    elsif max_len == 4
      ratio >= 0.75
    else
      ratio >= 0.5
    end
  end

  def normalize_for_comparison(text)
    text = text.strip.downcase
    return "" if text.empty?

    if defined?(Tell::IcuPhonetic) && Tell::IcuPhonetic.available?
      if text.match?(/\p{Cyrillic}/)
        result = icu_transliterate(text, "Cyrillic-Latin; Latin-ASCII")
        return result if result
      end
      result = icu_transliterate(text, "Latin-ASCII")
      return result if result
    end

    text.unicode_normalize(:nfkd).gsub(/\p{M}/, "").tr("đ", "d").tr("ł", "l")
  end

  def icu_transliterate(text, tid)
    require "ffi-icu"
    t = ICU::Transliteration::Transliterator.new(tid)
    result = t.transliterate(text).downcase
    result.empty? ? nil : result
  rescue LoadError, ICU::Error
    nil
  end

  def all_forms_for(entry)
    ((entry[:words] || [entry[:word]]) + [entry[:lemma]]).compact.uniq(&:downcase)
  end

  # Split forms into [head_forms, particle_forms] for multi-word lemmas.
  # Particles are extracted from the lemma (e.g., "se" from "izviti se"),
  # regardless of whether Claude returned them in the words array.
  # Single-word lemmas return all forms as head, no particles.
  def partition_forms(entry)
    forms = all_forms_for(entry)
    lemma = entry[:lemma].to_s
    return [forms, []] unless lemma.include?(" ")

    particle_parts = lemma.split.select { |part| part.length <= MAX_PARTICLE_LENGTH }.map(&:downcase)
    return [forms, []] if particle_parts.empty?

    particle_set = Set.new(particle_parts)
    head_forms = forms.reject { |f| particle_set.include?(f.downcase) }
    [head_forms, particle_parts]
  end

  def count_occurrences(text, entries, language)
    entries.each do |entry|
      head_forms, particles = partition_forms(entry)
      if language && Tell::Hunspell.supports?(language)
        expanded = Tell::Hunspell.expand(entry[:lemma], lang: language)
        if expanded.any?
          particle_set = Set.new(particles.map(&:downcase))
          expanded = expanded.reject { |f| particle_set.include?(f.downcase) }
          entry[:_expanded] = expanded
          head_forms = (head_forms + expanded).uniq(&:downcase)
        end
      end
      entry[:frequency] = head_forms.sum { |f| text.scan(/\b#{Regexp.escape(f)}\b/i).length }
    end
  end

  def mark_words(text, entries, language = nil)
    marked = text.dup

    # Collect per-entry data: head/particle split + hunspell expansion
    entry_data = entries.map do |entry|
      head_forms, particle_forms = partition_forms(entry)

      expanded = entry.delete(:_expanded)
      if expanded.nil? && language && Tell::Hunspell.supports?(language)
        expanded = Tell::Hunspell.expand(entry[:lemma], lang: language)
      end

      if expanded&.any?
        particle_set = Set.new(particle_forms.map(&:downcase))
        expanded = expanded.reject { |f| particle_set.include?(f.downcase) }
        head_forms = (head_forms + expanded).uniq(&:downcase)
        existing = (entry[:words] || [entry[:word]]).map(&:downcase)
        expanded.each do |form|
          if !existing.include?(form.downcase) && text.match?(/\b#{Regexp.escape(form)}\b/i)
            entry[:words] ||= [entry[:word]]
            entry[:words] << form
          end
        end
      end

      { entry: entry, head_forms: head_forms, particle_forms: particle_forms }
    end

    # Pass 1: bold all head forms from all entries
    entry_data.each do |data|
      data[:head_forms].each do |form|
        pattern = /(?<!\*)\b(#{Regexp.escape(form)})\b(?!\*)/i
        marked.gsub!(pattern, '**\1**')
      end
    end

    # Pass 2: bold particles only in phrases containing a bolded head form from the same entry
    entry_data.each do |data|
      next if data[:particle_forms].empty?

      bolded_head_re = Regexp.union(data[:head_forms].map { |h| /\*\*#{Regexp.escape(h)}\*\*/i })

      data[:particle_forms].each do |particle|
        particle_re = /(?<!\*)\b(#{Regexp.escape(particle)})\b(?!\*)/i
        phrases = marked.split(PHRASE_BOUNDARY)
        phrases.each_index do |i|
          next unless phrases[i].match?(bolded_head_re)
          phrases[i] = phrases[i].sub(particle_re, '**\1**')
        end
        marked = phrases.join
      end
    end

    marked
  end

  KEY_GROUP_HEADING = "### Key words"
  REST_GROUP_HEADING = "### Also new"

  # Entries in order of first occurrence in text (any form; alphabetical
  # for ties and without text). With any key entry, two sub-headings —
  # Key words, then Also new — group them; otherwise a flat list. The entry
  # line format is unchanged (a parsed contract).
  def build_vocabulary_section(entries, target_languages = nil, text = nil)
    sorted = entries.sort_by { |e| [first_occurrence(e, text), e[:lemma].to_s.downcase] }
    multi = target_languages && target_languages.length > 1

    heading = multi ? "## Vocabulary (#{target_languages.join(', ')})" : "## Vocabulary"
    lines = [heading, ""]

    keys, rest = sorted.partition { |e| e[:key] }
    if keys.empty?
      rest.each { |e| lines.concat(vocab_entry_lines(e, multi, target_languages)) }
    else
      lines << KEY_GROUP_HEADING << ""
      keys.each { |e| lines.concat(vocab_entry_lines(e, multi, target_languages)) }
      unless rest.empty?
        lines << "" << REST_GROUP_HEADING << ""
        rest.each { |e| lines.concat(vocab_entry_lines(e, multi, target_languages)) }
      end
    end

    lines.join("\n").strip
  end

  def first_occurrence(entry, text)
    return Float::INFINITY unless text

    head_forms, _particles = partition_forms(entry)
    head_forms.filter_map { |f| text =~ /\b#{Regexp.escape(f)}\b/i }.min || Float::INFINITY
  end

  SENTENCE_END = /[.!?…\n]/
  MAX_SENTENCE_CHARS = 300

  # A previous sentence's closing quote or bracket (or dash) left at the start.
  LEADING_CLOSERS = /\A[\s"”’«)\]}—–]+/

  # The sentence holding the entry's first occurrence (whitespace folded,
  # leading closers stripped), or nil when no form occurs in the text. A
  # longer sentence is cut to a MAX_SENTENCE_CHARS window centred on the
  # occurrence, on word boundaries.
  def first_sentence(entry, text)
    at = first_occurrence(entry, text)
    return nil if at == Float::INFINITY

    start = at.zero? ? 0 : (text.rindex(SENTENCE_END, at - 1) || -1) + 1
    stop = text.index(SENTENCE_END, at) || text.length
    stop += 1 if text[stop] && text[stop] != "\n"
    head = text[start...at].gsub(/\s+/, " ").sub(LEADING_CLOSERS, "")
    tail = text[at...stop].gsub(/\s+/, " ").rstrip
    sentence = window_around(head + tail, head.length, text[at..][/\A\p{L}+/].to_s.length)
    sentence.empty? ? nil : sentence
  end

  def window_around(sentence, pos, length)
    return sentence if sentence.length <= MAX_SENTENCE_CHARS

    from = (pos + (length / 2) - (MAX_SENTENCE_CHARS / 2)).clamp(0, sentence.length - MAX_SENTENCE_CHARS)
    window = sentence[from, MAX_SENTENCE_CHARS]
    cut_head = from.positive? ? window.index(" ").to_i : 0
    cut_head = 0 if cut_head > pos - from
    cut_tail = (from + MAX_SENTENCE_CHARS < sentence.length) ? window.rindex(" ") || window.length : window.length
    cut_tail = window.length if cut_tail < pos - from + length
    window[cut_head...cut_tail].strip
  end

  # A target language without a gloss gets MISSING_GLOSS_LINE, so the
  # renderer's positional parse keeps every gloss under its own language.
  MISSING_GLOSS_LINE = "  - #{TranscriptRenderer::MISSING_GLOSS}"

  def vocab_entry_lines(entry, multi, target_languages)
    lines = []
    line = "- **#{entry[:lemma]}**"
    ipa = entry[:ipa].to_s.delete("/").strip
    line += " /#{ipa}/" unless ipa.empty?
    line += " (#{entry[:level]} #{entry[:pos]})"
    # Show word forms that differ from lemma, excluding particles
    _head, particle_forms = partition_forms(entry)
    particle_set = Set.new(particle_forms.map(&:downcase))
    # A sentence-start capital is not part of the form when the lemma is
    # lowercase; capitalised lemmas (German nouns) keep their forms' case.
    forms = entry[:words] || [entry[:word]]
    forms = forms.map(&:downcase).uniq if entry[:lemma] == entry[:lemma].downcase
    diff_forms = forms
      .reject { |w| w.downcase == entry[:lemma].downcase }
      .reject { |w| particle_set.include?(w.downcase) }
    line += " *#{diff_forms.join(', ')}*" unless diff_forms.empty?

    if multi
      lines << line
      target_languages.each do |tl|
        gloss = gloss_text(entry.dig(:translations, tl), entry.dig(:definitions, tl))
        lines << (gloss ? "  - #{gloss}" : MISSING_GLOSS_LINE)
      end
    else
      gloss = gloss_text(entry[:translation], entry[:definition])
      line += " — #{gloss}" if gloss
      lines << line
    end
    lines
  end

  # "translation. definition", either part alone, or nil when both are blank.
  def gloss_text(translation, definition)
    parts = [translation, definition].map { |s| s.to_s.strip }.reject(&:empty?)
    parts.empty? ? nil : parts.join(". ")
  end

end
