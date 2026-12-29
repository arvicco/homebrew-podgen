# frozen_string_literal: true

# Single source of truth for Claude model selection (P1-0).
#
# LINES holds the newest model in each line — the ONLY place a generation
# bump lands. ROLES maps each call site to a line. Resolution for a role:
#   1. per-role ENV   CLAUDE_<ROLE>_MODEL (historical names kept, ROLE_ENV)
#   2. per-line ENV   CLAUDE_OPUS_MODEL / CLAUDE_SONNET_MODEL /
#                     CLAUDE_HAIKU_MODEL; CLAUDE_MODEL aliases the opus
#                     line (ruling R1-a)
#   3. LINES[line]
# A drift check against the live Models API lives in test/api (R1-c).
#
# Effort (P5-1): EFFORT lists the roles sent a non-default effort level;
# every other role resolves to nil (the parameter is omitted). Per-role
# ENV CLAUDE_EFFORT_<ROLE> overrides; default/none/off turns effort off
# silently, any other invalid value warns and omits. Every call site passes
# the level through AnthropicClient.effort_params (P6-0).
module ClaudeModels
  LINES = {
    opus: "claude-opus-5-5",
    sonnet: "claude-sonnet-5-5",
    haiku: "claude-haiku-5-5"
  }.freeze

  ROLES = {
    script: :opus,
    topic: :opus,
    translation: :opus,
    reviewer: :opus,
    transcript_reconciler: :opus,
    gloss: :opus,
    story_boundary: :opus,
    description: :sonnet,
    vocab: :sonnet,
    subtitle_reconciler: :sonnet,
    image_rank: :sonnet,
    tell_translate: :sonnet,
    web_search: :haiku,
    language_detect: :haiku
  }.freeze

  # Pre-registry key names that stay valid.
  ROLE_ENV = {
    subtitle_reconciler: "CLAUDE_RECONCILER_MODEL",
    web_search: "CLAUDE_WEB_MODEL"
  }.freeze

  EFFORT_LEVELS = %w[low medium high].freeze
  # Override values that turn effort off (parameter omitted) without a warning.
  EFFORT_OFF = %w[default none off].freeze

  # Short-output roles: a title, a description, a one-word language name.
  EFFORT = {
    description: "low",
    language_detect: "low"
  }.freeze

  LINE_ENV = {
    opus: "CLAUDE_OPUS_MODEL",
    sonnet: "CLAUDE_SONNET_MODEL",
    haiku: "CLAUDE_HAIKU_MODEL"
  }.freeze

  # List prices in USD per million tokens (P37-4), read by `stats --spend`
  # to price the token counts in run logs. Cache writes are the 5-minute TTL
  # rate (1.25x input). Earlier lines stay so older logs still price. Source:
  # vendor model table and prompt-caching economics, as of 2026-11-03.
  PRICES = {
    "claude-opus-5-5" => {input: 4.0, output: 20.0, cache_write: 5.0, cache_read: 0.20},
    "claude-sonnet-5-5" => {input: 2.0, output: 10.0, cache_write: 2.5, cache_read: 0.10},
    "claude-haiku-5-5" => {input: 0.10, output: 0.50, cache_write: 0.125, cache_read: 0.01},
    "claude-opus-4-7" => {input: 5.0, output: 25.0, cache_write: 6.25, cache_read: 0.50},
    "claude-opus-4-6" => {input: 5.0, output: 25.0, cache_write: 6.25, cache_read: 0.50}
  }.freeze

  module_function

  # Dollars for one model's token counts; nil when the model has no price.
  def cost(model, input:, output:, cache_write: 0, cache_read: 0)
    price = PRICES[model] or return nil
    (input * price[:input] + output * price[:output] +
      cache_write * price[:cache_write] + cache_read * price[:cache_read]) / 1_000_000.0
  end

  def for(role)
    line = ROLES.fetch(role) { raise ArgumentError, "unknown Claude model role: #{role.inspect}" }
    env(role_env(role)) || line_id(line)
  end

  def line_id(line)
    key = LINE_ENV.fetch(line) { raise ArgumentError, "unknown Claude model line: #{line.inspect}" }
    env(key) || (line == :opus && env("CLAUDE_MODEL")) || LINES.fetch(line)
  end

  def effort(role)
    ROLES.fetch(role) { raise ArgumentError, "unknown Claude model role: #{role.inspect}" }
    key = "CLAUDE_EFFORT_#{role.to_s.upcase}"
    value = env(key)
    return EFFORT[role] unless value

    level = value.strip.downcase
    return level if EFFORT_LEVELS.include?(level)
    return nil if EFFORT_OFF.include?(level)

    warn "Warning: #{key}=#{value.inspect} is not one of #{EFFORT_LEVELS.join("/")}; omitting effort"
    nil
  end

  def role_env(role)
    ROLE_ENV.fetch(role) { "CLAUDE_#{role.to_s.upcase}_MODEL" }
  end

  def env(key)
    value = ENV[key]
    value unless value.nil? || value.strip.empty?
  end
end
