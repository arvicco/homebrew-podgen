# frozen_string_literal: true

require_relative "../test_helper"
require "yaml"
require "date"
require "fileutils"
require "episode_history"
require "agents/description_agent"
require "cli/language_pipeline"
require "cli/status_command"
require "time_value"
require "json"
require "subtitle_reconciler"
require "agents/story_boundary_agent"
require "trim_examples"
require "trim_feed_profile"
require "episode_source"

# Minimal logger that captures messages without file I/O
class StubLogger
  attr_reader :messages, :errors

  def initialize
    @messages = []
    @errors = []
  end

  def log(msg) = @messages << msg
  def error(msg) = @errors << msg
  def phase_start(_name) = nil
  def phase_end(_name) = nil
  def logged_warnings = []
end

# Minimal config double exposing only the fields private methods need
StubConfig = Struct.new(
  :podcast_dir, :episodes_dir, :history_path, :excluded_urls_path, :author,
  :cover_base_image, :cover_options, :cover_generation_enabled,
  :lingq_config, :lingq_enabled, :transcription_language,
  :transcription_engines, :target_language,
  :skip, :cut, :autotrim, :name,
  :min_pause_setting, :trim_review, :rss_feeds,
  keyword_init: true
) do
  def min_pause = min_pause_setting || 0.6
  def sources = {"rss" => rss_feeds || []}
  def cover_generation_enabled? = cover_generation_enabled
  def lingq_enabled? = lingq_enabled
  def episode_basename(_date) = "test-2026-03-10"
  def auto_cover_config = {}
  def min_length_seconds; nil; end
  def max_length_seconds; nil; end
end

# Stub DescriptionAgent for testing clean_or_generate_description
class StubDescriptionAgent
  def initialize(clean_title: nil, clean: nil, generate: nil, generate_title: nil)
    @clean_title_result = clean_title
    @clean_result = clean
    @generate_result = generate
    @generate_title_result = generate_title
  end

  def clean_title(title:) = @clean_title_result || title
  def clean(title:, description:) = @clean_result || description
  def generate(title:, transcript:, count_failure: true) = @generate_result || ""
  def generate_title(transcript:, language:) = @generate_title_result
end

class TestLanguagePipeline < Minitest::Test
  def setup
    @tmpdir = Dir.mktmpdir("podgen_lp_test")
    @episodes_dir = File.join(@tmpdir, "episodes")
    FileUtils.mkdir_p(@episodes_dir)

    @logger = StubLogger.new
    @history = EpisodeHistory.new(File.join(@tmpdir, "history.yml"))

    @config = StubConfig.new(
      podcast_dir: @tmpdir,
      episodes_dir: @episodes_dir,
      history_path: File.join(@tmpdir, "history.yml"),
      excluded_urls_path: File.join(@tmpdir, "excluded_urls.yml"),
      author: "Test Author",
      cover_base_image: nil,
      cover_options: {},
      cover_generation_enabled: false,
      lingq_config: nil,
      lingq_enabled: false,
      transcription_language: "sl"
    )
  end

  def teardown
    FileUtils.rm_rf(@tmpdir)
  end

  # --- write_transcript_file ---

  def test_write_transcript_file_creates_markdown
    pipeline = build_pipeline
    episode = { title: "My Episode", description: "Episode desc" }
    path = File.join(@episodes_dir, "test_transcript.md")

    pipeline.send(:write_transcript_file, path, episode, "Hello world transcript.")

    content = File.read(path)
    assert_includes content, "# My Episode"
    assert_includes content, "Episode desc"
    assert_includes content, "## Transcript"
    assert_includes content, "Hello world transcript."
  end

  def test_write_transcript_file_omits_empty_description
    pipeline = build_pipeline
    episode = { title: "No Desc", description: "" }
    path = File.join(@episodes_dir, "test_transcript.md")

    pipeline.send(:write_transcript_file, path, episode, "Text.")

    content = File.read(path)
    assert_includes content, "# No Desc"
    assert_includes content, "## Transcript"
    refute_includes content, "Episode desc"
  end

  def test_write_transcript_file_creates_directory
    pipeline = build_pipeline
    episode = { title: "Test", description: nil }
    nested_path = File.join(@episodes_dir, "sub", "transcript.md")

    pipeline.send(:write_transcript_file, nested_path, episode, "Content")

    assert File.exist?(nested_path)
  end

  # record_lingq_upload tests moved to test_post_pipeline_uploads.rb with
  # the extraction of upload side effects out of the pipeline.

  # --- resolve_episode_cover (delegation wiring) ---
  # The chain itself is tested in test_episode_cover_resolver.rb; these
  # verify the pipeline passes its state through and merges results back.

  def test_resolve_cover_delegates_pipeline_state_to_resolver
    pipeline = build_pipeline
    pipeline.instance_variable_set(:@rss_episode_image, "/tmp/rss_cover.jpg")

    path, desc = pipeline.send(:resolve_episode_cover, "Title")

    assert_equal "/tmp/rss_cover.jpg", path
    assert_includes desc, "RSS"
  end

  # Q-117: CoverResolver.generate rescues everything to nil, so the nil
  # result (not a raise) is what the resolver must count.
  def test_resolve_cover_merges_resolver_warnings_into_pipeline
    pipeline = build_pipeline(options: { base_image: "/tmp/base.png" })

    CoverResolver.stub(:generate, ->(**_) {}) do
      pipeline.send(:resolve_episode_cover, "Title")
    end

    warnings = pipeline.instance_variable_get(:@warnings)
    assert(warnings.any? { |w| w.include?("Cover generation failed") },
      "resolver warnings must merge into pipeline warnings, got: #{warnings.inspect}")
  end

  # The cover is resolved twice when LingQ is on (transcript, then upload):
  # the same fallback is one event, one count.
  def test_resolve_cover_twice_counts_the_same_fallback_once
    pipeline = build_pipeline(options: { base_image: "/tmp/base.png" })

    CoverResolver.stub(:generate, ->(**_) {}) do
      2.times { pipeline.send(:resolve_episode_cover, "Title") }
    end

    assert_equal ["Cover generation failed for /tmp/base.png (falling back)"], pipeline.warnings
  end

  # Q-117: a feed image that resolves to nothing, a failed RSS image
  # download and a failed LingQ cover resolution are counted warnings.
  def test_feed_image_and_download_fallbacks_each_count_once
    pipeline = build_pipeline

    assert_nil pipeline.send(:resolve_feed_image, File.join(@tmpdir, "missing.jpg"))
    CoverResolver.stub(:latest_screenshot, nil) { assert_nil pipeline.send(:resolve_feed_image, "last") }
    HttpDownloader.stub(:new, ->(**_) { raise SocketError, "offline" }) do
      assert_nil pipeline.send(:download_episode_image, "https://example.com/c.jpg")
    end

    assert_equal 3, pipeline.warnings.size, pipeline.warnings.inspect
    assert_equal "per-feed image not found: #{File.join(@tmpdir, "missing.jpg")}", pipeline.warnings[0]
    assert_equal "per-feed image: last but no screenshots found on ~/Desktop", pipeline.warnings[1]
    assert_equal "Failed to download episode image: SocketError: offline", pipeline.warnings[2]
  end

  def test_lingq_cover_resolution_failure_counts_once
    cfg = StubConfig.new(**@config.to_h.merge(lingq_enabled: true))
    pipeline = build_pipeline(config: cfg)
    pipeline.define_singleton_method(:resolve_episode_cover) { |_t| raise "magick exploded" }
    uploads = Object.new
    uploads.define_singleton_method(:upload_to_lingq) { |**_| nil }
    uploads.define_singleton_method(:warnings) { [] }

    PostPipelineUploads.stub(:new, uploads) do
      pipeline.send(:upload_to_lingq, { title: "T" }, "text", "/tmp/a.mp3", "base")
    end

    assert_equal ["cover resolution for LingQ failed: RuntimeError: magick exploded (uploading without image)"],
      pipeline.warnings
  end

  # --- skippable-step warnings must name the exception class ---

  def test_annotate_vocabulary_failure_warning_names_exception_class
    pipeline = build_pipeline
    pipeline.instance_variable_set(:@staging_dir, @tmpdir)
    pipeline.instance_variable_set(:@base_name, "ep")

    TranscriptParser.stub(:parse_file, ->(_) { raise "boom" }) do
      pipeline.send(:annotate_vocabulary)
    end

    warn_line = @logger.messages.find { |m| m.include?("Vocabulary annotation failed") }
    refute_nil warn_line, "failure must be logged"
    assert_includes warn_line, "RuntimeError",
      "warning must name the exception class so permanent failures are distinguishable from transient ones"
  end

  # P36-5: a run without the annotation key ships without the vocabulary
  # section; that is a degradation the outcome line must count.
  def test_annotate_vocabulary_without_key_is_a_counted_warning
    File.write(File.join(@tmpdir, "ep_transcript.md"), "# T\n\n## Transcript\n\nIl gatto.\n")
    pipeline = build_pipeline
    pipeline.instance_variable_set(:@staging_dir, @tmpdir)
    pipeline.instance_variable_set(:@base_name, "ep")
    original_key = ENV["ANTHROPIC_API_KEY"]
    ENV.delete("ANTHROPIC_API_KEY")

    VocabularyAnnotator.stub(:new, ->(*) { flunk "no annotator without a key" }) do
      pipeline.send(:annotate_vocabulary)
    end

    assert_equal 1, pipeline.warnings.grep(/ANTHROPIC_API_KEY not set.*vocabulary/).size
    assert @logger.messages.any? { |m| m.start_with?("Warning: ANTHROPIC_API_KEY not set") }
  ensure
    ENV["ANTHROPIC_API_KEY"] = original_key
  end

  # P9-8a: the pipeline passes the show's ledger (all published episodes; the
  # staged transcript is not in episodes_dir yet), the cache and the basename.
  def test_annotate_vocabulary_passes_ledger_cache_and_episode
    require "known_vocabulary"
    File.write(File.join(@episodes_dir, "test-2026-03-09_transcript.md"),
      "# T\n\n## Transcript\n\nTesto.\n\n## Vocabulary\n\n- **asino** (A1 noun) — donkey. An animal.\n")
    File.write(File.join(@tmpdir, "test-2026-03-10_transcript.md"), "# T\n\n## Transcript\n\nIl gatto.\n")
    cfg = @config.dup
    {vocabulary_level: "B1", vocabulary_max: 40, vocabulary_filters: {},
     vocabulary_target_languages: ["English"], transcription_language: "it"}.each do |k, v|
      cfg.define_singleton_method(k) { v }
    end
    pipeline = build_pipeline(config: cfg)
    pipeline.instance_variable_set(:@staging_dir, @tmpdir)
    pipeline.instance_variable_set(:@base_name, "test-2026-03-10")

    captured = nil
    annotator = Object.new
    annotator.define_singleton_method(:annotate) do |text, **kw|
      captured = kw
      [text, ""]
    end
    known = Object.new
    known.define_singleton_method(:lemma_set) { |_| Set.new }
    original_key = ENV["ANTHROPIC_API_KEY"]
    ENV["ANTHROPIC_API_KEY"] = "test-key"
    VocabularyAnnotator.stub(:new, annotator) do
      KnownVocabulary.stub(:for_config, known) { pipeline.send(:annotate_vocabulary) }
    end

    refute_nil captured, "annotate was not called: #{@logger.messages.inspect}"
    assert_equal 1, captured[:ledger].episodes
    assert_equal ["test-2026-03-09"], captured[:ledger].explained("asino")
    assert_equal File.join(File.dirname(@episodes_dir), "vocab_cache.yml"), captured[:cache].path
    assert_equal "test-2026-03-10", captured[:episode]
  ensure
    ENV["ANTHROPIC_API_KEY"] = original_key
  end

  # Q-160 point 3 (pinned): a corrupt known_vocabulary.yml read during the
  # Vocabulary phase leaves no partial state — no annotation call, the
  # staged transcript untouched, the file untouched, one counted warning.
  def test_annotate_vocabulary_corrupt_known_vocabulary_skips_without_partial_state
    require "known_vocabulary"
    cfg = @config.dup
    podcast_dir = @tmpdir
    {vocabulary_level: "B1", transcription_language: "it", podcast_dir: podcast_dir}.each do |k, v|
      cfg.define_singleton_method(k) { v }
    end
    known_path = File.join(podcast_dir, "known_vocabulary.yml")
    File.write(known_path, "it: [unclosed\n")
    transcript = File.join(@tmpdir, "test-2026-03-10_transcript.md")
    File.write(transcript, "# T\n\n## Transcript\n\nIl gatto.\n")
    pipeline = build_pipeline(config: cfg)
    pipeline.instance_variable_set(:@staging_dir, @tmpdir)
    pipeline.instance_variable_set(:@base_name, "test-2026-03-10")
    original_key = ENV["ANTHROPIC_API_KEY"]
    ENV["ANTHROPIC_API_KEY"] = "test-key"

    VocabularyAnnotator.stub(:new, ->(*) { flunk "no paid annotation after a refused read" }) do
      pipeline.send(:annotate_vocabulary)
    end

    assert_equal "# T\n\n## Transcript\n\nIl gatto.\n", File.read(transcript)
    assert_equal "it: [unclosed\n", File.read(known_path)
    assert_equal 1, pipeline.instance_variable_get(:@warnings).grep(/Vocabulary annotation failed.*known_vocabulary/).size
  ensure
    ENV["ANTHROPIC_API_KEY"] = original_key
  end

  # --- reconcile_subtitles (runs through SubtitleReconciliationRunner, P4-2) ---

  def test_reconcile_subtitles_already_reconciled_skips_reconciler_and_logs
    pipeline = build_reconcile_pipeline("Text.", reconciled: true)

    calls = with_counting_reconciler { pipeline.send(:reconcile_subtitles) }

    assert_equal 0, calls
    assert @logger.messages.any? { |m| m.include?("skipped") && m.include?("already reconciled") },
      "expected an already-reconciled log line, got #{@logger.messages.inspect}"
    assert_empty pipeline.instance_variable_get(:@warnings)
  end

  def test_reconcile_subtitles_blank_text_skips_reconciler_and_logs
    pipeline = build_reconcile_pipeline("   ")

    calls = with_counting_reconciler { pipeline.send(:reconcile_subtitles) }

    assert_equal 0, calls
    assert @logger.messages.any? { |m| m.include?("skipped") && m.include?("empty") },
      "expected a blank-transcript log line, got #{@logger.messages.inspect}"
  end

  def test_reconcile_subtitles_missing_api_key_logs_reason
    pipeline = build_reconcile_pipeline("Text.")

    calls = with_counting_reconciler(api_key: nil) { pipeline.send(:reconcile_subtitles) }

    assert_equal 0, calls
    assert @logger.messages.any? { |m| m.include?("skipped") && m.include?("ANTHROPIC_API_KEY not set") },
      "expected a missing-key log line, got #{@logger.messages.inspect}"
  end

  # --- enforce_length_post_download ---

  def test_enforce_length_returns_nil_when_in_range
    pipeline = build_pipeline
    pipeline.instance_variable_set(:@source_audio_path, "/tmp/x.mp3")
    fake_source = Object.new
    fake_source.define_singleton_method(:length_check) { |_d| :ok }
    pipeline.instance_variable_set(:@episode_source, fake_source)
    AudioAssembler.stub :probe_duration, 300.0 do
      result = pipeline.send(:enforce_length_post_download)
      assert_nil result
    end
  end

  # Q-120 (P14-5): unattended, an out-of-range candidate is skipped for the
  # run; the run aborts only when no further candidate is in range.
  def test_enforce_length_aborts_on_too_long_without_ask_trim
    pipeline = build_pipeline(options: {})
    pipeline.instance_variable_set(:@config, build_config_with_length(min: 120, max: 570))
    source = length_source(too_long: %w[a b], candidates: %w[a b])
    pipeline.instance_variable_set(:@episode_source, source)

    result = with_length_probe { pipeline.send(:acquire_rss) }

    assert_equal 1, result
    assert_equal %w[a b].map { "https://ex.com/#{it}.mp3" }, source.run_excluded
    assert_empty source.excluded, "a length miss is never a permanent exclusion"
  end

  def test_acquire_rss_unattended_too_long_candidate_skipped_and_next_processed
    pipeline = build_pipeline(options: {})
    pipeline.instance_variable_set(:@config, build_config_with_length(min: 120, max: 570))
    source = length_source(too_long: %w[a], candidates: %w[a b])
    pipeline.instance_variable_set(:@episode_source, source)

    result = with_length_probe { pipeline.send(:acquire_rss) }

    assert_nil result, "the run proceeds with the next candidate"
    assert_equal "https://ex.com/b.mp3", pipeline.instance_variable_get(:@episode)[:audio_url]
    assert_equal ["https://ex.com/a.mp3"], source.run_excluded
    assert_empty source.excluded
    refute File.exist?(File.join(@tmpdir, "excluded_urls.yml"))
    assert_equal 1, pipeline.warnings.length
    assert_match(/11:40 is too long/, pipeline.warnings.first)
  end

  def test_acquire_rss_unattended_length_misses_stop_after_three_picks
    pipeline = build_pipeline(options: {})
    pipeline.instance_variable_set(:@config, build_config_with_length(min: 120, max: 570))
    names = %w[a b c d]
    source = length_source(too_long: names, candidates: names)
    pipeline.instance_variable_set(:@episode_source, source)

    result = with_length_probe { pipeline.send(:acquire_rss) }

    assert_equal 1, result
    assert_equal 3, source.run_excluded.length
    assert_equal 3, pipeline.warnings.length
  end

  # Q-101 (P11-4): the unattended out-of-range abort joins the run's warnings.
  def test_enforce_length_unattended_out_of_range_is_a_run_warning
    pipeline = build_pipeline(options: {})
    pipeline.instance_variable_set(:@source_audio_path, "/tmp/x.mp3")
    pipeline.instance_variable_set(:@config, build_config_with_length(min: 120, max: 570))
    fake_source = Object.new
    fake_source.define_singleton_method(:length_check) { |_d| :too_long }
    pipeline.instance_variable_set(:@episode_source, fake_source)
    AudioAssembler.stub(:probe_duration, 700.0) do
      assert_raises(PodgenCLI::LanguagePipeline.const_get(:LengthOutOfRange)) do
        pipeline.send(:enforce_length_post_download)
      end
    end

    assert_equal 1, pipeline.warnings.size
    assert_match(/11:40 is too long \(allowed range 2:00–9:30\)/, pipeline.warnings.first)
  end

  def test_enforce_length_with_ask_trim_excludes_on_x
    # `x` is the project-wide exclude key (matches other prompts in this file
    # at lines ~321,326 — "x to exclude" — and scrap_command).
    pipeline = build_pipeline(options: { ask_trim: true })
    pipeline.instance_variable_set(:@source_audio_path, "/tmp/x.mp3")
    pipeline.instance_variable_set(:@config, build_config_with_length(min: 120, max: 570))
    pipeline.instance_variable_set(:@episode, { audio_url: "https://ex.com/ep.mp3" })

    excluded_url = nil
    fake_source = Object.new
    fake_source.define_singleton_method(:length_check) { |_d| :too_long }
    fake_source.define_singleton_method(:exclude_url!) { |url| excluded_url = url }
    pipeline.instance_variable_set(:@episode_source, fake_source)

    out = nil
    $stdin.stub :gets, "x\n" do
      AudioAssembler.stub :probe_duration, 700.0 do
        out, _ = capture_io do
          result = pipeline.send(:enforce_length_post_download)
          assert_equal :excluded, result, "the run picks the next candidate (P29-5)"
        end
      end
    end
    assert_equal "https://ex.com/ep.mp3", excluded_url
    assert_match(/\[x\](?:clude|.*exclude)/i, out,
      "prompt must offer [x] for exclude (project-wide convention)")
  end

  # P34-10 (1): the run ends ok with warnings=0 after [t]; a "Warning:" line
  # in its log would still turn the status board WARN (its ok-outcome scan).
  def test_enforce_length_with_ask_trim_trim_choice_logs_no_warning_line
    pipeline = build_pipeline(options: {ask_trim: true})
    pipeline.instance_variable_set(:@source_audio_path, "/tmp/x.mp3")
    pipeline.instance_variable_set(:@config, build_config_with_length(min: 120, max: 570))
    fake_source = Object.new
    fake_source.define_singleton_method(:length_check) { |_d| :too_long }
    pipeline.instance_variable_set(:@episode_source, fake_source)

    result = :unset
    $stdin.stub :gets, "t\n" do
      AudioAssembler.stub :probe_duration, 700.0 do
        capture_io { result = pipeline.send(:enforce_length_post_download) }
      end
    end

    assert_nil result
    assert_empty pipeline.warnings
    assert_empty @logger.messages.grep(PodgenCLI::StatusCommand::WARNING_RE)
    assert(@logger.messages.any? { it.include?("11:40 is too long (allowed range 2:00–9:30)") }, @logger.messages.inspect)
  end

  # P34-10 (2): the exits that log no error carry a refusal reason that
  # GenerateCommand#finish_run puts on the RUN-OUTCOME line.
  def test_enforce_length_with_ask_trim_abort_sets_the_refusal
    pipeline = build_pipeline(options: {ask_trim: true})
    pipeline.instance_variable_set(:@source_audio_path, "/tmp/x.mp3")
    pipeline.instance_variable_set(:@config, build_config_with_length(min: 120, max: 570))
    fake_source = Object.new
    fake_source.define_singleton_method(:length_check) { |_d| :too_long }
    pipeline.instance_variable_set(:@episode_source, fake_source)

    result = nil
    $stdin.stub :gets, "a\n" do
      AudioAssembler.stub :probe_duration, 700.0 do
        pipeline.stub(:archive_rejection, nil) { capture_io { result = pipeline.send(:enforce_length_post_download) } }
      end
    end

    assert_equal 1, result
    assert_equal "aborted at the length prompt (11:40 is too long, allowed 2:00–9:30)", pipeline.refusal
  end

  def test_validate_image_options_thumb_without_url_sets_the_refusal
    pipeline = build_pipeline(options: {image: "thumb"})

    capture_io { assert_equal 1, pipeline.send(:validate_image_options) }

    assert_equal "--image thumb is only valid with --url (YouTube)", pipeline.refusal
  end

  def test_validate_image_options_last_without_screenshot_sets_the_refusal
    pipeline = build_pipeline(options: {image: "last"})

    CoverResolver.stub(:latest_screenshot, nil) { capture_io { assert_equal 1, pipeline.send(:validate_image_options) } }

    assert_equal "no screenshots found on ~/Desktop", pipeline.refusal
  end

  def test_enforce_length_with_ask_trim_e_no_longer_triggers_exclude
    # Regression: "e" used to be the exclude key. After the rename to "x",
    # "e" must NOT call exclude_url! — it should fall through to abort.
    pipeline = build_pipeline(options: { ask_trim: true })
    pipeline.instance_variable_set(:@source_audio_path, "/tmp/x.mp3")
    pipeline.instance_variable_set(:@config, build_config_with_length(min: 120, max: 570))
    pipeline.instance_variable_set(:@episode, { audio_url: "https://ex.com/ep.mp3" })

    exclude_called = false
    fake_source = Object.new
    fake_source.define_singleton_method(:length_check) { |_d| :too_long }
    fake_source.define_singleton_method(:exclude_url!) { |_url| exclude_called = true }
    pipeline.instance_variable_set(:@episode_source, fake_source)

    $stdin.stub :gets, "e\n" do
      AudioAssembler.stub :probe_duration, 700.0 do
        capture_io { pipeline.send(:enforce_length_post_download) }
      end
    end
    refute exclude_called, "'e' must no longer trigger exclude_url!"
  end

  # --- re-post guard prompt (Q-88, P10-0) ---

  def test_acquire_rss_with_ask_trim_passes_duplicate_prompt_reading_stdin
    pipeline = build_pipeline(options: { ask_trim: true })
    passed = capture_fetch_next_kwargs(pipeline)
    prompt = passed[:duplicate_prompt]
    refute_nil prompt, "--ask-trim must pass a duplicate prompt"

    answer = nil
    err = nil
    $stdin.stub :gets, "k\n" do
      _, err = capture_io do
        answer = prompt.call({ title: "Il lupo e il pastore. Esopo" },
                             { basename: "my_show-2026-04-28", date: "2026-04-28", title: "Il lupo e il pastore", same_feed: false })
      end
    end
    assert_equal "k", answer
    assert_includes err, '[d]uplicate skip / [a]ll duplicates of this feed / [k]eep (other feed — possibly a different telling; earlier: my_show-2026-04-28 "Il lupo e il pastore")'
  end

  def test_duplicate_prompt_names_a_same_feed_match_as_a_likely_repost
    pipeline = build_pipeline(options: { ask_trim: true })
    prompt = capture_fetch_next_kwargs(pipeline)[:duplicate_prompt]

    err = nil
    $stdin.stub :gets, nil do
      _, err = capture_io do
        prompt.call({ title: "Il lupo e il pastore" },
                    { basename: "my_show-2026-04-28", date: "2026-04-28", title: "Il lupo e il pastore", same_feed: true })
      end
    end
    assert_includes err, '[d]uplicate skip / [a]ll duplicates of this feed / [k]eep (same feed — likely a re-post; earlier: my_show-2026-04-28 "Il lupo e il pastore")'
  end

  def test_acquire_rss_without_ask_trim_passes_no_duplicate_prompt
    pipeline = build_pipeline
    passed = capture_fetch_next_kwargs(pipeline)
    assert passed.key?(:duplicate_prompt)
    assert_nil passed[:duplicate_prompt]
  end

  # --- source episode gone (Q-100, P11-1) ---

  def test_acquire_rss_gone_url_is_excluded_warned_and_next_candidate_picked
    pipeline = build_pipeline
    source = gone_source(gone: ["https://ex.com/a.mp3"],
      candidates: ["https://ex.com/a.mp3", "https://ex.com/b.mp3"])
    pipeline.instance_variable_set(:@episode_source, source)

    result = AudioAssembler.stub(:probe_duration, 300.0) { pipeline.send(:acquire_rss) }

    assert_nil result, "the run proceeds with the next candidate"
    assert_equal ["https://ex.com/a.mp3"], source.excluded
    assert_equal "https://ex.com/b.mp3", pipeline.instance_variable_get(:@episode)[:audio_url]
    assert_equal 1, pipeline.warnings.length
    assert_includes pipeline.warnings.first, "https://ex.com/a.mp3"
    assert_includes pipeline.warnings.first, "404"
  end

  # P29-2: a candidate's cover comes from its own data or the config
  # chain, never from a candidate rejected earlier in the run.
  def test_acquire_rss_next_candidate_does_not_inherit_a_rejected_ones_images
    pipeline = build_pipeline
    source = gone_source(gone: [], candidates: ["https://ex.com/b.mp3"])
    source.define_singleton_method(:fetch_next) { |**| {title: "B", audio_url: "https://ex.com/b.mp3", image: "none"} }
    pipeline.instance_variable_set(:@episode_source, source)
    pipeline.instance_variable_set(:@rss_episode_image, "/tmp/rejected_episode.jpg")
    pipeline.instance_variable_set(:@current_episode_feed_image, "/tmp/rejected_feed.jpg")

    result = AudioAssembler.stub(:probe_duration, 300.0) { pipeline.send(:acquire_rss) }

    assert_nil result
    assert_nil pipeline.instance_variable_get(:@rss_episode_image)
    assert_nil pipeline.instance_variable_get(:@current_episode_feed_image)
  end

  def test_acquire_rss_gives_up_after_three_gone_picks_with_last_status
    pipeline = build_pipeline
    urls = (1..4).map { |i| "https://ex.com/#{i}.mp3" }
    source = gone_source(gone: urls, candidates: urls)
    pipeline.instance_variable_set(:@episode_source, source)

    err = assert_raises(HttpDownloader::Gone) { pipeline.send(:acquire_rss) }

    assert_match(/HTTP 404/, err.message)
    assert_equal urls.first(3), source.excluded
    assert_equal 3, pipeline.warnings.length
  end

  def test_enforce_length_with_ask_trim_continues_on_t
    pipeline = build_pipeline(options: { ask_trim: true })
    pipeline.instance_variable_set(:@source_audio_path, "/tmp/x.mp3")
    pipeline.instance_variable_set(:@config, build_config_with_length(min: 120, max: 570))
    pipeline.instance_variable_set(:@episode, { audio_url: "https://ex.com/ep.mp3" })

    fake_source = Object.new
    fake_source.define_singleton_method(:length_check) { |_d| :too_long }
    pipeline.instance_variable_set(:@episode_source, fake_source)

    $stdin.stub :gets, "t\n" do
      AudioAssembler.stub :probe_duration, 700.0 do
        capture_io do
          result = pipeline.send(:enforce_length_post_download)
          assert_nil result
        end
      end
    end
  end

  def test_resolve_cover_per_feed_image_auto_uses_resolver_winner
    pipeline = build_pipeline
    pipeline.instance_variable_set(:@current_episode_feed_image, "auto")
    pipeline.instance_variable_set(:@base_name, "show-2026-04-25")
    pipeline.instance_variable_set(:@episode, { description: "Episode about a king." })

    fake = Object.new
    fake.define_singleton_method(:try) do |title:, description:, episodes_dir:, basename:|
      { winner_path: "/tmp/winner.jpg", top_paths: ["/tmp/winner.jpg"], candidates: [{ score: 18 }] }
    end

    PodgenCLI::LanguagePipeline.const_get(:AutoCoverResolver).stub(:new, fake) do
      path, desc = pipeline.send(:resolve_episode_cover, "King Title")
      assert_equal "/tmp/winner.jpg", path
      assert_includes desc, "auto"
    end
  end

  def test_resolve_cover_per_feed_image_auto_persists_into_staging_dir
    pipeline = build_pipeline
    pipeline.instance_variable_set(:@current_episode_feed_image, "auto")
    pipeline.instance_variable_set(:@base_name, "show-2026-04-25")
    pipeline.instance_variable_set(:@episode, { description: "x" })
    staging = pipeline.instance_variable_get(:@staging_dir)

    captured_dir = nil
    fake = Object.new
    fake.define_singleton_method(:try) do |title:, description:, episodes_dir:, basename:|
      captured_dir = episodes_dir
      { winner_path: nil, top_paths: [], candidates: [] }
    end

    PodgenCLI::LanguagePipeline.const_get(:AutoCoverResolver).stub(:new, fake) do
      pipeline.send(:resolve_episode_cover, "Title")
    end
    assert_equal staging, captured_dir,
                 "candidates must be persisted into @staging_dir so they participate in commit_episode's atomic move"
  end

  def test_resolve_cover_per_feed_image_auto_falls_through_when_no_winner
    pipeline = build_pipeline
    pipeline.instance_variable_set(:@current_episode_feed_image, "auto")
    pipeline.instance_variable_set(:@base_name, "show-2026-04-25")
    pipeline.instance_variable_set(:@episode, { description: "x" })
    # Set RSS image so the chain has something to fall through TO
    pipeline.instance_variable_set(:@rss_episode_image, "/tmp/rss_fallback.jpg")

    fake = Object.new
    fake.define_singleton_method(:try) { |**_kw| { winner_path: nil, top_paths: [], candidates: [] } }

    PodgenCLI::LanguagePipeline.const_get(:AutoCoverResolver).stub(:new, fake) do
      path, desc = pipeline.send(:resolve_episode_cover, "Title")
      assert_equal "/tmp/rss_fallback.jpg", path, "should fall through to RSS image when auto returns no winner"
      assert_includes desc, "RSS"
    end
  end

  def test_resolve_cover_base_image_option_beats_rss_image
    base_path = File.join(@tmpdir, "base.png")
    FileUtils.touch(base_path)

    config = build_config(cover_base_image: base_path, cover_generation_enabled: true)
    pipeline = build_pipeline(options: { base_image: base_path }, config: config)
    pipeline.instance_variable_set(:@rss_episode_image, "/tmp/rss_cover.jpg")

    path, = pipeline.send(:resolve_episode_cover, "Title")
    refute_equal "/tmp/rss_cover.jpg", path
  end

  def test_resolve_cover_image_option_beats_rss_image
    image_path = File.join(@tmpdir, "explicit.png")
    FileUtils.touch(image_path)

    pipeline = build_pipeline(options: { image: image_path })
    pipeline.instance_variable_set(:@rss_episode_image, "/tmp/rss_cover.jpg")

    path, = pipeline.send(:resolve_episode_cover, "Title")
    assert_equal File.expand_path(image_path), path
  end

  def test_resolve_cover_falls_through_to_youtube_thumbnail
    pipeline = build_pipeline
    pipeline.instance_variable_set(:@youtube_thumbnail, "/tmp/yt.jpg")

    path, desc = pipeline.send(:resolve_episode_cover, "Title")
    assert_equal "/tmp/yt.jpg", path
    assert_includes desc, "thumbnail"
  end

  # --- cleanup_temp_files ---

  def test_cleanup_temp_files_removes_files
    f1 = File.join(@tmpdir, "temp1.mp3")
    f2 = File.join(@tmpdir, "temp2.mp3")
    FileUtils.touch(f1)
    FileUtils.touch(f2)

    pipeline = build_pipeline
    pipeline.instance_variable_set(:@temp_files, [f1, f2])
    pipeline.instance_variable_set(:@trimmer, nil)

    pipeline.send(:cleanup_temp_files)

    refute File.exist?(f1)
    refute File.exist?(f2)
  end

  def test_cleanup_temp_files_ignores_missing
    pipeline = build_pipeline
    pipeline.instance_variable_set(:@temp_files, ["/nonexistent/file.mp3"])
    pipeline.instance_variable_set(:@trimmer, nil)

    # Should not raise
    pipeline.send(:cleanup_temp_files)
  end

  # P34-10 (1): a leftover temp file is no degradation of the episode; the
  # line must not read as a warning on the status board.
  def test_cleanup_temp_files_failure_logs_no_warning_line
    f1 = File.join(@tmpdir, "temp1.mp3")
    FileUtils.touch(f1)
    pipeline = build_pipeline
    pipeline.instance_variable_set(:@temp_files, [f1])
    pipeline.instance_variable_set(:@trimmer, nil)

    File.stub(:delete, ->(_) { raise Errno::EACCES, f1 }) { pipeline.send(:cleanup_temp_files) }

    assert_equal 1, @logger.messages.grep(/failed to clean ?up/).size, @logger.messages.inspect
    assert_empty @logger.messages.grep(PodgenCLI::StatusCommand::WARNING_RE)
  end

  def test_cleanup_includes_trimmer_temp_files
    f1 = File.join(@tmpdir, "pipeline.mp3")
    f2 = File.join(@tmpdir, "trimmer.mp3")
    FileUtils.touch(f1)
    FileUtils.touch(f2)

    pipeline = build_pipeline
    pipeline.instance_variable_set(:@temp_files, [f1])

    trimmer_stub = Struct.new(:temp_files).new([f2])
    pipeline.instance_variable_set(:@trimmer, trimmer_stub)

    pipeline.send(:cleanup_temp_files)

    refute File.exist?(f1)
    refute File.exist?(f2)
  end

  # --- clean_or_generate_description ---

  def test_clean_or_generate_description_cleans_existing
    pipeline = build_pipeline
    episode = { title: "Test", description: "Original desc" }

    stub_agent = StubDescriptionAgent.new(clean_title: "Test", clean: "Cleaned desc")
    DescriptionAgent.stub(:new, stub_agent) do
      pipeline.send(:clean_or_generate_description, episode, "transcript text")
    end

    assert_equal "Cleaned desc", episode[:description]
  end

  def test_clean_or_generate_description_generates_when_empty
    pipeline = build_pipeline
    episode = { title: "Test", description: "" }

    stub_agent = StubDescriptionAgent.new(clean_title: "Test", generate: "Generated desc")
    DescriptionAgent.stub(:new, stub_agent) do
      pipeline.send(:clean_or_generate_description, episode, "transcript text")
    end

    assert_equal "Generated desc", episode[:description]
  end

  # Q-106 (P12-1): an empty first generation never ships an empty
  # description. The failure is counted once, by the agent's own warning,
  # so the pipeline adds none of its own.
  def test_clean_or_generate_description_empty_generation_falls_back_to_title
    pipeline = build_pipeline
    episode = { title: "Test", description: "" }

    stub_agent = StubDescriptionAgent.new(clean_title: "Test", generate: nil)
    DescriptionAgent.stub(:new, stub_agent) do
      pipeline.send(:clean_or_generate_description, episode, "transcript text")
    end

    assert_equal "Test", episode[:description]
    assert_empty pipeline.warnings
    assert_includes @logger.messages, "No description could be generated — using the title"
  end

  # P29-4: a cleaned description that is only the title again is no
  # synopsis; one is generated from the transcript.
  def test_clean_or_generate_description_cleaned_to_the_title_is_generated_from_the_transcript
    pipeline = build_pipeline
    episode = { title: "La zorra y el cuervo", description: "Escucha más cuentos en nuestra web. La zorra y el cuervo" }

    stub_agent = StubDescriptionAgent.new(clean: "«La Zorra y el Cuervo».", generate: "Una zorra engaña a un cuervo vanidoso.")
    DescriptionAgent.stub(:new, stub_agent) do
      pipeline.send(:clean_or_generate_description, episode, "transcript text")
    end

    assert_equal "Una zorra engaña a un cuervo vanidoso.", episode[:description]
    assert_empty pipeline.warnings
  end

  def test_clean_or_generate_description_cleaned_to_the_title_keeps_it_when_nothing_is_generated
    pipeline = build_pipeline
    episode = { title: "La zorra y el cuervo", description: "La zorra y el cuervo — suscríbete" }

    stub_agent = StubDescriptionAgent.new(clean: "La zorra y el cuervo", generate: nil)
    DescriptionAgent.stub(:new, stub_agent) do
      pipeline.send(:clean_or_generate_description, episode, "transcript text")
    end

    assert_equal "La zorra y el cuervo", episode[:description]
  end

  def test_clean_or_generate_description_cleans_title
    pipeline = build_pipeline
    episode = { title: "CATEGORY: Real Title", description: "Desc" }

    stub_agent = StubDescriptionAgent.new(clean_title: "Real Title", clean: "Desc")
    DescriptionAgent.stub(:new, stub_agent) do
      pipeline.send(:clean_or_generate_description, episode, "text")
    end

    assert_equal "Real Title", episode[:title]
  end

  def test_clean_or_generate_description_non_fatal
    pipeline = build_pipeline
    episode = { title: "Test", description: "Keep me" }

    # Raise during agent construction
    DescriptionAgent.stub(:new, ->(**_) { raise "API error" }) do
      # Should not raise
      pipeline.send(:clean_or_generate_description, episode, "text")
    end

    # Original description preserved on error
    assert_equal "Keep me", episode[:description]
  end

  def test_generic_title_matching_podcast_name_regenerated
    pipeline = build_pipeline(name: "Basnie", transcription_language: "pl")
    episode = { title: "Basnie", description: "Desc" }

    stub_agent = StubDescriptionAgent.new(clean_title: "Basnie", clean: "Desc", generate_title: "Szczepan i smok")
    DescriptionAgent.stub(:new, stub_agent) do
      pipeline.send(:clean_or_generate_description, episode, "Dawno temu żył Szczepan...")
    end

    assert_equal "Szczepan i smok", episode[:title]
  end

  def test_non_generic_title_not_regenerated
    pipeline = build_pipeline(name: "Basnie", transcription_language: "pl")
    episode = { title: "Szczepan i smok", description: "Desc" }

    stub_agent = StubDescriptionAgent.new(clean_title: "Szczepan i smok", clean: "Desc")
    DescriptionAgent.stub(:new, stub_agent) do
      pipeline.send(:clean_or_generate_description, episode, "transcript")
    end

    assert_equal "Szczepan i smok", episode[:title]
  end

  def test_wrong_language_description_regenerated
    pipeline = build_pipeline(name: "Basnie", transcription_language: "pl")
    episode = { title: "Story Title", description: "Audiobook fairy tales with stories and morals for children and families" }

    stub_agent = StubDescriptionAgent.new(
      clean_title: "Story Title",
      clean: "Audiobook fairy tales with stories and morals for children and families",
      generate: "Opowieść o chłopcu i smoku."
    )
    DescriptionAgent.stub(:new, stub_agent) do
      pipeline.send(:clean_or_generate_description, episode, "Dawno temu żył sobie chłopiec")
    end

    assert_equal "Opowieść o chłopcu i smoku.", episode[:description]
  end

  # Q-101 (P11-4): an empty regeneration must not wipe the description.
  def test_wrong_language_description_empty_regeneration_keeps_existing_and_warns
    pipeline = build_pipeline(name: "Basnie", transcription_language: "pl")
    original = "Audiobook fairy tales with stories and morals for children and families"
    episode = { title: "Story Title", description: original }

    stub_agent = StubDescriptionAgent.new(clean_title: "Story Title", clean: original, generate: nil)
    DescriptionAgent.stub(:new, stub_agent) do
      pipeline.send(:clean_or_generate_description, episode, "Dawno temu żył sobie chłopiec")
    end

    assert_equal original, episode[:description]
    assert_equal 1, pipeline.warnings.size
    assert_match(/description/i, pipeline.warnings.first)
  end

  # Q-107 (P20-7): a regeneration that RAISES is one counted warning — the
  # pipeline's line naming the effect — not the agent's plus the pipeline's.
  def test_wrong_language_description_regeneration_raising_counts_one_warning
    counted = []
    @logger.define_singleton_method(:warning) { |m| counted << m }
    pipeline = build_pipeline(name: "Basnie", transcription_language: "pl")
    original = "Audiobook fairy tales with stories and morals for children and families"
    episode = { title: "Story Title", description: original }
    client = Object.new
    client.define_singleton_method(:messages) { self }
    client.define_singleton_method(:create) { |**| raise "API down" }
    agent = DescriptionAgent.allocate
    agent.instance_variable_set(:@logger, @logger)
    agent.instance_variable_set(:@client, client)
    agent.instance_variable_set(:@effort_params, {})
    agent.define_singleton_method(:clean_title) { |title:| title }
    agent.define_singleton_method(:clean) { |title:, description:| description }

    DescriptionAgent.stub(:new, agent) do
      pipeline.send(:clean_or_generate_description, episode, "Dawno temu żył sobie chłopiec")
    end

    assert_equal original, episode[:description]
    assert_equal ["Description regeneration returned nothing; kept the existing (wrong-language) description"],
      pipeline.warnings + counted
    assert(@logger.messages.any? { |m| m.include?("Description generation failed: RuntimeError: API down") },
      "the cause stays in the log: #{@logger.messages.inspect}")
  end

  def test_correct_language_description_not_regenerated
    pipeline = build_pipeline(name: "Basnie", transcription_language: "pl")
    episode = { title: "Title", description: "Opowieść o chłopcu który spotkał smoka w lesie" }

    stub_agent = StubDescriptionAgent.new(
      clean_title: "Title",
      clean: "Opowieść o chłopcu który spotkał smoka w lesie"
    )
    DescriptionAgent.stub(:new, stub_agent) do
      pipeline.send(:clean_or_generate_description, episode, "transcript")
    end

    assert_equal "Opowieść o chłopcu który spotkał smoka w lesie", episode[:description]
  end

  def test_wrong_language_title_regenerated
    pipeline = build_pipeline(name: "Basnie", transcription_language: "pl")
    episode = { title: "Audio fairy tales for children and families to enjoy", description: "Desc" }

    stub_agent = StubDescriptionAgent.new(
      clean_title: "Audio fairy tales for children and families to enjoy",
      clean: "Desc",
      generate_title: "Szczepan i smok"
    )
    DescriptionAgent.stub(:new, stub_agent) do
      pipeline.send(:clean_or_generate_description, episode, "Dawno temu żył Szczepan...")
    end

    assert_equal "Szczepan i smok", episode[:title]
  end

  # --- warnings tracking ---

  def test_description_failure_adds_warning
    pipeline = build_pipeline
    episode = { title: "Test", description: "Keep me" }

    DescriptionAgent.stub(:new, ->(**_) { raise "API error" }) do
      pipeline.send(:clean_or_generate_description, episode, "text")
    end

    warnings = pipeline.instance_variable_get(:@warnings)
    assert_equal 1, warnings.size
    assert_includes warnings.first, "Description cleanup failed (RuntimeError: API error)"
  end

  def test_reconciliation_failure_raises_error
    config = StubConfig.new(
      podcast_dir: @tmpdir, episodes_dir: @episodes_dir,
      history_path: File.join(@tmpdir, "history.yml"),
      author: "Test", cover_base_image: nil, cover_options: {},
      cover_generation_enabled: false, lingq_config: nil, lingq_enabled: false,
      transcription_language: "sl",
      transcription_engines: %w[open groq], target_language: "en"
    )
    pipeline = build_pipeline
    pipeline.instance_variable_set(:@config, config)

    fake_manager = Object.new
    fake_manager.define_singleton_method(:transcribe) do |*, **|
      { all: { "open" => { text: "raw" }, "groq" => { text: "raw" } },
        errors: {}, reconciled: nil, primary: { text: "raw" } }
    end

    err = assert_raises(RuntimeError) do
      Transcription::EngineManager.stub(:new, fake_manager) do
        pipeline.send(:transcribe_audio, "/fake/audio.mp3")
      end
    end
    assert_includes err.message, "reconciliation failed"
  end

  # P34-1: a normal (non-verbose) three-engine run keeps each engine's text,
  # model id and error beside episodes/; staging, and so episodes/, gain
  # nothing beyond the transcript.
  def test_save_transcript_three_engine_run_keeps_the_engine_record_outside_episodes
    pipeline = build_pipeline(config: StubConfig.new(**@config.to_h.merge(transcription_engines: %w[open elab groq])))
    fake_manager = Object.new
    fake_manager.define_singleton_method(:transcribe) do |*, **|
      { all: { "open" => { text: "open raw" }, "groq" => { text: "groq raw", words: [] } },
        errors: { "elab" => "RuntimeError: elab down" }, reconciled: "merged", primary: { text: "open raw" },
        models: { "open" => "model-o", "elab" => "model-e", "groq" => "model-g" } }
    end
    pipeline.send(:setup_staging)
    Transcription::EngineManager.stub(:new, fake_manager) do
      pipeline.send(:transcribe_audio, "/fake/audio.mp3")
    end

    pipeline.send(:save_transcript, { title: "T", description: "D" }, "merged", "test-2026-03-10")

    record = JSON.parse(File.read(File.join(@tmpdir, "engine_transcripts", "test-2026-03-10.json")))
    assert_equal({ "engines" => { "open" => { "model" => "model-o", "text" => "open raw" },
                                  "groq" => { "model" => "model-g", "text" => "groq raw" } },
                   "errors" => { "elab" => "RuntimeError: elab down" } }, record)
    assert_equal ["test-2026-03-10_transcript.md"], Dir.children(File.join(@tmpdir, "episodes_staged"))
    assert_empty Dir.children(@episodes_dir)
  end

  # P34-4: the merge sees the episode's title and description.
  def test_transcribe_audio_hands_the_episode_title_and_description_to_the_merge
    pipeline = build_pipeline(config: StubConfig.new(**@config.to_h.merge(transcription_engines: %w[open groq])))
    pipeline.instance_variable_set(:@episode, { title: "Kralj Matjaž", description: "Pravljica." })
    passed = nil
    fake_manager = Object.new
    fake_manager.define_singleton_method(:transcribe) do |_path, captions: nil, context: nil|
      passed = context
      { all: { "open" => { text: "o" } }, errors: {}, reconciled: "merged", primary: { text: "o" } }
    end

    Transcription::EngineManager.stub(:new, fake_manager) do
      pipeline.send(:transcribe_audio, "/fake/audio.mp3")
    end

    assert_equal({ title: "Kralj Matjaž", description: "Pravljica." }, passed)
  end

  def test_save_transcript_record_write_failure_keeps_the_transcript_with_a_counted_warning
    pipeline = build_pipeline
    pipeline.instance_variable_set(:@engine_record, { "engines" => {}, "errors" => {} })
    pipeline.send(:setup_staging)

    Transcription::EngineTranscripts.stub(:write, ->(*, **) { raise Errno::EACCES, "record" }) do
      pipeline.send(:save_transcript, { title: "T", description: "D" }, "merged", "test-2026-03-10")
    end

    assert_includes File.read(File.join(@tmpdir, "episodes_staged", "test-2026-03-10_transcript.md")), "merged"
    assert_equal 1, pipeline.instance_variable_get(:@warnings).grep(/Engine transcripts not saved.*EACCES/).size
  end

  def test_log_completion_with_warnings_shows_warning_marker
    pipeline = build_pipeline
    pipeline.instance_variable_set(:@pipeline_start, Time.now - 1)
    pipeline.instance_variable_set(:@output_path, "/tmp/test.mp3")
    pipeline.instance_variable_get(:@warnings) << "Test warning"

    pipeline.send(:log_completion)

    assert @logger.messages.any? { |m| m.include?("\u26A0") }
    assert @logger.messages.any? { |m| m.include?("with warnings") }
    assert @logger.messages.any? { |m| m.include?("Test warning") }
  end

  def test_log_completion_without_warnings_shows_checkmark
    pipeline = build_pipeline
    pipeline.instance_variable_set(:@pipeline_start, Time.now - 1)
    pipeline.instance_variable_set(:@output_path, "/tmp/test.mp3")

    pipeline.send(:log_completion)

    assert @logger.messages.any? { |m| m.include?("\u2713") }
    refute @logger.messages.any? { |m| m.include?("warning") }
  end

  # P34-10 (3): a library warning (Logger#warning) is in RUN-OUTCOME; the
  # summary must not read ✓ beside it.
  def test_log_completion_with_only_library_warnings_shows_warning_marker
    pipeline = build_pipeline
    pipeline.instance_variable_set(:@pipeline_start, Time.now - 1)
    pipeline.instance_variable_set(:@output_path, "/tmp/test.mp3")
    @logger.define_singleton_method(:logged_warnings) { ["Source x down"] }

    pipeline.send(:log_completion)

    assert_includes @logger.messages, "⚠ Episode ready (with warnings): /tmp/test.mp3"
    assert_includes @logger.messages, "  - Source x down"
  end

  def test_log_completion_lists_multiple_warnings
    pipeline = build_pipeline
    pipeline.instance_variable_set(:@pipeline_start, Time.now - 1)
    pipeline.instance_variable_set(:@output_path, "/tmp/test.mp3")
    warnings = pipeline.instance_variable_get(:@warnings)
    warnings << "Warning one"
    warnings << "Warning two"

    pipeline.send(:log_completion)

    assert @logger.messages.any? { |m| m.include?("Warning one") }
    assert @logger.messages.any? { |m| m.include?("Warning two") }
  end

  # --- log_dry_run ---

  def test_log_dry_run_logs_summary
    pipeline = build_pipeline(options: { verbosity: :quiet })
    pipeline.instance_variable_set(:@pipeline_start, Time.now - 1)
    pipeline.send(:log_dry_run, "Config validated")

    assert @logger.messages.any? { |m| m.include?("dry-run") }
    assert @logger.messages.any? { |m| m.include?("Config validated") }
  end

  # --- validate_image_options ---

  def test_validate_image_options_thumb_without_url_returns_error
    pipeline = build_pipeline(options: { image: "thumb" })
    # No @youtube_url set
    result = nil
    assert_output(nil, "Error: --image thumb is only valid with --url (YouTube)\n") do
      result = pipeline.send(:validate_image_options)
    end
    assert_equal 1, result
  end

  def test_validate_image_options_thumb_with_url_returns_nil
    pipeline = build_pipeline(options: { image: "thumb", url: "https://youtube.com/watch?v=abc" })
    pipeline.instance_variable_set(:@youtube_url, "https://youtube.com/watch?v=abc")
    result = pipeline.send(:validate_image_options)
    assert_nil result
  end

  def test_validate_image_options_nil_returns_nil
    pipeline = build_pipeline
    result = pipeline.send(:validate_image_options)
    assert_nil result
  end

  def test_validate_image_options_last_with_no_screenshots
    pipeline = build_pipeline(options: { image: "last" })
    # Stub Dir.glob to return empty
    Dir.stub(:glob, []) do
      result = nil
      assert_output(nil, "Error: no screenshots found on ~/Desktop\n") do
        result = pipeline.send(:validate_image_options)
      end
      assert_equal 1, result
    end
  end

  # --- --no-skip / --no-cut / --no-autotrim ---

  def test_no_skip_overrides_config_skip
    config = build_config(skip: 38.0)
    pipeline = build_pipeline(options: { no_skip: true }, config: config)
    pipeline.instance_variable_set(:@episode, { skip: 10.0 })
    pipeline.instance_variable_set(:@source_audio_path, "/fake/audio.mp3")

    called_with = {}
    stub_trimmer(called_with) do
      pipeline.send(:trim_source_audio)
    end
    assert_nil called_with[:skip]
  end

  def test_no_cut_overrides_config_cut
    config = build_config(cut: 10.0)
    pipeline = build_pipeline(options: { no_cut: true }, config: config)
    pipeline.instance_variable_set(:@episode, { cut: 5.0 })
    pipeline.instance_variable_set(:@source_audio_path, "/fake/audio.mp3")

    called_with = {}
    stub_trimmer(called_with) do
      pipeline.send(:trim_source_audio)
    end
    assert_nil called_with[:cut]
  end

  def test_no_autotrim_overrides_config_autotrim
    config = build_config(autotrim: true)
    pipeline = build_pipeline(options: { no_autotrim: true }, config: config)
    pipeline.instance_variable_set(:@episode, { autotrim: true })
    pipeline.instance_variable_set(:@reconciled_text, "some text")
    pipeline.instance_variable_set(:@groq_words, [{ word: "text", end: 10.0 }])

    pipeline.send(:trim_outro)

    assert @logger.messages.any? { |m| m.include?("autotrim not enabled") }
  end

  # P35-2: the outro trim takes groq's word timings when groq ran, and the
  # Scribe words otherwise, so a show without groq keeps its outro trim.
  SCRIBE_WORDS = [{word: "Konec", start: 100.0, end: 100.4}, {word: "zgodbe.", start: 100.5, end: 101.0}].freeze
  GROQ_WORDS = [{word: "Konec", start: 99.9, end: 100.3}, {word: "zgodbe.", start: 100.4, end: 100.9}].freeze

  def outro_trim_words(engines, all)
    pipeline = build_pipeline(config: build_config(autotrim: true, transcription_engines: engines))
    pipeline.instance_variable_set(:@episode, {})
    pipeline.instance_variable_set(:@source_audio_path, "/fake/audio.mp3")
    fake_manager = Object.new
    fake_manager.define_singleton_method(:transcribe) do |*, **|
      {all: all, errors: {}, reconciled: "Konec zgodbe.", primary: all.values.first}
    end
    received = source_seen = nil
    trimmer = Object.new
    trimmer.define_singleton_method(:trim_outro) do |path, groq_words:, source:, **|
      source_seen = source
      received = groq_words
      path
    end
    pipeline.instance_variable_set(:@trimmer, trimmer)

    Transcription::EngineManager.stub(:new, fake_manager) { pipeline.send(:transcribe_audio, "/fake/audio.mp3") }
    pipeline.send(:trim_outro)
    @outro_source = source_seen
    received
  end

  def test_trim_outro_without_groq_uses_the_scribe_words
    received = outro_trim_words(%w[open elab gemi],
      {"open" => {text: "o"}, "elab" => {text: "e", words: SCRIBE_WORDS}, "gemi" => {text: "g"}})

    assert_equal SCRIBE_WORDS, received
    assert_equal "elab", @outro_source
    assert(@logger.messages.any? { it.include?("Outro trim word timings from elab") }, @logger.messages.inspect)
  end

  def test_trim_outro_prefers_groq_words_over_the_scribe_words
    received = outro_trim_words(%w[open elab groq],
      {"open" => {text: "o"}, "elab" => {text: "e", words: SCRIBE_WORDS}, "groq" => {text: "g", words: GROQ_WORDS}})

    assert_equal GROQ_WORDS, received
    assert_equal "groq", @outro_source
    assert(@logger.messages.any? { it.include?("Outro trim word timings from groq") }, @logger.messages.inspect)
  end

  def test_skip_applies_without_no_skip_flag
    config = build_config(skip: 38.0)
    pipeline = build_pipeline(config: config)
    pipeline.instance_variable_set(:@episode, {})
    pipeline.instance_variable_set(:@source_audio_path, "/fake/audio.mp3")

    called_with = {}
    stub_trimmer(called_with) do
      pipeline.send(:trim_source_audio)
    end
    assert_equal 38.0, called_with[:skip]
  end

  # --- ask_trim exclude ---

  def test_ask_trim_x_at_skip_prompt_excludes_episode
    config = build_config
    pipeline = build_pipeline(options: { ask_trim: true }, config: config)
    episode = { title: "Unwanted Episode", audio_url: "https://example.com/ep1.mp3?utm_source=rss&fbclid=abc" }
    pipeline.instance_variable_set(:@episode, episode)
    pipeline.instance_variable_set(:@source_audio_path, "/fake/audio.mp3")

    # Stub probe_duration and system("open", ...) to avoid real calls
    fake_assembler = Minitest::Mock.new
    fake_assembler.expect(:probe_duration, 120.0, ["/fake/audio.mp3"])

    $stdin.stub(:gets, "x\n") do
      AudioAssembler.stub(:new, fake_assembler) do
        pipeline.stub(:start_preview, nil) do
          result = nil
          capture_io { result = pipeline.send(:trim_source_audio) }
          assert_equal :excluded, result
        end
      end
    end

    excluded_path = config.excluded_urls_path
    assert File.exist?(excluded_path), "excluded_urls.yml should be created"
    excluded = YAML.load_file(excluded_path)
    assert_includes excluded, "https://example.com/ep1.mp3"
    refute excluded.any? { |u| u.include?("utm_source") }, "tracking params should be cleaned"
    assert @logger.messages.any? { |m| m.include?("Excluded episode") }
  end

  def test_ask_trim_x_at_cut_prompt_excludes_episode
    config = build_config
    pipeline = build_pipeline(options: { ask_trim: true }, config: config)
    episode = { title: "Unwanted Episode", audio_url: "https://example.com/ep2.mp3" }
    pipeline.instance_variable_set(:@episode, episode)
    pipeline.instance_variable_set(:@source_audio_path, "/fake/audio.mp3")

    fake_assembler = Minitest::Mock.new
    fake_assembler.expect(:probe_duration, 120.0, ["/fake/audio.mp3"])

    # First gets returns "10" (skip value), second returns "x" (exclude at cut prompt)
    inputs = ["10\n", "x\n"]
    call_count = 0
    fake_gets = -> { r = inputs[call_count]; call_count += 1; r }

    AudioAssembler.stub(:new, fake_assembler) do
      pipeline.stub(:start_preview, nil) do
        $stdin.stub(:gets, fake_gets) do
          result = nil
          capture_io { result = pipeline.send(:trim_source_audio) }
          assert_equal :excluded, result
        end
      end
    end

    excluded = YAML.load_file(config.excluded_urls_path)
    assert_includes excluded, "https://example.com/ep2.mp3"
  end

  def test_ask_trim_normal_input_does_not_exclude
    config = build_config
    pipeline = build_pipeline(options: { ask_trim: true }, config: config)
    episode = { title: "Good Episode", audio_url: "https://example.com/ep3.mp3" }
    pipeline.instance_variable_set(:@episode, episode)
    pipeline.instance_variable_set(:@source_audio_path, "/fake/audio.mp3")

    fake_assembler = Minitest::Mock.new
    fake_assembler.expect(:probe_duration, 120.0, ["/fake/audio.mp3"])

    inputs = ["5\n", "10\n"]
    call_count = 0
    fake_gets = -> { r = inputs[call_count]; call_count += 1; r }

    called_with = {}
    fake_trimmer = Object.new
    fake_trimmer.define_singleton_method(:apply_trim) do |path, skip:, cut:, snip:|
      called_with[:skip] = skip
      called_with[:cut] = cut
      path
    end

    AudioAssembler.stub(:new, fake_assembler) do
      AudioTrimmer.stub(:new, fake_trimmer) do
        pipeline.stub(:start_preview, nil) do
          $stdin.stub(:gets, fake_gets) do
            result = nil
            capture_io { result = pipeline.send(:trim_source_audio) }
            refute_equal :excluded, result
          end
        end
      end
    end

    refute File.exist?(config.excluded_urls_path)
    assert_equal 5.0, called_with[:skip]
    assert_equal 10.0, called_with[:cut]
  end

  # --- ask_trim preview via QuickTime Player (P00-7) ---
  # QT: frontmost + autoplay natively scriptable (Quick Look could do
  # neither from a spawned process); still imports nothing.

  def test_preview_open_command_uses_quicktime
    pipeline = build_pipeline
    assert_equal ["open", "-a", "QuickTime Player", "/fake/audio.mp3"],
      pipeline.send(:preview_open_command, "/fake/audio.mp3")
  end

  def run_ask_trim(pipeline, input:)
    calls = {system: [], spawned: []}
    pipeline.define_singleton_method(:system) { |*args| calls[:system] << args; true }
    pipeline.define_singleton_method(:spawn) { |*args| calls[:spawned] << args; 4242 }

    fake_assembler = Minitest::Mock.new
    fake_assembler.expect(:probe_duration, 120.0, ["/fake/audio.mp3"])

    result = nil
    AudioAssembler.stub(:new, fake_assembler) do
      Process.stub(:detach, nil) do
        $stdin.stub(:gets, input) do
          capture_io { result = pipeline.send(:ask_trim_interactive) }
        end
      end
    end
    [result, calls]
  end

  def test_ask_trim_opens_quicktime_frontmost_and_autoplays
    pipeline = build_pipeline(options: {ask_trim: true})
    pipeline.instance_variable_set(:@episode, {title: "Ep"})
    pipeline.instance_variable_set(:@source_audio_path, "/fake/audio.mp3")

    _result, calls = run_ask_trim(pipeline, input: "\n")

    assert_equal pipeline.send(:preview_open_command, "/fake/audio.mp3"),
      calls[:system].first, "must open via open -a (frontmost, no launch race)"
    play = calls[:spawned].first
    refute_nil play, "autoplay osascript must be spawned in background"
    assert_equal "osascript", play.first
    assert_includes play.join(" "), "play d"
    assert_includes play.join(" "), "\"/fake/audio.mp3\""
  end

  def test_ask_trim_closes_quicktime_document_after_prompts_and_on_exclude
    ["\n", "x\n"].each do |input|
      pipeline = build_pipeline(options: {ask_trim: true})
      pipeline.instance_variable_set(:@episode, {title: "Ep"})
      pipeline.instance_variable_set(:@source_audio_path, "/fake/audio.mp3")

      result, calls = run_ask_trim(pipeline, input: input)

      assert_equal(:exclude, result) if input.start_with?("x")
      close = calls[:system].last
      assert_equal "osascript", close.first, "close script must run after prompts (input=#{input.inspect})"
      assert_includes close.join(" "), "close d saving no"
      assert_includes close.join(" "), "\"/fake/audio.mp3\""
    end
  end

  # An already-open QuickTime document must never be played or closed in
  # place of ours: the scripts target the document for our file.
  def test_preview_scripts_target_the_document_for_the_path
    pipeline = build_pipeline
    path = %(/tmp/a "b" \\c.mp3)
    [pipeline.send(:preview_play_script, path), pipeline.send(:preview_close_script, path)].each do |script|
      assert_includes script, %("/tmp/a \\"b\\" \\\\c.mp3")
      refute_includes script, "front document"
    end
  end

  def test_preview_scripts_compare_against_the_resolved_path
    pipeline = build_pipeline
    Dir.mktmpdir("qt_path") do |dir|
      file = File.join(dir, "ep.mp3")
      FileUtils.touch(file)
      assert_includes pipeline.send(:preview_play_script, file), %("#{File.realpath(file)}")
    end
  end

  # --- listening archive (P11-0, Q-104) ---

  LISTEN_URL = "https://cdn.ex.com/show/ep1.mp3"

  def archive_root = File.join(@tmpdir, "archive")

  def build_listening_pipeline(options: { ask_trim: true }, config: build_config)
    pipeline = build_pipeline(options: options, config: config)
    source = File.join(@tmpdir, "podgen_source_test.mp3")
    File.binwrite(source, "ID3\x00source-audio\xFF".b)
    pipeline.instance_variable_set(:@episode, { title: "Zlata ribica", audio_url: LISTEN_URL })
    pipeline.instance_variable_set(:@source_audio_path, source)
    [pipeline, source]
  end

  # Runs trim_source_audio with scripted stdin (a Proc entry is called,
  # e.g. to raise Interrupt) and a trimmer that records what it saw.
  def run_listening_trim(pipeline, inputs, duration: 300.0)
    queue = inputs.dup
    fake_gets = -> { v = queue.shift; v.respond_to?(:call) ? v.call : v }
    fake_assembler = Object.new
    fake_assembler.define_singleton_method(:probe_duration) { |_p| duration }
    seen = {}
    fake_trimmer = Object.new
    fake_trimmer.define_singleton_method(:apply_trim) do |path, skip:, cut:, snip:|
      seen[:pair_at_trim] = Dir.glob(File.join(File.dirname(path), "archive", "*")).map { File.basename(it) }.sort
      seen[:skip] = skip
      seen[:cut] = cut
      path
    end
    result = nil
    AudioAssembler.stub(:new, fake_assembler) do
      AudioTrimmer.stub(:new, fake_trimmer) do
        pipeline.stub(:start_preview, nil) do
          $stdin.stub(:gets, fake_gets) do
            _, seen[:stderr] = capture_io { result = pipeline.send(:trim_source_audio) }
          end
        end
      end
    end
    [result, seen]
  end

  def test_ask_trim_kept_episode_archives_source_copy_and_sidecar_before_trimming
    pipeline, source = build_listening_pipeline

    _result, seen = run_listening_trim(pipeline, ["0:49\n", "4:07\n"])

    copy = File.join(archive_root, "test-2026-03-10.source.mp3")
    assert File.exist?(copy), "untrimmed source must be archived"
    assert_equal File.binread(source), File.binread(copy)
    assert_equal ["test-2026-03-10.source.mp3", "test-2026-03-10.trim.yml"], seen[:pair_at_trim],
      "the pair is complete before the trimmer runs"
    data = YAML.load_file(File.join(archive_root, "test-2026-03-10.trim.yml"))
    assert_equal LISTEN_URL, data["audio_url"]
    assert_equal "Zlata ribica", data["title"]
    assert_equal "cdn.ex.com/show", data["feed_key"]
    assert_equal 300.0, data["source_duration"]
    assert_equal 49.0, data["skip"]
    assert_equal 247.0, data["cut"]
    assert_equal true, data["cut_absolute"]
    assert_equal 247.0, data["cut_point"]
    assert_nil data["snip"]
    assert_equal [[49.0, 247.0]], data["kept_segments"]
    assert_equal 198.0, data["final_duration"]
    refute_nil data["recorded_at"]
  end

  def test_ask_trim_blank_values_still_archive_the_pair
    pipeline, _source = build_listening_pipeline

    run_listening_trim(pipeline, ["\n", "\n"])

    data = YAML.load_file(File.join(archive_root, "test-2026-03-10.trim.yml"))
    assert_nil data["skip"]
    assert_nil data["cut"]
    assert_nil data["cut_absolute"]
    assert_nil data["cut_point"]
    assert_equal [[0.0, 300.0]], data["kept_segments"]
    assert_equal 300.0, data["final_duration"]
  end

  def test_ask_trim_relative_cut_records_that_it_was_relative_and_its_point
    [["30\n", 30.0, 270.0, [[49.0, 270.0]]], ["400\n", 400.0, nil, [[49.0, 300.0]]]].each do |cut_in, cut, point, keeps|
      FileUtils.rm_rf(archive_root)
      pipeline, _source = build_listening_pipeline

      run_listening_trim(pipeline, ["0:49\n", cut_in])

      data = YAML.load_file(File.join(archive_root, "test-2026-03-10.trim.yml"))
      assert_equal cut, data["cut"]
      assert_equal false, data["cut_absolute"]
      if point
        assert_equal point, data["cut_point"], "absolute seconds"
      else
        assert_nil data["cut_point"], "nil when the cut was invalid and ignored" # Q-159 (14): Minitest 6
      end
      assert_equal keeps, data["kept_segments"]
    end
  end

  def test_ask_trim_x_archives_the_rejected_download_with_reason_listened
    [[["x\n"], "skip"], [["10\n", "x\n"], "cut"]].each do |inputs, prompt|
      FileUtils.rm_rf(archive_root)
      pipeline, source = build_listening_pipeline

      result, = run_listening_trim(pipeline, inputs)

      assert_equal :excluded, result
      file = File.join(archive_root, "rejected", "2026-03-10-zlata-ribica.mp3")
      assert File.exist?(file), "rejected download must be archived (#{prompt})"
      assert_equal File.binread(source), File.binread(file)
      rows = YAML.load_file(File.join(archive_root, "rejected.yml"))
      assert_equal 1, rows.length
      assert_equal({ "audio_url" => LISTEN_URL, "title" => "Zlata ribica", "feed_key" => "cdn.ex.com/show",
                     "duration" => 300.0, "reason" => "listened", "prompt" => prompt },
        rows.first.slice("audio_url", "title", "feed_key", "duration", "reason", "prompt"))
      refute File.exist?(File.join(archive_root, "test-2026-03-10.trim.yml")), "no kept pair for a rejection"
      assert_includes YAML.load_file(@config.excluded_urls_path), LISTEN_URL, "selection filter unchanged"
    end
  end

  def test_ask_trim_interrupt_archives_rejection_and_hands_the_signal_on
    pipeline, source = build_listening_pipeline
    handed_on = false
    marker = proc { handed_on = true }
    original = Signal.trap("INT", marker)
    begin
      assert_raises(Interrupt) { run_listening_trim(pipeline, [-> { raise Interrupt }]) }
      restored = Signal.trap("INT", original)
    ensure
      Signal.trap("INT", original)
    end

    assert_same marker, restored, "the previous INT handler is restored"
    assert handed_on, "the previous handler (bin/podgen's exit 130) gets the signal"
    rows = YAML.load_file(File.join(archive_root, "rejected.yml"))
    assert_equal ["interrupted"], rows.map { it["reason"] }
    assert_equal "skip", rows.first["prompt"]
    assert File.exist?(File.join(archive_root, rows.first["file"])), "the download is kept"
    assert File.exist?(source)
    refute File.exist?(@config.excluded_urls_path), "an interrupt is not an exclusion"
  end

  # --- trim prompt re-ask on a bad value (P11-5, Q-103) ---

  def test_ask_trim_bad_value_reasks_then_accepts
    pipeline, _source = build_listening_pipeline
    pipeline.instance_variable_set(:@source_audio_path, "/fake/audio.mp3")

    result, calls = run_ask_trim(pipeline, input: fake_gets_from(["e43\n", "30\n", "\n"]))

    assert_equal [30.0, nil], result
    assert_equal "osascript", calls[:system].last.first, "preview still closes after a re-ask"
  end

  def test_ask_trim_three_bad_values_take_the_rejected_path_with_bad_input
    [[["e43\n", "x1\n", "1:2:3\n"], "skip"], [["10\n", "a\n", "b\n", "c\n"], "cut"]].each do |inputs, prompt|
      FileUtils.rm_rf(archive_root)
      FileUtils.rm_f(@config.excluded_urls_path)
      pipeline, _source = build_listening_pipeline

      result, seen = run_listening_trim(pipeline, inputs)

      assert_equal :excluded, result
      assert_nil seen[:skip], "the trimmer never runs"
      rows = YAML.load_file(File.join(archive_root, "rejected.yml"))
      assert_equal [["bad_input", prompt]], rows.map { [it["reason"], it["prompt"]] }
      assert_includes YAML.load_file(@config.excluded_urls_path), LISTEN_URL
    end
  end

  # A skip/cut pair that leaves nothing would ship the untrimmed source;
  # the pair is asked again instead.
  def test_ask_trim_nothing_kept_reasks_both_values
    pipeline, _source = build_listening_pipeline

    result, seen = run_listening_trim(pipeline, ["700\n", "\n", "29\n", "4:37\n"], duration: 302.0)

    refute_equal :excluded, result
    assert_in_delta 29.0, seen[:skip]
    assert_in_delta 277.0, seen[:cut]
    assert seen[:cut].absolute?
  end

  def test_ask_trim_nothing_kept_three_times_takes_the_bad_input_path
    pipeline, _source = build_listening_pipeline

    result, seen = run_listening_trim(pipeline, ["700\n", "\n"] * 3, duration: 302.0)

    assert_equal :excluded, result
    assert_nil seen[:skip], "the trimmer never runs"
    rows = YAML.load_file(File.join(archive_root, "rejected.yml"))
    assert_equal ["bad_input"], rows.map { it["reason"] }
  end

  # A --snip that removes everything can never be satisfied at the
  # skip/cut prompt: it used to take three rounds, then exclude the URL
  # for what was a CLI typo. Now it fails the run before asking.
  def test_ask_trim_snip_covering_everything_fails_before_asking_and_excludes_nothing
    pipeline, _source = build_listening_pipeline(options: { ask_trim: true, snip: SnipInterval.parse("0-end") })

    error = assert_raises(AudioTrimmer::NothingKept) do
      run_listening_trim(pipeline, [-> { flunk "no prompt may be asked" }], duration: 302.0)
    end

    assert_includes error.message, "snip"
    refute File.exist?(@config.excluded_urls_path), "a CLI typo excludes nothing"
    refute File.exist?(File.join(archive_root, "rejected.yml")), "nothing was listened to and rejected"
  end

  # A hand-edited sidecar value used to raise outside recorded_trim's
  # rescue and fail the run; it is a counted warning, prompts as without.
  def test_ask_trim_unreadable_recorded_value_warns_and_prompts_as_without_a_record
    pipeline, _source = build_listening_pipeline
    write_recorded_trim(audio_url: LISTEN_URL, skip: "abc")

    _result, seen = run_listening_trim(pipeline, ["r\n", "29\n", "\n"], duration: 302.0)

    refute_includes seen[:stderr], "Recorded for this episode"
    assert_in_delta 29.0, seen[:skip], 0.001, "r is not offered: re-asked"
    assert_nil seen[:cut]
  end

  # The hint is the record's own values: not the current run's snip, and a
  # blank cut prints no cut (it used to read "cut 0.0s").
  def test_ask_trim_recorded_hint_shows_only_the_records_values
    pipeline, _source = build_listening_pipeline(options: { ask_trim: true, snip: SnipInterval.parse("1:00-1:10") })
    write_recorded_trim(audio_url: LISTEN_URL, skip: 29.0, cut: nil)

    _result, seen = run_listening_trim(pipeline, ["29\n", "\n"], duration: 302.0)

    hint = seen[:stderr].lines.find { it.include?("Recorded for this episode") }
    refute_nil hint, seen[:stderr]
    assert_includes hint, "skip 29.0s"
    refute_includes hint, "cut"
    refute_includes hint, "snip"
  end

  def fake_gets_from(inputs)
    queue = inputs.dup
    -> { queue.shift }
  end

  def test_unattended_trim_writes_nothing_to_the_archive
    pipeline, _source = build_listening_pipeline(options: {}, config: build_config(skip: 10))

    run_listening_trim(pipeline, [])

    refute Dir.exist?(archive_root), "unattended runs never write the archive"
  end

  # --- recorded trim reuse (the archive read back under --ask-trim) ---

  def write_recorded_trim(audio_url:, skip: 29.0, cut: 277.0)
    FileUtils.mkdir_p(archive_root)
    File.write(File.join(archive_root, "test-2026-03-10.trim.yml"),
      {"audio_url" => audio_url, "skip" => skip, "cut" => cut, "cut_absolute" => !cut.nil?,
       "final_duration" => 248.0}.to_yaml)
  end

  def test_ask_trim_recorded_pair_reused_with_r_asks_once
    pipeline, _source = build_listening_pipeline
    write_recorded_trim(audio_url: LISTEN_URL)

    _result, seen = run_listening_trim(pipeline, ["R\n", -> { flunk "the cut prompt must not be asked" }], duration: 302.0)

    assert_includes seen[:stderr], "Recorded for this episode: skip 29.0s + cut at 277.0s — r to reuse both"
    assert_in_delta 29.0, seen[:skip]
    refute seen[:skip].absolute?
    assert_in_delta 277.0, seen[:cut]
    assert seen[:cut].absolute?
  end

  def test_ask_trim_record_for_another_url_is_not_offered
    pipeline, _source = build_listening_pipeline
    write_recorded_trim(audio_url: "https://cdn.ex.com/show/other.mp3")

    _result, seen = run_listening_trim(pipeline, ["r\n", "29\n", "\n"], duration: 302.0)

    refute_includes seen[:stderr], "Recorded for this episode"
    assert_in_delta 29.0, seen[:skip], 0.001, "r is not a time value without a record: re-asked"
    assert_nil seen[:cut]
  end

  def run_length_prompt(answer, verdict:, duration:)
    pipeline, source = build_listening_pipeline
    pipeline.instance_variable_set(:@config, build_config_with_length(min: 120, max: 570))
    fake_source = Object.new
    fake_source.define_singleton_method(:length_check) { |_d| verdict }
    fake_source.define_singleton_method(:exclude_url!) { |_url| nil }
    pipeline.instance_variable_set(:@episode_source, fake_source)
    result = nil
    $stdin.stub :gets, answer do
      AudioAssembler.stub :probe_duration, duration do
        capture_io { result = pipeline.send(:enforce_length_post_download) }
      end
    end
    [result, source]
  end

  def test_length_prompt_x_archives_rejection_with_too_long_or_too_short
    [[:too_long, 700.0, "too_long"], [:too_short, 60.0, "too_short"]].each do |verdict, duration, reason|
      FileUtils.rm_rf(archive_root)
      result, source = run_length_prompt("x\n", verdict: verdict, duration: duration)

      assert_equal :excluded, result
      rows = YAML.load_file(File.join(archive_root, "rejected.yml"))
      assert_equal [[reason, "length", duration, "cdn.ex.com/show"]],
        rows.map { [it["reason"], it["prompt"], it["duration"], it["feed_key"]] }
      assert_equal File.binread(source), File.binread(File.join(archive_root, rows.first["file"]))
    end
  end

  def test_length_prompt_abort_archives_rejection_with_reason_aborted
    result, _source = run_length_prompt("a\n", verdict: :too_long, duration: 700.0)

    assert_equal 1, result
    rows = YAML.load_file(File.join(archive_root, "rejected.yml"))
    assert_equal [["aborted", "length"]], rows.map { [it["reason"], it["prompt"]] }
  end

  def test_length_prompt_trim_choice_archives_nothing_yet
    result, _source = run_length_prompt("t\n", verdict: :too_long, duration: 700.0)

    assert_nil result
    refute Dir.exist?(archive_root)
  end

  def test_listening_window_interrupt_in_length_prompt_is_archived_and_reraised
    pipeline, _source = build_listening_pipeline
    original = Signal.trap("INT", "DEFAULT")
    begin
      assert_raises(Interrupt) do
        pipeline.send(:listening_window, "length") { raise Interrupt }
      end
    ensure
      Signal.trap("INT", original)
    end
    rows = YAML.load_file(File.join(archive_root, "rejected.yml"))
    assert_equal [["interrupted", "length"]], rows.map { [it["reason"], it["prompt"]] }
  end

  def test_listening_window_without_ask_trim_leaves_the_trap_alone
    pipeline, _source = build_listening_pipeline(options: {})
    marker = proc {}
    original = Signal.trap("INT", marker)
    begin
      inside = pipeline.send(:listening_window, "length") { Signal.trap("INT", marker) }
      assert_same marker, inside, "no handler is installed for unattended runs"
    ensure
      Signal.trap("INT", original)
    end
    refute Dir.exist?(archive_root)
  end

  # --- staged output lifecycle ---

  def test_setup_staging_creates_directory
    pipeline = build_pipeline
    staging = pipeline.instance_variable_get(:@staging_dir)

    pipeline.send(:setup_staging)
    assert Dir.exist?(staging)
  ensure
    FileUtils.rm_rf(staging)
  end

  def test_setup_staging_clears_prior_contents
    pipeline = build_pipeline
    staging = pipeline.instance_variable_get(:@staging_dir)
    FileUtils.mkdir_p(staging)
    File.write(File.join(staging, "leftover.mp3"), "old")

    pipeline.send(:setup_staging)
    assert Dir.exist?(staging)
    assert_empty Dir.glob(File.join(staging, "*"))
  ensure
    FileUtils.rm_rf(staging)
  end

  def test_commit_episode_moves_files_to_episodes
    pipeline = build_pipeline
    staging = pipeline.instance_variable_get(:@staging_dir)
    FileUtils.mkdir_p(staging)
    pipeline.instance_variable_set(:@base_name, "test-2026-03-10")
    pipeline.instance_variable_set(:@episode, { title: "Test", audio_url: "http://test.mp3" })
    pipeline.instance_variable_set(:@today, Date.new(2026, 3, 10))
    pipeline.instance_variable_set(:@history, EpisodeHistory.new(File.join(@tmpdir, "history.yml")))

    # Create staged files
    File.write(File.join(staging, "test-2026-03-10.mp3"), "audio")
    File.write(File.join(staging, "test-2026-03-10_transcript.md"), "text")

    pipeline.send(:commit_episode)

    assert File.exist?(File.join(@episodes_dir, "test-2026-03-10.mp3"))
    assert File.exist?(File.join(@episodes_dir, "test-2026-03-10_transcript.md"))
    assert_equal File.join(@episodes_dir, "test-2026-03-10.mp3"), pipeline.instance_variable_get(:@output_path)
  ensure
    FileUtils.rm_rf(staging)
  end

  def test_cleanup_staging_removes_directory
    pipeline = build_pipeline
    staging = pipeline.instance_variable_get(:@staging_dir)
    FileUtils.mkdir_p(staging)
    File.write(File.join(staging, "orphan.mp3"), "data")

    pipeline.send(:cleanup_staging)
    refute Dir.exist?(staging)
  end

  # --- CRPR round 1 (Phase 15): nothing-kept through the pipeline, archive read guard ---

  def test_unattended_nothing_kept_fails_the_run_and_writes_no_history
    pipeline, _source = build_listening_pipeline(options: {}, config: build_config(skip: 700.0))
    fake_assembler = Object.new
    fake_assembler.define_singleton_method(:probe_duration) { |_p| 302.0 }
    fake_assembler.define_singleton_method(:snip_segments) { |*_a| flunk "nothing to keep: ffmpeg must not run" }
    code = nil
    AudioAssembler.stub(:new, fake_assembler) do
      pipeline.stub(:validate_image_options, nil) do
        pipeline.stub(:acquire_episode, nil) do
          pipeline.stub(:setup_staging, nil) do
            capture_io { code = pipeline.run }
          end
        end
      end
    end

    assert_equal 1, code
    assert_includes @logger.errors.first, "AudioTrimmer::NothingKept"
    refute File.exist?(File.join(@tmpdir, "history.yml")), "no history row for an episode that never shipped"
  end

  def test_ask_trim_recorded_pair_leaving_nothing_is_reasked
    pipeline, _source = build_listening_pipeline
    write_recorded_trim(audio_url: LISTEN_URL, skip: 400.0, cut: nil)

    _result, seen = run_listening_trim(pipeline, ["r\n", "29\n", "\n"], duration: 302.0)

    assert_includes seen[:stderr], "leave nothing of 302.0s"
    assert_in_delta 29.0, seen[:skip], 0.001, "the recorded pair is re-asked when it leaves nothing"
    assert_nil seen[:cut]
  end

  def test_ask_trim_unreadable_record_is_a_warning_not_a_crash
    pipeline, _source = build_listening_pipeline
    FileUtils.mkdir_p(archive_root)
    File.write(File.join(archive_root, "test-2026-03-10.trim.yml"), "audio_url: !ruby/object:Date {}\nskip: 29.0\n")

    _result, seen = run_listening_trim(pipeline, ["29\n", "\n"], duration: 302.0)

    refute_includes seen[:stderr], "Recorded for this episode"
    assert_in_delta 29.0, seen[:skip], 0.001, "the prompts behave as without a record"
    assert pipeline.warnings.any? { |w| w.include?("Listening archive read failed") }, pipeline.warnings.inspect
  end

  def test_ask_trim_nothing_kept_message_names_the_snip
    snip = SnipInterval.parse("0:00-1:00")
    pipeline, _source = build_listening_pipeline(options: { ask_trim: true, snip: snip })

    _result, seen = run_listening_trim(pipeline, ["700\n", "\n"] * 3, duration: 302.0)

    assert_includes seen[:stderr], "+ snip 0-1:00 leave nothing"
  end

  # --- automatic story trim: --ask-nothing (P26-2) ---

  # A 300 s source: packaging (0-1), the tale (2-4), a request (5). The
  # pauses at both tale edges are long, so the plan cuts at the tale:
  # skip 10.0 - 0.3 = 9.7, cut point 203.0 + 0.5 = 203.5.
  STORY_LINES = [
    {index: 0, text: "Station ident", start: 0.5, end: 3.0},
    {index: 1, text: "Here comes your story", start: 4.0, end: 6.0},
    {index: 2, text: "Once upon a time", start: 10.0, end: 14.0},
    {index: 3, text: "And so it went on", start: 14.8, end: 200.0},
    {index: 4, text: "The end", start: 201.0, end: 203.0},
    {index: 5, text: "Write to us", start: 210.0, end: 215.0}
  ].freeze

  def story_marking(start_confidence: "high", end_confidence: "high")
    {first: 2, last: 4, labels: {0 => "hard", 1 => "soft", 5 => "hard"},
     start_confidence: start_confidence, end_confidence: end_confidence,
     start_note: "opens with the formula", end_note: "closes with the end", tale: true}
  end

  # Engine and agent doubles; an answer that is a Proc is called (to raise).
  def story_doubles(marking: story_marking, lines: STORY_LINES)
    calls = {lines: 0, marks: []}
    engine = Object.new
    engine.define_singleton_method(:transcribe_lines) do |_path|
      calls[:lines] += 1
      lines.respond_to?(:call) ? lines.call : {text: "", lines: lines, events: []}
    end
    agent = Object.new
    agent.define_singleton_method(:mark) do |**kw|
      calls[:marks] << kw
      marking.respond_to?(:call) ? marking.call : marking
    end
    [engine, agent, calls]
  end

  # Runs trim_source_audio with the story doubles, scripted stdin (an
  # empty script flunks on any read), a stubbed preview and a trimmer and
  # assembler that record what they saw.
  def run_story_trim(pipeline, inputs: [], marking: story_marking, lines: STORY_LINES, duration: 300.0)
    engine, agent, calls = story_doubles(marking: marking, lines: lines)
    queue = inputs.dup
    fake_gets = -> {
      flunk "no prompt may be read" if queue.empty?
      v = queue.shift
      v.respond_to?(:call) ? v.call : v
    }
    seen = {calls: calls, previews: [], seeks: [], fades: []}
    fake_assembler = Object.new
    fake_assembler.define_singleton_method(:probe_duration) { |_p| duration.respond_to?(:call) ? duration.call : duration }
    fake_assembler.define_singleton_method(:fade_edges) do |path, out, fade_in:, fade_out:|
      seen[:fades] << {path: path, fade_in: fade_in, fade_out: fade_out}
      out
    end
    fake_trimmer = Object.new
    fake_trimmer.define_singleton_method(:apply_trim) do |path, skip:, cut:, snip:|
      seen[:skip] = skip
      seen[:cut] = cut
      seen[:snip] = snip
      path
    end
    fake_trimmer.define_singleton_method(:temp_files) { [] }
    pipeline.define_singleton_method(:story_engine) { engine }
    pipeline.define_singleton_method(:story_agent) { agent }
    pipeline.define_singleton_method(:start_preview) { |path| seen[:previews] << path }
    pipeline.define_singleton_method(:preview_seek) { |secs| seen[:seeks] << secs }
    result = nil
    AudioAssembler.stub(:new, fake_assembler) do
      AudioTrimmer.stub(:new, fake_trimmer) do
        $stdin.stub(:gets, fake_gets) do
          _, seen[:stderr] = capture_io { result = pipeline.send(:trim_source_audio) }
        end
      end
    end
    [result, seen]
  end

  def story_record = YAML.load_file(File.join(archive_root, "test-2026-03-10.trim.yml"))

  def test_trim_source_audio_ask_nothing_high_rating_cuts_at_the_plan_without_a_prompt
    pipeline, _source = build_listening_pipeline(options: {ask_nothing: true})

    result, seen = run_story_trim(pipeline)

    refute_equal :excluded, result
    assert_in_delta 9.7, seen[:skip]
    assert_in_delta 203.5, seen[:cut]
    assert seen[:cut].absolute?, "the plan's cut is an absolute point"
    assert_empty seen[:previews], "no preview player under --ask-nothing"
    assert_empty pipeline.warnings
    assert_equal 1, seen[:calls][:lines], "one pre-pass transcription"
    assert_equal 2, seen[:calls][:marks].length, "two markings"
    mark = seen[:calls][:marks].first
    assert_equal "Zlata ribica", mark[:title]
    assert_equal [], mark[:examples]
    assert_nil mark[:anchors]
    assert_equal 300.0, mark[:duration]
  end

  def test_trim_source_audio_ask_nothing_archives_an_auto_record
    pipeline, source = build_listening_pipeline(options: {ask_nothing: true})

    run_story_trim(pipeline)

    assert_equal File.binread(source), File.binread(File.join(archive_root, "test-2026-03-10.source.mp3"))
    data = story_record
    assert_equal "auto", data["method"]
    assert_equal 85, data["rating"]
    assert_equal 9.7, data["skip"]
    assert_equal 203.5, data["cut"]
    assert_equal true, data["cut_absolute"]
    assert_equal 203.5, data["cut_point"]
    assert_equal [[9.7, 203.5]], data["kept_segments"]
    assert_equal 193.8, data["final_duration"]
    assert_equal({"skip" => 9.7, "cut_point" => 203.5}, data["plan"])
    assert_equal({"start" => true, "end" => true}, data["markings_agree"])
    start = data["edges"]["start"]
    assert_equal "Once upon a time", start["tale_line"]
    assert_equal "high", start["confidence"]
    assert_equal "opens with the formula", start["note"]
    assert_equal 0, start["moved"]
    assert_equal false, start["fade"]
    assert_equal 4.0, start["pause"]
    assert_equal 85, start["rating"]
    assert_equal "The end", data["edges"]["end"]["tale_line"]
    assert_equal "closes with the end", data["edges"]["end"]["note"]
  end

  def test_archive_kept_pair_writes_the_feed_url_only_when_the_episode_carries_it
    pipeline, _source = build_listening_pipeline(options: {ask_nothing: true})
    pipeline.instance_variable_get(:@episode)[:feed_url] = "https://ex.com/feed.xml"
    run_story_trim(pipeline)
    assert_equal "https://ex.com/feed.xml", story_record["feed_url"]

    FileUtils.rm_rf(archive_root)
    pipeline, _source = build_listening_pipeline(options: {ask_nothing: true})
    run_story_trim(pipeline)
    refute story_record.key?("feed_url"), "no feed_url key for a file or video source"
  end

  # --- feed history, anchors and config in the automatic trim (P26-4) ---

  # A human-checked archive record of the LISTEN_URL feed: kept start 9.7,
  # tail 96.5 (the plan's own cut over STORY_LINES at 300 s).
  def write_feed_record(basename, method: "reviewed", start: 9.7, tail: 96.5, url: "https://cdn.ex.com/show/old.mp3")
    FileUtils.mkdir_p(archive_root)
    File.write(File.join(archive_root, "#{basename}.trim.yml"), {
      "audio_url" => url, "title" => "Old #{basename}", "feed_key" => EpisodeSource.feed_key(url),
      "source_duration" => 300.0, "kept_segments" => [[start, 300.0 - tail]], "method" => method,
      "edges" => {"start" => {"tale_line" => "Once upon a time"}, "end" => {"tale_line" => "The end"}}
    }.to_yaml)
  end

  def test_plan_story_trim_passes_feed_examples_and_anchors_to_both_markings
    write_feed_record("old-2026-01-01")
    config = build_config(rss_feeds: [{url: "https://ex.com/feed.xml", starts_after: "here comes your story"}])
    pipeline, _source = build_listening_pipeline(options: {ask_nothing: true}, config: config)

    _result, seen = run_story_trim(pipeline)

    marks = seen[:calls][:marks]
    assert_equal 2, marks.length
    marks.each do |mark|
      assert_equal 1, mark[:examples].length
      assert_includes mark[:examples].first, %(Old old-2026-01-01 (reviewed): the tale starts at "Once upon a time")
      assert_equal({starts_after: "here comes your story"}, mark[:anchors])
    end
  end

  # P35-3: the Scribe prepass gets the key terms of the episode's title and
  # description, as the engines EngineManager builds do.
  def test_story_engine_is_given_key_terms_from_the_episode
    saved = ENV["ELEVENLABS_API_KEY"]
    ENV["ELEVENLABS_API_KEY"] = "test-key"
    pipeline = build_pipeline
    pipeline.instance_variable_set(:@episode,
      {title: "Mačka Tilka", description: "Pravljico je zapisal Branko Vidmar."})

    engine = pipeline.send(:story_engine)

    assert_instance_of Transcription::ElevenlabsEngine, engine
    assert_equal ["Mačka Tilka", "Branko Vidmar"], engine.instance_variable_get(:@key_terms)
    assert_includes @logger.messages, "Key terms (2): Mačka Tilka, Branko Vidmar" # P36-5
  ensure
    saved ? ENV["ELEVENLABS_API_KEY"] = saved : ENV.delete("ELEVENLABS_API_KEY")
  end

  # P37-9: the key-terms line prints once a run: after the prepass logged
  # it, the transcription step's EngineManager is asked not to repeat it.
  def test_transcribe_audio_after_the_prepass_does_not_log_key_terms_again
    saved = ENV["ELEVENLABS_API_KEY"]
    ENV["ELEVENLABS_API_KEY"] = "test-key"
    pipeline = build_pipeline
    pipeline.instance_variable_set(:@episode, {title: "Mačka Tilka", description: "Zapisal Branko Vidmar."})
    fake_manager = Object.new
    fake_manager.define_singleton_method(:transcribe) do |*, **|
      {all: {}, errors: {}, reconciled: "text", primary: {text: "raw"}}
    end
    pipeline.instance_variable_get(:@config).define_singleton_method(:transcription_engines) { %w[elab groq] }
    passed = []
    capture = ->(**kw) { passed << kw; fake_manager }

    Transcription::EngineManager.stub(:new, capture) { pipeline.send(:transcribe_audio, "/fake/a.mp3") }
    pipeline.send(:story_engine)
    Transcription::EngineManager.stub(:new, capture) { pipeline.send(:transcribe_audio, "/fake/a.mp3") }
    pipeline.send(:forget_abandoned_pick)
    Transcription::EngineManager.stub(:new, capture) { pipeline.send(:transcribe_audio, "/fake/a.mp3") }

    assert_equal [true, false, true], passed.map { it.fetch(:log_key_terms, true) }, "a new pick logs its own terms"
  ensure
    saved ? ENV["ELEVENLABS_API_KEY"] = saved : ENV.delete("ELEVENLABS_API_KEY")
  end

  def test_plan_story_trim_leaves_this_episode_own_record_out
    write_feed_record("old-2026-01-01", url: LISTEN_URL)
    pipeline, _source = build_listening_pipeline(options: {ask_nothing: true})

    _result, seen = run_story_trim(pipeline)

    assert_equal [], seen[:calls][:marks].first[:examples], "a re-run is not its own example"
  end

  def test_plan_story_trim_anchors_match_the_episode_feed_url
    feeds = [{url: "https://ex.com/a.xml", ends_with: "nope"}, {url: "https://ex.com/b.xml", ends_with: "the end"}]
    pipeline, _source = build_listening_pipeline(options: {ask_nothing: true}, config: build_config(rss_feeds: feeds))
    pipeline.instance_variable_get(:@episode)[:feed_url] = "https://ex.com/b.xml"

    _result, seen = run_story_trim(pipeline)

    assert_equal({ends_with: "the end"}, seen[:calls][:marks].first[:anchors])
  end

  def test_plan_story_trim_uses_the_show_min_pause
    # The 4.0 s pause before the tale is under a 5 s min_pause; line 1 is
    # soft but line 0 is hard, so the start stays at the tale with a fade.
    pipeline, _source = build_listening_pipeline(options: {ask_nothing: true}, config: build_config(min_pause_setting: 5.0))

    run_story_trim(pipeline)

    assert_equal true, story_record["edges"]["start"]["fade"]
  end

  def test_plan_story_trim_feed_range_and_anchor_rate_and_show_in_the_review
    5.times { write_feed_record("old-2026-01-0#{it + 1}") }
    write_feed_record("old-2026-01-06", method: "auto", start: 90.0) # no reference
    config = build_config(rss_feeds: [{url: "https://ex.com/feed.xml", starts_after: "here comes your story"}])
    pipeline, _source = build_listening_pipeline(options: {ask_review: 80}, config: config)

    _result, seen = run_story_trim(pipeline, inputs: ["\n"], marking: low_marking)

    # end: low 30 + agree 10 + in range 5 = 45; start 75 + 10 + 5 + 10, capped at 95 (it cuts).
    assert_includes seen[:stderr], "Automatic trim rated 45 (under --ask-review 80): " \
      "start 95 (in feed range, anchor ok), end 45 (in feed range)"
    assert_equal 45, story_record["rating"]
  end

  def test_plan_story_trim_out_of_range_and_missed_anchor_lower_the_rating
    5.times { write_feed_record("old-2026-01-0#{it + 1}", start: 40.0) }
    config = build_config(rss_feeds: [{url: "https://ex.com/feed.xml", starts_after: "nothing like this"}])
    pipeline, _source = build_listening_pipeline(options: {ask_nothing: true}, config: config)

    run_story_trim(pipeline)

    # start: 85 - 20 (out of range) - 25 (anchor missed) = 40; end 85 + 5.
    assert_equal 40, story_record["edges"]["start"]["rating"]
    assert_equal 40, story_record["rating"]
  end

  def test_plan_story_trim_unreadable_feed_history_is_logged_not_counted
    pipeline, _source = build_listening_pipeline(options: {ask_nothing: true})

    result = seen = nil
    TrimFeedProfile.stub(:new, ->(**) { raise Errno::EACCES, "archive" }) do
      result, seen = run_story_trim(pipeline)
    end

    refute_equal :excluded, result
    assert_in_delta 9.7, seen[:skip]
    assert_equal [], seen[:calls][:marks].first[:examples]
    assert_empty pipeline.warnings
    assert @logger.messages.any? { it.include?("Feed trim history unreadable") }, @logger.messages.inspect
    assert_equal 85, story_record["rating"]
  end

  def test_trim_source_audio_ask_nothing_low_rating_still_cuts_with_one_counted_warning
    pipeline, _source = build_listening_pipeline(options: {ask_nothing: true})

    _result, seen = run_story_trim(pipeline, marking: story_marking(end_confidence: "low"))

    assert_in_delta 9.7, seen[:skip]
    assert_in_delta 203.5, seen[:cut]
    assert_equal 1, pipeline.warnings.length, pipeline.warnings.inspect
    warning = pipeline.warnings.first
    assert_includes warning, "40"
    assert_includes warning, "opens with the formula"
    assert_includes warning, "closes with the end"
    assert_equal "auto", story_record["method"]
  end

  # P28-6: the words of the story pre-pass give the Scribe transcript of
  # the kept part; the transcription step does not request it again.
  def story_words
    STORY_LINES.flat_map do |line|
      [{"text" => line[:text], "start" => line[:start], "end" => line[:end], "type" => "word"},
        {"text" => " ", "start" => line[:end], "end" => line[:end], "type" => "spacing"}]
    end
  end

  def manager_kwargs_after_story_trim(pipeline, **run)
    run_story_trim(pipeline, **run)
    passed = nil
    fake_manager = Object.new
    fake_manager.define_singleton_method(:transcribe) do |*, **|
      {all: {}, errors: {}, reconciled: "text", primary: {text: "raw"}}
    end
    pipeline.instance_variable_get(:@config).define_singleton_method(:transcription_engines) { %w[elab groq] }
    Transcription::EngineManager.stub(:new, ->(**kw) { passed = kw; fake_manager }) do
      pipeline.send(:transcribe_audio, "/fake/trimmed.mp3")
    end
    passed
  end

  def test_transcribe_audio_after_a_story_trim_reuses_the_pre_pass_words_for_scribe
    pipeline, _source = build_listening_pipeline(options: {ask_nothing: true})
    words = story_words

    passed = manager_kwargs_after_story_trim(pipeline,
      lines: -> { {text: "", lines: STORY_LINES, events: [], words: words} })

    reused = passed[:precomputed].fetch("elab")
    kept = STORY_LINES.select { it[:start] >= 9.7 && it[:end] <= 203.5 }
    assert_equal kept.map { it[:text] }.join(" "), reused[:text]
    assert_in_delta kept.first[:start] - 9.7, reused[:segments].first[:start]
    assert_operator reused[:segments].last[:end], :<=, 203.5 - 9.7 + 0.001
  end

  def test_transcribe_audio_after_a_story_trim_without_words_requests_scribe_as_before
    pipeline, _source = build_listening_pipeline(options: {ask_nothing: true})

    passed = manager_kwargs_after_story_trim(pipeline)

    refute passed.key?(:precomputed), passed.inspect
  end

  # --ask-trim has no pre-pass: nothing is transcribed before the cut and
  # the transcription step asks every engine as before.
  def test_ask_trim_runs_no_pre_pass_and_hands_the_manager_nothing_precomputed
    pipeline, _source = build_listening_pipeline
    pipeline.define_singleton_method(:story_engine) { flunk "--ask-trim never transcribes before the cut" }
    pipeline.define_singleton_method(:story_agent) { flunk "--ask-trim never marks the story" }
    run_listening_trim(pipeline, ["10", "1:00"])
    passed = nil
    fake_manager = Object.new
    fake_manager.define_singleton_method(:transcribe) do |*, **|
      {all: {}, errors: {}, reconciled: "text", primary: {text: "raw"}}
    end
    pipeline.instance_variable_get(:@config).define_singleton_method(:transcription_engines) { %w[elab groq] }

    Transcription::EngineManager.stub(:new, ->(**kw) { passed = kw; fake_manager }) do
      pipeline.send(:transcribe_audio, "/fake/trimmed.mp3")
    end

    refute passed.key?(:precomputed), passed.inspect
    assert_nil pipeline.instance_variable_get(:@story)
  end

  # A 420 s source whose marking keeps one 5 s line: the plan keeps
  # 99.7-105.5, 5.8 s, under 20 % of the source.
  SHORT_STORY_LINES = [
    {index: 0, text: "Station ident", start: 0.5, end: 3.0},
    {index: 1, text: "A short line", start: 100.0, end: 105.0},
    {index: 2, text: "Write to us", start: 400.0, end: 405.0}
  ].freeze

  def short_story_marking
    story_marking.merge(first: 1, last: 1, labels: {0 => "hard", 2 => "hard"})
  end

  # P28-1: a source that fails the screening ends the run with an error in
  # either mode — no cut, no prompt, no preview, nothing archived.
  def assert_story_rejected(pipeline, reason, **run)
    err = assert_raises(StoryScreen::Rejected) { run_story_trim(pipeline, **run) }

    assert_match reason, err.message
    assert_empty pipeline.warnings
    refute Dir.exist?(archive_root), "nothing archived"
    err
  end

  def test_trim_source_audio_ask_nothing_snippet_of_the_source_is_rejected
    pipeline, _source = build_listening_pipeline(options: {ask_nothing: true}, config: build_config(skip: 38.0))

    assert_story_rejected(pipeline, /only 0:13 of the 7:00 source was transcribed as speech/,
      marking: short_story_marking, lines: SHORT_STORY_LINES, duration: 420.0)
  end

  def test_trim_source_audio_ask_review_snippet_of_the_source_is_rejected_without_a_prompt
    pipeline, _source = build_listening_pipeline(options: {ask_review: 100})

    assert_story_rejected(pipeline, /transcribed as speech/,
      marking: short_story_marking, lines: SHORT_STORY_LINES, duration: 420.0)
  end

  def test_trim_source_audio_ask_nothing_extract_under_the_show_min_length_is_rejected
    config = build_config_with_length(min: 300, max: 600)
    pipeline, _source = build_listening_pipeline(options: {ask_nothing: true}, config: config)

    assert_story_rejected(pipeline, /the extracted part is 3:14, under the show's minimum length 5:00/, duration: 300.0)
  end

  def test_trim_source_audio_ask_nothing_tale_false_is_rejected_as_not_a_story
    pipeline, _source = build_listening_pipeline(options: {ask_nothing: true})

    assert_story_rejected(pipeline, /\Anot a story \(opens with the formula\)\z/,
      marking: story_marking.merge(tale: false))
  end

  def test_trim_source_audio_ask_review_another_language_is_rejected_without_a_prompt
    pipeline, _source = build_listening_pipeline(options: {ask_review: 100})

    assert_story_rejected(pipeline, /\Anot in .+ \(the tale's lines are in another language\)\z/,
      marking: story_marking.merge(in_language: false))
  end

  # Runs the whole pipeline up to the trim: every candidate in +episodes+
  # is "acquired" in turn, marked with the next entry of +markings+ (one
  # per candidate), and the run stops after the trim step.
  def run_screened(pipeline, episodes:, markings:, lines: STORY_LINES)
    queue = episodes.dup
    per_source = markings.flat_map { [it] * PodgenCLI::LanguagePipeline::STORY_MARKINGS }
    engine, agent, = story_doubles(marking: -> { per_source.shift }, lines: lines)
    seen = {excluded: [], trims: 0, acquired: []}
    source = Object.new
    source.define_singleton_method(:exclude_url!) { |url| seen[:excluded] << url }
    pipeline.instance_variable_set(:@episode_source, source)
    pipeline.define_singleton_method(:story_engine) { engine }
    pipeline.define_singleton_method(:story_agent) { agent }
    pipeline.define_singleton_method(:acquire_episode) do
      return 1 if queue.empty?
      @episode = queue.shift
      seen[:acquired] << @episode[:title]
      @episode.delete(:acquire_code)
    end
    pipeline.define_singleton_method(:discover_transcript) { throw :trimmed }
    fake_assembler = Object.new
    fake_assembler.define_singleton_method(:probe_duration) { |_p| 300.0 }
    fake_assembler.define_singleton_method(:fade_edges) { |_path, out, **| out }
    fake_trimmer = Object.new
    fake_trimmer.define_singleton_method(:apply_trim) do |path, **|
      seen[:trims] += 1
      path
    end
    fake_trimmer.define_singleton_method(:temp_files) { [] }
    AudioAssembler.stub(:new, fake_assembler) do
      AudioTrimmer.stub(:new, fake_trimmer) do
        pipeline.stub(:validate_image_options, nil) do
          pipeline.stub(:setup_staging, nil) do
            _, seen[:stderr] = capture_io { seen[:code] = catch(:trimmed) { pipeline.run } }
          end
        end
      end
    end
    seen
  end

  def candidate(n) = {title: "Tale #{n}", audio_url: "https://feed.example/tale-#{n}.mp3"}

  NOT_A_TALE = {tale: false, in_language: false}.freeze

  # P28-5: an RSS pick that fails the screening is excluded and the next
  # candidate is drawn, as for a skipped duplicate.
  def test_run_screening_rejection_of_an_rss_pick_excludes_it_and_draws_the_next
    pipeline, _source = build_listening_pipeline(options: {ask_nothing: true, verbosity: :normal})

    seen = run_screened(pipeline, episodes: [candidate(1), candidate(2)],
      markings: [story_marking.merge(NOT_A_TALE), story_marking])

    assert_nil seen[:code], "the run went on past the trim"
    assert_equal ["Tale 1", "Tale 2"], seen[:acquired]
    assert_equal ["https://feed.example/tale-1.mp3"], seen[:excluded]
    assert_equal 1, seen[:trims]
    assert_empty @logger.errors
    assert_equal 1, pipeline.warnings.length, pipeline.warnings.inspect
    assert_includes pipeline.warnings.first, "Source rejected by screening — \"Tale 1\""
    assert_includes pipeline.warnings.first, "not a story (opens with the formula); not in "
    assert_equal "auto", story_record["method"]
  end

  def test_run_screening_rejection_of_every_pick_stops_at_the_pick_limit_with_an_error
    pipeline, _source = build_listening_pipeline(options: {ask_nothing: true, verbosity: :normal})
    limit = PodgenCLI::LanguagePipeline::MAX_GONE_PICKS

    seen = run_screened(pipeline, episodes: (1..limit + 2).map { candidate(it) },
      markings: [story_marking.merge(NOT_A_TALE)] * (limit + 2))

    assert_equal 1, seen[:code]
    assert_equal limit, seen[:acquired].length
    assert_equal limit, seen[:excluded].length
    assert_equal 0, seen[:trims]
    assert_equal 1, @logger.errors.length, @logger.errors.inspect
    assert_includes @logger.errors.first, "Source rejected by screening — \"Tale #{limit}\""
    assert_includes seen[:stderr], "  - not a story"
    refute Dir.exist?(archive_root), "nothing archived"
  end

  # P28-7: re-post detection by the narrated text.
  def tale_text(seed) = (1..30).map { |i| "#{seed}a#{i} #{seed}b#{i} #{seed}c#{i} #{seed}d#{i} #{seed}e#{i} river." }.join(" ")

  # STORY_LINES with the tale's middle line carrying +seed+'s text.
  def tale_lines(seed) = STORY_LINES.map { (it[:index] == 3) ? it.merge(text: tale_text(seed)) : it }

  def publish_transcript(basename, body)
    File.write(File.join(@episodes_dir, "#{basename}_transcript.md"), "# Old title\n\n## Transcript\n\n#{body}\n")
  end

  def test_run_tale_already_published_is_excluded_before_the_cut_and_the_next_is_drawn
    publish_transcript("test-2026-01-01", "Once upon a time #{tale_text("red")} The end")
    pipeline, _source = build_listening_pipeline(options: {ask_nothing: true, verbosity: :normal})
    sources = [tale_lines("red"), tale_lines("blue")]

    seen = run_screened(pipeline, episodes: [candidate(1), candidate(2)], markings: [story_marking, story_marking],
      lines: -> { {text: "", lines: sources.shift, events: []} })

    assert_nil seen[:code], "the run went on past the trim"
    assert_equal ["https://feed.example/tale-1.mp3"], seen[:excluded]
    assert_equal 1, seen[:trims], "the re-post is never cut"
    assert_equal 1, pipeline.warnings.length, pipeline.warnings.inspect
    assert_includes pipeline.warnings.first, "\"Tale 1\""
    assert_includes pipeline.warnings.first, "already published as test-2026-01-01 (100 % of the text is the same"
  end

  def test_run_force_does_not_check_for_a_repost
    publish_transcript("test-2026-01-01", "Once upon a time #{tale_text("red")} The end")
    pipeline, _source = build_listening_pipeline(options: {ask_nothing: true, force: true, verbosity: :normal})

    seen = run_screened(pipeline, episodes: [candidate(1)], markings: [story_marking], lines: tale_lines("red"))

    assert_nil seen[:code]
    assert_empty seen[:excluded]
    assert_equal 1, seen[:trims]
  end

  # Whatever the trim path (here a flag-less run with no pre-pass), the
  # final transcript is checked before anything is built from it.
  def run_transcribed(pipeline, episodes:, transcripts:, trim: nil, at_transcribe: nil)
    queue = episodes.dup
    texts = transcripts.dup
    seen = {excluded: [], acquired: [], built: 0}
    source = Object.new
    source.define_singleton_method(:exclude_url!) { |url| seen[:excluded] << url }
    pipeline.instance_variable_set(:@episode_source, source)
    pipeline.define_singleton_method(:acquire_episode) do
      return 1 if queue.empty?
      @episode = queue.shift
      seen[:acquired] << @episode[:title]
      @episode.delete(:acquire_code)
    end
    pipeline.define_singleton_method(:trim_source_audio) { (trim && instance_exec(&trim) == :excluded) ? :excluded : nil }
    pipeline.define_singleton_method(:discover_transcript) { nil }
    pipeline.define_singleton_method(:transcribe) do
      instance_exec(&at_transcribe) if at_transcribe
      @reconciled_text = texts.shift
      @transcription_result = {text: @reconciled_text}
    end
    pipeline.define_singleton_method(:clean_or_generate_description) do |*|
      seen[:built] += 1
      throw :transcribed
    end
    pipeline.stub(:validate_image_options, nil) do
      pipeline.stub(:setup_staging, nil) do
        _, seen[:stderr] = capture_io { seen[:code] = catch(:transcribed) { pipeline.run } }
      end
    end
    seen
  end

  def test_run_final_transcript_already_published_is_excluded_and_the_next_is_drawn
    publish_transcript("test-2026-01-01", tale_text("red"))
    pipeline = build_pipeline(options: {verbosity: :normal})

    seen = run_transcribed(pipeline, episodes: [candidate(1), candidate(2)],
      transcripts: ["Hello. #{tale_text("red")} Bye.", tale_text("blue")])

    assert_nil seen[:code]
    assert_equal ["Tale 1", "Tale 2"], seen[:acquired]
    assert_equal ["https://feed.example/tale-1.mp3"], seen[:excluded]
    assert_equal 1, seen[:built], "only the new tale is built"
    assert_includes pipeline.warnings.first, "already published as test-2026-01-01"
  end

  # A redraw starts the next pick clean: no reference text, trim record or
  # prompt state of the abandoned pick, and its cut file is still deleted.
  def test_run_redraw_carries_nothing_of_the_abandoned_pick_into_the_next
    publish_transcript("test-2026-01-01", tale_text("red"))
    pipeline = build_pipeline(options: {verbosity: :normal})
    cut_file = File.join(@tmpdir, "podgen_trimmed_first.mp3")
    File.write(cut_file, "x")
    first = true
    trim = lambda do
      if first
        @youtube_captions = "show notes of the first pick"
        @trim_method = "auto"
        @listening_prompt = "review"
        @trim_reject_reason = "listened"
        @trimmer = Struct.new(:temp_files).new([cut_file])
      else
        @trimmer = Struct.new(:temp_files).new([])
      end
      first = false
    end
    carried = []
    pipeline.define_singleton_method(:transcribe_audio) { |*| nil }

    seen = run_transcribed(pipeline, episodes: [candidate(1), candidate(2)],
      transcripts: [tale_text("red"), tale_text("blue")], trim: trim,
      at_transcribe: -> { carried << [@youtube_captions, @trim_method, @listening_prompt, @trim_reject_reason] })
    pipeline.send(:cleanup_temp_files)

    assert_equal ["Tale 1", "Tale 2"], seen[:acquired]
    assert_equal [nil, nil, nil, nil], carried.last
    refute_path_exists cut_file, "the abandoned pick's cut file is cleaned up with the run"
  end

  # P29-5: `x` at a prompt excludes the candidate and the run offers the
  # next one, as the unattended rejections do.
  def test_run_x_at_the_trim_prompt_picks_the_next_candidate_in_the_same_run
    pipeline = build_pipeline(options: {verbosity: :normal, ask_trim: true})
    answers = [:excluded, nil]

    seen = run_transcribed(pipeline, episodes: [candidate(1), candidate(2)],
      transcripts: [tale_text("blue")], trim: -> { answers.shift })

    assert_nil seen[:code]
    assert_equal ["Tale 1", "Tale 2"], seen[:acquired]
    assert_equal 1, seen[:built]
    assert_includes @logger.messages, "Picking the next candidate"
    assert_empty pipeline.warnings, "the owner's own exclusion is no warning"
  end

  def test_run_x_at_the_length_prompt_picks_the_next_candidate_in_the_same_run
    pipeline = build_pipeline(options: {verbosity: :normal, ask_trim: true})

    seen = run_transcribed(pipeline, episodes: [candidate(1).merge(acquire_code: :excluded), candidate(2)],
      transcripts: [tale_text("blue")])

    assert_nil seen[:code]
    assert_equal ["Tale 1", "Tale 2"], seen[:acquired]
    assert_equal 1, seen[:built]
  end

  def test_run_three_exclusions_end_the_run_with_exit_0
    pipeline = build_pipeline(options: {verbosity: :normal, ask_trim: true})

    seen = run_transcribed(pipeline, episodes: (1..4).map { candidate(it) }, transcripts: [], trim: -> { :excluded })

    assert_equal 0, seen[:code]
    assert_equal ["Tale 1", "Tale 2", "Tale 3"], seen[:acquired]
    assert_equal 0, seen[:built]
  end

  def test_run_x_on_a_named_file_ends_the_run_with_exit_0
    pipeline = build_pipeline(options: {verbosity: :normal, ask_trim: true, file: "tale.mp3"})

    seen = run_transcribed(pipeline, episodes: [candidate(1), candidate(2)], transcripts: [], trim: -> { :excluded })

    assert_equal 0, seen[:code]
    assert_equal ["Tale 1"], seen[:acquired]
  end

  def test_run_final_transcript_of_a_named_file_already_published_is_an_error
    publish_transcript("test-2026-01-01", tale_text("red"))
    pipeline = build_pipeline(options: {verbosity: :normal, file: "tale.mp3"})

    seen = run_transcribed(pipeline, episodes: [candidate(1), candidate(2)],
      transcripts: [tale_text("red"), tale_text("blue")])

    assert_equal 1, seen[:code]
    assert_equal ["Tale 1"], seen[:acquired]
    assert_empty seen[:excluded]
    assert_equal 0, seen[:built]
    assert_includes @logger.errors.first, "already published as test-2026-01-01"
    assert_includes seen[:stderr], "--force to process it anyway"
  end

  # A named file has no next candidate: one error, exit 1, nothing
  # excluded or recorded.
  def test_run_screening_rejection_of_a_named_file_is_one_error_exit_1_and_nothing_recorded
    pipeline, _source = build_listening_pipeline(options: {ask_nothing: true, verbosity: :normal, file: "tale.mp3"},
      config: build_config(skip: 38.0))

    seen = run_screened(pipeline, episodes: [candidate(1), candidate(2)],
      markings: [story_marking.merge(NOT_A_TALE), story_marking])

    assert_equal 1, seen[:code]
    assert_equal ["Tale 1"], seen[:acquired]
    assert_empty seen[:excluded]
    assert_equal 0, seen[:trims]
    assert_equal 1, @logger.errors.length, @logger.errors.inspect
    assert_includes @logger.errors.first, "Source rejected by screening"
    assert_includes @logger.errors.first, "not a story (opens with the formula); not in "
    assert_includes seen[:stderr], "Source rejected by screening"
    assert_includes seen[:stderr], "  - not a story"
    assert_empty pipeline.warnings
    refute Dir.exist?(archive_root), "nothing archived"
  end

  def test_trim_source_audio_ask_nothing_no_transcribed_lines_is_rejected
    pipeline, _source = build_listening_pipeline(options: {ask_nothing: true}, config: build_config(skip: 38.0))

    err = assert_raises(StoryScreen::Rejected) { run_story_trim(pipeline, lines: []) }

    assert_match(/only 0:00 of the 5:00 source was transcribed as speech/, err.message)
  end

  def test_trim_source_audio_ask_nothing_marker_failure_uses_the_configured_trim_with_a_warning
    [
      -> { raise StoryBoundaryAgent::MalformedAnswerError, "not a JSON object" },
      -> { raise StoryBoundaryAgent::RefusalError, "the model refused" }
    ].each do |failure|
      FileUtils.rm_rf(archive_root)
      pipeline, _source = build_listening_pipeline(options: {ask_nothing: true},
        config: build_config(skip: 38.0, cut: TimeValue.new(12.0)))

      _result, seen = run_story_trim(pipeline, marking: failure)

      assert_equal 38.0, seen[:skip]
      assert_equal 12.0, seen[:cut]
      assert_equal 1, pipeline.warnings.length, pipeline.warnings.inspect
      assert_match(/StoryBoundaryAgent::(MalformedAnswer|Refusal)Error/, pipeline.warnings.first)
      assert_includes pipeline.warnings.first, "configured skip/cut"
      refute Dir.exist?(archive_root), "a fallback archives nothing, like a flag-less run"
    end
  end

  def test_trim_source_audio_ask_nothing_engine_failure_falls_back
    pipeline, _source = build_listening_pipeline(options: {ask_nothing: true}, config: build_config(skip: 38.0))

    _result, seen = run_story_trim(pipeline, lines: -> { raise "Scribe unavailable" })

    assert_equal 38.0, seen[:skip]
    assert_nil seen[:cut]
    assert_equal 1, pipeline.warnings.length, pipeline.warnings.inspect
    assert_empty seen[:calls][:marks]
  end

  def test_trim_source_audio_ask_nothing_probe_failure_uses_the_configured_trim_with_a_warning
    pipeline, _source = build_listening_pipeline(options: {ask_nothing: true}, config: build_config(skip: 38.0))

    _result, seen = run_story_trim(pipeline, duration: -> { raise "ffprobe failed: no duration" })

    assert_equal 38.0, seen[:skip]
    assert_nil seen[:cut]
    assert_equal 1, pipeline.warnings.length, pipeline.warnings.inspect
    assert_includes pipeline.warnings.first, "ffprobe failed"
    assert_includes pipeline.warnings.first, "configured skip/cut"
    assert_equal 0, seen[:calls][:lines], "no pre-pass without a duration"
  end

  def test_trim_source_audio_ask_nothing_fade_edge_gets_a_short_fade
    # Line 2 starts 0.2 s after line 1, which is hard: no pause in reach,
    # the start edge stays at the tale with fade: true.
    lines = STORY_LINES.map(&:dup)
    lines[2] = lines[2].merge(start: 6.2)
    marking = story_marking.merge(labels: {0 => "hard", 1 => "hard", 5 => "hard"})
    pipeline, source = build_listening_pipeline(options: {ask_nothing: true})

    _result, seen = run_story_trim(pipeline, marking: marking, lines: lines)

    assert_equal [{path: source, fade_in: true, fade_out: false}], seen[:fades]
    faded = pipeline.instance_variable_get(:@source_audio_path)
    refute_equal source, faded, "the pipeline continues with the faded file"
    assert_includes pipeline.instance_variable_get(:@temp_files), faded
    assert_equal true, story_record["edges"]["start"]["fade"]
  end

  def test_trim_source_audio_ask_trim_record_gains_method_manual
    pipeline, _source = build_listening_pipeline

    run_listening_trim(pipeline, ["0:49\n", "4:07\n"])

    data = story_record
    assert_equal "manual", data["method"]
    assert_nil data["plan"]
    assert_nil data["rating"]
  end

  def test_recorded_trim_reads_an_auto_record_like_a_manual_one
    pipeline, _source = build_listening_pipeline(options: {ask_nothing: true})
    run_story_trim(pipeline)
    manual, = build_listening_pipeline

    skip, cut = manual.send(:recorded_trim)

    assert_in_delta 9.7, skip
    assert_in_delta 203.5, cut
    assert cut.absolute?
  end

  def test_acquire_rss_dry_run_asks_the_source_not_to_persist_skips
    assert_equal false, capture_fetch_next_kwargs(build_pipeline(options: {dry_run: true}))[:persist]
    assert_equal true, capture_fetch_next_kwargs(build_pipeline)[:persist]
  end

  def test_acquire_rss_ask_nothing_passes_no_duplicate_prompt
    pipeline = build_pipeline(options: {ask_nothing: true})
    assert_nil capture_fetch_next_kwargs(pipeline)[:duplicate_prompt]
  end

  def test_enforce_length_ask_nothing_skips_the_candidate_without_a_prompt
    pipeline = build_pipeline(options: {ask_nothing: true}, config: build_config_with_length(min: 120, max: 570))
    pipeline.instance_variable_set(:@episode, {title: "Long", audio_url: "https://ex.com/long.mp3"})
    pipeline.instance_variable_set(:@source_audio_path, "/fake/long.mp3")

    $stdin.stub(:gets, -> { flunk "no length prompt under --ask-nothing" }) do
      AudioAssembler.stub(:probe_duration, 700.0) do
        assert_raises(PodgenCLI::LanguagePipeline::LengthOutOfRange) do
          capture_io { pipeline.send(:enforce_length_post_download) }
        end
      end
    end
  end

  # --- automatic story trim: --ask-review N (P26-3) ---

  # end_confidence low: start 100, end 40, cut 40.
  def low_marking = story_marking(end_confidence: "low")

  def test_trim_source_audio_ask_review_rating_at_or_over_n_behaves_as_ask_nothing
    pipeline, _source = build_listening_pipeline(options: {ask_review: 80})

    _result, seen = run_story_trim(pipeline)

    assert_in_delta 9.7, seen[:skip]
    assert_in_delta 203.5, seen[:cut]
    assert_empty seen[:previews]
    assert_equal "auto", story_record["method"]
  end

  # P28-3: 100 means every cut is reviewed, whatever its rating.
  def test_trim_source_audio_ask_review_100_reviews_every_cut
    pipeline, _source = build_listening_pipeline(options: {ask_review: 100})

    _result, seen = run_story_trim(pipeline, inputs: ["\n"])

    assert_equal 1, seen[:previews].length
    assert_includes seen[:stderr], "Automatic trim rated 85 (--ask-review 100 reviews every cut)"
    assert_equal "reviewed", story_record["method"]
  end

  def test_trim_source_audio_ask_review_n_passes_a_cut_rated_n
    pipeline, _source = build_listening_pipeline(options: {ask_review: 85})

    _result, seen = run_story_trim(pipeline)

    assert_empty seen[:previews]
    assert_equal "auto", story_record["method"]
  end

  # P29-7: the review header names where the threshold came from.
  def test_trim_source_audio_review_header_names_the_show_threshold_when_no_n_is_given
    pipeline, _source = build_listening_pipeline(options: {ask_review: true}, config: build_config(trim_review: 100))

    _result, seen = run_story_trim(pipeline, inputs: ["\n"])

    assert_includes seen[:stderr], "Automatic trim rated 85 (the show's trim_review 100 reviews every cut)"
    refute_includes seen[:stderr], "--ask-review 100"
  end

  def test_trim_source_audio_ask_review_without_n_uses_the_show_trim_review
    pipeline, _source = build_listening_pipeline(options: {ask_review: true}, config: build_config(trim_review: 30))

    _result, seen = run_story_trim(pipeline, marking: low_marking)

    assert_empty seen[:previews], "rated 40, at or over the show's 30: no review"
    assert_equal "auto", story_record["method"]
  end

  def test_trim_source_audio_ask_review_without_n_or_show_setting_defaults_to_80
    pipeline, _source = build_listening_pipeline(options: {ask_review: true})

    _result, seen = run_story_trim(pipeline, inputs: ["\n"], marking: low_marking)

    assert_includes seen[:stderr], "rated 40 (under the default threshold 80)"
    assert_equal "reviewed", story_record["method"]
  end

  def test_trim_source_audio_ask_review_under_n_prints_the_review_and_enter_accepts
    pipeline, source = build_listening_pipeline(options: {ask_review: 80})

    _result, seen = run_story_trim(pipeline, inputs: ["\n"], marking: low_marking)

    err = seen[:stderr]
    assert_includes err, "rated 40"
    assert_includes err, "opens with the formula"
    assert_includes err, "closes with the end"
    assert_match(/\[1\] 0:04\.0-0:06\.0 +drop soft +Here comes your story/, err)
    assert_match(/\[2\] 0:10\.0-0:14\.0 +keep +Once upon a time/, err)
    assert_match(/\[5\] 3:30\.0-3:35\.0 +drop hard +Write to us/, err)
    assert_includes err, "skip 0:09.7, cut at 3:23.5"
    assert_equal [source], seen[:previews], "the preview plays the untrimmed source"
    assert_equal [5.7], seen[:seeks], "positioned 4 s before the start cut"
    assert_in_delta 9.7, seen[:skip]
    assert_in_delta 203.5, seen[:cut]
    assert_equal "reviewed", story_record["method"]
    assert_empty pipeline.warnings, "a reviewed cut is no warning"
  end

  def test_trim_source_audio_ask_review_eof_keeps_the_plan_as_auto_with_the_low_rating_warning
    pipeline, _source = build_listening_pipeline(options: {ask_review: 80})

    _result, seen = run_story_trim(pipeline, inputs: [nil], marking: low_marking)

    assert_in_delta 9.7, seen[:skip]
    assert_in_delta 203.5, seen[:cut]
    assert_equal "auto", story_record["method"], "nobody answered: not a reviewed cut"
    assert_equal 1, pipeline.warnings.length, pipeline.warnings.inspect
    assert_includes pipeline.warnings.first, "under #{PodgenCLI::LanguagePipeline::LOW_RATING}"
  end

  def test_trim_source_audio_ask_review_eof_over_the_low_rating_limit_is_no_warning
    pipeline, _source = build_listening_pipeline(options: {ask_review: 100})

    run_story_trim(pipeline, inputs: [nil], marking: story_marking(end_confidence: "medium"))

    assert_equal "auto", story_record["method"]
    assert_empty pipeline.warnings
  end

  # The record the pipeline writes is the record the marker's examples
  # read (one edge key, tale_line).
  def test_story_record_as_written_feeds_trim_examples
    pipeline, _source = build_listening_pipeline(options: {ask_review: 80})
    run_story_trim(pipeline, inputs: ["\n"], marking: low_marking)

    examples = TrimExamples.build([story_record])

    assert_equal 1, examples.length
    assert_includes examples.first, %(starts at "Once upon a time" and ends at "The end")
  end

  def test_trim_source_audio_ask_review_s_and_e_replay_the_cuts
    pipeline, _source = build_listening_pipeline(options: {ask_review: 80})

    _result, seen = run_story_trim(pipeline, inputs: ["s\n", "e\n", "\n"], marking: low_marking)

    assert_equal [5.7, 5.7, 199.5], seen[:seeks]
    assert_equal "reviewed", story_record["method"]
  end

  def test_trim_source_audio_ask_review_typed_values_are_a_correction_with_the_plan_kept
    pipeline, _source = build_listening_pipeline(options: {ask_review: 80})

    _result, seen = run_story_trim(pipeline, inputs: ["0:12\n", "nope 3:20\n", "0:12 3:20\n"], marking: low_marking)

    assert_includes seen[:stderr], "Two values: skip and cut"
    assert_includes seen[:stderr], "Not a time value"
    assert_in_delta 12.0, seen[:skip]
    assert_in_delta 200.0, seen[:cut]
    assert seen[:cut].absolute?
    data = story_record
    assert_equal "corrected", data["method"]
    assert_equal 12.0, data["skip"]
    assert_equal 200.0, data["cut_point"]
    assert_equal({"skip" => 9.7, "cut_point" => 203.5}, data["plan"])
    assert_equal 40, data["rating"]
  end

  def test_trim_source_audio_ask_review_bare_seconds_cut_is_reasked_and_nothing_corrected
    pipeline, _source = build_listening_pipeline(options: {ask_review: 80})

    result, seen = run_story_trim(pipeline, inputs: ["12 245\n", "x\n"], marking: low_marking)

    assert_equal :excluded, result
    assert_includes seen[:stderr], "cut as min:sec"
    refute File.exist?(File.join(archive_root, "test-2026-03-10.trim.yml")), "nothing archived as corrected"
  end

  def test_trim_source_audio_ask_review_min_sec_cut_after_a_bare_seconds_one_is_accepted
    pipeline, _source = build_listening_pipeline(options: {ask_review: 80})

    _result, seen = run_story_trim(pipeline, inputs: ["12 245\n", "0:12 4:05\n"], marking: low_marking)

    assert_in_delta 12.0, seen[:skip]
    assert_in_delta 245.0, seen[:cut]
    assert seen[:cut].absolute?
    assert_equal "corrected", story_record["method"]
    assert_equal 245.0, story_record["cut_point"]
  end

  def test_trim_source_audio_ask_review_zero_cut_still_means_none
    pipeline, _source = build_listening_pipeline(options: {ask_review: 80})

    _result, seen = run_story_trim(pipeline, inputs: ["0:12 0\n"], marking: low_marking)

    assert_in_delta 12.0, seen[:skip]
    assert_equal 0.0, seen[:cut].to_f
    assert_equal "corrected", story_record["method"]
  end

  def test_trim_source_audio_ask_review_m_falls_through_to_the_manual_prompts
    pipeline, _source = build_listening_pipeline(options: {ask_review: 80})

    _result, seen = run_story_trim(pipeline, inputs: ["m\n", "0:20\n", "3:00\n"], marking: low_marking)

    assert_includes seen[:stderr], "Enter skip intro"
    assert_in_delta 20.0, seen[:skip]
    assert_in_delta 180.0, seen[:cut]
    data = story_record
    assert_equal "manual", data["method"]
    assert_equal({"skip" => 9.7, "cut_point" => 203.5}, data["plan"])
  end

  def test_trim_source_audio_ask_review_m_record_keeps_the_plan_without_the_model_edges
    pipeline, _source = build_listening_pipeline(options: {ask_review: 80})

    run_story_trim(pipeline, inputs: ["m\n", "0:20\n", "3:00\n"], marking: low_marking)

    data = story_record
    assert_equal "manual", data["method"]
    assert_equal({"skip" => 9.7, "cut_point" => 203.5}, data["plan"])
    refute data.key?("edges"), "the model's edges do not describe a manual cut"
    refute data.key?("rating")
    refute data.key?("markings_agree")
    assert_empty TrimExamples.build([data]), "no example from the model's edge lines"
  end

  def test_trim_source_audio_ask_review_x_excludes_and_archives_the_rejection
    pipeline, _source = build_listening_pipeline(options: {ask_review: 80})

    result, seen = run_story_trim(pipeline, inputs: ["x\n"], marking: low_marking)

    assert_equal :excluded, result
    assert_nil seen[:skip], "the trimmer never runs"
    rows = YAML.load_file(File.join(archive_root, "rejected.yml"))
    assert_equal [["listened", "review"]], rows.map { [it["reason"], it["prompt"]] }
    assert_includes YAML.load_file(@config.excluded_urls_path), LISTEN_URL
    refute File.exist?(File.join(archive_root, "test-2026-03-10.trim.yml"))
  end

  def test_trim_source_audio_ask_review_interrupt_archives_the_rejection
    pipeline, _source = build_listening_pipeline(options: {ask_review: 80})
    original = Signal.trap("INT", "DEFAULT")
    begin
      assert_raises(Interrupt) { run_story_trim(pipeline, inputs: [-> { raise Interrupt }], marking: low_marking) }
    ensure
      Signal.trap("INT", original)
    end

    rows = YAML.load_file(File.join(archive_root, "rejected.yml"))
    assert_equal [["interrupted", "review"]], rows.map { [it["reason"], it["prompt"]] }
  end

  def test_trim_source_audio_ask_review_marker_failure_falls_through_to_the_manual_prompts
    pipeline, _source = build_listening_pipeline(options: {ask_review: 80}, config: build_config(skip: 38.0))

    _result, seen = run_story_trim(pipeline, inputs: ["0:20\n", "\n"],
      marking: -> { raise StoryBoundaryAgent::TruncatedError, "answer truncated" })

    assert_match(/Automatic story trim failed \(StoryBoundaryAgent::TruncatedError: answer truncated\)/, seen[:stderr])
    assert_in_delta 20.0, seen[:skip]
    assert_nil seen[:cut]
    assert_equal "manual", story_record["method"]
    assert_nil story_record["plan"]
  end

  def test_preview_play_script_at_a_time_positions_before_playing
    pipeline = build_pipeline
    script = pipeline.send(:preview_play_script, "/fake/audio.mp3", at: 5.7)
    assert_operator script.index("set current time of d to 5.7"), :<, script.index("play d")
    refute_includes pipeline.send(:preview_play_script, "/fake/audio.mp3"), "current time"
  end

  private

  def build_config(**overrides)
    StubConfig.new(
      podcast_dir: @tmpdir,
      episodes_dir: @episodes_dir,
      history_path: File.join(@tmpdir, "history.yml"),
      excluded_urls_path: File.join(@tmpdir, "excluded_urls.yml"),
      author: "Test Author",
      cover_base_image: nil,
      cover_options: {},
      cover_generation_enabled: false,
      lingq_config: nil,
      lingq_enabled: false,
      transcription_language: "sl",
      **overrides
    )
  end

  def build_config_with_length(min:, max:)
    klass = Class.new(StubConfig) do
      attr_accessor :min_length_override, :max_length_override
      def min_length_seconds; @min_length_override; end
      def max_length_seconds; @max_length_override; end
    end
    cfg = klass.new(
      podcast_dir: @tmpdir,
      episodes_dir: @episodes_dir,
      history_path: File.join(@tmpdir, "history.yml"),
      excluded_urls_path: File.join(@tmpdir, "excluded_urls.yml"),
      author: "Test Author",
      cover_base_image: nil,
      cover_options: {},
      cover_generation_enabled: false,
      lingq_config: nil,
      lingq_enabled: false,
      transcription_language: "sl"
    )
    cfg.min_length_override = min
    cfg.max_length_override = max
    cfg
  end

  def stub_trimmer(called_with)
    fake_trimmer = Object.new
    fake_trimmer.define_singleton_method(:apply_trim) do |path, skip:, cut:, snip:|
      called_with[:skip] = skip
      called_with[:cut] = cut
      called_with[:snip] = snip
      path
    end
    AudioTrimmer.stub(:new, fake_trimmer) do
      yield
    end
  end

  def build_reconcile_pipeline(text, reconciled: false)
    pipeline = build_pipeline
    pipeline.instance_variable_set(:@base_name, "ep")
    pipeline.instance_variable_set(:@reconciled_text, text)
    staging = pipeline.instance_variable_get(:@staging_dir)
    FileUtils.mkdir_p(staging)
    data = { "version" => 1, "engine" => "groq", "intro_duration" => 0.0,
             "segments" => [{ "start" => 0.0, "end" => 1.0, "text" => "raw" }] }
    data["reconciled"] = true if reconciled
    File.write(File.join(staging, "ep_timestamps.json"), JSON.generate(data))
    pipeline
  end

  def with_counting_reconciler(api_key: "test-key-not-real")
    calls = 0
    saved = ENV["ANTHROPIC_API_KEY"]
    api_key.nil? ? ENV.delete("ANTHROPIC_API_KEY") : ENV["ANTHROPIC_API_KEY"] = api_key
    SubtitleReconciler.stub(:reconcile, ->(segs, _text, **) { calls += 1; segs }) { yield }
    calls
  ensure
    saved.nil? ? ENV.delete("ANTHROPIC_API_KEY") : ENV["ANTHROPIC_API_KEY"] = saved
  end

  # A source double serving https://ex.com/<name>.mp3 candidates in order,
  # minus run- and permanently-excluded ones; names in +too_long+ download
  # to a file with_length_probe reports as 11:40.
  def length_source(too_long:, candidates:)
    urls = candidates.map { "https://ex.com/#{it}.mp3" }
    long = too_long.map { "https://ex.com/#{it}.mp3" }
    tmpdir = @tmpdir
    excluded = []
    run_excluded = []
    source = Object.new
    source.define_singleton_method(:excluded) { excluded }
    source.define_singleton_method(:run_excluded) { run_excluded }
    source.define_singleton_method(:fetch_next) do |**|
      url = urls.find { |u| !excluded.include?(u) && !run_excluded.include?(u) }
      url && { title: "Ep #{url}", audio_url: url }
    end
    source.define_singleton_method(:exclude_url!) { |url| excluded << url }
    source.define_singleton_method(:exclude_for_run!) { |url| run_excluded << url }
    source.define_singleton_method(:length_check) { |d| (d > 570) ? :too_long : :ok }
    source.define_singleton_method(:download_audio) do |ep|
      path = File.join(tmpdir, long.include?(ep[:audio_url]) ? "long.mp3" : "fits.mp3")
      File.write(path, "audio")
      path
    end
    source
  end

  def with_length_probe(&block)
    AudioAssembler.stub(:probe_duration, ->(path) { path.end_with?("long.mp3") ? 700.0 : 300.0 }, &block)
  end

  # A source double serving +candidates+ in order (minus excluded ones);
  # downloading a URL listed in +gone+ raises HttpDownloader::Gone (404).
  def gone_source(gone:, candidates:)
    audio = File.join(@tmpdir, "source.mp3")
    File.write(audio, "audio")
    source = Object.new
    excluded = []
    source.define_singleton_method(:excluded) { excluded }
    source.define_singleton_method(:fetch_next) do |**|
      url = candidates.find { |u| !excluded.include?(u) }
      url && { title: "Ep #{url}", audio_url: url }
    end
    source.define_singleton_method(:exclude_url!) { |url| excluded << url }
    source.define_singleton_method(:length_check) { |_d| :ok }
    source.define_singleton_method(:download_audio) do |ep|
      raise HttpDownloader::Gone.new(404, ep[:audio_url]) if gone.include?(ep[:audio_url])
      audio
    end
    source
  end

  def capture_fetch_next_kwargs(pipeline)
    passed = nil
    fake_source = Object.new
    fake_source.define_singleton_method(:fetch_next) { |**kw| passed = kw; nil }
    pipeline.instance_variable_set(:@episode_source, fake_source)
    assert_equal 1, pipeline.send(:acquire_rss)
    passed
  end

  def build_pipeline(options: {}, config: nil, name: nil, transcription_language: nil)
    cfg = config || @config
    if name || transcription_language
      cfg = StubConfig.new(**cfg.to_h.merge(
        **(name ? { name: name } : {}),
        **(transcription_language ? { transcription_language: transcription_language } : {})
      ))
    end
    opts = { verbosity: :quiet }.merge(options)
    PodgenCLI::LanguagePipeline.new(
      config: cfg,
      options: opts,
      logger: @logger,
      history: @history,
      today: Date.new(2026, 3, 10)
    )
  end
end
