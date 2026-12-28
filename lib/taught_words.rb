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
# and a page with no such word is returned unchanged. Only a single-word
# lemma is matched (the ledger key: reflexive particle dropped for the
# reflexive languages), never a recorded form.
class TaughtWords
  include TranscriptRenderer

  Explained = Struct.new(:basename, :title, :lemma_key, :entry)

  WORD = /&[#\w]+;|\p{L}+/
  SINGLE_WORD = /\A\p{L}+\z/
  # A word in more than this share of the show's episodes (and in more than
  # MIN_COMMON of them) is not marked: it is usually a function word that
  # only shares its spelling with the explained lemma, and its gloss would
  # sit on most later pages.
  MAX_DF_SHARE = 0.25
  MIN_COMMON = 5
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
        taught.add(basename, title: parsed.title || basename, entries: entries || {}, body: parsed.body)
      end
    taught
  end

  def initialize(language: nil)
    @keys = VocabLedger.new(language: language)
    @by_form = Hash.new { |h, k| h[k] = [] } # form → [Explained, ...] chronological
    @lemmas_of = {} # basename → Set of lemma keys it explains
    @df = Hash.new(0) # word → episodes whose text has it
    @episodes = 0
  end

  # Appends one episode's parsed vocabulary entries (in chronological order).
  def add(basename, title:, entries:, body: nil)
    @episodes += 1
    body.to_s.downcase.scan(WORD).uniq.each { @df[it] += 1 }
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

  # The lemma (or, for a reflexive verb, its ledger key) when it is one
  # word. The recorded forms are not matched: stored entries file unrelated
  # words under a lemma (a preposition as a verb's form), and a wrong gloss
  # would then sit on every later page that has the word.
  def matched_forms(entry, key)
    own_words = entry[:lemma].to_s.downcase.strip.split
    return [] unless own_words.length == 1 || entry[:pos].to_s.include?("verb")

    [key].grep(SINGLE_WORD)
  end

  def mark_text(text, basename, own, seen)
    text.gsub(WORD) do |word|
      next word if word.start_with?("&")

      next word if common?(word.downcase)

      found = latest_before(word.downcase, basename)
      next word if found.nil? || own.include?(found.lemma_key) || seen.include?(found.lemma_key)

      seen << found.lemma_key
      taught_span(word, found)
    end
  end

  def common?(word)
    @df[word] > [MAX_DF_SHARE * @episodes, MIN_COMMON].max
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
