# frozen_string_literal: true

require_relative "../test_helper"
require "model_check"
require "cli/validate_command"

# P31-1: `validate --models` asks the vendors, through an injected probe
# here, whether the chat models a show would use are served.
class TestModelCheck < Minitest::Test
  Config = Struct.new(:languages, :primary_language)

  # The entries depend on the model variables: cleared, so a developer's
  # own settings cannot change what these tests see.
  def setup
    @saved = ENV.to_h
    ENV.delete_if { |key, _| key == "OPENAI_TRANSLATION_MODEL" || key.match?(/\ACLAUDE_.*MODEL\z/) }
  end

  def teardown
    ENV.replace(@saved)
  end

  def config
    Config.new([
      {"code" => "en"},
      {"code" => "es", "translator" => "openai", "translation_model" => "gpt-old"},
      {"code" => "it", "translator" => "openai", "translation_model" => "gpt-old"},
      {"code" => "jp", "translator" => "openai"},
      {"code" => "de"}
    ], "en")
  end

  def test_entries_group_each_distinct_model_with_every_setting_that_names_it
    entries = ModelCheck.new(config).entries

    old = entries.find { it.model == "gpt-old" }
    assert_equal "openai", old.vendor
    assert_equal ["es translation (translation_model)", "it translation (translation_model)"], old.used_by
    default = entries.find { it.model == OpenAIClient::DEFAULT_TRANSLATION_MODEL }
    assert_equal ["jp translation (built-in default)"], default.used_by
    opus = entries.find { it.vendor == "anthropic" && it.model == ClaudeModels.for(:translation) }
    assert_includes opus.used_by, "de translation (role translation)"
    assert_includes opus.used_by, "role script"
    assert_equal entries.size, entries.map { [it.vendor, it.model] }.uniq.size
  end

  def test_entries_name_the_env_variable_when_it_chose_the_model
    ENV["OPENAI_TRANSLATION_MODEL"] = "gpt-env"

    entry = ModelCheck.new(config).entries.find { it.model == "gpt-env" }

    assert_equal ["jp translation (OPENAI_TRANSLATION_MODEL)"], entry.used_by
  end

  def test_run_reports_served_not_served_and_a_vendor_that_could_not_be_asked
    probe = lambda do |vendor, model|
      raise "no key" if vendor == "anthropic"

      (model == "gpt-old") ? :not_served : :served
    end

    results = ModelCheck.new(config, probe: probe).run

    assert_equal :not_served, results.find { it.entry.model == "gpt-old" }.state
    assert_equal :served, results.find { it.entry.model == OpenAIClient::DEFAULT_TRANSLATION_MODEL }.state
    unknown = results.select { it.entry.vendor == "anthropic" }
    assert(unknown.all? { it.state == :unknown && it.detail == "RuntimeError: no key" })
  end

  def test_validate_models_prints_one_line_per_model_and_fails_on_a_model_not_served
    cmd = PodgenCLI::ValidateCommand.new(["--models", "myshow"], {})
    entry = ->(vendor, model, used) { ModelCheck::Entry.new(vendor: vendor, model: model, used_by: used) }
    results = [
      ModelCheck::Result.new(entry: entry.call("openai", "gpt-old", ["es translation (translation_model)"]), state: :not_served, detail: nil),
      ModelCheck::Result.new(entry: entry.call("openai", "gpt-new", ["jp translation (built-in default)"]), state: :served, detail: nil),
      ModelCheck::Result.new(entry: entry.call("anthropic", "claude-x", ["role script"]), state: :unknown, detail: "RuntimeError: no key")
    ]
    fake = Struct.new(:run).new(results)

    code = nil
    out, = ModelCheck.stub(:new, ->(_config) { fake }) { capture_io { code = cmd.send(:report_models, :config, false) } }

    assert_equal 2, code
    assert_equal [
      "  ✗ openai gpt-old is not served — es translation (translation_model)",
      "  ✓ openai gpt-new is served — jp translation (built-in default)",
      "  ⚠ anthropic claude-x could not be asked (RuntimeError: no key) — role script"
    ], out.lines.map(&:chomp)
  end

  def test_validate_all_models_does_not_carry_one_shows_env_into_the_next
    cmd = PodgenCLI::ValidateCommand.new(["--all", "--models"], {verbosity: :quiet})
    seen = []
    cmd.define_singleton_method(:run_single) do |name|
      seen << [name, ENV["OPENAI_TRANSLATION_MODEL"]]
      ENV["OPENAI_TRANSLATION_MODEL"] = "from-#{name}"
      0
    end

    PodcastConfig.stub(:available, %w[one two]) { capture_io { cmd.run } }

    assert_equal [["one", nil], ["two", nil]], seen
    assert_nil ENV["OPENAI_TRANSLATION_MODEL"]
  end

  def test_validate_without_the_option_asks_nobody
    cmd = PodgenCLI::ValidateCommand.new(["myshow"], {})

    refute cmd.instance_variable_get(:@models)
  end
end
