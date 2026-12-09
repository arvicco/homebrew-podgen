# frozen_string_literal: true

require_relative "transcript_parser"

# Re-post detection by content (P28-7): a text is compared with the
# transcript bodies of the episodes already in episodes_dir. A re-post
# changes its title, its URL, its packaging and its length; the narrated
# text stays. Deterministic: the share of the smaller text's word
# sequences (SHINGLE words each, case, marks and punctuation folded) that
# the other text holds too.
class RepostCheck
  SHINGLE = 5
  # Published re-posts measured 0.87-1.0, unrelated episodes at most 0.23.
  THRESHOLD = 0.5
  # Under this many sequences a text is too short to judge.
  MIN_SHINGLES = 50

  def self.shingles(text)
    words = text.to_s.unicode_normalize(:nfkd).gsub(/\p{Mn}/, "").downcase.gsub(/[^\p{L}\p{N}]+/, " ").split
    words.each_cons(SHINGLE).to_set(&:hash)
  end

  def self.overlap(a, b)
    small = [a.size, b.size].min
    small.zero? ? 0.0 : (a & b).size.to_f / small
  end

  def initialize(episodes_dir:)
    @episodes_dir = episodes_dir
  end

  # { basename:, overlap: } of the published episode +text+ repeats most,
  # when that is THRESHOLD or more; nil otherwise. +except+ names the
  # episode being built (its own earlier file is not a re-post).
  def match(text, except: nil)
    mine = self.class.shingles(text)
    return nil if mine.size < MIN_SHINGLES

    best = published.reject { |name, _| name == except }
      .map { |name, theirs| {basename: name, overlap: self.class.overlap(mine, theirs)} }
      .max_by { it[:overlap] }
    best if best && best[:overlap] >= THRESHOLD
  end

  private

  def published
    @published ||= Dir.glob(File.join(@episodes_dir, "*_transcript.md")).sort.filter_map do |path|
      set = self.class.shingles(TranscriptParser.parse_file(path).body)
      [File.basename(path, "_transcript.md"), set] if set.size >= MIN_SHINGLES
    end
  end
end
