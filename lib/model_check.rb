# frozen_string_literal: true

require_relative "claude_models"
require_relative "openai_client"

# Asks the vendors whether the chat models a show would use are served
# (P31-1, `podgen validate --models`). One minimal request per distinct
# model: a vendor's model list keeps naming a model after requests to it
# have started to fail, so only a request tells. On demand only — it is
# the one validate mode that reaches the network and spends (a few tokens
# per model). Transcription, speech and image models are not asked.
class ModelCheck
  Entry = Data.define(:vendor, :model, :used_by)
  Result = Data.define(:entry, :state, :detail)

  PROBE_TIMEOUT = 30

  # probe: ->(vendor, model) { :served | :not_served }; raises when the
  # vendor could not be asked. Tests inject a fake.
  def initialize(config, probe: nil)
    @config = config
    @probe = probe || method(:ask_vendor)
  end

  # Distinct [vendor, model] pairs with every setting that names them.
  def entries
    uses = Hash.new { |h, k| h[k] = [] }
    ClaudeModels::ROLES.each_key { |role| uses[["anthropic", ClaudeModels.for(role)]] << "role #{role}" }
    @config.languages.each do |lang|
      next if lang["code"] == @config.primary_language

      vendor, model, source = translation_model(lang)
      uses[[vendor, model]] << "#{lang["code"]} translation (#{source})"
    end
    uses.map { |(vendor, model), used_by| Entry.new(vendor: vendor, model: model, used_by: used_by) }
  end

  # One Result per entry: state :served, :not_served or :unknown (detail
  # says why the vendor could not be asked).
  def run
    entries.map do |entry|
      Result.new(entry: entry, state: @probe.call(entry.vendor, entry.model), detail: nil)
    rescue => e # skippable: one vendor out of reach must not hide the other's answer
      Result.new(entry: entry, state: :unknown, detail: "#{e.class}: #{e.message.to_s.lines.first.to_s.strip[0, 120]}")
    end
  end

  private

  def translation_model(lang)
    override = lang["translation_model"]
    if lang["translator"] == "openai"
      env = ENV[OpenAIClient::TRANSLATION_MODEL_ENV]
      return ["openai", override, "translation_model"] if override
      return ["openai", env, OpenAIClient::TRANSLATION_MODEL_ENV] if env

      ["openai", OpenAIClient::DEFAULT_TRANSLATION_MODEL, "built-in default"]
    else
      ["anthropic", override || ClaudeModels.for(:translation), override ? "translation_model" : "role translation"]
    end
  end

  def ask_vendor(vendor, model)
    (vendor == "openai") ? ask_openai(model) : ask_anthropic(model)
  end

  def ask_openai(model)
    require "openai"
    key = ENV.fetch("OPENAI_API_KEY") { raise "OPENAI_API_KEY environment variable is not set" }
    client = OpenAI::Client.new(api_key: key, timeout: PROBE_TIMEOUT, max_retries: 1)
    client.responses.create(model: model, input: "ok", max_output_tokens: 16)
    :served
  rescue OpenAI::Errors::NotFoundError
    :not_served
  end

  def ask_anthropic(model)
    require "anthropic"
    key = ENV.fetch("ANTHROPIC_API_KEY") { raise "ANTHROPIC_API_KEY environment variable is not set" }
    client = Anthropic::Client.new(api_key: key, timeout: PROBE_TIMEOUT, max_retries: 1)
    client.messages.create(model: model, max_tokens: 1, messages: [{role: "user", content: "ok"}])
    :served
  rescue Anthropic::Errors::NotFoundError
    :not_served
  end
end
