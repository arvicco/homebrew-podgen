# frozen_string_literal: true

require_relative "../anthropic_client"
require_relative "../loggable"
require_relative "../retryable"
require_relative "../usage_logger"

class DescriptionAgent
  include AnthropicClient
  include Loggable
  include Retryable
  include UsageLogger
  MAX_RETRIES = 3
  TRANSCRIPT_LIMIT = 2000

  def initialize(logger: nil)
    @logger = logger
    init_anthropic_client(role: :description)
  end

  # A cleaned title that still ends in a bare number ("… Cleo 291") is
  # flagged in the run log (Q-78); the model's answer is kept.
  TRAILING_BARE_NUMBER = /\s\d{1,4}\z/

  # Cleans a YouTube/RSS episode title by stripping category prefixes, labels, and noise.
  # e.g. "PRAVLJICA ZA OTROKE: Lačni medved" → "Lačni medved"
  # Returns cleaned title, or original on failure.
  def clean_title(title:)
    return title if title.to_s.strip.empty?

    title = normalize_screaming_title(title)
    log("Cleaning title: \"#{title}\"")

    message = request(
      "Description clean_title",
      model: @model,
      max_tokens: 256,
      system: clean_title_system_prompt,
      messages: [
        { role: "user", content: title }
      ],
      **@effort_params
    )

    result = AnthropicClient.text_of(message).strip

    if result.empty?
      log("Cleaned title was empty, keeping original")
      return title
    end

    # Re-run screaming-caps normalization on the LLM output: stripping a
    # mixed-case suffix from a screaming prefix flips a sub-threshold input
    # into an over-threshold output, which the input-side normalization
    # already missed.
    result = normalize_screaming_title(result)

    if result != title
      log("Title cleaned: \"#{title}\" → \"#{result}\"")
    else
      log("Title already clean")
    end
    # Q-78: an unlabelled counter the model kept ("… Cleo 291") is a
    # listener-visible title; say so in the run log, keep the answer.
    if result.match?(TRAILING_BARE_NUMBER)
      log("Warning: cleaned title still ends in a bare number — an episode counter? \"#{result}\"")
    end
    result
  rescue => e # skippable: cosmetic LLM cleanup; the original title stands
    log_warning("Title cleanup failed: #{e.class}: #{e.message} (non-fatal, keeping original)")
    title
  end

  # Cleans a YouTube/RSS episode description by extracting only story-relevant content.
  # Drops links, credits, promos, hashtags, emoji headers, parent notes, etc.
  # Returns cleaned description string, or original on failure.
  def clean(title:, description:)
    return description if description.to_s.strip.empty?

    log("Cleaning description for \"#{title}\" (#{description.length} chars)")

    message = request(
      "Description clean",
      model: @model,
      max_tokens: 1024,
      system: clean_system_prompt,
      messages: [
        {
          role: "user",
          content: "Title: #{title}\n\nDescription:\n#{description}"
        }
      ],
      **@effort_params
    )

    result = AnthropicClient.text_of(message).strip

    if result.empty?
      log("Cleaned description was empty, keeping original")
      return description
    end

    log("Description cleaned: #{description.length} → #{result.length} chars")
    result
  rescue => e # skippable: cosmetic LLM cleanup; the original description stands
    log_warning("Description cleanup failed: #{e.class}: #{e.message} (non-fatal, keeping original)")
    description
  end

  # Generates a story title from the transcript content.
  # Returns generated title string, or nil on failure.
  def generate_title(transcript:, language:)
    return nil if transcript.to_s.strip.empty?

    truncated = transcript[0, TRANSCRIPT_LIMIT]
    log("Generating title from transcript (#{language}, #{truncated.length} chars)")

    message = request(
      "Description generate_title",
      model: @model,
      max_tokens: 256,
      system: generate_title_system_prompt(language),
      messages: [
        { role: "user", content: truncated }
      ],
      **@effort_params
    )

    result = AnthropicClient.text_of(message).strip

    if result.empty?
      log("Generated title was empty")
      return nil
    end

    log("Title generated: \"#{result}\"")
    result
  rescue => e # skippable: nil tells the caller to keep its fallback title
    log_warning("Title generation failed: #{e.class}: #{e.message} (non-fatal)")
    nil
  end

  # Generates a short description from the transcript for local file episodes.
  # Returns generated description string, or empty string on failure.
  # count_failure: false is for a caller that counts the empty result itself
  # (the failure is then a plain log line: one count per event, Q-107).
  def generate(title:, transcript:, count_failure: true)
    return "" if transcript.to_s.strip.empty?

    truncated = transcript[0, TRANSCRIPT_LIMIT]
    log("Generating description for \"#{title}\" from transcript (#{truncated.length} chars)")

    message = request(
      "Description generate",
      model: @model,
      max_tokens: 512,
      system: generate_system_prompt,
      messages: [
        {
          role: "user",
          content: "Title: #{title}\n\nTranscript:\n#{truncated}"
        }
      ],
      **@effort_params
    )

    result = AnthropicClient.text_of(message).strip

    log("Description generated: #{result.length} chars")
    result
  rescue => e # skippable (non-fatal): callers keep or fall back (title, or the existing description); counted (Q-106)
    message = "Description generation failed: #{e.class}: #{e.message}"
    count_failure ? log_warning(message) : log(message)
    ""
  end

  private

  # One Messages API call, its usage logged under label. Transient errors are
  # retried like the other Claude call sites; an answer cut at max_tokens is
  # a failure, never a title or description (P37-6).
  def request(label, **params)
    with_retries(max: MAX_RETRIES, on: ANTHROPIC_RETRIABLE, reraise: true) do
      message, elapsed = measure_time { @client.messages.create(**params) }
      log_api_usage(label, message, elapsed)
      raise TruncatedOutputError, "answer stopped at max_tokens" if message.stop_reason.to_s == "max_tokens"

      message
    end
  end

  # YouTube/RSS source titles are often screamed in all caps. Detect and downcase
  # to sentence case so the LLM (which is told to preserve capitalization) can't
  # echo the screaming back. Triggers only on long, mostly-uppercase strings.
  # Proper nouns past the first word will be lowercased — acceptable trade-off
  # versus an extra LLM call for smart casing.
  def normalize_screaming_title(title)
    return title if title.length < 5

    letters = title.scan(/\p{L}/)
    return title if letters.empty?

    upper_count = letters.count { |c| c == c.upcase && c != c.downcase }
    return title if (upper_count.to_f / letters.length) < 0.7

    downcased = title.downcase
    # Capitalize first letter (Unicode-safe via single-char upcase).
    downcased.sub(/\p{L}/) { |c| c.upcase }
  end

  def clean_title_system_prompt
    <<~PROMPT
      You receive ONE title and output ONE title. You never ask questions.
      You never explain. You never apologize. You never echo examples back.

      Your job: return the proper name of a story/episode/work, with
      surrounding labels stripped.

      Strip:
      - Category/genre prefixes (e.g. "PRAVLJICA ZA OTROKE:", "FAIRY TALE:", "KIDS STORY:")
      - Subtitles/taglines after colon or dash (e.g. "Title: gentle bedtime story" → "Title")
      - Content descriptions (e.g. "mirna Grimmova pravljica za lahko noč")
      - Series labels (e.g. "S1E3 -", "Episode 12:")
      - A bare number at the END of the name that is an episode counter
        (feeds number their items: "Story 291 | Channel" → "Story"); keep a
        number that belongs to the name ("House number 203" stays)
      - Channel names, emoji, audience labels, mood/tone descriptors
      - Redundant quotes or brackets around the title

      Examples (input → output):
      - "Trnuljčica: mirna Grimmova pravljica za lahko noč" → "Trnuljčica"
      - "PRAVLJICA ZA OTROKE: Lačni medved" → "Lačni medved"
      - "The Three Bears - A Bedtime Story for Kids" → "The Three Bears"
      - "Sleeping Beauty" → "Sleeping Beauty"
      - "Kaj delam narobe" → "Kaj delam narobe"
      - "El jardín de doña Cleo 291 | Cuentos infantiles" → "El jardín de doña Cleo"
      - "Hiša številka 203" → "Hiša številka 203"

      Rules:
      - The entire input IS a title. Even if it reads like a question or a
        plain sentence, treat it as a title and process accordingly.
      - Preserve language, capitalization, and punctuation of the core name.
      - If the input is already clean, output it unchanged.
      - Output ONLY the cleaned title text, on a single line, with no
        commentary, no quotes around the result, no preamble.
    PROMPT
  end

  def clean_system_prompt
    <<~PROMPT
      Extract ONLY the story synopsis or content summary from this episode description. Return just the plot or topic — nothing else.

      Remove ALL of the following:
      - Links and URLs
      - Emoji-prefixed lines
      - Credits, attributions, music credits
      - Target audience mentions (e.g. "for children aged 3-7", "ideal for bedtime")
      - Usage suggestions (e.g. "perfect for evening ritual", "great for learning")
      - Tone/style descriptions (e.g. "gentle pace", "soft voice", "calming")
      - Parent/teacher/listener notes
      - Hashtags
      - Playlist or channel promotions
      - Subscription calls to action
      - Timestamps or chapter markers
      - Social media handles
      - Copyright notices

      Return ONLY the plot summary or content description — 1-3 sentences max.
      If there is no relevant content description, return the title as-is.
      Do not add any commentary, labels, or explanation. Output the cleaned text directly.
    PROMPT
  end

  def generate_title_system_prompt(language)
    <<~PROMPT
      Generate a concise title for this #{language} story/episode based on the transcript.
      The title should be in #{language} — like a book title on a library shelf.
      Focus on the main character, event, or theme of the story.
      Output only the title, nothing else. No quotes, no labels, no explanation.
    PROMPT
  end

  def generate_system_prompt
    <<~PROMPT
      Generate a brief 1-2 sentence description of this episode based on the transcript.
      Focus on what the episode is about — the story, topic, or main content.
      Write in the same language as the transcript.
      Do not add any commentary, labels, or explanation. Output the description directly.
    PROMPT
  end

end
