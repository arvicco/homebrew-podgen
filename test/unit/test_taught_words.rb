# frozen_string_literal: true

require_relative "../test_helper"
require "taught_words"

# P36-3: words explained in an earlier episode, marked on the site page.
class TestTaughtWords < Minitest::Test
  include TranscriptRenderer

  def test_mark_multi_word_lemma_skips_its_own_particle_words
    taught = TaughtWords.new(language: "sl")
    taught.add("ep-1", title: "One", entries: parse_vocab_entries(<<~MD))
      - **prestrašiti se** (B1 verb) *prestrašila, se* — to get frightened. To become scared.
      - **pred se** (B2 adv) *predse* — ahead. In front of oneself.
    MD

    html = taught.mark("<p>Pred hišo se je prestrašila. Prestrašiti.</p>", "ep-2")

    assert_equal %w[Prestrašiti], html.scan(/taught-word">(\p{L}+)/).flatten
  end

  # The recorded forms of stored entries are not reliable (a preposition
  # filed under a verb): only the lemma itself is matched.
  def test_mark_matches_the_lemma_only_never_a_recorded_form
    taught = TaughtWords.new(language: "sl")
    taught.add("ep-1", title: "One", entries: parse_vocab_entries(<<~MD))
      - **poditi** (B1 verb) *podijo, pod* — to chase. To run after.
      - **hiša** (A2 noun) *hišo* — house. A building.
    MD

    html = taught.mark("<p>Pod mizo jih podijo v hišo, kjer je hiša.</p>", "ep-2")

    assert_equal %w[hiša], html.scan(/taught-word">(\p{L}+)/).flatten
  end

  # A lemma that is also a common function word (a noun "corner" spelled like
  # the conjunction "as") would carry its gloss onto most later pages.
  def test_mark_skips_a_word_most_episodes_use
    taught = TaughtWords.new(language: "sl")
    entries = parse_vocab_entries("- **kot** (B1 noun) — corner. Where two walls meet.\n- **skrinja** (B1 noun) — chest. A large box.\n")
    taught.add("ep-01", title: "One", entries: entries, body: "V kot je dal skrinjo, skrinja je težka.")
    (2..20).each { taught.add(format("ep-%02d", it), title: "T", entries: {}, body: "Bel kot sneg.") }

    html = taught.mark("<p>Bel kot sneg, skrinja v hiši.</p>", "ep-21")

    assert_equal %w[skrinja], html.scan(/taught-word">(\p{L}+)/).flatten
  end

  # P37-8: the cap's boundary. A word in exactly a quarter of the episodes
  # is still marked; one more episode and it is skipped.
  def test_mark_keeps_a_word_in_exactly_a_quarter_of_the_episodes
    assert_equal %w[skrinja], marked_with_document_frequency(episodes: 40, using: 10)
    assert_empty marked_with_document_frequency(episodes: 40, using: 11)
  end

  # Below twenty episodes a quarter is under five: the floor of five
  # episodes applies (five marked, six skipped).
  def test_mark_applies_the_floor_of_five_episodes_on_a_small_show
    assert_equal %w[skrinja], marked_with_document_frequency(episodes: 8, using: 5)
    assert_empty marked_with_document_frequency(episodes: 8, using: 6)
  end

  def test_mark_returns_html_unchanged_without_earlier_word
    taught = TaughtWords.new
    taught.add("ep-1", title: "One", entries: parse_vocab_entries("- **gatto** (B1 noun) — cat. An animal.\n"))
    html = "<p>Il cane &amp; il <a href=\"#x\">gatto</a>.</p>"

    assert_same html, taught.mark(html, "ep-2")
    plain = "<p>gatto</p>"
    assert_same plain, taught.mark(plain, "ep-1"), "never the page's own word"
  end

  private

  # Words marked on a later page when the show has `episodes` episodes and
  # `using` of them (the explaining one first) have the explained word.
  def marked_with_document_frequency(episodes:, using:)
    taught = TaughtWords.new(language: "sl")
    taught.add("ep-01", title: "One", entries: parse_vocab_entries("- **skrinja** (B1 noun) — chest. A large box.\n"),
      body: "Skrinja je težka.")
    (2..episodes).each do |n|
      taught.add(format("ep-%02d", n), title: "T", entries: {}, body: (n <= using) ? "Stara skrinja." : "Bel sneg.")
    end

    taught.mark("<p>Tu je skrinja.</p>", "ep-99").scan(/taught-word">(\p{L}+)/).flatten
  end
end
