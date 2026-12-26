# frozen_string_literal: true

require_relative "../test_helper"

ENV["ANTHROPIC_API_KEY"] ||= "test-key"
ENV["OPENAI_API_KEY"] ||= "test-key"
require "agents/translation_agent"

class TestTranslationAgent < Minitest::Test
  def test_translate_returns_translated_script
    agent = build_agent("sl")
    stub_client(agent, title: "Epizoda 1", segments: [{ name: "Uvod", text: "Pozdravljeni!" }, { name: "Konec", text: "Hvala." }])

    result = agent.translate(sample_script)
    assert_equal "Epizoda 1", result[:title]
    assert_equal 2, result[:segments].length
    assert_equal "Uvod", result[:segments].first[:name]
    assert_equal "Pozdravljeni!", result[:segments].first[:text]
  end

  # --- P1-11: output cap + truncation (incident 2026-10-09) ---

  def test_translate_requests_max_tokens_of_at_least_16384
    agent = build_agent("sl")
    client = stub_client(agent, title: "E")

    agent.translate(sample_script)

    assert_operator client.last_call[:max_tokens], :>=, 16384
  end

  def test_translate_does_not_retry_when_output_truncated_at_max_tokens
    agent = build_agent("sl")
    client = MockClient.new({ error: "unexpected end of input" }, stop_reason: "max_tokens")
    agent.instance_variable_set(:@client, client)

    assert_raises(TruncatedOutputError) { agent.translate(sample_script) }
    assert_equal 1, client.calls.length, "a max_tokens truncation is deterministic; must not be retried"
  end

  def test_translate_raises_on_nil_parsed_output
    agent = build_agent("sl")
    stub_client(agent, nil_output: true)

    err = assert_raises(RuntimeError) { agent.translate(sample_script) }
    assert_includes err.message, "No parsed output"
  end

  def test_prompt_includes_language_name
    agent = build_agent("sl")
    client = stub_client(agent, title: "T")

    agent.translate(sample_script)
    system = client.last_call[:system]
    assert_includes system, "Slovenian"
  end

  def test_prompt_uses_natural_conventions_not_blanket_preserve
    agent = build_agent("de")
    client = stub_client(agent, title: "T")

    agent.translate(sample_script)
    system = client.last_call[:system]
    # New prompt: trust target-language conventions, don't force English-as-is.
    assert_includes system, "natural conventions"
    refute_includes system, "as-is"
    # Mentions both Latin-script preservation and non-Latin transliteration as examples
    assert_includes system, "ビットコイン"
  end

  def test_prompt_omits_glossary_block_when_empty
    agent = build_agent("de")
    client = stub_client(agent, title: "T")

    agent.translate(sample_script)
    refute_includes client.last_call[:system], "GLOSSARY"
  end

  def test_prompt_includes_glossary_pairs_when_provided
    agent = TranslationAgent.new(target_language: "jp", glossary: {
      "Bitcoin" => "ビットコイン",
      "GitHub" => "GitHub",
      "mining" => "マイニング"
    })
    agent.define_singleton_method(:sleep) { |_| }
    stub_client(agent, title: "T")

    agent.translate(sample_script)
    system = agent.instance_variable_get(:@client).last_call[:system]

    assert_includes system, "GLOSSARY"
    assert_includes system, %{"Bitcoin" → "ビットコイン"}
    assert_includes system, %{"GitHub" → "GitHub"}
    assert_includes system, %{"mining" → "マイニング"}
  end

  def test_prompt_instructs_segment_name_translation
    agent = build_agent("de")
    client = stub_client(agent, title: "T")

    agent.translate(sample_script)
    system = client.last_call[:system]
    assert_includes system, "Translate every segment name"
    refute_includes system, "same segment names"
  end

  def test_format_script_for_translation
    agent = build_agent("sl")
    formatted = agent.send(:format_script_for_translation, sample_script)

    assert_includes formatted, "Title: Episode 1"
    assert_includes formatted, "--- Opening ---"
    assert_includes formatted, "Hello everyone!"
    assert_includes formatted, "--- Wrap-Up ---"
    assert_includes formatted, "Thanks for listening."
  end

  def test_unknown_language_code_uses_code_as_name
    agent = build_agent("xx")
    client = stub_client(agent, title: "T")

    agent.translate(sample_script)
    system = client.last_call[:system]
    assert_includes system, "xx"
  end

  def test_country_code_aliases_resolve_to_language_name
    # jp/cn/kr are common country-code aliases for ja/zh/ko
    {
      "jp" => "Japanese",
      "cn" => "Chinese",
      "kr" => "Korean"
    }.each do |code, expected_name|
      agent = build_agent(code)
      client = stub_client(agent, title: "T")
      agent.translate(sample_script)
      assert_includes client.last_call[:system], expected_name,
        "Expected #{code} to resolve to #{expected_name} in prompt"
    end
  end

  def test_translate_carries_top_level_sources_from_original
    agent = build_agent("sl")
    stub_client(agent, title: "T")

    script_with_sources = sample_script.merge(sources: [
      { title: "S1", url: "https://example.com/1" }
    ])

    result = agent.translate(script_with_sources)
    assert_equal [{ title: "S1", url: "https://example.com/1" }], result[:sources]
  end

  def test_translate_carries_per_segment_sources_by_index
    agent = build_agent("sl")
    stub_client(agent, title: "T", segments: [
      { name: "Open", text: "A." },
      { name: "Conclude", text: "B." }
    ])

    script_with_sources = {
      title: "Original",
      segments: [
        { name: "Opening", text: "Hello.", sources: [{ title: "Src1", url: "https://example.com/1" }] },
        { name: "Wrap", text: "Bye.", sources: [{ title: "Src2", url: "https://example.com/2" }] }
      ]
    }

    result = agent.translate(script_with_sources)

    assert_equal [{ title: "Src1", url: "https://example.com/1" }], result[:segments][0][:sources]
    assert_equal [{ title: "Src2", url: "https://example.com/2" }], result[:segments][1][:sources]
  end

  # P17-3 (Q-135): a translation with fewer segments than the script would
  # shift every per-segment source by index; it is a structured-output
  # error, so the existing retry re-asks.
  def test_translate_segment_count_mismatch_raises_structured_output_error_and_retries
    agent = build_agent("sl")
    client = stub_client(agent, title: "T", segments: [{ name: "Open", text: "A." }])

    err = assert_raises(RuntimeError) { agent.translate(sample_script) }

    assert_includes err.message, "Segment count mismatch: expected 2, got 1"
    assert_equal TranslationAgent::MAX_RETRIES + 1, client.calls.length, "retried like any StructuredOutputError"
  end

  def test_translate_segment_count_mismatch_then_full_answer_succeeds
    agent = build_agent("sl")
    short = MockTranslation.new("T", [MockSegment.new("Open", "A.")])
    full = MockTranslation.new("T", [MockSegment.new("Open", "A."), MockSegment.new("Wrap", "B.")])
    client = MockClient.new(short)
    outputs = [short, full]
    client.define_singleton_method(:create) { |**kw| (@calls << kw; MockMsg.new(outputs.shift)) }
    agent.instance_variable_set(:@client, client)

    result = agent.translate(sample_script)

    assert_equal 2, client.calls.length
    assert_equal %w[A. B.], result[:segments].map { |s| s[:text] }
  end

  # A segment far shorter than its source is a summary or a gap, not a
  # language script: retried like a malformed structure.
  def test_translate_segment_below_length_floor_raises_structured_output_error_and_retries
    agent = build_agent("es")
    long_source = { title: "T", segments: [{ name: "Open", text: "Lorem ipsum dolor sit amet. " * 10 }, { name: "Wrap", text: "Bye." }] }
    client = stub_client(agent, title: "T", segments: [{ name: "Abre", text: "Resumen breve." }, { name: "Fin", text: "Adios." }])

    err = assert_raises(RuntimeError) { agent.translate(long_source) }

    assert_includes err.message, "Segment 1 (Abre) is 14 characters against 279 in the source"
    assert_equal TranslationAgent::MAX_RETRIES + 1, client.calls.length, "retried like any StructuredOutputError"
  end

  def test_translate_empty_segment_for_a_short_source_raises
    agent = build_agent("es")
    stub_client(agent, title: "T", segments: [{ name: "Abre", text: "Hola a todos." }, { name: "Fin", text: "  " }])

    err = assert_raises(RuntimeError) { agent.translate(sample_script) }

    assert_includes err.message, "Segment 2 (Fin) is empty"
  end

  # Japanese needs far fewer characters than a Latin-script source for the
  # same content; its floor is set for that.
  def test_translate_dense_script_language_at_a_third_of_the_source_passes
    agent = build_agent("ja")
    long_source = { title: "T", segments: [{ name: "Open", text: "a" * 300 }, { name: "Wrap", text: "b" * 300 }] }
    stub_client(agent, title: "T", segments: [{ name: "開始", text: "あ" * 90 }, { name: "終わり", text: "い" * 90 }])

    result = agent.translate(long_source)

    assert_equal 2, result[:segments].length
  end

  def test_translate_dense_script_language_code_is_matched_in_any_case
    agent = build_agent("JA")
    long_source = { title: "T", segments: [{ name: "Open", text: "a" * 300 }, { name: "Wrap", text: "b" * 300 }] }
    stub_client(agent, title: "T", segments: [{ name: "開始", text: "あ" * 90 }, { name: "終わり", text: "い" * 90 }])

    assert_equal 2, agent.translate(long_source)[:segments].length
  end

  def test_translate_omits_sources_when_original_has_none
    agent = build_agent("sl")
    stub_client(agent, title: "T")

    result = agent.translate(sample_script)  # sample has no sources
    refute result[:segments].first.key?(:sources)
    refute result.key?(:sources)
  end

  def test_unknown_backend_raises
    err = assert_raises(ArgumentError) { TranslationAgent.new(target_language: "jp", backend: "bogus") }
    assert_includes err.message, "Unknown translation backend"
  end

  def test_model_override_is_applied_for_claude_backend
    agent = TranslationAgent.new(target_language: "es", backend: "claude", model_override: "claude-haiku-4-5-20251001")
    assert_equal "claude-haiku-4-5-20251001", agent.instance_variable_get(:@model)
  end

  # --- OpenAI backend ---

  def test_openai_backend_uses_responses_api
    agent = build_openai_agent("jp")
    client = stub_openai_client(agent, title: "エピソード1", segments: [{ name: "オープニング", text: "こんにちは" }, { name: "まとめ", text: "ありがとう" }])

    result = agent.translate(sample_script)
    assert_equal "エピソード1", result[:title]
    assert_equal 2, result[:segments].length
    assert_equal "オープニング", result[:segments].first[:name]
    # Confirm we hit responses.create, not messages.create
    assert_equal :responses, client.api_called
  end

  def test_openai_backend_uses_default_model_when_no_override
    agent = TranslationAgent.new(target_language: "jp", backend: "openai")
    assert_equal "gpt-6.2-sol", agent.instance_variable_get(:@openai_model)
  end

  def test_openai_backend_respects_model_override
    agent = TranslationAgent.new(target_language: "jp", backend: "openai", model_override: "gpt-4o")
    assert_equal "gpt-4o", agent.instance_variable_get(:@openai_model)
  end

  # --- P31-1: a model the vendor does not serve is one named error ---

  def openai_404(code)
    OpenAI::Errors::APIStatusError.for(
      url: URI("https://api.openai.com/v1/responses"), status: 404, headers: {}, request: nil, response: nil,
      body: {error: {message: "The model `gpt-5` has been deprecated", type: "invalid_request_error", param: nil, code: code}}
    )
  end

  def raising_openai_agent(error, **opts)
    agent = TranslationAgent.new(target_language: "es", backend: "openai", **opts)
    agent.define_singleton_method(:sleep) { |_| }
    calls = []
    agent.define_singleton_method(:openai_request) { |*| calls << 1 and raise error }
    [agent, calls]
  end

  def test_openai_model_not_found_is_raised_as_not_served_naming_the_setting
    agent, calls = raising_openai_agent(openai_404("model_not_found"), model_override: "gpt-5")

    error = assert_raises(ModelNotServedError) { agent.translate(sample_script) }

    assert_equal "model gpt-5 is not served by openai — change translation_model in guidelines.md", error.message
    assert_equal 1, calls.size, "not retried"
  end

  def test_openai_model_not_found_on_the_default_names_the_language_row
    ENV.delete("OPENAI_TRANSLATION_MODEL")
    agent, = raising_openai_agent(openai_404("model_not_found"))

    error = assert_raises(ModelNotServedError) { agent.translate(sample_script) }

    assert_equal "model #{OpenAIClient::DEFAULT_TRANSLATION_MODEL} is not served by openai — set translation_model in guidelines.md", error.message
  end

  def test_openai_model_not_found_on_the_env_model_names_the_variable
    ENV["OPENAI_TRANSLATION_MODEL"] = "gpt-old"
    agent, = raising_openai_agent(openai_404("model_not_found"))

    error = assert_raises(ModelNotServedError) { agent.translate(sample_script) }

    assert_equal "model gpt-old is not served by openai — change OPENAI_TRANSLATION_MODEL", error.message
  ensure
    ENV.delete("OPENAI_TRANSLATION_MODEL")
  end

  def test_openai_other_404_is_not_a_model_error
    agent, = raising_openai_agent(openai_404("not_found"), model_override: "gpt-5")

    assert_raises(OpenAI::Errors::NotFoundError) { agent.translate(sample_script) }
  end

  def test_claude_404_is_raised_as_not_served_naming_the_role_variable
    agent = build_agent("es")
    error = Anthropic::Errors::APIStatusError.for(
      url: URI("https://api.anthropic.com/v1/messages"), status: 404, headers: {}, request: nil, response: nil,
      body: {type: "error", error: {type: "not_found_error", message: "model: claude-old"}}
    )
    agent.define_singleton_method(:claude_request) { |*| raise error }

    raised = assert_raises(ModelNotServedError) { agent.translate(sample_script) }

    assert_match(/\Amodel \S+ is not served by anthropic — set CLAUDE_TRANSLATION_MODEL\z/, raised.message)
  end

  def test_openai_backend_respects_env_default_model
    ENV["OPENAI_TRANSLATION_MODEL"] = "gpt-4o-mini"
    agent = TranslationAgent.new(target_language: "jp", backend: "openai")
    assert_equal "gpt-4o-mini", agent.instance_variable_get(:@openai_model)
  ensure
    ENV.delete("OPENAI_TRANSLATION_MODEL")
  end

  def test_openai_backend_raises_on_empty_output
    agent = build_openai_agent("jp")
    stub_openai_client(agent, empty: true)

    err = assert_raises(RuntimeError) { agent.translate(sample_script) }
    assert_includes err.message, "no parsed output"
  end

  def test_openai_backend_skips_reasoning_items_with_nil_content
    # Regression: GPT-5 interleaves ResponseReasoningItem entries (content: nil)
    # with message items in response.output. Prior code crashed with
    # `undefined method 'parsed' for nil` because flat_map(&:content) included nil.
    agent = build_openai_agent("ja")

    reasoning = OpenAI::Models::Responses::ResponseReasoningItem.new({})
    reasoning.define_singleton_method(:content) { nil }

    parsed = MockTranslation.new("Title", [MockSegment.new("Open", "Hello"), MockSegment.new("Wrap", "Bye")])
    msg = OpenAI::Models::Responses::ResponseOutputMessage.new({})
    msg.define_singleton_method(:content) { [MockOpenAIContent.new(parsed)] }

    response = MockOpenAIResponse.new([reasoning, msg])
    agent.instance_variable_set(:@openai_client, MockOpenAIClient.new(response))

    result = agent.translate(sample_script)
    assert_equal "Title", result[:title]
    assert_equal "Hello", result[:segments].first[:text]
  end

  # --- P4-4: one core — no OpenAI output cap, truncation check, shared log shape ---

  # No output cap on the OpenAI path: Responses API `max_output_tokens`
  # counts reasoning tokens too, and the production ja translator (a reasoning model)
  # reasons by default — a cap could truncate a long script and drop the
  # episode. Only the model's own ceiling can produce an incomplete response.
  def test_openai_backend_request_carries_no_max_output_tokens
    agent = build_openai_agent("jp")
    client = stub_openai_client(agent, title: "T")

    agent.translate(sample_script)

    refute client.last_call.key?(:max_output_tokens)
  end

  def test_openai_backend_does_not_retry_when_incomplete_at_max_output_tokens
    agent = build_openai_agent("jp")
    response = OpenAI::Internal::Type::Converter.coerce(
      OpenAI::Models::Responses::Response,
      { status: "incomplete", incomplete_details: { reason: "max_output_tokens" }, output: [],
        usage: openai_usage_hash(output_tokens: 16384) }
    )
    client = MockOpenAIClient.new(response)
    agent.instance_variable_set(:@openai_client, client)

    err = assert_raises(TruncatedOutputError) { agent.translate(sample_script) }
    assert_match(/\AOutput truncated at max_output_tokens \(16384 output tokens\)/, err.message)
    assert_equal 1, client.calls.length, "a max-output truncation is deterministic; must not be retried"
  end

  def test_openai_backend_logs_same_four_line_shape_as_claude
    lines = []
    logger = Object.new
    logger.define_singleton_method(:log) { |msg| lines << msg }
    agent = TranslationAgent.new(target_language: "sl", backend: "openai", logger: logger)
    response = stub_openai_client(agent, title: "T").response
    response.status = :completed
    response.usage = OpenAI::Internal::Type::Converter.coerce(
      OpenAI::Models::Responses::ResponseUsage, openai_usage_hash(output_tokens: 400)
    )

    agent.translate(sample_script)

    assert_equal 4, lines.length
    assert_match(/\A\[TranslationAgent\] Translation generated in [\d.]+s \(completed\)\z/, lines[1])
    assert_equal "[TranslationAgent]   Input: 500 tokens | Output: 400 tokens", lines[2]
    assert_equal "[TranslationAgent] Translation complete: 2 segments", lines[3]
  end

  def test_prompt_glossary_block_unindented_with_escaped_quotes
    agent = TranslationAgent.new(target_language: "sl", glossary: { "say \"hi\"" => "x", "Bitcoin" => "bitcoin" })

    prompt = agent.send(:build_system_prompt)

    assert prompt.end_with?("overriding the natural-conventions rule above):\n" \
      "- \"say \\\"hi\\\"\" → \"x\"\n" \
      "- \"Bitcoin\" → \"bitcoin\"\n"), prompt
  end

  private

  def sample_script
    {
      title: "Episode 1",
      segments: [
        { name: "Opening", text: "Hello everyone!" },
        { name: "Wrap-Up", text: "Thanks for listening." }
      ]
    }
  end

  def build_agent(lang)
    agent = TranslationAgent.new(target_language: lang)
    agent.define_singleton_method(:sleep) { |_| }
    agent
  end

  def build_openai_agent(lang)
    agent = TranslationAgent.new(target_language: lang, backend: "openai")
    agent.define_singleton_method(:sleep) { |_| }
    agent
  end

  def stub_openai_client(agent, title: nil, segments: nil, empty: false)
    response = if empty
      MockOpenAIResponse.new([])
    else
      segs = (segments || TWO_SEGMENTS).map { |s| MockSegment.new(s[:name], s[:text]) }
      content = MockOpenAIContent.new(MockTranslation.new(title, segs))
      # Real ResponseOutputMessage so the production code's `grep(class)` matches.
      msg = OpenAI::Models::Responses::ResponseOutputMessage.new({})
      msg.define_singleton_method(:content) { [content] }
      MockOpenAIResponse.new([msg])
    end
    client = MockOpenAIClient.new(response)
    agent.instance_variable_set(:@openai_client, client)
    client
  end

  def openai_usage_hash(output_tokens:)
    { input_tokens: 500, output_tokens: output_tokens, total_tokens: 500 + output_tokens,
      input_tokens_details: { cached_tokens: 0 }, output_tokens_details: { reasoning_tokens: 0 } }
  end

  def stub_client(agent, title: nil, segments: nil, nil_output: false)
    output = if nil_output
      nil
    else
      segs = (segments || TWO_SEGMENTS).map { |s| MockSegment.new(s[:name], s[:text]) }
      MockTranslation.new(title, segs)
    end
    client = MockClient.new(output)
    agent.instance_variable_set(:@client, client)
    client
  end

  MockSegment = Struct.new(:name, :text)
  # Default fake answer: as many segments as sample_script (P17-3 checks the count).
  TWO_SEGMENTS = [{ name: "Uvod", text: "Pozdravljeni!" }, { name: "Konec", text: "Hvala." }].freeze
  MockTranslation = Struct.new(:title, :segments)

  class MockClient
    attr_reader :calls
    def initialize(output, stop_reason: "end_turn") = (@output = output; @stop_reason = stop_reason; @calls = [])
    def messages = self
    def last_call = @calls.last
    def create(**kw) = (@calls << kw; MockMsg.new(@output, @stop_reason))
  end

  class MockMsg
    attr_reader :stop_reason
    def initialize(output, stop_reason = "end_turn") = (@output = output; @stop_reason = stop_reason)
    def parsed_output = @output
    def usage = MockUsage.new
  end

  class MockUsage
    def input_tokens = 500
    def output_tokens = 400
    def cache_creation_input_tokens = 0
    def cache_read_input_tokens = 0
  end

  # OpenAI response shape: response.output → [item], item.content → [content], content.parsed → parsed schema.
  # The output items must be real OpenAI::Models::Responses::ResponseOutputMessage instances
  # because the production code filters via Array#grep on that class.
  MockOpenAIContent = Struct.new(:parsed)
  MockOpenAIResponse = Struct.new(:output, :status, :usage, :incomplete_details)

  class MockOpenAIClient
    attr_reader :calls, :api_called, :response
    def initialize(response) = (@response = response; @calls = [])
    def responses
      @api_called = :responses
      self
    end
    def last_call = @calls.last
    def create(**kw) = (@calls << kw; @response)
  end
end
