# frozen_string_literal: true

# Normalized-title comparison for the re-post guard at selection (Q-88,
# P10-0 loop call 1). Sources re-post the same story under a new audio URL
# with an extended title ("Il lupo e il pastore" → "Il lupo e il pastore.
# Una favola di Esopo"), so an exact-URL check misses it.
module TitleMatch
  SUBTITLE_SEPARATORS = [". ", " — ", " – ", " - ", ": ", " | "].freeze
  # A bracketed note closing the title ("Abuelita (Hans Christian Andersen)").
  # One holding a number ("(parte 1)") stays: the digit rules read it. Two
  # titles closing with notes match only when the notes match too
  # ("(prima parte)" / "(seconda parte)" are two parts).
  TRAILING_NOTE = /\s*[(\[][^()\[\]\p{Nd}]*[)\]]\s*\z/
  MIN_STEM_CHARS = 8
  MIN_PREFIX_CHARS = 12
  MIN_TOKEN_LETTERS = 3
  JACCARD_THRESHOLD = 0.8

  module_function

  # NFKD, strip marks, downcase, non-letters/digits → space, collapse.
  def normalize(text)
    text.to_s.unicode_normalize(:nfkd).gsub(/\p{Mn}/, "").downcase
      .gsub(/[^\p{L}\p{N}]+/, " ").strip
  end

  # The normalized part before the first subtitle separator, a trailing
  # bracketed note dropped first; a stem
  # shorter than MIN_STEM_CHARS falls back to the whole normalized title.
  def stem(title)
    whole = title.to_s
    raw = whole.sub(TRAILING_NOTE, "")
    cut = SUBTITLE_SEPARATORS.filter_map { |sep| raw.index(sep) }.min
    stem = normalize(cut ? raw[0...cut] : raw)
    (stem.length < MIN_STEM_CHARS) ? normalize(whole) : stem
  end

  # A title's comparison key: its stem, the set of digit runs in the whole
  # title (P10-0b: "Planeta Przyjaźni 1" and "… 2" are two parts), and
  # whether those digits are a counter: one run that is the title's final
  # token and the stem's ("Il lupo e il pastore 291"; not "Pinocchio.
  # Capitolo 1", whose number lies past the stem, P16-6).
  # +note+ is the normalized trailing note, nil without one.
  Key = Data.define(:stem, :digits, :counter, :note)

  def key(title)
    runs = title.to_s.scan(/\p{Nd}+/)
    stem = stem(title)
    last = normalize(runs.last) if runs.length == 1
    counter = !last.nil? && normalize(title).split.last == last && stem.split.last == last
    note = normalize(title.to_s[TRAILING_NOTE])
    Key.new(stem: stem, digits: runs.to_set, counter: counter, note: (note unless note.empty?))
  end

  # No match when both titles carry digit runs and the runs differ, or when
  # only one does and its digits are not a counter (a counter on one side
  # only, "… 291", is a re-post; Q-122); otherwise stems equal, or one a
  # word-aligned prefix of the other with the shorter ≥ MIN_PREFIX_CHARS,
  # or token-set Jaccard ≥ JACCARD_THRESHOLD over tokens of ≥
  # MIN_TOKEN_LETTERS letters.
  def match?(a, b) = keys_match?(key(a), key(b))

  # match? over precomputed keys (the selection guard keys history once).
  def keys_match?(ka, kb)
    return false if digits_conflict?(ka, kb)

    return false if ka.note && kb.note && !notes_match?(ka.note, kb.note)

    stems_match?(ka.stem, kb.stem)
  end

  # Two notes match as stems do, or when one holds every word of the
  # other ("(Andersen)" / "(Hans Christian Andersen)").
  def notes_match?(na, nb)
    return true if stems_match?(na, nb)

    few, many = [tokens(na), tokens(nb)].sort_by(&:size)
    !few.empty? && few.subset?(many)
  end

  def digits_conflict?(ka, kb)
    return ka.digits != kb.digits unless ka.digits.empty? || kb.digits.empty?

    numbered = ka.digits.empty? ? kb : ka
    !numbered.digits.empty? && !numbered.counter
  end

  def stems_match?(sa, sb)
    return false if sa.empty? || sb.empty?
    return true if sa == sb

    short, long = [sa, sb].sort_by(&:length)
    return true if short.length >= MIN_PREFIX_CHARS && long.start_with?("#{short} ")

    jaccard(tokens(sa), tokens(sb)) >= JACCARD_THRESHOLD
  end

  def tokens(stem)
    stem.split.select { |t| t.scan(/\p{L}/).length >= MIN_TOKEN_LETTERS }.to_set
  end

  def jaccard(x, y)
    return 0.0 if x.empty? || y.empty?
    (x & y).size.to_f / (x | y).size
  end
end
