# frozen_string_literal: true

require_relative "../test_helper"
require "title_match"

class TestTitleMatch < Minitest::Test
  def test_stem_drops_subtitle_after_first_separator
    assert_equal "il lupo e il pastore", TitleMatch.stem("Il lupo e il pastore. Una favola di Esopo")
    assert_equal "il lupo e il pastore", TitleMatch.stem("Il lupo e il pastore — e altre favole")
    assert_equal "il lupo e il pastore", TitleMatch.stem("Il lupo e il pastore – e altre favole")
    assert_equal "il lupo e il pastore", TitleMatch.stem("Il lupo e il pastore - e altre favole")
    assert_equal "il lupo e il pastore", TitleMatch.stem("Il lupo e il pastore: e altre favole")
    assert_equal "il lupo e il pastore", TitleMatch.stem("Il lupo e il pastore | Esopo")
  end

  def test_stem_cuts_at_first_separator_of_any_kind
    assert_equal "la volpe", TitleMatch.stem("La volpe: e il corvo. Esopo")
  end

  # P28-7: a trailing bracketed note (an author, a source) is a subtitle too.
  def test_stem_drops_a_trailing_bracketed_note
    assert_equal "abuelita", TitleMatch.stem("Abuelita (Hans Christian Andersen)")
    assert_equal "il lupo e il pastore", TitleMatch.stem("Il lupo e il pastore [Esopo]")
  end

  def test_match_bracketed_author_on_one_side_matches
    assert TitleMatch.match?("Abuelita (Hans Christian Andersen)", "Abuelita")
  end

  # Two titles that both close with a note match only when the notes
  # match too: parts named in words stay apart.
  def test_match_two_bracketed_notes_must_match_each_other
    refute TitleMatch.match?("La bella addormentata (prima parte)", "La bella addormentata (seconda parte)")
    refute TitleMatch.match?("Sleeping Beauty [Part One]", "Sleeping Beauty [Part Two]")
    assert TitleMatch.match?("Abuelita (Andersen)", "Abuelita (H. C. Andersen)")
    assert TitleMatch.match?("Abuelita (Andersen)", "Abuelita (ANDERSEN)")
    assert TitleMatch.match?("Abuelita (Andersen)", "Abuelita (Hans Christian Andersen)"), "a note extended on re-post"
  end

  def test_match_a_note_without_letters_or_digits_is_no_note
    assert TitleMatch.match?("Il lupo e il pastore (…)", "Il lupo e il pastore (…)")
    assert TitleMatch.match?("Il lupo e il pastore (*)", "Il lupo e il pastore [-]")
    assert_nil TitleMatch.key("Il lupo e il pastore (…)").note
  end

  def test_match_bracketed_part_number_still_tells_parts_apart
    refute TitleMatch.match?("Pinocchio (2)", "Pinocchio (3)")
  end

  def test_stem_keeps_a_bracketed_note_that_holds_a_number
    assert_equal "il lupo e il pastore parte 1", TitleMatch.stem("Il lupo e il pastore (parte 1)")
  end

  def test_stem_title_that_is_only_a_bracket_falls_back_to_the_whole_title
    assert_equal "el gato", TitleMatch.stem("(El gato)")
  end

  def test_stem_folds_case_diacritics_and_punctuation
    assert_equal "la cigarra y la hormiga", TitleMatch.stem("¡La Cigarra y la Hormiga!")
    assert_equal "zlata ribica", TitleMatch.stem("Zlatá ribica")
  end

  def test_stem_short_stem_falls_back_to_whole_title
    assert_equal "zec 1 kornjaca", TitleMatch.stem("Zec - 1 kornjača")
  end

  def test_match_subtitle_extension_matches
    assert TitleMatch.match?("Il lupo e il pastore", "Il lupo e il pastore. Una favola di Esopo")
  end

  def test_match_different_story_same_opening_does_not_match
    refute TitleMatch.match?("Il lupo e il pastore", "Il lupo e i sette capretti")
  end

  def test_match_prefix_with_shorter_at_least_twelve_chars_matches
    assert TitleMatch.match?("Il lupo e il pastore", "Il lupo e il pastore e altre favole di Esopo")
  end

  def test_match_prefix_shorter_than_twelve_chars_does_not_match
    refute TitleMatch.match?("Il lupo e", "Il lupo e il cane dei vicini")
  end

  def test_match_token_set_jaccard_matches_reordered_title
    assert TitleMatch.match?("La volpe e l'uva — favola", "L'uva e la volpe")
  end

  def test_match_different_number_tokens_do_not_match
    refute TitleMatch.match?("Planeta Przyjaźni 1", "Planeta Przyjaźni 2")
    refute TitleMatch.match?("Pinocchio. Capitolo 1", "Pinocchio. Capitolo 2")
  end

  def test_match_counter_on_one_side_only_matches
    assert TitleMatch.match?("Il lupo e il pastore", "Il lupo e il pastore 291")
    assert TitleMatch.match?("Il lupo e il pastore 291", "Il lupo e il pastore")
  end

  # P16-6: a one-sided number is a counter only as the title's final token
  # within the compared stem; a chapter number past the stem is a part.
  def test_match_chapter_number_past_the_stem_does_not_match_unnumbered
    refute TitleMatch.match?("Pinocchio. Introduzione", "Pinocchio. Capitolo 1")
    refute TitleMatch.match?("Pinocchio. Capitolo 1", "Pinocchio. Introduzione")
  end

  def test_match_one_sided_number_not_final_does_not_match
    refute TitleMatch.match?("Il lupo e il pastore", "Il lupo e il pastore 2 e la volpe")
  end

  def test_match_part_numbers_on_both_sides_still_distinct
    refute TitleMatch.match?("Part 1", "Part 2")
  end

  def test_match_same_number_tokens_still_match
    assert TitleMatch.match?("Planeta Przyjaźni 2", "Planeta Przyjaźni 2 — bajka")
  end

  def test_match_sequel_without_numbers_still_matches
    assert TitleMatch.match?("L'investigatore Poldo", "L'investigatore Poldo ha colpito ancora")
  end

  def test_match_blank_titles_never_match
    refute TitleMatch.match?("", "")
    refute TitleMatch.match?(nil, "Il lupo e il pastore")
  end
end
