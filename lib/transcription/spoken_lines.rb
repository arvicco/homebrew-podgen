# frozen_string_literal: true

require_relative "../timestamp_persister"

module Transcription
  # Sentence lines for story-boundary marking (P26-1), built from word
  # timestamps of an untrimmed source. Unlike the engine's segments, a
  # line's start/end come from SPOKEN words only: an audio-event token
  # (Scribe type "audio_event", or an untyped token that is wholly a
  # bracketed tag such as "(music)" / "[music]") never extends a line and
  # is returned as a separate non-speech span instead.
  # A line is a sentence, or the part of one between two pauses (below).
  #
  #   build(words, language: nil)
  #     => { lines:  [{ index:, text:, start:, end: }],
  #          events: [{ text:, start:, end: }] }
  module SpokenLines
    EVENT_TAG = /\A\s*(?:\([^()]*\)|\[[^\[\]]*\])\s*\z/
    # A line also ends at a pause inside a sentence (P28-2): after a colon
    # (a hand-over such as "and it goes like this:") at COLON_PAUSE seconds
    # of silence before the next spoken word, anywhere at LONG_PAUSE. Over
    # one measured episode the pauses after commas reached 1.36 s.
    COLON_PAUSE = 0.6
    LONG_PAUSE = 1.5
    COLON_END = /[:：]["'»”’)\]]*\z/

    module_function

    def build(words, language: nil)
      joiner = TimestampPersister::UNSPACED_LANGUAGES.include?(language.to_s.downcase.split(/[-_]/).first) ? "" : " "
      lines = []
      events = []
      current = []

      flush = lambda do
        next if current.empty?

        lines << {index: lines.length, text: current.map { it[:text] }.join(joiner).strip,
                  start: current.first[:start], end: [current.last[:end], current.first[:start]].max}
        current = []
      end

      words.each do |w|
        type = field(w, :type).to_s
        next if type == "spacing"

        text = (field(w, :word) || field(w, :text)).to_s
        token = {text: text, start: time(field(w, :start)), end: time(field(w, :end))}
        if type == "audio_event" || (type.empty? && text.match?(EVENT_TAG))
          events << token
          next
        end
        next if text.strip.empty?

        flush.call if current.any? && pause_break?(current.last, token)
        current << token
        flush.call if text.match?(TimestampPersister::SENTENCE_END)
      end
      flush.call

      {lines: lines, events: events}
    end

    def pause_break?(last, token)
      gap = token[:start] - last[:end]
      gap >= (last[:text].match?(COLON_END) ? COLON_PAUSE : LONG_PAUSE)
    end

    def field(word, key)
      word.key?(key) ? word[key] : word[key.to_s]
    end

    def time(value)
      Float(value)
    rescue ArgumentError, TypeError
      0.0
    end
  end
end
