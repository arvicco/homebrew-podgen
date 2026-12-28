# frozen_string_literal: true

require_relative "../test_helper"
require "claude_models"

ENV["ANTHROPIC_API_KEY"] ||= "test-key"
require "agents/description_agent"

class TestDescriptionAgent < Minitest::Test
  # --- clean_title ---

  def test_clean_title_returns_cleaned
    agent = build_agent("Lačni medved")
    result = agent.clean_title(title: "PRAVLJICA ZA OTROKE: Lačni medved")
    assert_equal "Lačni medved", result
  end

  def test_clean_title_empty_returns_original
    agent = build_agent("anything")
    assert_equal "", agent.clean_title(title: "")
    assert_nil agent.clean_title(title: nil)
  end

  def test_clean_title_on_api_error_returns_original
    agent = build_agent_with_error
    result = agent.clean_title(title: "Some Title")
    assert_equal "Some Title", result
  end

  def test_clean_title_empty_result_returns_original
    agent = build_agent("")
    result = agent.clean_title(title: "Original Title")
    assert_equal "Original Title", result
  end

  # --- Q-78: trailing episode counters ---

  def test_clean_title_prompt_names_trailing_episode_counters_with_both_examples
    prompt = DescriptionAgent.new.send(:clean_title_system_prompt)

    assert_match(/episode counter/i, prompt)
    assert_includes prompt, '"El jardín de doña Cleo 291 | Cuentos infantiles" → "El jardín de doña Cleo"'
    assert_includes prompt, '"Hiša številka 203" → "Hiša številka 203"'
  end

  def test_clean_title_warns_when_the_result_still_ends_in_a_bare_number
    logs = []
    logger = Object.new
    logger.define_singleton_method(:log) { |m| logs << m }
    logger.define_singleton_method(:error) { |m| logs << m }
    agent = DescriptionAgent.new(logger: logger)
    agent.instance_variable_set(:@client, MockTextClient.new("El jardín de doña Cleo 291"))

    result = agent.clean_title(title: "El jardín de doña Cleo 291 | Cuentos infantiles")

    assert_equal "El jardín de doña Cleo 291", result, "the model's answer is kept; the warning is the signal"
    assert_equal 1, logs.count { |l| l.include?("Warning:") && l.include?("bare number") }
  end

  def test_clean_title_warns_even_for_a_real_title_ending_in_a_number
    # Intended: the warning is a glance point for a human reading the run
    # log, not a verdict; "Hiša številka 203" is kept AND flagged.
    logs = []
    logger = Object.new
    logger.define_singleton_method(:log) { |m| logs << m }
    logger.define_singleton_method(:error) { |m| logs << m }
    agent = DescriptionAgent.new(logger: logger)
    agent.instance_variable_set(:@client, MockTextClient.new("Hiša številka 203"))

    result = agent.clean_title(title: "Hiša številka 203")

    assert_equal "Hiša številka 203", result
    assert_equal 1, logs.count { |l| l.include?("bare number") }
  end

  def test_clean_title_does_not_warn_for_a_clean_title
    logs = []
    logger = Object.new
    logger.define_singleton_method(:log) { |m| logs << m }
    logger.define_singleton_method(:error) { |m| logs << m }
    agent = DescriptionAgent.new(logger: logger)
    agent.instance_variable_set(:@client, MockTextClient.new("El conejo de la luna"))

    agent.clean_title(title: "El conejo de la luna")

    assert_empty logs.select { |l| l.include?("bare number") }
  end

  # --- ALL CAPS normalization (pre-LLM) ---
  # We assert on what the LLM RECEIVES, not the response, because the LLM is
  # mocked. The point of normalization is to denormalize at input so the LLM's
  # "preserve capitalization" rule can't echo screaming caps back.

  def test_clean_title_sends_normalized_title_to_llm_when_all_caps
    agent = build_agent("ignored")
    client = agent.instance_variable_get(:@client)
    agent.clean_title(title: "UNA NOTTE FANTASMAGORICA")
    sent = client.last_call[:messages].first[:content]
    assert_equal "Una notte fantasmagorica", sent
  end

  def test_clean_title_normalizes_all_caps_unicode_preserving_accents
    agent = build_agent("ignored")
    client = agent.instance_variable_get(:@client)
    agent.clean_title(title: "PRAVLJICA O ČRNI OVCI")
    sent = client.last_call[:messages].first[:content]
    assert_equal "Pravljica o črni ovci", sent
  end

  def test_clean_title_leaves_mixed_case_unchanged
    agent = build_agent("ignored")
    client = agent.instance_variable_get(:@client)
    agent.clean_title(title: "Una notte FANTASMAGORICA")
    sent = client.last_call[:messages].first[:content]
    assert_equal "Una notte FANTASMAGORICA", sent
  end

  def test_clean_title_does_not_normalize_short_uppercase
    agent = build_agent("ignored")
    client = agent.instance_variable_get(:@client)
    agent.clean_title(title: "AI")
    sent = client.last_call[:messages].first[:content]
    assert_equal "AI", sent
  end

  # --- ALL CAPS normalization (post-LLM) ---
  # Regression for fiabe-2026-05-17: the RSS title was
  #   "LA VERA STORIA DELL'APE E DEL FIORE SENZA NOME di Julian Canettieri (vincitore...)"
  # Mixed-case suffix pulled the uppercase ratio under 70%, so the input
  # was not normalized. The LLM then stripped the suffix and returned
  # "LA VERA STORIA DELL'APE E DEL FIORE SENZA NOME" — now all-caps but
  # past the normalization point. Output must also be normalized.

  def test_clean_title_normalizes_all_caps_in_llm_response
    agent = build_agent("LA VERA STORIA DELL'APE E DEL FIORE SENZA NOME")
    # Pre-normalization sees a mixed-case input and leaves it alone.
    result = agent.clean_title(title: "Una storia: LA VERA STORIA DELL'APE E DEL FIORE SENZA NOME di Julian Canettieri")
    assert_equal "La vera storia dell'ape e del fiore senza nome", result
  end

  def test_clean_title_leaves_properly_cased_llm_response_unchanged
    agent = build_agent("La vera storia dell'ape")
    result = agent.clean_title(title: "Una storia: La vera storia dell'ape")
    assert_equal "La vera storia dell'ape", result
  end

  # --- clean ---

  def test_clean_returns_cleaned_description
    agent = build_agent("A bear goes on an adventure.")
    result = agent.clean(title: "Lačni medved", description: "A bear goes on an adventure. Subscribe! #kids")
    assert_equal "A bear goes on an adventure.", result
  end

  def test_clean_empty_description_returns_original
    agent = build_agent("anything")
    assert_equal "", agent.clean(title: "T", description: "")
    assert_nil agent.clean(title: "T", description: nil)
  end

  def test_clean_on_api_error_returns_original
    agent = build_agent_with_error
    result = agent.clean(title: "T", description: "Original desc")
    assert_equal "Original desc", result
  end

  def test_clean_empty_result_returns_original
    agent = build_agent("")
    result = agent.clean(title: "T", description: "Original desc")
    assert_equal "Original desc", result
  end

  # --- generate_title ---

  def test_generate_title_returns_generated_title
    agent = build_agent("Szczepan i smok")
    result = agent.generate_title(transcript: "Dawno temu żył sobie chłopiec imieniem Szczepan...", language: "Polish")
    assert_equal "Szczepan i smok", result
  end

  def test_generate_title_empty_transcript_returns_nil
    agent = build_agent("anything")
    assert_nil agent.generate_title(transcript: "", language: "Polish")
    assert_nil agent.generate_title(transcript: nil, language: "Polish")
  end

  def test_generate_title_on_api_error_returns_nil
    agent = build_agent_with_error
    assert_nil agent.generate_title(transcript: "Some text", language: "Polish")
  end

  def test_generate_title_empty_result_returns_nil
    agent = build_agent("")
    assert_nil agent.generate_title(transcript: "Some text", language: "Polish")
  end

  # --- generate ---

  def test_generate_returns_description
    agent = build_agent("A story about a hungry bear.")
    result = agent.generate(title: "Lačni medved", transcript: "Nekoč je živel medved...")
    assert_equal "A story about a hungry bear.", result
  end

  def test_generate_empty_transcript_returns_empty
    agent = build_agent("anything")
    assert_equal "", agent.generate(title: "T", transcript: "")
    assert_equal "", agent.generate(title: "T", transcript: nil)
  end

  def test_generate_on_api_error_returns_empty
    agent = build_agent_with_error
    result = agent.generate(title: "T", transcript: "Some transcript")
    assert_equal "", result
  end

  # Q-106 (P12-1): a failed generation is a counted warning, not a plain line.
  def test_generate_on_api_error_records_one_counted_warning
    warnings = []
    logger = Object.new
    logger.define_singleton_method(:log) { |_m| }
    logger.define_singleton_method(:warning) { |m| warnings << m }
    agent = DescriptionAgent.new(logger: logger)
    agent.instance_variable_set(:@client, MockTextClient.new(nil, error: RuntimeError.new("API down")))

    assert_equal "", agent.generate(title: "T", transcript: "Some transcript")
    assert_equal ["[DescriptionAgent] Warning: Description generation failed: RuntimeError: API down"], warnings
  end

  # Q-107 (P20-7): a caller that counts the empty result itself gets the
  # cause as a plain line, never a second count.
  def test_generate_on_api_error_uncounted_when_caller_counts
    warnings = []
    lines = []
    logger = Object.new
    logger.define_singleton_method(:log) { |m| lines << m }
    logger.define_singleton_method(:warning) { |m| warnings << m }
    agent = DescriptionAgent.new(logger: logger)
    agent.instance_variable_set(:@client, MockTextClient.new(nil, error: RuntimeError.new("API down")))

    assert_equal "", agent.generate(title: "T", transcript: "Some transcript", count_failure: false)
    assert_empty warnings
    assert_includes lines, "[DescriptionAgent] Description generation failed: RuntimeError: API down"
  end

  def test_generate_truncates_long_transcript
    agent = build_agent("Short description")
    client = agent.instance_variable_get(:@client)

    long_transcript = "x" * 5000
    agent.generate(title: "T", transcript: long_transcript)

    user_msg = client.last_call[:messages].first[:content]
    # TRANSCRIPT_LIMIT is 2000
    assert user_msg.length < 5000
  end

  # --- model selection ---

  def test_default_model_is_sonnet
    prev_desc = ENV.delete("CLAUDE_DESCRIPTION_MODEL")
    prev_web = ENV.delete("CLAUDE_WEB_MODEL")
    agent = DescriptionAgent.new
    assert_equal ClaudeModels.for(:description), agent.instance_variable_get(:@model)
  ensure
    ENV["CLAUDE_DESCRIPTION_MODEL"] = prev_desc if prev_desc
    ENV["CLAUDE_WEB_MODEL"] = prev_web if prev_web
  end

  def test_claude_description_model_env_overrides_default
    ENV["CLAUDE_DESCRIPTION_MODEL"] = "claude-haiku-4-5-20251001"
    agent = DescriptionAgent.new
    assert_equal "claude-haiku-4-5-20251001", agent.instance_variable_get(:@model)
  ensure
    ENV.delete("CLAUDE_DESCRIPTION_MODEL")
  end

  def test_claude_web_model_does_not_affect_description_agent
    ENV.delete("CLAUDE_DESCRIPTION_MODEL")
    ENV["CLAUDE_WEB_MODEL"] = "claude-haiku-4-5-20251001"
    agent = DescriptionAgent.new
    assert_equal ClaudeModels.for(:description), agent.instance_variable_get(:@model)
  ensure
    ENV.delete("CLAUDE_WEB_MODEL")
  end

  # --- system prompt anti-conversational guards ---

  def test_clean_title_prompt_forbids_conversational_responses
    agent = DescriptionAgent.new
    prompt = agent.send(:clean_title_system_prompt)
    assert_match(/never ask questions/i, prompt)
    assert_match(/never explain/i, prompt)
  end

  def test_clean_title_prompt_includes_question_shaped_title_example
    # Regression: bajke 2026-05-01 — "Kaj delam narobe" was interpreted as
    # a question by the LLM, which then echoed example titles back as a
    # conversational reply. The prompt must teach: ambiguous input is a title.
    agent = DescriptionAgent.new
    prompt = agent.send(:clean_title_system_prompt)
    assert_match(/Kaj delam narobe.*Kaj delam narobe/m, prompt,
      "expected the question-shaped title example to be present")
  end

  # --- effort (P5-1): short-output role runs at low effort ---

  def test_every_call_passes_low_effort
    saved = ENV.delete("CLAUDE_EFFORT_DESCRIPTION")
    agent = build_agent("Some text")
    client = agent.instance_variable_get(:@client)

    agent.clean_title(title: "A title")
    agent.clean(title: "A title", description: "A description")
    agent.generate_title(transcript: "Once upon a time", language: "English")
    agent.generate(title: "A title", transcript: "Once upon a time")

    assert_equal 4, client.calls.length
    client.calls.each { |kw| assert_equal({effort: :low}, kw[:output_config]) }
  ensure
    ENV["CLAUDE_EFFORT_DESCRIPTION"] = saved if saved
  end

  # P10-1 (Q-87): every call carries the bounded request options.
  def test_every_call_carries_the_bounded_request_options
    agent = build_agent("Some text")
    client = agent.instance_variable_get(:@client)

    agent.clean_title(title: "A title")
    agent.clean(title: "A title", description: "A description")
    agent.generate_title(transcript: "Once upon a time", language: "English")
    agent.generate(title: "A title", transcript: "Once upon a time")

    assert_equal 4, client.calls.length
    client.calls.each do |kw|
      assert_equal({timeout: AnthropicClient::REQUEST_TIMEOUT, max_retries: 1}, kw[:request_options])
    end
  end

  # Q-117: each failed LLM cleanup/generation is one counted warning.
  def test_clean_title_clean_and_generate_title_failures_each_count_once
    warnings = []
    logger = Object.new
    logger.define_singleton_method(:log) { |_m| nil }
    logger.define_singleton_method(:warning) { |m| warnings << m }
    agent = DescriptionAgent.new(logger: logger)
    agent.instance_variable_set(:@client, MockTextClient.new(nil, error: RuntimeError.new("API down")))

    assert_equal "Some Title", agent.clean_title(title: "Some Title")
    assert_equal "Desc", agent.clean(title: "T", description: "Desc")
    assert_nil agent.generate_title(transcript: "Some transcript", language: "sl")

    assert_equal [
      "[DescriptionAgent] Warning: Title cleanup failed: RuntimeError: API down (non-fatal, keeping original)",
      "[DescriptionAgent] Warning: Description cleanup failed: RuntimeError: API down (non-fatal, keeping original)",
      "[DescriptionAgent] Warning: Title generation failed: RuntimeError: API down (non-fatal)"
    ], warnings
  end

  # P37-6: transient API errors are retried like the other Claude call sites.
  def test_clean_title_retries_internal_server_error
    agent, client = build_flaky_agent("Lačni medved", failures: [overloaded_error])

    assert_equal "Lačni medved", agent.clean_title(title: "PRAVLJICA ZA OTROKE: Lačni medved")
    assert_equal 2, client.calls.size
  end

  def test_every_call_retries_a_transient_error_three_times
    {
      -> { it.clean_title(title: "Some Title") } => "answer",
      -> { it.clean(title: "T", description: "Desc") } => "answer",
      -> { it.generate_title(transcript: "Some transcript", language: "sl") } => "answer",
      -> { it.generate(title: "T", transcript: "Some transcript") } => "answer"
    }.each do |call, expected|
      agent, client = build_flaky_agent("answer", failures: Array.new(3) { overloaded_error })
      assert_equal expected, call.call(agent)
      assert_equal 4, client.calls.size
    end
  end

  def test_max_tokens_stop_is_a_failure_on_every_call
    agent, = build_flaky_agent("Cut ti", stop_reason: "max_tokens")

    assert_equal "Some Title", agent.clean_title(title: "Some Title")
    assert_equal "Desc", agent.clean(title: "T", description: "Desc")
    assert_nil agent.generate_title(transcript: "Some transcript", language: "sl")
    assert_equal "", agent.generate(title: "T", transcript: "Some transcript")
  end

  private

  def overloaded_error
    Anthropic::Errors::InternalServerError.new(url: URI("https://api.anthropic.com"), status: 529, headers: {},
      body: nil, request: nil, response: nil, message: "overloaded")
  end

  def build_flaky_agent(text, failures: [], stop_reason: "end_turn")
    agent = DescriptionAgent.new
    agent.define_singleton_method(:sleep) { |_s| nil }
    client = FlakyClient.new(text, failures: failures, stop_reason: stop_reason)
    agent.instance_variable_set(:@client, client)
    [agent, client]
  end

  # Raises each queued failure in turn, then answers.
  class FlakyClient
    attr_reader :calls

    def initialize(text, failures:, stop_reason:)
      @text = text
      @failures = failures.dup
      @stop_reason = stop_reason
      @calls = []
    end

    def messages = self

    def create(**kw)
      @calls << kw
      raise @failures.shift unless @failures.empty?

      msg = MockTextMsg.new(@text)
      reason = @stop_reason
      msg.define_singleton_method(:stop_reason) { reason }
      msg
    end
  end

  def build_agent(response_text)
    agent = DescriptionAgent.new
    client = MockTextClient.new(response_text)
    agent.instance_variable_set(:@client, client)
    agent
  end

  def build_agent_with_error
    agent = DescriptionAgent.new
    client = MockTextClient.new(nil, error: RuntimeError.new("API down"))
    agent.instance_variable_set(:@client, client)
    agent
  end

  class MockTextClient
    attr_reader :calls

    def initialize(text, error: nil)
      @text = text
      @error = error
      @calls = []
    end

    def messages = self
    def last_call = @calls.last

    def create(**kw)
      @calls << kw
      raise @error if @error
      MockTextMsg.new(@text)
    end
  end

  class MockTextMsg
    def initialize(text) = @text = text
    def stop_reason = "end_turn"
    def usage = MockUsage.new
    def content = [MockBlock.new(@text)]
  end

  MockBlock = Struct.new(:text)

  class MockUsage
    def input_tokens = 100
    def output_tokens = 30
    def cache_creation_input_tokens = 0
    def cache_read_input_tokens = 0
  end
end
