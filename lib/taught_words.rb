# frozen_string_literal: true

require_relative "episode_filtering"
require_relative "transcript_parser"
require_relative "transcript_renderer"
require_relative "vocab_ledger"

# Words a show explained in an earlier episode, for the site pages (P36-3).
# Read, like VocabLedger, from the vocabulary sections of the show's
# *_transcript.md files in basename order; nothing is stored. A page's
# transcript HTML gets, at the first occurrence of each such word, a
# `vocab-word taught-word` span whose tooltip names the latest earlier
# episode that explained it and repeats that episode's gloss. Words the page
# explains itself, links, headings and the vocabulary list are left alone,
# and a page with no such word is returned unchanged. Only single-word
# lemmas and recorded forms are matched (the ledger key: reflexive particle
# dropped for the reflexive languages).
class TaughtWords
  include TranscriptRenderer

  Explained = Struct.new(:basename, :title, :lemma_key, :entry)

  WORD = /&[#\w]+;|\p{L}+/
  SINGLE_WORD = /\A\p{L}+\z/
  SKIPPED = /\A<(a|h2)[\s>]/
  SKIPPED_END = %r{\A</(a|h2)>}

  # Transcripts of the language lang_code (episode naming), in basename order.
  def self.build(episodes_dir, lang_code:, languages: nil, language: nil)
    taught = new(language: language)
    EpisodeFiltering.all_transcripts(episodes_dir)
      .map { |path| [File.basename(path, "_transcript.md"), path] }
      .select { |basename, _| EpisodeFiltering.matches_language?(basename, lang_code, languages: languages) }
      .sort_by(&:first)
      .each do |basename, path|
        parsed = TranscriptParser.parse_file(path)
        entries = parsed.vocabulary && taught.parse_vocab_entries(parsed.vocabulary)
        taught.add(basename, title: parsed.title || basename, entries: entries || {})
      end
    taught
  end

  def initialize(language: nil)
    @keys = VocabLedger.new(language: language)
    @by_form = Hash.new { |h, k| h[k] = [] } # form → [Explained, ...] chronological
    @lemmas_of = {} # basename → Set of lemma keys it explains
  end

  # Appends one episode's parsed vocabulary entries (in chronological order).
  def add(basename, title:, entries:)
    lemmas = @lemmas_of[basename] = Set.new
    entries.each_value.uniq(&:object_id).each do |entry|
      key = @keys.lemma_key(entry[:lemma])
      lemmas << key
      explained = Explained.new(basename, title, key, entry)
      matched_forms(entry, key).each { |form| @by_form[form] << explained }
    end
    self
  end

  # html with the first occurrence of each word explained before basename
  # (and not by basename itself) marked; the vocabulary list is untouched.
  def mark(html, basename)
    return html if html.nil? || @by_form.empty?

    own = @lemmas_of.fetch(basename, Set.new)
    head, sep, tail = html.partition('<div class="vocabulary"')
    seen = Set.new
    depth = 0
    marked = head.split(/(<[^>]*>)/).map do |part|
      if part.start_with?("<")
        depth += 1 if part.match?(SKIPPED)
        depth -= 1 if part.match?(SKIPPED_END) && depth.positive?
        part
      elsif depth.zero?
        mark_text(part, basename, own, seen)
      else
        part
      end
    end
    seen.empty? ? html : marked.join + sep + tail
  end

  private

  # The lemma (or, for a reflexive verb, its ledger key) and the recorded
  # single-word forms. A multi-word lemma's own words ("se", "sobie") are
  # never forms, and only a verb's key stands for a multi-word lemma.
  def matched_forms(entry, key)
    lemma = entry[:lemma].to_s.downcase.strip
    own_words = lemma.split
    forms = entry[:original].to_s.split(/,\s*/).map { it.strip.downcase }
    forms -= own_words if own_words.length > 1
    forms.unshift(key) if own_words.length == 1 || entry[:pos].to_s.include?("verb")
    forms.uniq.grep(SINGLE_WORD)
  end

  def mark_text(text, basename, own, seen)
    text.gsub(WORD) do |word|
      next word if word.start_with?("&")

      found = latest_before(word.downcase, basename)
      next word if found.nil? || own.include?(found.lemma_key) || seen.include?(found.lemma_key)

      seen << found.lemma_key
      taught_span(word, found)
    end
  end

  def latest_before(form, basename)
    @by_form.fetch(form, nil)&.reverse_each&.find { it.basename < basename }
  end

  def taught_span(word, found)
    entry = found.entry
    defs = if entry[:definitions] && entry[:languages]
      entry[:languages].filter_map do |lang|
        d = entry[:definitions][lang]
        next if d.nil? || d.empty?

        cls = (lang == entry[:languages].first) ? "vocab-tip-def active" : "vocab-tip-def"
        "<span class=\"#{cls}\" data-vocab-lang=\"#{escape_attr(lang)}\">#{escape_html(d)}</span>"
      end.join
    elsif entry[:definition] && !entry[:definition].empty?
      "<span class=\"vocab-tip-def\">#{escape_html(entry[:definition])}</span>"
    end
    tip = "<strong>#{escape_html(entry[:lemma])}</strong> " \
      "<span class=\"taught-in\">explained in #{escape_html(found.title)}</span>#{defs}"
    "<span class=\"vocab-word taught-word\">#{word}<span class=\"vocab-tip\">#{tip}</span></span>"
  end
end
