# frozen_string_literal: true

# Examples of earlier human-checked story cuts for StoryBoundaryAgent#mark's
# examples: (P26-4). Pure: takes listening-archive trim records (string
# keys, oldest first — TrimFeedProfile#records order) and returns up to
# +limit+ short strings, newest first.
#
# A record qualifies when its method is reviewed, corrected or manual and
# it carries edges: { "start" => { "tale_line" => ... }, "end" => { "tale_line" => ... } }
# (the tale's edge line texts, as LanguagePipeline#story_record writes
# them). The string names both edge lines and what
# was kept (kept_segments' first start .. last end); a corrected record
# with a plan adds the plan's skip .. cut_point.
module TrimExamples
  METHODS = %w[reviewed corrected manual].freeze
  LIMIT = 3
  TEXT_MAX = 100

  module_function

  def build(records, limit: LIMIT)
    records.reverse.lazy.filter_map { example(it) }.first(limit)
  end

  def example(record)
    return nil unless METHODS.include?(record["method"])

    edges = record["edges"]
    return nil unless edges.is_a?(Hash)

    first = edge_text(edges["start"])
    last = edge_text(edges["end"])
    return nil unless first && last

    %(#{record["title"]} (#{record["method"]}): the tale starts at "#{first}" and ends at "#{last}"; #{kept(record)})
  end

  def edge_text(edge)
    text = edge.is_a?(Hash) ? edge["tale_line"].to_s.strip : ""
    return nil if text.empty?

    (text.length > TEXT_MAX) ? "#{text[0, TEXT_MAX - 1].rstrip}…" : text
  end

  def kept(record)
    segments = record["kept_segments"]
    duration = record["source_duration"]
    return "kept the whole source" unless segments.is_a?(Array) && segments.any?

    window = "#{seconds(segments.first[0])}-#{seconds(segments.last[1])}"
    window += " of #{seconds(duration)}" if duration.is_a?(Numeric)
    plan = record["plan"]
    if record["method"] == "corrected" && plan.is_a?(Hash) && plan["skip"] && plan["cut_point"]
      "the editor kept #{window} (the plan said #{seconds(plan["skip"])}-#{seconds(plan["cut_point"])})"
    else
      "kept #{window}"
    end
  end

  def seconds(value) = format("%.1fs", value.to_f)
end
