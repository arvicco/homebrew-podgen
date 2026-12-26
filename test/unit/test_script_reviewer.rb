# frozen_string_literal: true

require_relative "../test_helper"
require "agents/script_reviewer"

class TestScriptReviewer < Minitest::Test
  def setup
    @date = Date.new(2026, 4, 7) # Tuesday
    @research_data = [
      {
        topic: "Bitcoin market",
        findings: [
          { title: "Bitcoin hits $70K", url: "https://example.com/btc", summary: "Bitcoin rose to $70,000." }
        ]
      }
    ]
  end

  # --- check_weekday ---

  def test_check_weekday_correct_day_no_issue
    script = make_script(opening: "Tuesday, April 7th, and Bitcoin is up.")
    reviewer = build_reviewer

    corrected, issues = reviewer.run_deterministic_checks(script)

    weekday_issues = issues.select { |i| i[:check] == "weekday" }
    assert_empty weekday_issues
    assert_equal script[:segments].first[:text], corrected[:segments].first[:text]
  end

  def test_check_weekday_wrong_day_auto_fixes
    script = make_script(opening: "Saturday, April 7th, and Bitcoin is up.")
    reviewer = build_reviewer

    corrected, issues = reviewer.run_deterministic_checks(script)

    weekday_issues = issues.select { |i| i[:check] == "weekday" }
    assert_equal 1, weekday_issues.length
    assert_equal ScriptReviewer::BLOCKER, weekday_issues.first[:severity]
    assert weekday_issues.first[:auto_fixed]
    assert_includes weekday_issues.first[:message], "Saturday"
    assert_includes weekday_issues.first[:message], "Tuesday"
    assert_includes corrected[:segments].first[:text], "Tuesday, April 7th"
    refute_includes corrected[:segments].first[:text], "Saturday"
  end

  def test_check_weekday_without_suffix
    script = make_script(opening: "Friday, April 7 and Bitcoin is up.")
    reviewer = build_reviewer

    corrected, issues = reviewer.run_deterministic_checks(script)

    weekday_issues = issues.select { |i| i[:check] == "weekday" }
    assert_equal 1, weekday_issues.length
    assert_includes corrected[:segments].first[:text], "Tuesday, April 7"
  end

  def test_check_weekday_no_date_in_text_no_issue
    script = make_script(opening: "Welcome back. Bitcoin is up today.")
    reviewer = build_reviewer

    _, issues = reviewer.run_deterministic_checks(script)

    weekday_issues = issues.select { |i| i[:check] == "weekday" }
    assert_empty weekday_issues
  end

  def test_check_weekday_invalid_date_ignored
    script = make_script(opening: "Monday, February 30th and things happened.")
    reviewer = build_reviewer

    _, issues = reviewer.run_deterministic_checks(script)

    weekday_issues = issues.select { |i| i[:check] == "weekday" }
    assert_empty weekday_issues
  end

  def test_check_weekday_matching_adjacent_year_no_issue
    script = make_script(opening: "Wednesday, December 31, and Bitcoin closed the year.")
    reviewer = build_reviewer(date: Date.new(2026, 1, 2))

    corrected, issues = reviewer.run_deterministic_checks(script)

    assert_empty issues.select { |i| i[:check] == "weekday" }
    assert_equal script[:segments].first[:text], corrected[:segments].first[:text]
  end

  def test_check_weekday_wrong_in_every_nearby_year_fixed_to_nearest_year
    script = make_script(opening: "Monday, December 31, and Bitcoin closed the year.")
    reviewer = build_reviewer(date: Date.new(2026, 1, 2))

    corrected, issues = reviewer.run_deterministic_checks(script)

    assert_equal 1, issues.count { |i| i[:check] == "weekday" }
    assert_includes corrected[:segments].first[:text], "Wednesday, December 31"
  end

  def test_check_weekday_off_by_one_fitting_an_adjacent_year_still_fixed
    # 2025-11-04 is a Tuesday and 2027-11-04 a Thursday; the run date's own
    # year says Wednesday — an adjacent-year fit must not excuse the error.
    script = make_script(opening: "Tuesday, November 4, and Bitcoin is up.")
    reviewer = build_reviewer(date: Date.new(2026, 11, 3))

    corrected, issues = reviewer.run_deterministic_checks(script)

    assert_equal 1, issues.count { |i| i[:check] == "weekday" }
    assert_includes corrected[:segments].first[:text], "Wednesday, November 4"
  end

  # P16-5: a date about six months from the run date may be meant for
  # either year — reported, never rewritten.
  def test_check_weekday_far_from_run_date_reported_not_auto_fixed
    # 2026-01-01 is a Thursday, 2027-01-01 a Friday: Saturday fits neither.
    text = "Saturday, January 1, and the new rules take effect."
    script = make_script(opening: text)
    reviewer = build_reviewer(date: Date.new(2026, 7, 1))

    corrected, issues = reviewer.run_deterministic_checks(script)

    weekday_issues = issues.select { |i| i[:check] == "weekday" }
    assert_equal 1, weekday_issues.length
    refute weekday_issues.first[:auto_fixed]
    assert_equal ScriptReviewer::WARNING, weekday_issues.first[:severity]
    assert_includes weekday_issues.first[:message], "Saturday, January 1"
    assert_equal text, corrected[:segments].first[:text]
  end

  # Q-152 point 2: about six months out, a weekday right for the other
  # year (2027-01-01 is a Friday, 184 days after 2026-07-01) is no issue.
  def test_check_weekday_far_matching_other_year_within_window_no_issue
    text = "Friday, January 1, and the new rules take effect."
    script = make_script(opening: text)
    reviewer = build_reviewer(date: Date.new(2026, 7, 1))

    corrected, issues = reviewer.run_deterministic_checks(script)

    assert_empty issues.select { |i| i[:check] == "weekday" }
    assert_equal text, corrected[:segments].first[:text]
  end

  # A weekday with an explicit year is judged against that year only: a
  # correct historical date stays as written.
  def test_check_weekday_explicit_year_is_not_rewritten
    text = "On Tuesday, November 5, 2024, voters went to the polls."
    script = make_script(opening: text)

    corrected, issues = build_reviewer(date: Date.new(2026, 11, 14)).run_deterministic_checks(script)

    assert_empty issues.select { |i| i[:check] == "weekday" }
    assert_equal text, corrected[:segments].first[:text]
  end

  # A stated year near the run date is the episode's own date, not a
  # recalled event: a wrong weekday there is fixed like one without a year.
  def test_check_weekday_wrong_with_a_stated_year_near_the_run_date_is_fixed
    script = make_script(opening: "On Wednesday, December 24, 2026 the market closed early.")

    corrected, issues = build_reviewer(date: Date.new(2026, 12, 25)).run_deterministic_checks(script)

    assert_equal "On Thursday, December 24, 2026 the market closed early.", corrected[:segments].first[:text]
    weekday_issues = issues.select { |i| i[:check] == "weekday" }
    assert_equal [true], weekday_issues.map { |i| i[:auto_fixed] }
  end

  def test_check_weekday_wrong_with_explicit_year_reported_not_rewritten
    text = "On Thursday, November 5th 2024, voters went to the polls."
    script = make_script(opening: text)

    corrected, issues = build_reviewer(date: Date.new(2026, 11, 14)).run_deterministic_checks(script)

    weekday_issues = issues.select { |i| i[:check] == "weekday" }
    assert_equal 1, weekday_issues.length
    assert_equal ScriptReviewer::WARNING, weekday_issues.first[:severity]
    refute weekday_issues.first[:auto_fixed]
    assert_includes weekday_issues.first[:message], "Tuesday in 2024"
    assert_equal text, corrected[:segments].first[:text]
  end

  def test_check_weekday_does_not_mutate_original
    script = make_script(opening: "Saturday, April 7th, and Bitcoin is up.")
    original_text = script[:segments].first[:text].dup
    reviewer = build_reviewer

    reviewer.run_deterministic_checks(script)

    assert_equal original_text, script[:segments].first[:text]
  end

  # --- check_title_length ---

  def test_check_title_length_under_40_no_issue
    script = make_script(title: "Bitcoin Hits New High")
    reviewer = build_reviewer

    corrected, issues = reviewer.run_deterministic_checks(script)

    title_issues = issues.select { |i| i[:check] == "title_length" }
    assert_empty title_issues
    assert_equal "Bitcoin Hits New High", corrected[:title]
  end

  def test_check_title_length_exactly_40_no_issue
    title = "A" * 40
    script = make_script(title: title)
    reviewer = build_reviewer

    _, issues = reviewer.run_deterministic_checks(script)

    title_issues = issues.select { |i| i[:check] == "title_length" }
    assert_empty title_issues
  end

  def test_check_title_length_over_40_warns_and_keeps_title_whole
    title = "AI Power Plays, Bitcoin ETF Reversals, and the Tokenization Race"
    script = make_script(title: title)
    reviewer = build_reviewer

    corrected, issues = reviewer.run_deterministic_checks(script)

    title_issues = issues.select { |i| i[:check] == "title_length" }
    assert_equal 1, title_issues.length
    assert_equal ScriptReviewer::WARNING, title_issues.first[:severity]
    refute title_issues.first[:auto_fixed]
    assert_includes title_issues.first[:message], "64 chars"
    assert_equal title, corrected[:title]
  end

  # Regression (Q-32): a nil title raised NoMethodError on title.length.
  def test_check_title_length_nil_title_reports_one_missing_blocker
    script = make_script(title: nil)
    reviewer = build_reviewer

    _, issues = reviewer.run_deterministic_checks(script)

    title_issues = issues.select { |i| i[:segment] == "title" }
    assert_equal 1, title_issues.length
    assert_equal({severity: ScriptReviewer::BLOCKER, check: "title_missing", segment: "title",
                  message: "Title is missing", auto_fixed: false}, title_issues.first)
  end

  def test_check_title_length_blank_title_reports_one_missing_blocker
    script = make_script(title: "  ")
    reviewer = build_reviewer

    _, issues = reviewer.run_deterministic_checks(script)

    title_issues = issues.select { |i| i[:segment] == "title" }
    assert_equal 1, title_issues.length
    assert_equal "title_missing", title_issues.first[:check]
    assert_equal ScriptReviewer::BLOCKER, title_issues.first[:severity]
  end

  def test_check_title_length_empty_title_reports_one_missing_blocker
    script = make_script(title: "")
    reviewer = build_reviewer

    _, issues = reviewer.run_deterministic_checks(script)

    title_issues = issues.select { |i| i[:segment] == "title" }
    assert_equal ["title_missing"], title_issues.map { |i| i[:check] }
  end

  # Regression (fulgur_news 2026-10-11, P1-17): a 42-char title shipped to the
  # feed as "GPT-6's Interface Bet and the CFTC…" — half a headline. The
  # reviewer never cuts a title; a listener-visible title is always whole.
  def test_check_title_length_never_emits_an_ellipsis
    title = "GPT-6's Interface Bet and the CFTC Charter"
    script = make_script(title: title)
    reviewer = build_reviewer

    corrected, issues = reviewer.run_deterministic_checks(script)

    assert_equal title, corrected[:title]
    refute_includes corrected[:title], "…"
    assert issues.none? { |i| i[:severity] == ScriptReviewer::BLOCKER && i[:check] == "title_length" }
  end

  # --- check_stage_directions ---

  def test_check_stage_directions_removes_pause_phrase
    script = make_script(segments: [
      { name: "Opening", text: "That approach is smart. Two seconds pause here. Next topic." }
    ])
    reviewer = build_reviewer

    corrected, issues = reviewer.run_deterministic_checks(script)

    sd_issues = issues.select { |i| i[:check] == "stage_direction" }
    assert_equal 1, sd_issues.length
    assert sd_issues.first[:auto_fixed]
    assert_equal "That approach is smart. Next topic.", corrected[:segments].first[:text]
  end

  def test_check_stage_directions_removes_pause_at_end_of_text
    script = make_script(segments: [
      { name: "Opening", text: "That approach is smart. Two seconds pause here." }
    ])
    reviewer = build_reviewer

    corrected, issues = reviewer.run_deterministic_checks(script)

    sd_issues = issues.select { |i| i[:check] == "stage_direction" }
    assert_equal 1, sd_issues.length
    assert_equal "That approach is smart.", corrected[:segments].first[:text]
  end

  def test_check_stage_directions_removes_brackets
    script = make_script(segments: [
      { name: "Segment 1", text: "Big news today. [pause] And more news." }
    ])
    reviewer = build_reviewer

    corrected, issues = reviewer.run_deterministic_checks(script)

    sd_issues = issues.select { |i| i[:check] == "stage_direction" }
    assert_equal 1, sd_issues.length
    assert_equal "Big news today. And more news.", corrected[:segments].first[:text]
  end

  def test_check_stage_directions_removes_parens
    script = make_script(segments: [
      { name: "Segment 1", text: "Consider this. (brief pause) Moving on." }
    ])
    reviewer = build_reviewer

    corrected, issues = reviewer.run_deterministic_checks(script)

    sd_issues = issues.select { |i| i[:check] == "stage_direction" }
    assert_equal 1, sd_issues.length
    assert_equal "Consider this. Moving on.", corrected[:segments].first[:text]
  end

  def test_check_stage_directions_bare_beat_in_parens_removed
    script = make_script(segments: [
      { name: "Segment 1", text: "Markets rose. (beat) Then they fell." }
    ])
    reviewer = build_reviewer

    corrected, issues = reviewer.run_deterministic_checks(script)

    assert_equal 1, issues.count { |i| i[:check] == "stage_direction" }
    assert_equal "Markets rose. Then they fell.", corrected[:segments].first[:text]
  end

  def test_check_stage_directions_timed_and_adverb_parens_removed
    [
      "(two-second pause)", "(3-second pause)", "(3 second pause)",
      "(laughs softly)", "(sighs heavily)", "(pause for effect)", "(Pause.)",
      "(laughs warmly)", "(soft laugh)", "(quiet laugh)", "(pregnant pause)", "(momentary pause)"
    ].each do |direction|
      script = make_script(segments: [
        { name: "Segment 1", text: "Markets rose. #{direction} Then they fell." }
      ])
      corrected, issues = build_reviewer.run_deterministic_checks(script)

      assert_equal 1, issues.count { |i| i[:check] == "stage_direction" }, direction
      assert_equal "Markets rose. Then they fell.", corrected[:segments].first[:text], direction
    end
  end

  def test_check_stage_directions_content_parenthetical_kept
    text = "Rates held (after a long pause in hikes) this month."
    script = make_script(segments: [{ name: "Segment 1", text: text }])
    reviewer = build_reviewer

    corrected, issues = reviewer.run_deterministic_checks(script)

    assert_empty issues.select { |i| i[:check] == "stage_direction" }
    assert_equal text, corrected[:segments].first[:text]
  end

  def test_check_stage_directions_phrase_inside_a_sentence_kept
    text = "The Fed's long pause on rates ended. Revenue hit $5B (which beat estimates) this quarter."
    script = make_script(segments: [{ name: "Opening", text: text }])
    reviewer = build_reviewer

    corrected, issues = reviewer.run_deterministic_checks(script)

    assert_empty issues.select { |i| i[:check] == "stage_direction" }
    assert_equal text, corrected[:segments].first[:text]
  end

  def test_check_stage_directions_standalone_phrase_sentence_removed
    script = make_script(segments: [
      { name: "Opening", text: "Rates held steady. Long pause. Then the market moved." }
    ])
    reviewer = build_reviewer

    corrected, _ = reviewer.run_deterministic_checks(script)

    assert_equal "Rates held steady. Then the market moved.", corrected[:segments].first[:text]
  end

  def test_check_stage_directions_bracketed_phrase_removed
    script = make_script(segments: [
      { name: "Opening", text: "Rates held steady. [long pause] Then the market moved." }
    ])
    reviewer = build_reviewer

    corrected, _ = reviewer.run_deterministic_checks(script)

    assert_equal "Rates held steady. Then the market moved.", corrected[:segments].first[:text]
  end

  # P16-5: a standalone direction after a sentence-ending closing quote or
  # an ellipsis is a sentence start too.
  def test_check_stage_directions_phrase_after_quote_or_ellipsis_removed
    {
      %(The chair said "we wait." Long pause. Then the market moved.) =>
        %(The chair said "we wait." Then the market moved.),
      "The chair said \u201cwe wait.\u201d Long pause. Then the market moved." =>
        "The chair said \u201cwe wait.\u201d Then the market moved.",
      "Rates held\u2026 Long pause. Then the market moved." =>
        "Rates held\u2026 Then the market moved."
    }.each do |text, expected|
      script = make_script(segments: [{ name: "Opening", text: text }])
      corrected, issues = build_reviewer.run_deterministic_checks(script)

      assert_equal 1, issues.count { |i| i[:check] == "stage_direction" }, text
      assert_equal expected, corrected[:segments].first[:text]
    end
  end

  # CRPR round 1 (P16-5): a direction phrase that opens a dash clause is
  # content; the quote anchor never reaches past it.
  def test_check_stage_directions_phrase_after_quote_then_dash_kept
    text = %(The chair said "we wait." Long pause — the Fed's sixth — ended.)
    script = make_script(segments: [{ name: "Opening", text: text }])
    corrected, issues = build_reviewer.run_deterministic_checks(script)

    assert_empty issues.select { |i| i[:check] == "stage_direction" }
    assert_equal text, corrected[:segments].first[:text]
  end

  # P16-5: a parenthetical is a direction only when every token is a cue,
  # a duration/modifier or a listed adverb; content holding a cue word stays.
  def test_check_stage_directions_content_parentheticals_with_cue_word_kept
    [
      "(pause likely)", "(Q3 beat)", "(EPS beat)", "(rate pause)",
      "(the long wait)", "(beat weekly)"
    ].each do |paren|
      text = "Markets rose #{paren} this quarter."
      script = make_script(segments: [{ name: "Segment 1", text: text }])
      corrected, issues = build_reviewer.run_deterministic_checks(script)

      assert_empty issues.select { |i| i[:check] == "stage_direction" }, paren
      assert_equal text, corrected[:segments].first[:text], paren
    end
  end

  def test_check_stage_directions_listed_adverb_parens_removed
    %w[softly heavily quietly nervously briefly].each do |adverb|
      script = make_script(segments: [
        { name: "Segment 1", text: "Markets rose. (laughs #{adverb}) Then they fell." }
      ])
      corrected, _ = build_reviewer.run_deterministic_checks(script)

      assert_equal "Markets rose. Then they fell.", corrected[:segments].first[:text], adverb
    end
  end

  # Q-152 point 7 (pinned as accepted): a direction ended by a dash is not
  # removed — no rule tells "Long pause — " (a direction) from "Long
  # pause — the Fed's sixth — ended." (content), so both stay.
  def test_check_stage_directions_dash_ended_phrase_kept
    ["Long pause — the Fed's sixth — ended.", "Rates held. Long pause — then markets rallied."].each do |text|
      script = make_script(segments: [{ name: "Opening", text: text }])

      corrected, issues = build_reviewer.run_deterministic_checks(script)

      assert_empty issues.select { |i| i[:check] == "stage_direction" }, text
      assert_equal text, corrected[:segments].first[:text]
    end
  end

  # The cleanup after a removal touches only the place of the removal:
  # paragraph breaks (the TTS splitter's first cut), ellipses and dotted
  # names elsewhere in the segment stay as written.
  def test_check_stage_directions_removal_keeps_paragraphs_ellipses_and_dotted_names
    text = "Node.js shipped a release... and then?\n\nMarkets rose. (beat) Then they fell.\n\nThe end."
    script = make_script(segments: [{ name: "Segment 1", text: text }])

    corrected, issues = build_reviewer.run_deterministic_checks(script)

    assert_equal 1, issues.count { |i| i[:check] == "stage_direction" }
    assert_equal "Node.js shipped a release... and then?\n\nMarkets rose. Then they fell.\n\nThe end.",
      corrected[:segments].first[:text]
  end

  def test_check_stage_directions_paragraph_of_a_direction_alone_removed_with_its_break
    text = "First paragraph.\n\nPause here.\n\nSecond paragraph.\n\n[pause]"
    script = make_script(segments: [{ name: "Segment 1", text: text }])

    corrected, _ = build_reviewer.run_deterministic_checks(script)

    assert_equal "First paragraph.\n\nSecond paragraph.", corrected[:segments].first[:text]
  end

  def test_check_stage_directions_direction_line_under_text_keeps_the_paragraph_break
    text = "Intro ends.\n[pause]\n\nNext paragraph.\nSame paragraph.\n[pause]\nStill the same."
    script = make_script(segments: [{ name: "Segment 1", text: text }])

    corrected, _ = build_reviewer.run_deterministic_checks(script)

    assert_equal "Intro ends.\n\nNext paragraph.\nSame paragraph.\nStill the same.", corrected[:segments].first[:text]
  end

  # Direction lines in a row are one gap: the largest break before, between
  # or after them stays.
  def test_check_stage_directions_consecutive_direction_lines_keep_the_paragraph_break
    {
      "A.\n[pause]\n(beat)\n\nB." => "A.\n\nB.",
      "A.\n\n[pause]\n(beat)\nB." => "A.\n\nB.",
      "A.\n[pause]\n\n(beat)\nB." => "A.\n\nB.",
      "A.\n[pause]\n(beat)\nB." => "A.\nB.",
      "[pause]\n(beat)\n\nB." => "B."
    }.each do |text, expected|
      script = make_script(segments: [{ name: "Segment 1", text: text }])

      corrected, _ = build_reviewer.run_deterministic_checks(script)

      assert_equal expected, corrected[:segments].first[:text], text.inspect
    end
  end

  # The language-script checks call no model, so they need no API key: a
  # show whose other languages come from another vendor can still run them.
  def test_check_language_script_runs_without_a_client_and_logs_each_fix
    logger = Struct.new(:messages) { def log(msg) = messages << msg }.new([])
    script = make_script(segments: [{ name: "Segment 1", text: "Buon **giorno**. [pause] Ciao." }])

    checked = Anthropic::Client.stub(:new, ->(**) { flunk "no client is needed" }) do
      ScriptReviewer.check_language_script(script, lang_code: "it", logger: logger)
    end

    assert_equal "Buon giorno. Ciao.", checked[:segments].first[:text]
    assert_includes logger.messages, "  WARNING (it): [markdown] Markdown formatting stripped from segment text [auto-fixed]"
    assert_includes logger.messages, "  WARNING (it): [stage_direction] Stage direction removed from segment text [auto-fixed]"
  end

  def test_check_stage_directions_clean_text_no_issue
    script = make_script(segments: [
      { name: "Opening", text: "Bitcoin rallied to $70,000 on strong ETF inflows." }
    ])
    reviewer = build_reviewer

    corrected, issues = reviewer.run_deterministic_checks(script)

    sd_issues = issues.select { |i| i[:check] == "stage_direction" }
    assert_empty sd_issues
    assert_equal script[:segments].first[:text], corrected[:segments].first[:text]
  end

  def test_check_stage_directions_preserves_decimals
    # Regression test: decimals like $30.6 million must NOT be split into "$30. 6 million"
    script = make_script(segments: [
      { name: "Opening", text: "Morgan Stanley's ETF pulled in about $30.6 million on day one." },
      { name: "Mining", text: "Hashrate dropped 5.8 percent in Q1, with prices at 27.89 dollars per petahash." }
    ])
    reviewer = build_reviewer

    corrected, issues = reviewer.run_deterministic_checks(script)

    sd_issues = issues.select { |i| i[:check] == "stage_direction" }
    assert_empty sd_issues, "Decimals must not trigger false stage_direction issues"
    assert_equal script[:segments][0][:text], corrected[:segments][0][:text]
    assert_equal script[:segments][1][:text], corrected[:segments][1][:text]
  end

  def test_check_stage_directions_preserves_abbreviations
    # Regression test: U.S., e.g., i.e. must NOT be split into "U. S."
    script = make_script(segments: [
      { name: "Opening", text: "The U.S. Treasury issued a notice. U.S. lenders remain cautious." }
    ])
    reviewer = build_reviewer

    corrected, issues = reviewer.run_deterministic_checks(script)

    sd_issues = issues.select { |i| i[:check] == "stage_direction" }
    assert_empty sd_issues, "Abbreviations must not trigger false stage_direction issues"
    assert_equal script[:segments].first[:text], corrected[:segments].first[:text]
  end

  # --- check_markdown ---

  def test_check_markdown_bold_stripped
    script = make_script(segments: [
      { name: "Segment 1", text: "This is **very important** news." }
    ])
    reviewer = build_reviewer

    corrected, issues = reviewer.run_deterministic_checks(script)

    md_issues = issues.select { |i| i[:check] == "markdown" }
    assert_equal 1, md_issues.length
    assert md_issues.first[:auto_fixed]
    assert_equal "This is very important news.", corrected[:segments].first[:text]
  end

  def test_check_markdown_links_stripped
    script = make_script(segments: [
      { name: "Segment 1", text: "According to [CoinDesk](https://coindesk.com), Bitcoin rose." }
    ])
    reviewer = build_reviewer

    corrected, _ = reviewer.run_deterministic_checks(script)

    assert_equal "According to CoinDesk, Bitcoin rose.", corrected[:segments].first[:text]
  end

  def test_check_markdown_code_stripped
    script = make_script(segments: [
      { name: "Segment 1", text: "The `STRC` token surged." }
    ])
    reviewer = build_reviewer

    corrected, _ = reviewer.run_deterministic_checks(script)

    assert_equal "The STRC token surged.", corrected[:segments].first[:text]
  end

  def test_check_markdown_italic_stripped
    script = make_script(segments: [{ name: "Segment 1", text: "This is *very* important." }])

    corrected, _ = build_reviewer.run_deterministic_checks(script)

    assert_equal "This is very important.", corrected[:segments].first[:text]
  end

  # Italics need a non-space character next to each asterisk; spaced
  # asterisks are arithmetic, not markup.
  def test_check_markdown_spaced_asterisks_kept
    text = "The formula is 5 * 3 * 2, which gives 30."
    script = make_script(segments: [{ name: "Segment 1", text: text }])

    corrected, issues = build_reviewer.run_deterministic_checks(script)

    assert_empty issues.select { |i| i[:check] == "markdown" }
    assert_equal text, corrected[:segments].first[:text]
  end

  def test_check_markdown_asterisks_inside_words_kept
    text = "Shares of Q*Mart rose, and Q*Mart users cheered."
    script = make_script(segments: [{ name: "Segment 1", text: text }])

    corrected, _ = build_reviewer.run_deterministic_checks(script)

    assert_equal text, corrected[:segments].first[:text]
  end

  def test_check_markdown_clean_text_no_issue
    script = make_script(segments: [
      { name: "Opening", text: "Plain text with no formatting at all." }
    ])
    reviewer = build_reviewer

    _, issues = reviewer.run_deterministic_checks(script)

    md_issues = issues.select { |i| i[:check] == "markdown" }
    assert_empty md_issues
  end

  # --- check_forbidden_phrases ---

  def test_check_forbidden_phrases_detected
    script = make_script(segments: [
      { name: "Opening", text: "In today's episode, we cover Bitcoin." }
    ])
    reviewer = build_reviewer

    _, issues = reviewer.run_deterministic_checks(script)

    fp_issues = issues.select { |i| i[:check] == "forbidden_phrase" }
    assert_equal 1, fp_issues.length
    assert_equal ScriptReviewer::WARNING, fp_issues.first[:severity]
    refute fp_issues.first[:auto_fixed]
    assert_includes fp_issues.first[:message], "today's episode"
  end

  def test_check_forbidden_phrases_multiple_detected
    script = make_script(segments: [
      { name: "Opening", text: "In today's episode, let's dive in. Stay tuned!" }
    ])
    reviewer = build_reviewer

    _, issues = reviewer.run_deterministic_checks(script)

    fp_issues = issues.select { |i| i[:check] == "forbidden_phrase" }
    assert_equal 3, fp_issues.length
  end

  def test_check_forbidden_phrases_none_found
    script = make_script(segments: [
      { name: "Opening", text: "Bitcoin rallied to $70,000 on strong ETF inflows." }
    ])
    reviewer = build_reviewer

    _, issues = reviewer.run_deterministic_checks(script)

    fp_issues = issues.select { |i| i[:check] == "forbidden_phrase" }
    assert_empty fp_issues
  end

  def test_check_forbidden_phrases_detects_hallucinated_host_name
    script = make_script(segments: [
      { name: "Wrap-Up", text: "That's all for today. I'm Alex, and this has been Fulgur News." }
    ])
    reviewer = build_reviewer

    _, issues = reviewer.run_deterministic_checks(script)

    fp_issues = issues.select { |i| i[:check] == "forbidden_phrase" }
    assert_equal 1, fp_issues.length
    assert_includes fp_issues.first[:message], "I'm Alex"
  end

  # --- check_number_format ---

  def test_check_number_format_spelled_out_detected
    script = make_script(segments: [
      { name: "Segment 1", text: "They raised four hundred million dollars and invested two billion more." }
    ])
    reviewer = build_reviewer

    _, issues = reviewer.run_deterministic_checks(script)

    nf_issues = issues.select { |i| i[:check] == "number_format" }
    assert_equal 1, nf_issues.length
    assert_includes nf_issues.first[:message], "2 spelled-out"
  end

  def test_check_number_format_digits_no_issue
    script = make_script(segments: [
      { name: "Segment 1", text: "They raised $400 million and invested $2 billion more." }
    ])
    reviewer = build_reviewer

    _, issues = reviewer.run_deterministic_checks(script)

    nf_issues = issues.select { |i| i[:check] == "number_format" }
    assert_empty nf_issues
  end

  def test_check_number_format_many_triggers_warning
    script = make_script(segments: [
      { name: "Segment 1", text: "One hundred million here. Two billion there. Three thousand users. Five hundred transactions." }
    ])
    reviewer = build_reviewer

    _, issues = reviewer.run_deterministic_checks(script)

    nf_issues = issues.select { |i| i[:check] == "number_format" }
    assert_equal 1, nf_issues.length
    assert_equal ScriptReviewer::WARNING, nf_issues.first[:severity]
  end

  def test_check_number_format_few_triggers_nit
    script = make_script(segments: [
      { name: "Segment 1", text: "About one hundred users signed up." }
    ])
    reviewer = build_reviewer

    _, issues = reviewer.run_deterministic_checks(script)

    nf_issues = issues.select { |i| i[:check] == "number_format" }
    assert_equal 1, nf_issues.length
    assert_equal ScriptReviewer::NIT, nf_issues.first[:severity]
  end

  # --- check_priority_urls ---

  def test_check_priority_urls_all_present_no_issue
    script = make_script(
      sources: [{ title: "BTC article", url: "https://example.com/btc" }]
    )
    reviewer = build_reviewer(priority_urls: ["https://example.com/btc"])

    _, issues = reviewer.run_deterministic_checks(script)

    pu_issues = issues.select { |i| i[:check] == "priority_url" }
    assert_empty pu_issues
  end

  def test_check_priority_urls_missing_blocker
    script = make_script(
      sources: [{ title: "BTC article", url: "https://example.com/btc" }]
    )
    reviewer = build_reviewer(priority_urls: ["https://other.com/missing"])

    _, issues = reviewer.run_deterministic_checks(script)

    pu_issues = issues.select { |i| i[:check] == "priority_url" }
    assert_equal 1, pu_issues.length
    assert_equal ScriptReviewer::BLOCKER, pu_issues.first[:severity]
    refute pu_issues.first[:auto_fixed]
    assert_includes pu_issues.first[:message], "other.com/missing"
  end

  def test_check_priority_urls_matches_with_different_scheme
    script = make_script(
      sources: [{ title: "Article", url: "https://example.com/btc" }]
    )
    reviewer = build_reviewer(priority_urls: ["http://example.com/btc"])

    _, issues = reviewer.run_deterministic_checks(script)

    pu_issues = issues.select { |i| i[:check] == "priority_url" }
    assert_empty pu_issues
  end

  def test_check_priority_urls_finds_in_segment_sources
    script = make_script(
      sources: [],
      segments: [
        { name: "Seg 1", text: "News.", sources: [{ title: "A", url: "https://example.com/btc" }] }
      ]
    )
    reviewer = build_reviewer(priority_urls: ["https://example.com/btc"])

    _, issues = reviewer.run_deterministic_checks(script)

    pu_issues = issues.select { |i| i[:check] == "priority_url" }
    assert_empty pu_issues
  end

  def test_check_priority_urls_empty_no_issue
    script = make_script
    reviewer = build_reviewer(priority_urls: [])

    _, issues = reviewer.run_deterministic_checks(script)

    pu_issues = issues.select { |i| i[:check] == "priority_url" }
    assert_empty pu_issues
  end

  # --- Integration: multiple fixes ---

  def test_review_deterministic_applies_multiple_fixes
    script = make_script(
      title: "AI Power Plays, Bitcoin ETF Reversals, and the Tokenization Race",
      opening: "Saturday, April 7th. Big news today. [pause] Let's go."
    )
    reviewer = build_reviewer

    corrected, issues = reviewer.run_deterministic_checks(script)

    assert_equal "AI Power Plays, Bitcoin ETF Reversals, and the Tokenization Race", corrected[:title]
    assert_includes corrected[:segments].first[:text], "Tuesday"
    refute_includes corrected[:segments].first[:text], "[pause]"
    assert issues.length >= 3 # weekday + title + stage direction
  end

  def test_review_deterministic_does_not_mutate_original
    script = make_script(
      title: "Very Long Title That Exceeds Forty Characters Limit",
      opening: "Saturday, April 7th."
    )
    original_title = script[:title].dup
    original_text = script[:segments].first[:text].dup
    reviewer = build_reviewer

    reviewer.run_deterministic_checks(script)

    assert_equal original_title, script[:title]
    assert_equal original_text, script[:segments].first[:text]
  end

  # --- AI review (mocked) ---

  def test_review_ai_review_failure_without_logger_prints_to_stderr
    reviewer = build_reviewer
    reviewer.define_singleton_method(:run_ai_review) { |_| raise "401 revoked" }

    _out, err = capture_io { reviewer.review(make_script) }

    assert_includes err, "[ScriptReviewer] Warning: AI review failed: RuntimeError: 401 revoked"
  end

  def test_review_ai_review_failure_records_run_warning
    reviewer = build_reviewer
    reviewer.define_singleton_method(:run_ai_review) { |_| raise "401 revoked" }
    logger = Dir.mktmpdir do |dir|
      PodcastAgent::Logger.new(log_path: File.join(dir, "rv.log"), verbosity: :quiet).tap do |l|
        reviewer.instance_variable_set(:@logger, l)
        reviewer.review(make_script)
      end
    end

    assert_equal 1, logger.logged_warnings.size
    assert_match(/\[ScriptReviewer\] Warning: AI review failed: RuntimeError: 401 revoked/, logger.logged_warnings.first)
  end

  def test_ai_review_returns_structured_issues
    reviewer = build_reviewer
    mock_issues = [
      ReviewIssue.new(severity: "BLOCKER", check: "hallucination",
                      segment: "Segment 1", message: "Fabricated statistic about ETF inflows")
    ]
    mock_review = ScriptReview.new(
      issues: mock_issues,
      overall_assessment: "Script has factual issues"
    )

    mock_message = stub_api_message(mock_review)

    mock_client = Minitest::Mock.new
    mock_client.expect(:messages, mock_client)
    mock_client.expect(:create, mock_message, [], model: String, max_tokens: Integer,
                       system: String, messages: Array, output_config: Hash, request_options: Hash)

    reviewer.instance_variable_set(:@client, mock_client)

    script = make_script
    issues = reviewer.send(:run_ai_review, script)

    assert_equal 1, issues.length
    assert_equal "BLOCKER", issues.first[:severity]
    assert_equal "hallucination", issues.first[:check]
    assert_includes issues.first[:message], "ETF inflows"
    refute issues.first[:auto_fixed]
  end

  # The AI review's severity is free text: a mixed-case "Blocker" is read
  # as BLOCKER, so the review fails and the script is sent back.
  def test_review_mixed_case_ai_blocker_fails_the_review
    reviewer = build_reviewer
    review = ScriptReview.new(
      issues: [ReviewIssue.new(severity: " Blocker ", check: "hallucination", segment: "Opening", message: "Made up")],
      overall_assessment: "One fabricated claim"
    )
    reviewer.instance_variable_set(:@client, FakeReviewClient.new([parsed_message(review)]))

    result = nil
    capture_io { result = reviewer.review(make_script) }

    refute result[:passed]
    assert_equal [ScriptReviewer::BLOCKER], result[:issues].select { |i| i[:check] == "hallucination" }.map { |i| i[:severity] }
  end

  # --- run_language_script_checks (non-primary language scripts) ---

  def test_language_script_checks_fix_markup_and_skip_primary_only_checks
    script = make_script(title: "Un titolo molto lungo che supera di gran lunga quaranta caratteri",
      segments: [
        { name: "Apertura", text: "Saturday, April 7th. Una notizia **importante**. [pause] Poi altro." },
        { name: "Chiusura", text: "Four hundred million, five hundred million, six hundred million, seven hundred million. Stay tuned." }
      ])
    reviewer = ScriptReviewer.new(date: @date, research_data: [], priority_urls: ["https://example.com/missing"],
      guidelines: LENGTH_GUIDELINES, logger: nil)

    corrected, issues = reviewer.run_language_script_checks(script)

    assert_equal %w[markdown stage_direction], issues.map { |i| i[:check] }.sort
    assert issues.all? { |i| i[:severity] == ScriptReviewer::WARNING && i[:auto_fixed] }
    assert_equal "Saturday, April 7th. Una notizia importante. Poi altro.", corrected[:segments].first[:text]
    assert_equal script[:segments].last[:text], corrected[:segments].last[:text]
  end

  def test_ai_review_empty_issues_on_good_script
    reviewer = build_reviewer
    mock_review = ScriptReview.new(
      issues: [],
      overall_assessment: "Script looks good"
    )

    mock_message = stub_api_message(mock_review)

    mock_client = Minitest::Mock.new
    mock_client.expect(:messages, mock_client)
    mock_client.expect(:create, mock_message, [], model: String, max_tokens: Integer,
                       system: String, messages: Array, output_config: Hash, request_options: Hash)

    reviewer.instance_variable_set(:@client, mock_client)

    script = make_script
    issues = reviewer.send(:run_ai_review, script)

    assert_empty issues
  end

  # --- AI review truncation: one retry at a doubled cap (P8-0, Q-84) ---

  def test_run_ai_review_truncated_then_parses_retries_once_with_larger_cap
    reviewer = build_reviewer
    good = ScriptReview.new(issues: [], overall_assessment: "fine")
    client = FakeReviewClient.new([truncated_message, parsed_message(good)])
    reviewer.instance_variable_set(:@client, client)

    _out, err = capture_io { @issues = reviewer.send(:run_ai_review, make_script) }

    assert_equal 2, client.calls.size
    assert_operator client.calls[1][:max_tokens], :>, client.calls[0][:max_tokens]
    assert_equal 2 * client.calls[0][:max_tokens], client.calls[1][:max_tokens]
    assert_empty @issues
    refute_includes err, "Warning"
  end

  def test_run_ai_review_parses_first_time_makes_exactly_one_call
    reviewer = build_reviewer
    good = ScriptReview.new(issues: [], overall_assessment: "fine")
    client = FakeReviewClient.new([parsed_message(good)])
    reviewer.instance_variable_set(:@client, client)

    capture_io { reviewer.send(:run_ai_review, make_script) }

    assert_equal 1, client.calls.size
    assert_equal ScriptReviewer::MAX_TOKENS, client.calls[0][:max_tokens]
  end

  def test_review_truncated_twice_warns_once_naming_max_tokens_and_final_cap
    reviewer = build_reviewer
    client = FakeReviewClient.new([truncated_message, truncated_message])
    reviewer.instance_variable_set(:@client, client)

    _out, err = capture_io { @result = reviewer.review(make_script) }

    assert_equal 2, client.calls.size
    warnings = err.lines.grep(/Warning/)
    assert_equal 1, warnings.size
    assert_includes warnings.first, "max_tokens"
    assert_includes warnings.first, (2 * ScriptReviewer::MAX_TOKENS).to_s
    assert @result[:passed], "warn-never-cut: a failed AI review does not fail the script"
  end

  def test_run_ai_review_retry_runs_with_its_own_bounded_request_budget
    reviewer = build_reviewer
    good = ScriptReview.new(issues: [], overall_assessment: "fine")
    client = FakeReviewClient.new([truncated_message, parsed_message(good)])
    reviewer.instance_variable_set(:@client, client)

    capture_io { reviewer.send(:run_ai_review, make_script) }

    assert_equal({ timeout: AnthropicClient::REQUEST_TIMEOUT, max_retries: 1 }, client.calls[0][:request_options],
      "the first call carries the shared bound (P10-1)")
    assert_equal({ timeout: 420, max_retries: 0 }, client.calls[1][:request_options])
    assert_equal ScriptReviewer::RETRY_REQUEST_OPTIONS, client.calls[1][:request_options]
  end

  def test_review_retry_timeout_is_not_retried_and_warns_once
    reviewer = build_reviewer
    reviewer.define_singleton_method(:sleep) { |_| nil }
    timeout = Anthropic::Errors::APITimeoutError.new(url: URI("https://api.anthropic.com/v1/messages"))
    client = FakeReviewClient.new([truncated_message, timeout, timeout, timeout])
    reviewer.instance_variable_set(:@client, client)

    _out, err = capture_io { @result = reviewer.review(make_script) }

    assert_equal 2, client.calls.size
    assert_equal 1, err.lines.grep(/Warning/).size
    assert @result[:passed]
  end

  def test_ai_review_prompt_includes_research_data
    reviewer = build_reviewer

    script = make_script
    user_msg = reviewer.send(:build_review_user_message, script)

    assert_includes user_msg, "Bitcoin hits $70K"
    assert_includes user_msg, "example.com/btc"
    assert_includes user_msg, "Bitcoin rose to $70,000"
  end

  def test_ai_review_prompt_includes_date
    reviewer = build_reviewer

    prompt = reviewer.send(:build_review_system_prompt)

    assert_includes prompt, "2026-04-07"
    assert_includes prompt, "Tuesday"
  end

  # --- check_spoken_length ---

  LENGTH_GUIDELINES = "## Format\n- Target length: 11–13 minutes\n"

  def length_reviewer(guidelines)
    ScriptReviewer.new(date: @date, research_data: @research_data, guidelines: guidelines, logger: nil)
  end

  def script_of_chars(count)
    make_script(segments: [{ name: "Opening", text: "a" * (count - 100) }, { name: "Wrap-Up", text: "b" * 100 }])
  end

  def test_check_spoken_length_over_budget_warns_with_count_and_budget
    _, issues = length_reviewer(LENGTH_GUIDELINES).run_deterministic_checks(script_of_chars(12_345))

    length_issues = issues.select { |i| i[:check] == "spoken_length" }
    assert_equal 1, length_issues.length
    issue = length_issues.first
    assert_equal ScriptReviewer::WARNING, issue[:severity]
    refute issue[:auto_fixed]
    assert_includes issue[:message], "12,345"
    assert_includes issue[:message], "9,200–10,900 characters (11–13 minutes)"
  end

  def test_check_spoken_length_under_budget_warns
    _, issues = length_reviewer(LENGTH_GUIDELINES).run_deterministic_checks(script_of_chars(8_000))

    length_issues = issues.select { |i| i[:check] == "spoken_length" }
    assert_equal [ScriptReviewer::WARNING], length_issues.map { |i| i[:severity] }
    assert_includes length_issues.first[:message], "8,000"
  end

  def test_check_spoken_length_within_budget_no_issue
    _, issues = length_reviewer(LENGTH_GUIDELINES).run_deterministic_checks(script_of_chars(10_000))

    assert_empty issues.select { |i| i[:check] == "spoken_length" }
  end

  def test_check_spoken_length_without_target_length_no_issue
    _, issues = build_reviewer.run_deterministic_checks(script_of_chars(20_000))

    assert_empty issues.select { |i| i[:check] == "spoken_length" }
  end

  # --- normalize_url / urls_match? (characterization, private) ---

  def test_normalize_url_strips_scheme_trailing_slash_and_case
    reviewer = build_reviewer
    assert_equal "example.com/path", reviewer.send(:normalize_url, "https://Example.com/Path/")
  end

  def test_normalize_url_http_and_https_equivalent
    reviewer = build_reviewer
    assert_equal reviewer.send(:normalize_url, "http://example.com/a"),
      reviewer.send(:normalize_url, "https://example.com/a")
  end

  def test_urls_match_scheme_and_trailing_slash_equivalent
    reviewer = build_reviewer
    assert reviewer.send(:urls_match?, "http://example.com/a", "https://example.com/a/")
  end

  def test_urls_match_different_paths_do_not_match
    reviewer = build_reviewer
    refute reviewer.send(:urls_match?, "https://example.com/a", "https://example.com/b")
  end

  def test_urls_match_uppercase_scheme_is_stripped
    reviewer = build_reviewer
    assert reviewer.send(:urls_match?, "HTTPS://example.com/a", "https://example.com/a")
  end

  private

  def make_script(title: "Bitcoin Hits New High", opening: nil, segments: nil, sources: nil)
    segs = segments || [
      { name: "Opening", text: opening || "Tuesday, April 7th, and Bitcoin is rallying." },
      { name: "Bitcoin Rally", text: "Bitcoin surged past $70,000 on strong ETF inflows." },
      { name: "Wrap-Up", text: "That's all for today." }
    ]
    {
      title: title,
      segments: segs,
      sources: sources || [{ title: "BTC article", url: "https://example.com/btc" }]
    }
  end

  def build_reviewer(priority_urls: [], date: @date)
    ScriptReviewer.new(
      date: date,
      research_data: @research_data,
      priority_urls: priority_urls,
      guidelines: "Test guidelines",
      logger: nil
    )
  end

  UsageStub = Struct.new(:input_tokens, :output_tokens, :cache_creation_input_tokens, :cache_read_input_tokens)

  FakeMessage = Struct.new(:parsed_output, :stop_reason, :usage, :model, :content)

  # Records each messages.create kwargs; returns the queued responses in order.
  class FakeReviewClient
    attr_reader :calls

    def initialize(responses)
      @responses = responses
      @calls = []
    end

    def messages = self

    def create(**kwargs)
      @calls << kwargs
      response = @responses.fetch(@calls.size - 1)
      raise response if response.is_a?(Exception)

      response
    end
  end

  # Thinking-only / cut JSON: no parsed output, stopped at the cap.
  def truncated_message
    FakeMessage.new(nil, "max_tokens", UsageStub.new(100, 4096, 0, 0), "claude-opus-5-5", [])
  end

  def parsed_message(review)
    FakeMessage.new(review, "end_turn", UsageStub.new(100, 50, 0, 0), "claude-opus-5-5", [])
  end

  def stub_api_message(parsed_output)
    msg = Minitest::Mock.new
    msg.expect(:parsed_output, parsed_output)
    msg.expect(:stop_reason, "end_turn")
    msg.expect(:usage, UsageStub.new(100, 50, 0, 0))
    msg.expect(:model, "claude-opus-4-7")
    msg
  end
end
