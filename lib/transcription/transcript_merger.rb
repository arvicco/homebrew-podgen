# frozen_string_literal: true

require_relative "../anthropic_client"
require_relative "../loggable"
require_relative "../retryable"
require_relative "../usage_logger"
require_relative "../timestamp_persister"
require_relative "../language_names"

module Transcription
  class TranscriptMerger
    include AnthropicClient
    include Loggable
    include Retryable
    include UsageLogger
    MAX_RETRIES = 3

    # A leading/trailing paragraph whose words are less than this share
    # present in the input transcripts is the model's own commentary (P26-5).
    COMMENTARY_OVERLAP = 0.5
    # A paragraph of fewer words (a title, a closing line) is never
    # commentary: too few to measure (P26-6).
    COMMENTARY_MIN_WORDS = 6
    COMMENTARY_REASK = "\n\nYour previous answer contained commentary about the transcript. " \
      "Output only the transcript text."

    def initialize(language: "Slovenian", logger: nil)
      init_anthropic_client(role: :transcript_reconciler)
      @language = language
      @logger = logger
    end

    # Multi-engine: reconcile 2+ transcripts sentence by sentence
    # Input: { "open" => "text...", "elab" => "text..." }
    # Output: reconciled text string
    def reconcile(transcripts)
      raise ArgumentError, "Need 2+ transcripts to reconcile" if transcripts.size < 2

      log("Reconciling #{transcripts.size} engine transcripts with #{@model}")
      sources = transcripts.respond_to?(:values) ? transcripts.values : transcripts.map(&:to_s)
      guarded_call(reconcile_system_prompt, reconcile_user_prompt(transcripts), sources)
    end

    # Single-engine: clean up grammar, fix obvious errors, regularize punctuation
    # Input: raw transcript text string
    # Output: cleaned text string
    def cleanup(text, captions: nil)
      raise ArgumentError, "Text is empty" if text.to_s.strip.empty?

      log("Cleaning up transcript with #{@model}")
      guarded_call(cleanup_system_prompt, cleanup_user_prompt(text, captions: captions), [text, captions])
    end

    private

    # The prompt asks for the transcript only, but a model can still open or
    # close with its own reasoning. Commentary at the edges gets one re-ask;
    # if it persists, those paragraphs are dropped and the drop is counted.
    # Never raises: an answer that would lose every paragraph is returned
    # whole, counted. Skipped for languages written without spaces, whose
    # words cannot be compared token by token.
    def guarded_call(system, user_content, sources)
      text = call_api(system, user_content)
      return text if unspaced_language?

      lead, trail = commentary_edges(text, sources)
      return text if lead.zero? && trail.zero?

      log("Answer opens or closes with commentary; asking once more")
      text = call_api(system, user_content + COMMENTARY_REASK)
      lead, trail = commentary_edges(text, sources)
      return text if lead.zero? && trail.zero?

      paragraphs = split_paragraphs(text)
      kept = paragraphs[lead...(paragraphs.size - trail)]
      if kept.empty?
        log_warning("every paragraph of the transcript answer read as commentary; kept it unfiltered")
        return text
      end

      log_warning("dropped #{lead + trail} commentary paragraph(s) from the transcript answer")
      kept.join("\n\n")
    end

    # [leading, trailing] counts of commentary paragraphs; only the edges are
    # examined, never the middle.
    def commentary_edges(text, sources)
      vocab = sources.compact.flat_map { |s| normalized_words(s) }.to_set
      paragraphs = split_paragraphs(text)
      lead = paragraphs.take_while { |p| commentary?(p, vocab) }.size
      rest = paragraphs.drop(lead)
      trail = rest.reverse.take_while { |p| commentary?(p, vocab) }.size
      [lead, trail]
    end

    def commentary?(paragraph, vocab)
      words = normalized_words(paragraph)
      return false if words.size < COMMENTARY_MIN_WORDS

      words.count { |w| vocab.include?(w) }.fdiv(words.size) < COMMENTARY_OVERLAP
    end

    # @language is a code (ja, zh-CN) or a name (Japanese).
    def unspaced_language?
      code = @language.to_s.downcase.split(/[-_]/).first
      TimestampPersister::UNSPACED_LANGUAGES.any? { it == code || LANGUAGE_NAMES[it]&.downcase == code }
    end

    def normalized_words(text)
      text.to_s.unicode_normalize(:nfc).downcase(:fold).scan(/[\p{L}\p{N}]+/)
    end

    def split_paragraphs(text)
      text.split(/\n[ \t]*\n/).map(&:strip).reject(&:empty?)
    end

    def call_api(system, user_content)
      with_retries(max: MAX_RETRIES, on: ANTHROPIC_RETRIABLE, reraise: true) do
        message, elapsed = measure_time do
          @client.messages.create(
            model: @model,
            max_tokens: 16384,
            system: system,
            messages: [
              { role: "user", content: user_content }
            ],
            **@effort_params
          )
        end

        log_api_usage("Completed", message, elapsed)

        text = message.content
          .select { |block| block.type.to_s == "text" }
          .map(&:text)
          .join("\n")
          .strip

        raise "Empty response from reconciler" if text.empty?

        log("Result: #{text.length} chars")
        text
      end
    end

    # Shared cleanup rules applied to both modes
    CLEANUP_RULES = <<~RULES
      - Fix obvious grammar and spelling errors
      - Regularize punctuation (proper sentence endings, quotation marks, dashes)
      - Remove hallucination artifacts: repeated phrases, nonsense text, filler artifacts
      - Remove STT artifacts like "[glazba]", "[music]", "[applause]" or similar tags
      - Do NOT change the meaning or rephrase sentences — only fix errors and clean up
      - Do NOT add content that isn't in the original
      - Preserve the original language — do NOT translate into English or any other language
      - Output ONLY the cleaned transcript text — no commentary, no headers, no engine labels
    RULES

    FORMATTING_RULES = <<~RULES
      - Divide text into paragraphs — separate them with a blank line
      - Start a new paragraph on topic shifts, scene changes, or after dialog exchanges
      - Format direct speech with straight double quotes "..."
        Example: Pirina je rekla: "Povej še kaj!"
        Example: "Kako si ljubezniva," je odvrnila Pirina. "Tudi ti si se zelo potrudila."
      - Use straight double quotes "..." for all direct speech (never »...« or „...")
      - When a speaker's dialog continues across multiple sentences, keep it in ONE paragraph
      - Separate different speakers' turns with a blank line
    RULES

    # --- Multi-engine reconciliation ---

    def reconcile_system_prompt
      <<~PROMPT
        You are a transcript reconciliation expert. You receive transcripts of the same audio from multiple speech-to-text engines. Your job is to produce the single best transcript.

        Reconciliation rules:
        - Compare the transcripts sentence by sentence
        - For each sentence, pick the best rendering (best grammar, most accurate words, most natural phrasing)
        - If a sentence appears in only one engine and looks like a hallucination (repetitive, nonsensical, or out of context), omit it
        - If a "captions" source is included, it contains auto-generated YouTube captions — these are lower quality (no punctuation, timing artifacts, possible errors) but can help as a tiebreaker when STT engines disagree on a word or phrase

        Cleanup rules:
        #{CLEANUP_RULES}
        Formatting rules:
        #{FORMATTING_RULES}
      PROMPT
    end

    def reconcile_user_prompt(transcripts)
      parts = transcripts.map do |code, text|
        "=== Engine: #{code} ===\n#{text}"
      end

      parts.join("\n\n") + <<~INSTRUCTIONS

        ---

        Reconcile these #{transcripts.size} transcripts of the same #{@language} audio into a single best transcript.
        Format with paragraphs and uniform dialog markers. Only output the transcript text, nothing else.
      INSTRUCTIONS
    end

    # --- Single-engine cleanup ---

    def cleanup_system_prompt
      <<~PROMPT
        You are a transcript cleanup expert. You receive a raw transcript from a speech-to-text engine. Your job is to produce a clean, polished version.

        Rules:
        #{CLEANUP_RULES}
        Formatting rules:
        #{FORMATTING_RULES}
      PROMPT
    end

    def cleanup_user_prompt(text, captions: nil)
      prompt = <<~PROMPT
        Clean up this #{@language} transcript:

        #{text}
      PROMPT

      if captions
        prompt += <<~CAPTIONS

          ---

          Reference: auto-generated YouTube captions (lower quality, use only to verify unclear words):

          #{captions}
        CAPTIONS
      end

      prompt += <<~INSTRUCTIONS

        ---

        Format with paragraphs and uniform dialog markers. Only output the transcript text, nothing else.
      INSTRUCTIONS

      prompt
    end

  end
end
