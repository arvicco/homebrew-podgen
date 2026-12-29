# frozen_string_literal: true

require "anthropic"
require_relative "anthropic_client"
require_relative "claude_models"
require "base64"
require "json"
require_relative "loggable"
require_relative "retryable"
require_relative "usage_logger"

# Ranks candidate cover images using a single batched Claude vision call.
# Each candidate gets a combined score (visual_quality + subject_match, each
# 1-10), a single hard veto (has_overlay_watermark), and a tie-breaker
# bonus for has_title_text.
#
# Returned candidates preserve the original metadata from ImageSearcher and
# add: :score (Integer 2-20), :visual_quality, :subject_match,
# :has_title_text, :has_overlay_watermark, :reasons (String),
# :vetoed (Boolean — true if has_overlay_watermark).
#
# Sort key: [vetoed, !has_title_text, -score, original index] ascending, i.e.
# vetoed last; among the rest, has_title_text first, then score DESC, with
# ties kept in input order.
class ImageRanker
  include Loggable
  include Retryable
  include UsageLogger

  def initialize(model: nil, logger: nil)
    @model = model || ClaudeModels.for(:image_rank)
    @client = Anthropic::Client.new(timeout: AnthropicClient::REQUEST_TIMEOUT)
    @logger = logger
  end

  def rank(candidates, title:, description:)
    return [] if candidates.nil? || candidates.empty?

    images = image_candidates(candidates)
    return [] if images.empty?

    candidates = images.map(&:first)

    # Transient API errors are retried like the other Claude call sites (P37-6).
    content = build_content(images, title, description)
    response, elapsed = with_retries(max: 3, on: AnthropicClient::ANTHROPIC_RETRIABLE, reraise: true) do
      measure_time do
        @client.messages.create(
          model: @model,
          # 4096, not 2000: the sonnet line thinks by default and thinking
          # shares this budget; the rankings JSON itself is ~70 tokens per
          # candidate (5 by default). A cap is billed only as used (P8-2).
          max_tokens: 4096,
          messages: [{ role: "user", content: content }],
          **AnthropicClient.effort_params(:image_rank)
        )
      end
    end
    log_api_usage("Images ranked", response, elapsed)

    parsed = parse_response(response)
    return [] if parsed.nil?

    annotated = candidates.each_with_index.map do |c, i|
      r = parsed.find { |row| row["index"] == i } || {}
      score = r["visual_quality"].to_i + r["subject_match"].to_i
      vetoed = r["has_overlay_watermark"] == true
      c.merge(
        score: score,
        visual_quality: r["visual_quality"].to_i,
        subject_match: r["subject_match"].to_i,
        has_title_text: r["has_title_text"] == true,
        has_overlay_watermark: r["has_overlay_watermark"] == true,
        reasons: r["reasons"].to_s,
        vetoed: !!vetoed
      )
    end

    annotated.sort_by.with_index do |c, i|
      [c[:vetoed] ? 1 : 0, c[:has_title_text] ? 0 : 1, -c[:score], i]
    end
  end

  # Q-159 (1): public so AutoCoverResolver names the persisted file from the
  # same reading. Returns "image/<type>" or nil.
  def self.sniff_media_type(bytes)
    if bytes.start_with?("\xFF\xD8\xFF".b) then "image/jpeg"
    elsif bytes.start_with?("\x89PNG\r\n\x1A\n".b) then "image/png"
    elsif bytes.start_with?("GIF87a", "GIF89a") then "image/gif"
    elsif bytes.byteslice(0, 4) == "RIFF" && bytes.byteslice(8, 4) == "WEBP" then "image/webp"
    end
  end

  private

  # Q-134: the media type is read from the file's magic bytes (the URL's
  # extension lies — a WEBP under .jpg 400s the whole call); a candidate
  # whose bytes are no supported image (an HTML block page) is dropped.
  # Returns [[candidate, bytes, media_type], ...].
  def image_candidates(candidates)
    candidates.filter_map do |c|
      bytes = File.binread(c[:path])
      media_type = self.class.sniff_media_type(bytes)
      next [c, bytes, media_type] if media_type

      log("dropped non-image candidate #{c[:url]}")
      nil
    end
  end

  def build_content(images, title, description)
    blocks = [{ type: "text", text: prompt_intro(title, description, images.length) }]
    images.each_with_index do |(_c, bytes, media_type), i|
      blocks << { type: "text", text: "Image #{i} (index #{i}):" }
      blocks << {
        type: "image",
        source: {
          type: "base64",
          media_type: media_type,
          data: Base64.strict_encode64(bytes)
        }
      }
    end
    blocks << { type: "text", text: prompt_schema }
    blocks
  end

  def prompt_intro(title, description, n)
    <<~TEXT
      You are evaluating #{n} candidate image#{n == 1 ? "" : "s"} for use as cover art for a podcast episode.

      Episode title: #{title}
      Episode description: #{description.to_s.empty? ? "(none)" : description}

      For each image, score:
      1. visual_quality (1-10): How clean is the image as a finished piece of cover artwork?
         HIGH (8-10): clean rendered illustration, sharp resolution, no JPEG artifacts, no
         visible damage or wear, professional finish.
         LOW (1-4): low-res scan, faded or worn document, photo of physical media (book on
         a shelf, CD on a basket, magazine on a table), screenshot artifacts, busy
         real-world photographic background, heavy noise, or dog-eared/scuffed edges.
      2. subject_match (1-10): How well does the depicted content match the episode title
         and description?
      3. has_title_text (boolean): Does the image already contain visible text matching the
         episode title? (Bonus if true.)
      4. has_overlay_watermark (boolean): Is there a REPEATING watermark pattern — the same
         logo or text tiled across the image, or a translucent overlay covering most of the
         artwork? Veto if true.
         IMPORTANT: small corner logos, attribution lines, theatre/publisher branding in
         the corners, or letterbox bars are NOT watermarks. Only flag a tiled/repeating
         watermark or a centered translucent stamp covering the artwork.
      5. reasons: one short sentence explaining your scoring.
    TEXT
  end

  def prompt_schema
    <<~TEXT
      Return ONLY valid JSON, no prose, no markdown fences. Schema:
      {
        "rankings": [
          {
            "index": 0,
            "visual_quality": 8,
            "subject_match": 9,
            "has_title_text": false,
            "has_overlay_watermark": false,
            "reasons": "..."
          }
        ]
      }
    TEXT
  end

  def parse_response(response)
    text = AnthropicClient.text_of(response)
    json = text.strip.sub(/\A```(?:json)?\s*/, "").sub(/\s*```\z/, "")
    data = JSON.parse(json)
    data["rankings"]
  rescue NoTextBlockError => e
    # skippable: no ranking means no auto cover; the episode keeps its fallback cover.
    log_warning("image ranking unusable (#{e.class}: #{e.message})")
    nil
  rescue JSON::ParserError => e
    # skippable: same as above — an unparseable ranking yields no auto cover.
    log_warning("malformed JSON (#{e.class}): #{e.message}")
    nil
  end

end
