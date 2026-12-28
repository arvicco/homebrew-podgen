# frozen_string_literal: true

require_relative "timestamp_persister"

# Start times for the sentences of a transcript, read from the episode's
# reconciled `*_timestamps.json` (P36-1). The site wraps each sentence the
# timing matches so a tap can play the audio from there.
#
# Matching runs on the transcript markdown: each segment's text is searched,
# in order, as whole words in the plain text of the transcript paragraphs
# (bold markers and double quotes dropped, whitespace and paragraph breaks
# collapsed to one space). A match is marked with private-use sentinels that
# survive the markdown rendering untouched; `expand` turns them into
# `<span data-t="12.34">` … `</span>`. A match running over a paragraph
# break is marked once per paragraph, with the same start. A segment that
# matches nothing, or starts or ends inside a bold word, is left unmarked.
module SegmentTiming
  OPEN = "\u{E000}"
  INDEX_END = "\u{E001}"
  CLOSE = "\u{E002}"
  SENTINELS = /[\u{E000}-\u{E002}]/
  BOLD = /\*\*([^*]+)\*\*/
  # A block the renderer turns into a heading or a link list, not a paragraph.
  NON_PARAGRAPH = /\A(?:## |- \[.+\]\(.+\))/
  # Where a heading or list sits in the plain stream: no segment text holds it.
  BARRIER = "\u0000"
  # The offsets entry of the space standing for a paragraph break.
  BREAK = :break
  # Quote marks a segment may place differently from the transcript.
  QUOTES = /["“”„«»‹›]/
  WORD_CHAR = /[\p{L}\p{N}]/

  # The segments of a reconciled timing file, or nil (no file, not
  # reconciled, or nothing usable in it). Raises
  # TimestampPersister::CorruptSidecarError on an unreadable file.
  def self.load(path)
    data = TimestampPersister.load(path)
    return nil unless data.is_a?(Hash) && data["reconciled"] == true

    segments = Array(data["segments"]).filter_map do |seg|
      next unless seg.is_a?(Hash) && seg["start"].is_a?(Numeric) && seg["text"].is_a?(String)

      text = normalize(seg["text"])
      {start: seg["start"].to_f, text: text} unless text.empty?
    end
    segments.empty? ? nil : segments
  end

  # [marked_body, starts] — body with sentinels around each matched segment
  # in its transcript part (before `## Vocabulary`), and the start time of
  # each mark by index. starts is empty when nothing matched.
  def self.mark(body, segments)
    return [body, []] if body.match?(SENTINELS)

    transcript, rest = body.split("## Vocabulary", 2)
    return [body, []] unless transcript

    plain, offsets = plain_stream(transcript)

    marks = []
    cursor = 0
    segments.each do |seg|
      idx = find(plain, seg[:text], cursor)
      next unless idx

      cursor = idx + seg[:text].length
      ranges = pieces(plain, offsets, idx, cursor).map { |first, last| raw_range(offsets[first], offsets[last]) }
      next if ranges.include?(nil)

      ranges.each do |from, to|
        # Quote marks at the edges go with the sentence, not across a mark.
        from -= 1 while from > (marks.last&.[](1) || 0) && transcript[from - 1].match?(QUOTES)
        to += 1 while to < transcript.length && transcript[to].match?(QUOTES)
        marks << [from, to, seg[:start]]
      end
    end

    marked = transcript.dup
    marks.each_with_index.reverse_each do |(from, to, _), i|
      marked.insert(to, CLOSE)
      marked.insert(from, "#{OPEN}#{i}#{INDEX_END}")
    end
    marked << "## Vocabulary" << rest if rest
    [marked, marks.map(&:last)]
  end

  # Turns the sentinels of `mark` in rendered HTML into spans.
  def self.expand(html, starts)
    html.gsub(/#{OPEN}(\d+)#{INDEX_END}/o) { %(<span data-t="#{format("%.2f", starts[Regexp.last_match(1).to_i])}">) }
      .gsub(CLOSE, "</span>")
  end

  # Rendered HTML with the sentinels dropped: what the page would be unmarked.
  def self.strip(html)
    html.gsub(/#{OPEN}\d+#{INDEX_END}/o, "").delete(CLOSE)
  end

  def self.normalize(text)
    text.gsub("**", "").gsub(QUOTES, "").gsub(/\s+/, " ").strip
  end

  # The first whole-word occurrence of text at or after cursor.
  def self.find(plain, text, cursor)
    idx = cursor
    while (idx = plain.index(text, idx))
      before = idx.zero? ? "" : plain[idx - 1]
      after = plain[idx + text.length].to_s
      return idx unless before.match?(WORD_CHAR) || after.match?(WORD_CHAR)

      idx += 1
    end
    nil
  end

  # [[first, last], ...] plain positions of the match from...to, one pair
  # per paragraph it covers, without the spaces at either end.
  def self.pieces(plain, offsets, from, to)
    (from...to).slice_when { |a, b| offsets[a] == BREAK || offsets[b] == BREAK }
      .map { |run| run.reject { |i| plain[i] == " " && (i == run.first || i == run.last) } }
      .reject(&:empty?)
      .map { |run| [run.first, run.last] }
  end

  # The raw [from, to] of a match from the offsets of its first and last
  # plain character, or nil when it starts or ends inside a bold word. A
  # bold word at either edge is taken whole.
  def self.raw_range(first, last)
    from, _, bold = first
    _, to, last_bold = last
    if bold
      return nil unless from == bold[0] + 2

      from = bold[0]
    end
    if last_bold
      return nil unless to == last_bold[1] - 2

      to = last_bold[1]
    end
    [from, to]
  end

  # [plain, offsets]: the transcript's paragraph text with bold markers and
  # double quotes dropped and whitespace collapsed; for each plain character
  # [raw_start, raw_end, bold], bold being the raw [start, end] of the
  # `**word**` it sits in, or nil. A paragraph break is one space whose entry
  # is BREAK; a heading or link list is a BARRIER (entry nil).
  def self.plain_stream(transcript)
    plain = +""
    offsets = []
    transcript.scan(/(?:[^\n]|\n(?!\n))+/) do
      block = Regexp.last_match
      text = block[0]
      next if text.strip.empty?

      if text.strip.match?(NON_PARAGRAPH)
        plain << BARRIER
        offsets << nil
        next
      end

      if plain.end_with?(" ")
        offsets[-1] = BREAK
      elsif !plain.empty? && !plain.end_with?(BARRIER)
        plain << " "
        offsets << BREAK
      end

      base = block.begin(0)
      bold = []
      text.scan(BOLD) { bold << Regexp.last_match.offset(0) }
      i = 0
      while i < text.length
        span = bold.find { |s, e| i >= s && i < e }
        if span && (i == span[0] || i == span[1] - 2)
          i += 2
          next
        end
        if text[i].match?(QUOTES)
          i += 1
          next
        end
        at = span && [base + span[0], base + span[1]]
        if text[i].match?(/\s/)
          unless plain.empty? || plain.end_with?(" ", BARRIER)
            plain << " "
            offsets << [base + i, base + i + 1, at]
          end
        else
          plain << text[i]
          offsets << [base + i, base + i + 1, at]
        end
        i += 1
      end
    end
    [plain, offsets]
  end

  private_class_method :normalize, :find, :pieces, :raw_range, :plain_stream
end
