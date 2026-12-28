# frozen_string_literal: true

require_relative "transcript_merger"

module Transcription
  # The proper names of an episode's title and description, given to the
  # transcription engines as key terms (P35-3). No model call; the rule:
  #
  # - Each text is cleaned as for the merge (invalid bytes dropped, NFKC,
  #   format characters deleted, capped at the merge's lengths).
  # - Words are runs of letters (a hyphen may join two runs); an apostrophe,
  #   digit or any other mark ends a word. A capitalised word starts with an
  #   upper-case letter; neighbouring capitalised words parted by spaces
  #   only form one term ("Papá Noel").
  # - Title and description alike: every capitalised term that does not
  #   open a sentence (first in the text or on a line, or after . ! ? …), and every
  #   opening term of two or more words. A lone opening word is skipped:
  #   in titles of these languages it is mostly a common noun ("Lisica in
  #   volk"), and an engine given it capitalises the noun all through.
  # - A one-word term of fewer than three letters is dropped.
  # - A term is cut to its first words within MAX_TERM_WORDS words and
  #   MAX_TERM_CHARS characters; a single word longer than that is dropped.
  # - Deduplicated case-insensitively (the first spelling kept), title terms
  #   first, at most MAX_TERMS.
  module KeyTerms
    MAX_TERMS = 30
    MAX_TERM_CHARS = 50
    MAX_TERM_WORDS = 5
    MAX_ERROR_CHARS = 200 # of the rescued error's first message line

    WORD = /\p{L}[\p{L}\p{M}]*(?:-\p{L}[\p{L}\p{M}]*)*/

    module_function

    def from(context)
      return [] unless context.is_a?(Hash)

      texts = [clean(context[:title], TranscriptMerger::CONTEXT_TITLE_MAX),
        clean(context[:description], TranscriptMerger::CONTEXT_DESCRIPTION_MAX)]
      candidates = texts.flat_map { runs(it) }.filter_map { it[:words] if !it[:initial] || it[:words].size > 1 }
      candidates.filter_map { fit(it) }.uniq(&:downcase).first(MAX_TERMS)
    rescue => e # skippable: the terms only bias the engines; none are sent
      warn "KeyTerms: no key terms (#{e.class}: #{e.message.to_s.lines.first.to_s.chomp[0, MAX_ERROR_CHARS]})"
      []
    end

    # Bytes are read as UTF-8 and a legacy encoding is transcoded, as the
    # merge's context is. A line break is kept as "\n": it ends a sentence
    # and parts a run; every other whitespace run becomes one space.
    def clean(value, cap)
      text = value.to_s
      text = (text.encoding == Encoding::BINARY) ? text.dup.force_encoding(Encoding::UTF_8) : text.encode(Encoding::UTF_8, invalid: :replace, undef: :replace, replace: "")
      text.scrub("").unicode_normalize(:nfkc).gsub(/\p{Cf}/, "")
        .gsub(/[[:space:]]*[\r\n\u0085\u2028\u2029][[:space:]]*/, "\n").gsub(/[[:space:]&&[^\n]]+/, " ").strip[0, cap].to_s
    end

    # Runs of capitalised words: { words: [...], initial: opens a sentence }.
    def runs(text)
      result = []
      previous_end = nil
      text.to_enum(:scan, WORD).each do
        match = Regexp.last_match
        word = match[0]
        if word.match?(/\A\p{Lu}/)
          gap = text[previous_end...match.begin(0)] if previous_end
          if gap&.match?(/\A +\z/) && result.last&.dig(:open)
            result.last[:words] << word
          else
            result.last&.delete(:open)
            result << {words: [word], initial: sentence_start?(text[0...match.begin(0)]), open: true}
          end
        else
          result.last&.delete(:open)
        end
        previous_end = match.end(0)
      end
      result
    end

    def sentence_start?(before)
      lead = before[/[\s¿¡«»"„“”'‘’(\[–—-]*\z/]
      return true if lead.include?("\n")

      before[0, before.length - lead.length].then { it.empty? || it.match?(/[.!?…]\z/) }
    end

    # The term within the limits, or nil.
    def fit(words)
      return nil if words.size == 1 && words.first.length < 3

      kept = []
      words.first(MAX_TERM_WORDS).each do |word|
        break if (kept + [word]).join(" ").length > MAX_TERM_CHARS

        kept << word
      end
      kept.empty? ? nil : kept.join(" ")
    end
  end
end
