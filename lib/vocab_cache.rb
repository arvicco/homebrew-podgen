# frozen_string_literal: true

require "fileutils"
require_relative "atomic_writer"
require_relative "yaml_loader"

# Per-show enrichment cache (output/<pod>/vocab_cache.yml): lemma →
# translations/definitions per target language, IPA, similar-language
# translations and the basename of the episode that first paid for it.
# Derived and regenerable (not a frozen schema); written atomically, once
# per annotate. Keys are downcased lemmas.
#
#   { "<lemma>" => { "translations" => { Lang => str }, "definitions" => { Lang => str },
#                    "pronunciation" => str|nil, "similar_translations" => { Lang => str }|nil,
#                    "first_seen" => "<basename>"|nil, "pos" => str|nil } }
#
# "pos" (P17-4, additive) is the part of speech the gloss was paid for: a
# fetch for another part of speech is a miss, and storing one replaces the
# entry (one gloss per lemma). An entry without "pos" (written before it
# existed) matches any part of speech and takes the first one stored.
#
# "source" (P36-7, additive) is HAND_EDITED on an entry written by
# `vocab edit`; machine-written entries carry none. clear_machine_entries!
# drops the unmarked entries and keeps the marked ones.
class VocabCache
  HAND_EDITED = "owner"

  attr_reader :path

  # output/<pod>/vocab_cache.yml, next to the show's episodes dir.
  def self.for_config(config)
    new(File.join(File.dirname(config.episodes_dir), "vocab_cache.yml"))
  end

  def initialize(path)
    @path = path
    @data = YamlLoader.load(path, default: {})
    @dirty = false
  end

  # The cached hash for lemma (string keys), or nil — also nil when pos is
  # given and the entry holds a different part of speech.
  def fetch(lemma, pos: nil)
    entry = @data[key(lemma)]
    entry unless pos_conflict?(entry, pos)
  end

  # Merges the given languages into the lemma's entry; first_seen and the
  # language-independent fields are kept once set. A different part of
  # speech replaces the entry, except a hand-edited one: that entry stays
  # untouched then, and for its own part of speech only languages it lacks
  # are added.
  def store(lemma, pos: nil, translations: {}, definitions: {}, pronunciation: nil, similar_translations: nil, first_seen: nil)
    hand_edited = hand_edited?(@data[key(lemma)])
    if pos_conflict?(@data[key(lemma)], pos)
      return @data[key(lemma)] if hand_edited

      @data.delete(key(lemma))
    end
    entry = slot(lemma)
    entry["pos"] ||= normalize_pos(pos)
    keep = ->(_lang, old, new) { hand_edited ? old : new }
    entry["translations"].merge!(stringify(translations), &keep)
    entry["definitions"].merge!(stringify(definitions), &keep)
    entry["pronunciation"] ||= pronunciation
    entry["similar_translations"] ||= similar_translations && stringify(similar_translations)
    entry["first_seen"] ||= first_seen
    @dirty = true
    entry
  end

  # Overwrites one language's translation (and definition, when given);
  # source: marks the entry (HAND_EDITED from `vocab edit`).
  def set(lemma, lang, translation:, definition: nil, source: nil)
    entry = slot(lemma)
    entry["translations"][lang.to_s] = translation
    entry["definitions"][lang.to_s] = definition if definition
    entry["source"] = source if source
    @dirty = true
    entry
  end

  # Clears the first_seen label of every entry that names +basename+ (a
  # scrapped episode); the glosses stay. Returns how many were cleared.
  def forget_episode(basename)
    named = first_seen_by(basename)
    named.each { it["first_seen"] = nil }
    @dirty = true if named.any?
    named.size
  end

  # Entries whose first_seen is +basename+.
  def first_seen_by(basename)
    @data.values.select { it.is_a?(Hash) && it["first_seen"] == basename }
  end

  # Copies the stored file to vocab_cache-<date>.yml beside it (never over
  # an existing copy, so a second clear on the same day keeps the original),
  # then removes every entry not marked HAND_EDITED and saves.
  # Returns {total:, cleared:, kept:, copy:, copy_written:}.
  def clear_machine_entries!(date:)
    copy = File.join(File.dirname(@path), "#{File.basename(@path, ".yml")}-#{date}.yml")
    copy_written = File.exist?(@path) && !File.exist?(copy)
    write_copy(copy) if copy_written
    total = @data.size
    @data.select! { |_lemma, entry| entry.is_a?(Hash) && entry["source"] == HAND_EDITED }
    @dirty = true if @data.size < total
    save
    {total: total, cleared: total - @data.size, kept: @data.size, copy: copy, copy_written: copy_written}
  end

  def save
    return unless @dirty

    AtomicWriter.write_yaml(@path, @data)
    @dirty = false
  end

  def lemmas
    @data.keys
  end

  def size
    @data.size
  end

  private

  def key(lemma)
    lemma.to_s.downcase.strip
  end

  def slot(lemma)
    @data[key(lemma)] ||= {
      "translations" => {}, "definitions" => {}, "pronunciation" => nil,
      "similar_translations" => nil, "first_seen" => nil
    }
  end

  # The dated name appears only once the copy is complete (temp file in the
  # same directory, then rename): a cut-off copy never passes for the backup.
  def write_copy(copy)
    tmp = "#{copy}.tmp.#{Process.pid}"
    FileUtils.cp(@path, tmp)
    File.rename(tmp, copy)
  ensure
    FileUtils.rm_f(tmp)
  end

  def hand_edited?(entry)
    entry.is_a?(Hash) && entry["source"] == HAND_EDITED
  end

  def pos_conflict?(entry, pos)
    cached = entry && entry["pos"]
    wanted = normalize_pos(pos)
    !cached.nil? && !wanted.nil? && cached != wanted
  end

  def normalize_pos(pos)
    value = pos.to_s.downcase.strip
    value.empty? ? nil : value
  end

  def stringify(hash)
    hash.to_h.transform_keys(&:to_s)
  end
end
