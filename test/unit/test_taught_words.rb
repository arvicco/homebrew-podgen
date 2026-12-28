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

  def test_mark_returns_html_unchanged_without_earlier_word
    taught = TaughtWords.new
    taught.add("ep-1", title: "One", entries: parse_vocab_entries("- **gatto** (B1 noun) — cat. An animal.\n"))
    html = "<p>Il cane &amp; il <a href=\"#x\">gatto</a>.</p>"

    assert_same html, taught.mark(html, "ep-2")
    plain = "<p>gatto</p>"
    assert_same plain, taught.mark(plain, "ep-1"), "never the page's own word"
  end
end
