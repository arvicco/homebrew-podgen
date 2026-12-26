# frozen_string_literal: true

require_relative "../test_helper"
require "set"

ENV["EXA_API_KEY"] ||= "test-key"
require "source_manager"

class TestSourceManager < Minitest::Test
  # --- normalize_result ---

  def test_normalize_result_with_symbol_keys
    manager = build_manager
    result = manager.send(:normalize_result, {
      topic: "AI", findings: [{ title: "T", url: "U", summary: "S" }]
    })

    assert_equal "AI", result[:topic]
    assert_equal "T", result[:findings].first[:title]
  end

  def test_normalize_result_with_string_keys
    manager = build_manager
    result = manager.send(:normalize_result, {
      "topic" => "AI", "findings" => [{ "title" => "T", "url" => "U", "summary" => "S" }]
    })

    assert_equal "AI", result[:topic]
    assert_equal "T", result[:findings].first[:title]
  end

  def test_normalize_result_missing_findings
    manager = build_manager
    result = manager.send(:normalize_result, { topic: "AI" })
    assert_equal [], result[:findings]
  end

  # --- merge_results ---

  def test_merge_results_combines_same_topic
    manager = build_manager
    existing = [{ topic: "AI", findings: [{ title: "A", url: "u1", summary: "s" }] }]
    new_results = [{ topic: "AI", findings: [{ title: "B", url: "u2", summary: "s" }] }]

    merged = manager.send(:merge_results, existing, new_results)
    assert_equal 1, merged.length
    assert_equal 2, merged.first[:findings].length
  end

  def test_merge_results_appends_new_topics
    manager = build_manager
    existing = [{ topic: "AI", findings: [] }]
    new_results = [{ topic: "Ruby", findings: [{ title: "R", url: "u", summary: "s" }] }]

    merged = manager.send(:merge_results, existing, new_results)
    assert_equal 2, merged.length
    assert_equal "Ruby", merged.last[:topic]
  end

  def test_merge_results_deduplicates_by_url
    manager = build_manager
    existing = [{ topic: "AI", findings: [{ title: "A", url: "same", summary: "s" }] }]
    new_results = [{ topic: "AI", findings: [{ title: "B", url: "same", summary: "s" }] }]

    merged = manager.send(:merge_results, existing, new_results)
    assert_equal 1, merged.first[:findings].length
  end

  def test_merge_results_does_not_mutate_existing
    manager = build_manager
    existing = [{ topic: "AI", findings: [{ title: "A", url: "u1", summary: "s" }] }]
    manager.send(:merge_results, existing, [{ topic: "Ruby", findings: [] }])
    assert_equal 1, existing.length
  end

  # --- research with mock sources ---

  def test_research_runs_sources_and_merges
    manager = build_manager
    source1 = MockSource.new([{ topic: "AI", findings: [{ title: "A", url: "u1", summary: "s" }] }])
    source2 = MockSource.new([{ topic: "Ruby", findings: [{ title: "R", url: "u2", summary: "s" }] }])

    manager.define_singleton_method(:enabled_sources) do
      [["src1", source1], ["src2", source2]]
    end

    results = manager.research(["AI", "Ruby"])
    assert_equal 2, results.length
    topics = results.map { |r| r[:topic] }
    assert_includes topics, "AI"
    assert_includes topics, "Ruby"
  end

  def test_research_deduplicates_urls_across_sources
    manager = build_manager
    source1 = MockSource.new([{ topic: "AI", findings: [{ title: "A", url: "same-url", summary: "s" }] }])
    source2 = MockSource.new([{ topic: "AI", findings: [{ title: "B", url: "same-url", summary: "s" }] }])

    manager.define_singleton_method(:enabled_sources) do
      [["src1", source1], ["src2", source2]]
    end

    results = manager.research(["AI"])
    total_findings = results.sum { |r| r[:findings].length }
    assert_equal 1, total_findings
  end

  def test_research_merges_in_configured_order_regardless_of_completion_order
    manager = build_manager
    slow = MockSource.new([{ topic: "Slow", findings: [{ title: "S", url: "us", summary: "s" }] }], delay: 0.05)
    fast = MockSource.new([{ topic: "Fast", findings: [{ title: "F", url: "uf", summary: "s" }] }])

    manager.define_singleton_method(:enabled_sources) do
      [["slow", slow], ["fast", fast]]
    end

    results = manager.research(%w[Slow Fast])
    assert_equal %w[Slow Fast], results.map { |r| r[:topic] }
  end

  def test_research_handles_source_failure
    manager = build_manager
    good = MockSource.new([{ topic: "AI", findings: [{ title: "A", url: "u1", summary: "s" }] }])
    bad = MockSource.new(nil, error: RuntimeError.new("API down"))

    manager.define_singleton_method(:enabled_sources) do
      [["good", good], ["bad", bad]]
    end

    results = manager.research(["AI"])
    assert_equal 1, results.length
    assert_equal 1, results.first[:findings].length
  end

  def test_research_source_failure_records_run_warning
    manager = build_manager
    bad = MockSource.new(nil, error: RuntimeError.new("API down"))
    manager.define_singleton_method(:enabled_sources) { [["bad", bad]] }
    logger = Dir.mktmpdir do |dir|
      PodcastAgent::Logger.new(log_path: File.join(dir, "s.log"), verbosity: :quiet).tap do |l|
        PodcastAgent.with_logger(l) { manager.research(["AI"]) }
      end
    end

    assert_equal ["[SourceManager] Warning: Source 'bad' failed: RuntimeError: API down"], logger.logged_warnings
  end

  def test_research_respects_exclude_urls
    manager = build_manager(exclude_urls: Set.new(["excluded-url"]))
    source = MockSource.new([{
      topic: "AI",
      findings: [
        { title: "Excluded", url: "excluded-url", summary: "s" },
        { title: "Kept", url: "new-url", summary: "s" }
      ]
    }])

    manager.define_singleton_method(:enabled_sources) do
      [["src", source]]
    end

    results = manager.research(["AI"])
    assert_equal 1, results.first[:findings].length
    assert_equal "Kept", results.first[:findings].first[:title]
  end

  # Q-130: a result set with an empty topic is never cached, so a same-day
  # rerun asks the source again instead of reading "no findings".
  def test_research_empty_topic_result_is_not_cached
    manager = build_manager
    cache = FakeCache.new
    manager.instance_variable_set(:@cache, cache)
    source = MockSource.new([{ topic: "AI", findings: [{ title: "A", url: "u1", summary: "s" }] },
      { topic: "Ruby", findings: [] }])
    manager.define_singleton_method(:enabled_sources) { [["src1", source]] }

    manager.research(["AI", "Ruby"])

    assert_empty cache.sets
  end

  def test_research_full_result_is_cached
    manager = build_manager
    cache = FakeCache.new
    manager.instance_variable_set(:@cache, cache)
    source = MockSource.new([{ topic: "AI", findings: [{ title: "A", url: "u1", summary: "s" }] }])
    manager.define_singleton_method(:enabled_sources) { [["src1", source]] }

    manager.research(["AI"])

    assert_equal ["src1"], cache.sets
  end

  # P3-1: the keyword map reaches the HN source only.
  def test_enabled_sources_passes_hn_queries_to_hackernews
    keywords = { "Long topic" => "kw" }
    manager = SourceManager.new(source_config: { "hackernews" => true }, hn_queries: keywords)

    hn = manager.send(:enabled_sources).to_h["hackernews"]

    assert_equal keywords, hn.instance_variable_get(:@hn_queries)
  end

  def test_enabled_sources_passes_run_date_to_exa
    manager = SourceManager.new(source_config: { "exa" => true }, date: Date.new(2026, 3, 4))

    exa = manager.send(:enabled_sources).to_h["exa"]

    assert_equal Date.new(2026, 3, 4), exa.instance_variable_get(:@date)
  end

  def test_research_total_source_failure_is_not_cached
    manager = build_manager
    cache = FakeCache.new
    manager.instance_variable_set(:@cache, cache)
    manager.define_singleton_method(:enabled_sources) { [["src1", MockSource.new([])]] }

    manager.research(["AI", "Ruby"])

    assert_empty cache.sets, "an empty result set (every feed failed) must not be cached for the day"
  end

  private

  def build_manager(exclude_urls: Set.new)
    SourceManager.new(source_config: {}, exclude_urls: exclude_urls)
  end

  class FakeCache
    attr_reader :sets

    def initialize = @sets = []
    def get(_name, _topics) = nil
    def set(name, _topics, _results) = @sets << name
    def prune! = nil
  end

  class MockSource
    def initialize(results, error: nil, delay: 0)
      @results = results
      @error = error
      @delay = delay
    end

    def research(_topics, exclude_urls: Set.new)
      sleep(@delay) if @delay > 0
      raise @error if @error
      @results
    end
  end
end
