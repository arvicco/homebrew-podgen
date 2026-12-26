# frozen_string_literal: true

require "json"
require_relative "../atomic_writer"

module Transcription
  # Each engine's raw text, its model id and any engine error, one JSON per
  # episode (P34-1): output/<pod>/engine_transcripts/<base>.json —
  # {"engines" => {code => {"model", "text"}}, "errors" => {code => message}}.
  # It sits beside episodes/, never in it, so no feed, site, mirror sync or
  # episode-naming glob sees it; the backup's output/ class covers it.
  module EngineTranscripts
    DIR = "engine_transcripts"

    module_function

    def path(episodes_dir, base_name)
      File.join(File.dirname(episodes_dir), DIR, "#{base_name}.json")
    end

    # The record of an EngineManager#transcribe result: the comparison shape
    # for 2+ engine codes, the single-engine shape otherwise.
    def record(result, engine_codes)
      models = result[:models] || {}
      if engine_codes.length > 1
        engines = (result[:all] || {}).to_h { |code, r| [code, {"model" => models[code], "text" => r[:text]}] }
        {"engines" => engines, "errors" => (result[:errors] || {}).to_h { |code, msg| [code, msg.to_s] }}
      else
        code = engine_codes.first
        {"engines" => {code => {"model" => models[code], "text" => result[:text]}}, "errors" => {}}
      end
    end

    # Writes atomically. merge: the engines of +record+ replace theirs in an
    # existing record (and clear their errors); the other engines stay.
    def write(path, record, merge: false)
      record = merged(read(path), record) if merge
      AtomicWriter.write(path, JSON.pretty_generate(record) + "\n")
    end

    def read(path)
      return nil unless File.exist?(path)

      data = JSON.parse(File.read(path))
      data.is_a?(Hash) ? data : nil
    rescue JSON::ParserError # skippable: an unreadable record is replaced whole
      nil
    end

    def merged(existing, record)
      return record unless existing

      engines = existing.fetch("engines", {}).merge(record["engines"])
      errors = existing.fetch("errors", {}).except(*record["engines"].keys).merge(record["errors"])
      {"engines" => engines, "errors" => errors}
    end
  end
end
