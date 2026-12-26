# frozen_string_literal: true

require "date"
require_relative "../anthropic_client"
require_relative "../loggable"
require_relative "../retryable"
require_relative "../usage_logger"
require_relative "../spoken_budget"

class ReviewIssue < Anthropic::BaseModel
  required :severity, String
  required :check, String
  required :segment, String
  required :message, String
end

class ScriptReview < Anthropic::BaseModel
  required :issues, Anthropic::ArrayOf[ReviewIssue]
  required :overall_assessment, String
end

class ScriptReviewer
  include AnthropicClient
  include Loggable
  include Retryable
  include UsageLogger

  BLOCKER = "BLOCKER"
  WARNING = "WARNING"
  TITLE_TARGET_CHARS = 40
  NIT     = "NIT"

  # Output cap for the AI review. Thinking counts toward it: on the
  # 2026-10-15 input (24k tokens in) the answer needed >4096, 2983 and 4028
  # output tokens on three runs (P8-0, Q-84), so 4x headroom. A max_tokens
  # stop is retried once at twice this cap before the review is skipped.
  MAX_TOKENS = 16_384
  # The doubled-cap retry runs once, under its own budget: no SDK retries,
  # no outer retries, and a 420 s request timeout - a full 32768-token answer
  # at the ~80 tok/s measured on 2026-10-16. Without it the call inherits
  # the SDK's 600 s per attempt x (1 + 2 SDK retries) x 3 outer attempts on
  # the generate critical path (CRPR W1, P8-0).
  RETRY_REQUEST_OPTIONS = { timeout: 420, max_retries: 0 }.freeze

  WEEKDAYS = %w[Monday Tuesday Wednesday Thursday Friday Saturday Sunday].freeze
  MONTHS = %w[January February March April May June July August September October November December].freeze

  # A weekday is auto-fixed only when the nearest candidate date lies within
  # this many days of the run date; beyond it the mismatch is reported.
  WEEKDAY_FIX_MAX_DAYS = 120
  # Beyond it, a stated weekday right for any candidate this close to the
  # run date (the other year, about six months out) is no issue.
  WEEKDAY_MATCH_WINDOW_DAYS = 185

  # An optional year after the day ("Tuesday, November 5, 2024") is read:
  # a date with its year is judged against that year only.
  WEEKDAY_PATTERN = /\b(#{WEEKDAYS.join("|")})\b(,?\s+)(#{MONTHS.join("|")})\s+(\d{1,2})(st|nd|rd|th)?\b(?:,?\s+((?:19|20)\d{2})\b)?/i

  # A phrase is a stage direction only when it is the whole sentence (at a
  # line start, after . ! ? or an ellipsis, or after a closing quote that
  # ends a sentence; ending in . ! ? or at the text end): "The Fed's long
  # pause on rates" is content and stays (P16-5). Only spaces and
  # tabs before the phrase go with it: a line break before it stays.
  # A removed direction leaves REMOVAL_MARK until #close_removals runs.
  REMOVAL_MARK = "\u0000"
  STAGE_DIRECTION_PHRASES = [
    /\w+\s+seconds?\s+pause\s+here/,
    /\d+\s+seconds?\s+pause\s+here/,
    /pause\s+here/,
    /brief\s+pause/,
    /take\s+a\s+breath/,
    /silence\s+here/,
    /long\s+pause/,
    /short\s+pause/
  ].map { |core| /(?:^|(?<=[.!?…#{REMOVAL_MARK}]|[.!?]["”]))[ \t]*#{core.source}(?:[.!?]+|(?=\s*\z))(?=\s|\z)/i }.freeze

  STAGE_DIRECTION_BRACKETS = /\[([^\]]*\b(?:pause|beat|silence|breath|wait|sigh|laugh)\b[^\]]*)\]/i
  # A parenthetical is a direction only when every token is a direction
  # token — up to two lead tokens (a duration "two-second" / "3 second", a
  # modifier "brief" / "long", "takes a"), the cue, and at most one
  # trailing "here" / "for effect" / listed adverb: "(beat)", "(brief
  # pause)", "(3-second pause)", "(laughs softly)", "(pause for effect)".
  # "(which beat estimates)", "(after a long pause in hikes)", "(Q3 beat)",
  # "(rate pause)", "(the long wait)" and "(pause likely)" are content and
  # stay (Q-113, CRPR, P16-5).
  STAGE_DIRECTION_COUNT = /\d+|one|two|three|four|five|six|seven|eight|nine|ten/
  STAGE_DIRECTION_LEAD = /(?:#{STAGE_DIRECTION_COUNT.source})(?:-seconds?)?|seconds?|a|takes?|brief|long|short|slight|quick|dramatic|deep|nervous|awkward|soft|quiet|pregnant|momentary/
  STAGE_DIRECTION_ADVERBS = /softly|heavily|quietly|nervously|briefly|warmly|gently/
  STAGE_DIRECTION_PARENS = /\(\s*(?:(?:#{STAGE_DIRECTION_LEAD.source})\s+){0,2}(?:pause|beat|silence|breath|wait|sigh|laugh)s?(?:\s+(?:here|for\s+effect|#{STAGE_DIRECTION_ADVERBS.source}))?\.?\s*\)/i

  FORBIDDEN_PHRASES = [
    /\bin today'?s episode\b/i,
    /\bstay tuned\b/i,
    /\bdon'?t forget to subscribe\b/i,
    /\bmake sure to subscribe\b/i,
    /\bhit that like button\b/i,
    /\blike and subscribe\b/i,
    /\bsponsored by\b/i,
    /\bbrought to you by\b/i,
    /\bwithout further ado\b/i,
    /\blet'?s dive (?:right )?in\b/i,
    /\bI'm \w+,? and this (?:has been|is)\b/i,
    /\bmy name is \w+/i,
    /\bI'm your host\b/i,
    /\bthis is \w+,? (?:signing off|for)\b/i
  ].freeze

  MARKDOWN_BOLD = /\*\*(.+?)\*\*/
  # Italics need a non-space character inside each asterisk and no Latin
  # letter or digit outside it: "5 * 3 * 2" is arithmetic, "Q*Mart" a name.
  MARKDOWN_ITALIC = /(?<![*\w])\*(?=[^*\s])([^*]+?)(?<=[^*\s])\*(?![*\w])/
  MARKDOWN_LINK = /\[([^\]]+)\]\([^)]+\)/
  MARKDOWN_CODE = /`([^`]+)`/
  MARKDOWN_HEADING = /^\#{1,6}\s+/

  NUMBER_MAGNITUDE = /\b(one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety|a|an)\s*[-\s]?\s*(hundred|thousand|million|billion|trillion)\b/i

  def initialize(date:, research_data:, priority_urls: [], guidelines: nil, logger: nil)
    @date = date
    @research_data = research_data
    @priority_urls = Array(priority_urls)
    @guidelines = guidelines
    @logger = logger
    init_anthropic_client(role: :reviewer)
  end

  # Main entry point.
  # Returns { script:, issues:, passed: }
  def review(script)
    corrected = deep_copy(script)
    all_issues = []

    # Layer 1: deterministic checks
    corrected, det_issues = run_deterministic_checks(corrected)
    all_issues.concat(det_issues)

    # Layer 2: AI review
    begin
      ai_issues = run_ai_review(corrected)
      all_issues.concat(ai_issues)
    rescue => e # skippable: the deterministic checks above still gate the script
      log_warning("AI review failed: #{e.class}: #{e.message} (proceeding with deterministic checks only)")
    end

    unfixed_blockers = all_issues.select { |i| i[:severity] == BLOCKER && !i[:auto_fixed] }
    {
      script: corrected,
      issues: all_issues,
      passed: unfixed_blockers.empty?
    }
  end

  # Run only deterministic checks (no API call). Useful for testing.
  def run_deterministic_checks(script)
    checks = %i[
      check_weekday
      check_title_length
      check_stage_directions
      check_markdown
      check_forbidden_phrases
      check_number_format
      check_priority_urls
      check_spoken_length
    ]

    run_checks(deep_copy(script), checks)
  end

  # The checks that hold in any language, for a non-primary language
  # script (no API call): stage directions and Markdown. The weekday,
  # forbidden-phrase and number checks read English words, the title
  # target and the spoken-length budget are English character counts, and
  # the sources are the primary script's copies, already checked there.
  LANGUAGE_SCRIPT_CHECKS = %i[check_stage_directions check_markdown].freeze

  def run_language_script_checks(script)
    run_checks(deep_copy(script), LANGUAGE_SCRIPT_CHECKS)
  end

  # The same checks for a caller that has no reviewer: they call no model,
  # so no client is built. Each finding is one log line; the checked
  # script is returned.
  def self.check_language_script(script, lang_code:, logger: nil)
    checked, issues = allocate.run_language_script_checks(script)
    issues.each do |issue|
      fixed = issue[:auto_fixed] ? " [auto-fixed]" : ""
      logger&.log("  #{issue[:severity]} (#{lang_code}): [#{issue[:check]}] #{issue[:message]}#{fixed}")
    end
    checked
  end

  private

  def run_checks(script, checks)
    all_issues = []
    checks.each do |check|
      script, issues = send(check, script)
      all_issues.concat(issues)
    end
    [script, all_issues]
  end

  # --- Layer 1: Deterministic Checks ---

  def check_weekday(script)
    issues = []
    corrected = deep_copy(script)

    corrected[:segments].each do |seg|
      seg[:text] = seg[:text].gsub(WEEKDAY_PATTERN) do |match|
        stated_weekday = $1
        month_name = $3
        day = $4.to_i
        year = $6&.to_i

        month_num = MONTHS.index { |m| m.casecmp(month_name) == 0 }&.+(1)
        next match unless month_num

        # A stated year leaves no doubt which date is meant: it is judged
        # against that year alone. Far from the run date the script is
        # recalling an event, and a mismatch is reported, never rewritten;
        # near it the date is the episode's own and takes the fix below.
        if year
          stated = begin
            Date.new(year, month_num, day)
          rescue Date::Error
            nil
          end
          next match unless stated

          if (stated - @date).abs > WEEKDAY_FIX_MAX_DAYS
            unless stated.strftime("%A").casecmp?(stated_weekday)
              issues << {
                severity: WARNING, check: "weekday", segment: seg[:name],
                message: "Wrong weekday: '#{stated_weekday}, #{month_name} #{day}, #{year}' is a #{stated.strftime("%A")} in #{year} (not auto-fixed)",
                auto_fixed: false
              }
            end
            next match
          end
        end

        # A date near a year boundary ("Wednesday, December 31" said on
        # January 2) belongs to the adjacent year: judge against the
        # candidate nearest to the run date, never against any year that
        # happens to fit — one year shifts a weekday by one, so "any of
        # three years" would pass most off-by-one errors (Q-113, CRPR).
        candidates = stated ? [stated] : (-1..1).filter_map do |offset|
          Date.new(@date.year + offset, month_num, day)
        rescue Date::Error
          nil
        end
        next match if candidates.empty?

        begin
          actual_date = candidates.min_by { |d| (d - @date).abs }
          correct_weekday = actual_date.strftime("%A")

          far = (actual_date - @date).abs > WEEKDAY_FIX_MAX_DAYS
          if stated_weekday.downcase == correct_weekday.downcase
            match
          elsif far && candidates.any? { |d| (d - @date).abs <= WEEKDAY_MATCH_WINDOW_DAYS && d.strftime("%A").casecmp?(stated_weekday) }
            match
          elsif far
            # About six months out either year may be meant ("Friday,
            # January 1" read on July 1): reported, not rewritten, and not
            # a blocker — a regenerated script would say the same (P16-5).
            issues << {
              severity: WARNING, check: "weekday", segment: seg[:name],
              message: "Weekday unverified: '#{stated_weekday}, #{month_name} #{day}' is a #{correct_weekday} in #{actual_date.year}, " \
                       "#{(actual_date - @date).abs.to_i} days from the run date (not auto-fixed)",
              auto_fixed: false
            }
            match
          else
            issues << {
              severity: BLOCKER, check: "weekday", segment: seg[:name],
              message: "Wrong weekday: '#{stated_weekday}, #{month_name} #{day}' should be '#{correct_weekday}, #{month_name} #{day}'",
              auto_fixed: true
            }
            "#{correct_weekday}#{match[stated_weekday.length..]}" # the weekday alone changes; a stated year stays
          end
        rescue Date::Error
          match
        end
      end
    end

    [corrected, issues]
  end

  # A title is listener-visible and must stay whole: an over-length title is
  # reported, never cut (13 episodes shipped with a "…" stub between
  # 2026-04 and 2026-10, P1-17). The 40-char target lives in the script
  # prompt, where the model can rephrase instead of truncate.
  def check_title_length(script)
    issues = []
    title = script[:title]

    if title.to_s.strip.empty?
      issues << {
        severity: BLOCKER, check: "title_missing", segment: "title",
        message: "Title is missing", auto_fixed: false
      }
    elsif title.length > TITLE_TARGET_CHARS
      issues << {
        severity: WARNING, check: "title_length", segment: "title",
        message: "Title is #{title.length} chars (target #{TITLE_TARGET_CHARS}): '#{title}' — kept whole",
        auto_fixed: false
      }
    end

    [deep_copy(script), issues]
  end

  def check_stage_directions(script)
    issues = []
    corrected = deep_copy(script)

    corrected[:segments].each do |seg|
      original = seg[:text]
      removed_something = false

      # Each removal leaves a mark; the cleanup below works at the marks only.
      [STAGE_DIRECTION_BRACKETS, STAGE_DIRECTION_PARENS, *STAGE_DIRECTION_PHRASES].each do |pattern|
        before = seg[:text]
        seg[:text] = seg[:text].gsub(pattern, REMOVAL_MARK)
        removed_something = true if seg[:text] != before
      end

      seg[:text] = close_removals(seg[:text]) if removed_something

      if seg[:text] != original
        issues << {
          severity: WARNING, check: "stage_direction", segment: seg[:name],
          message: "Stage direction removed from segment text",
          auto_fixed: true
        }
      end
    end

    [corrected, issues]
  end

  # Closes the gap each removal left, looking only at its mark and the
  # characters touching it: paragraph breaks (the TTS splitter's first cut),
  # ellipses and dotted names elsewhere in the text stay as written.
  def close_removals(text)
    mark = REMOVAL_MARK
    text
      .gsub(/[ \t]*#{mark}(?:[ \t]*#{mark})*[ \t]*/, mark) # one mark per gap, no spaces around it
      .gsub(/(\n*)^((?:#{mark}\n(?:[ \t]*\n)*)+)/) do     # lines that held only directions go as one gap; of the
        breaks = $2.split(mark).map { |piece| piece.count("\n") } # breaks before, between and after them
        $1.empty? ? "" : "\n" * [$1.size, *breaks].max    # the largest stays
      end
      .gsub(/(?<!\.)\.#{mark}\.(?!\.)/, ".")             # "said. (beat). Then" keeps one period
      .gsub(/^#{mark}|#{mark}$|#{mark}(?=[,.;:!?])/, "")   # nothing at a line edge or before punctuation
      .gsub(mark, " ")
      .strip
  end

  def check_markdown(script)
    issues = []
    corrected = deep_copy(script)

    corrected[:segments].each do |seg|
      original = seg[:text]

      seg[:text] = seg[:text]
        .gsub(MARKDOWN_BOLD, '\1')
        .gsub(MARKDOWN_ITALIC, '\1')
        .gsub(MARKDOWN_LINK, '\1')
        .gsub(MARKDOWN_CODE, '\1')
        .gsub(MARKDOWN_HEADING, "")

      if seg[:text] != original
        issues << {
          severity: WARNING, check: "markdown", segment: seg[:name],
          message: "Markdown formatting stripped from segment text",
          auto_fixed: true
        }
      end
    end

    [corrected, issues]
  end

  def check_forbidden_phrases(script)
    issues = []

    script[:segments].each do |seg|
      FORBIDDEN_PHRASES.each do |pattern|
        if seg[:text].match?(pattern)
          phrase = seg[:text].match(pattern)[0]
          issues << {
            severity: WARNING, check: "forbidden_phrase", segment: seg[:name],
            message: "Forbidden phrase detected: '#{phrase}'",
            auto_fixed: false
          }
        end
      end
    end

    [deep_copy(script), issues]
  end

  def check_number_format(script)
    issues = []
    count = 0

    script[:segments].each do |seg|
      seg[:text].scan(NUMBER_MAGNITUDE) do
        count += 1
      end
    end

    if count > 0
      severity = count > 3 ? WARNING : NIT
      issues << {
        severity: severity, check: "number_format", segment: "overall",
        message: "#{count} spelled-out number(s) found (should use digits, e.g. $400 million not four hundred million)",
        auto_fixed: false
      }
    end

    [deep_copy(script), issues]
  end

  def check_priority_urls(script)
    issues = []
    return [deep_copy(script), issues] if @priority_urls.empty?

    all_source_urls = collect_source_urls(script)

    @priority_urls.each do |url|
      unless all_source_urls.any? { |src_url| urls_match?(src_url, url) }
        issues << {
          severity: BLOCKER, check: "priority_url", segment: "overall",
          message: "Priority URL missing from script sources: #{url}",
          auto_fixed: false
        }
      end
    end

    [deep_copy(script), issues]
  end

  # A script outside the guidelines' spoken-character budget is reported,
  # never a blocker: a regenerated script is no surer to land inside it.
  # No target length in the guidelines, no check.
  def check_spoken_length(script)
    budget = SpokenBudget.from_guidelines(@guidelines)
    chars = SpokenBudget.spoken_chars(script)
    return [deep_copy(script), []] if budget.nil? || budget.cover?(chars)

    [deep_copy(script), [{
      severity: WARNING, check: "spoken_length", segment: "overall",
      message: "Spoken text is #{SpokenBudget.delimit(chars)} characters, outside the budget of #{budget.describe}",
      auto_fixed: false
    }]]
  end

  # --- Layer 2: AI Review ---

  def run_ai_review(script)
    log("Running AI review with #{@model}")

    begin
      request_ai_review(script, MAX_TOKENS)
    rescue TruncatedOutputError
      cap = MAX_TOKENS * 2
      log("AI review stopped at max_tokens #{MAX_TOKENS}; retrying once with max_tokens #{cap}")
      begin
        request_ai_review(script, cap, retries: 0, request_options: RETRY_REQUEST_OPTIONS)
      rescue TruncatedOutputError => e
        raise TruncatedOutputError, "stopped at max_tokens again with the retry cap #{cap}: #{e.message}"
      end
    end
  end

  def request_ai_review(script, max_tokens, retries: 2, request_options: nil)
    with_retries(max: retries, on: [*ANTHROPIC_RETRIABLE, StructuredOutputError], reraise: true) do
      message, elapsed = measure_time do
        @client.messages.create(
          model: @model,
          max_tokens: max_tokens,
          system: build_review_system_prompt,
          messages: [{ role: "user", content: build_review_user_message(script) }],
          **AnthropicClient.effort_params(:reviewer, format: ScriptReview, request_options: request_options)
        )
      end

      log_api_usage("Script review", message, elapsed)

      review = require_parsed_output!(message, ScriptReview)

      log("AI review: #{review.overall_assessment}")

      # Severity is free text in the schema: read in its canonical form, so
      # "Blocker" is a BLOCKER for every comparison downstream.
      review.issues.map do |issue|
        {
          severity: issue.severity.to_s.strip.upcase, check: issue.check,
          segment: issue.segment, message: issue.message,
          auto_fixed: false
        }
      end
    end
  end

  def build_review_system_prompt
    today = @date.strftime("%Y-%m-%d (%A)")
    prompt = <<~PROMPT
      You are a podcast script quality reviewer. Compare the script against
      the research data it was generated from and check for:

      1. FACTUAL ACCURACY: Every claim, statistic, price, date, and name in the script
         must be supported by the research data. Flag any statement that adds facts not
         present in any research summary. Be specific about what is unsupported.

      2. HALLUCINATION DETECTION: Identify fabricated content — statistics, quotes,
         events, or details that don't appear in any research finding. This is the most
         critical check.

      3. COVERAGE: Are the major findings from the research adequately covered?
         Flag significant topics that were dropped entirely.

      4. TONE: The script should be conversational and direct — like a smart, slightly
         opinionated friend explaining the news. Flag segments that are too formal,
         too breathless, or contain filler phrases.

      5. NUMBER FORMAT: Numbers should use digits ($67,500, 10 GW, 22%), not words
         (sixty-seven thousand five hundred). Flag spelled-out numbers.

      6. NATURAL FLOW: Would this sound natural read aloud by text-to-speech?
         Flag awkward phrasing, overly long sentences (>40 words), or abrupt transitions.

      Severity levels:
      - BLOCKER: Factual errors, hallucinated content, fabricated statistics
      - WARNING: Tone issues, coverage gaps, unnatural phrasing, number format violations
      - NIT: Minor style suggestions

      Be conservative with BLOCKERs — only flag something as BLOCKER if you are confident
      it is factually wrong or fabricated. Ambiguous cases should be WARNINGs.

      For reference: today's date is #{today}.

      If the script is good, return an empty issues array with a brief positive assessment.
    PROMPT

    prompt
  end

  def build_review_user_message(script)
    script_text = "SCRIPT:\nTitle: #{script[:title]}\n\n"
    script[:segments].each do |seg|
      script_text += "--- #{seg[:name]} ---\n#{seg[:text]}\n\n"
    end

    research_text = format_research(@research_data)

    "Review this podcast script against the research data.\n\n#{script_text}\nRESEARCH DATA:\n#{research_text}"
  end

  # --- Helpers ---

  def deep_copy(script)
    {
      title: script[:title].dup,
      segments: script[:segments].map { |s|
        seg = { name: s[:name].dup, text: s[:text].dup }
        seg[:sources] = s[:sources].map { |src| { title: src[:title].dup, url: src[:url].dup } } if s[:sources]
        seg
      },
      sources: (script[:sources] || []).map { |s| { title: s[:title].dup, url: s[:url].dup } }
    }
  end

  def collect_source_urls(script)
    urls = (script[:sources] || []).map { |s| s[:url] }
    script[:segments].each do |seg|
      (seg[:sources] || []).each { |s| urls << s[:url] }
    end
    urls
  end

  def urls_match?(a, b)
    normalize_url(a) == normalize_url(b)
  end

  def normalize_url(url)
    url.to_s.sub(%r{https?://}i, "").sub(/\/$/, "").downcase
  end

  def format_research(research_data)
    research_data.map do |item|
      findings = item[:findings].map do |f|
        "  - #{f[:title] || "Untitled"} (#{f[:url] || "no URL"})\n    #{f[:summary] || "No summary available"}"
      end.join("\n")
      "## #{item[:topic] || "Unknown topic"}\n#{findings}"
    end.join("\n\n")
  end

  def log(msg)
    if @logger
      @logger.log("[ScriptReviewer] #{msg}")
    else
      $stderr.puts "[ScriptReviewer] #{msg}"
    end
  end

  # Same stderr fallback as #log when standalone; with a logger the warning
  # is counted in the run's RUN-OUTCOME (Loggable#log_warning).
  def log_warning(msg)
    @logger ? super : $stderr.puts("[ScriptReviewer] Warning: #{msg}")
  end
end
