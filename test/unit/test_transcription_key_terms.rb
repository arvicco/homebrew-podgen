# frozen_string_literal: true

require_relative "../test_helper"
require "transcription/key_terms"

# P35-3: the proper names of an episode's title and description, handed to
# the transcription engines as key terms. Names in these cases are invented.
class TestTranscriptionKeyTerms < Minitest::Test
  def terms(title, description = nil)
    Transcription::KeyTerms.from({title: title, description: description})
  end

  def test_from_nil_or_empty_context_is_empty
    assert_equal [], Transcription::KeyTerms.from(nil)
    assert_equal [], Transcription::KeyTerms.from({})
    assert_equal [], terms(nil, nil)
    assert_equal [], terms("", "  ")
  end

  def test_from_extraction_table
    table = [
      # Slovenian: the title's capitalised words; a name run inside a sentence.
      ["Mačka Tilka", "Mačka Tilka je ljudska pravljica, ki jo je zapisal Branko Vidmar.",
        ["Mačka Tilka", "Branko Vidmar"]],
      # Slovenian: a lone word opening the title or a sentence is not a name.
      ["Lisica in volk", "Lisica in volk je pravljica iz zbirke Zlati Gozd.",
        ["Zlati Gozd"]],
      ["Medved", "Medved je pravljica o medvedu Brundu.",
        ["Brundu"]],
      # Polish: diacritics, runs, a sentence-initial word dropped.
      ["Bartek Wędrowiec", "Ubogi tragarz Bartek zostaje zaproszony do domu Bartka Wędrowca. Przez kolejne dni słucha.",
        ["Bartek Wędrowiec", "Bartek", "Bartka Wędrowca"]],
      # Spanish: a capitalised article alone is dropped (two letters); ¿ opens a sentence.
      ["La mágica noche de Lucinda", "Luci está muy feliz por Navidad, pero su primo Tomás calla. ¿Será que Papá Noel tiene un plan?",
        ["Lucinda", "Navidad", "Tomás", "Papá Noel"]],
      # Spanish: a title-opening article is dropped.
      ["Los zapatos de Mateo", "Con palabras simples, la autora cuenta un día de Mateo.",
        ["Mateo"]],
      # Italian: elision splits at the apostrophe; one-letter pieces dropped.
      ["L'orso in fuga", "C'era una volta un orso che Marcella chiamava D'Ambrosio...",
        ["Marcella", "Ambrosio"]],
      ["Babbo Gelo", "Una filastrocca di Natale su Babbo Gelo.",
        ["Babbo Gelo", "Natale"]],
      # Hyphenated names stay one word.
      ["Anna-Maria", "Pravljica o deklici, ki ji je ime Anna-Maria.",
        ["Anna-Maria"]]
    ]

    table.each do |title, description, expected|
      assert_equal expected, terms(title, description), title
    end
  end

  def test_from_binary_or_legacy_encoded_text_is_read_not_raised
    assert_equal ["Ana Bo"], Transcription::KeyTerms.from({title: "\xff\xfePravljica o Ana Bo".b})
    latin = "Zgodba o Žani Kos".encode(Encoding::ISO_8859_2)
    assert_equal ["Žani Kos"], Transcription::KeyTerms.from({title: latin})
    wide = "Zgodba o Ana Bo".encode(Encoding::UTF_16LE)
    assert_equal ["Ana Bo"], Transcription::KeyTerms.from({title: wide})
  end

  def test_from_a_failure_inside_the_rule_gives_no_terms
    broken = Object.new
    def broken.to_s = raise("no text")
    _out, err = capture_io { assert_equal [], Transcription::KeyTerms.from({title: broken}) }
    assert_match(/no key terms \(RuntimeError: no text\)/, err)
  end

  # P36-5: the warning names the message too, its first line, bounded.
  def test_from_a_failure_warning_carries_the_bounded_first_message_line
    broken = Object.new
    def broken.to_s = raise(ArgumentError, "bad title #{"x" * 300}\nsecond line")
    _out, err = capture_io { Transcription::KeyTerms.from({title: broken}) }
    line = err.lines.first.chomp
    assert_match(/\AKeyTerms: no key terms \(ArgumentError: bad title x+\)\z/, line)
    assert_operator line.length, :<=, 250
    refute_includes err, "second line"
  end

  def test_from_a_line_break_opens_a_sentence_and_parts_a_run
    context = {title: "Zgodba", description: "Pravljica\nVolk je lačen\nLisica pride. Glasba: Janez Novak"}
    assert_equal ["Janez Novak"], Transcription::KeyTerms.from(context)
    credits = {title: "Zgodba", description: "Pripoveduje: Ana\r\nGlasba: Bor"}
    assert_equal ["Ana", "Bor"], Transcription::KeyTerms.from(credits)
  end

  def test_from_dedupes_case_insensitively_keeping_first_spelling
    assert_equal ["Tilka"], terms("Pravljica o deklici", "Zgodba o deklici Tilka in njeni prijateljici TILKA.")
  end

  def test_from_ignores_digits_symbols_and_markup
    assert_equal ["Rozina"], terms("12", "Tu je <b>Rozina</b> = {x} [7] \\ 3.")
  end

  def test_from_caps_count_and_term_size
    many = (1..60).map { "Ime#{("a".ord + it % 26).chr * (it / 26 + 1)}x" }
    result = terms(nil, "Tu so " + many.map { "zdaj #{it}" }.join(", "))

    assert_equal many.first(Transcription::KeyTerms::MAX_TERMS), result
    # A run is cut to its first words within 50 chars and 5 words; a single
    # word over 50 chars is dropped.
    assert_equal ["Dolgoimenski Dolgoimenski Dolgoimenski"],
      terms(nil, "Tu je #{Array.new(8) { "Dolgoimenski" }.join(" ")} doma.")
    assert_equal ["Ana Bea Cene Dora Eva"], terms(nil, "Tu so Ana Bea Cene Dora Eva Fani doma.")
    assert_equal ["Rozina"], terms(nil, "Tu je R#{"o" * 60} in Rozina.")
  end

  def test_from_folds_format_characters_and_spaces
    assert_equal ["Rozina Kos"], terms(nil, "Tu je Rozina Kos​ doma.")
  end
end
