# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../support/fakes"
require "json"
require "transcription/engine_transcripts"
require "rss_generator"
require "site_generator"
require "r2_publisher"
require "backup_archive"

# P34-1: each engine's raw text, model id and error, one JSON per episode
# beside episodes/ (output/<pod>/engine_transcripts/<base>.json).
class TestEngineTranscripts < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("engine_transcripts_test")
    @pod_dir = File.join(@dir, "output", "mypod")
    @episodes_dir = File.join(@pod_dir, "episodes")
    FileUtils.mkdir_p(@episodes_dir)
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def test_path_is_beside_episodes_never_in_it
    path = Transcription::EngineTranscripts.path(@episodes_dir, "mypod-2026-01-15")

    assert_equal File.join(@pod_dir, "engine_transcripts", "mypod-2026-01-15.json"), path
    refute path.start_with?(@episodes_dir + "/")
  end

  def test_record_comparison_result_keeps_each_engine_text_model_and_error
    result = {
      primary: {text: "open text"}, reconciled: "merged",
      all: {"open" => {text: "open text", segments: []}, "groq" => {text: "groq text", words: []}},
      errors: {"elab" => "RuntimeError: elab down"},
      models: {"open" => "model-o", "groq" => "model-g", "elab" => "model-e"}
    }

    record = Transcription::EngineTranscripts.record(result, %w[open elab groq])

    assert_equal({"engines" => {"open" => {"model" => "model-o", "text" => "open text"},
                                "groq" => {"model" => "model-g", "text" => "groq text"}},
                  "errors" => {"elab" => "RuntimeError: elab down"}}, record)
  end

  def test_record_single_engine_result_keeps_its_text_and_model
    result = {text: "raw text", cleaned: "clean", segments: [], models: {"elab" => "model-e"}}

    record = Transcription::EngineTranscripts.record(result, ["elab"])

    assert_equal({"engines" => {"elab" => {"model" => "model-e", "text" => "raw text"}}, "errors" => {}}, record)
  end

  def test_write_is_atomic_and_round_trips
    path = Transcription::EngineTranscripts.path(@episodes_dir, "mypod-2026-01-15")
    record = {"engines" => {"open" => {"model" => "m", "text" => "Dober dan"}}, "errors" => {}}

    written = record_atomic_writes { Transcription::EngineTranscripts.write(path, record) }

    assert_equal [path], written
    assert_equal record, JSON.parse(File.read(path))
  end

  def test_write_merge_keeps_other_engines_and_clears_the_error_of_one_that_now_ran
    path = Transcription::EngineTranscripts.path(@episodes_dir, "mypod-2026-01-15")
    Transcription::EngineTranscripts.write(path,
      {"engines" => {"open" => {"model" => "m-o", "text" => "open"}}, "errors" => {"groq" => "boom"}})

    Transcription::EngineTranscripts.write(path,
      {"engines" => {"groq" => {"model" => "m-g", "text" => "groq"}}, "errors" => {}}, merge: true)

    assert_equal({"engines" => {"open" => {"model" => "m-o", "text" => "open"},
                                "groq" => {"model" => "m-g", "text" => "groq"}},
                  "errors" => {}}, JSON.parse(File.read(path)))
  end

  def test_write_without_merge_replaces_an_earlier_record
    path = Transcription::EngineTranscripts.path(@episodes_dir, "mypod-2026-01-15")
    Transcription::EngineTranscripts.write(path, {"engines" => {"open" => {"model" => "m", "text" => "old"}}, "errors" => {}})

    Transcription::EngineTranscripts.write(path, {"engines" => {"groq" => {"model" => "m", "text" => "new"}}, "errors" => {}})

    assert_equal %w[groq], JSON.parse(File.read(path))["engines"].keys
  end

  # Feed and site are built from episodes/ alone: a record beside it adds
  # nothing to either, and nothing to episodes/.
  def test_record_adds_nothing_to_episodes_feed_or_site
    base = "mypod-2026-01-15"
    File.write(File.join(@episodes_dir, "#{base}.mp3"), "x" * 1000)
    File.write(File.join(@episodes_dir, "#{base}_transcript.md"), "# Title\n\n## Transcript\n\nBody.\n")
    File.write(File.join(@pod_dir, "history.yml"), [{"date" => "2026-01-15", "title" => "Title", "duration" => 60.0}].to_yaml)
    before = build_surfaces
    assert_includes before.keys, "site/index.html"
    assert_includes before["feed.xml"], "#{base}.mp3"

    Transcription::EngineTranscripts.write(Transcription::EngineTranscripts.path(@episodes_dir, base),
      {"engines" => {"open" => {"model" => "m", "text" => "SENTINEL-ENGINE-TEXT"}}, "errors" => {}})
    after = build_surfaces

    assert_equal before, after
    refute(after.values.any? { it.include?("SENTINEL-ENGINE-TEXT") })
  end

  # The mirror sync ships only its include globs; none matches the record.
  def test_mirror_include_globs_never_match_the_record
    rel = "engine_transcripts/mypod-2026-01-15.json"

    refute(R2Publisher::INCLUDE_GLOBS.any? { File.fnmatch?(it, rel, File::FNM_PATHNAME) })
  end

  def test_backup_collects_the_record_as_an_output_text_file
    rel = "output/mypod/engine_transcripts/mypod-2026-01-15.json"
    Transcription::EngineTranscripts.write(File.join(@dir, rel), {"engines" => {}, "errors" => {}})

    files = BackupArchive.collect(root: @dir, home: File.join(@dir, "home"))

    assert_includes files.select { it["class"] == "output" }.map { it["path"] }, rel
  end

  private

  SiteConfig = Struct.new(:episodes_dir, :languages, :base_url, :history_path, :title, :description,
    :image, :site_config, :site_css_path, :favicon_path, keyword_init: true)

  # {relative path => content} for episodes/, the feed and the site.
  def build_surfaces
    feed = File.join(@pod_dir, "feed.xml")
    history = File.join(@pod_dir, "history.yml")
    AudioAssembler.stub(:probe_duration, ->(_) { 60.0 }) do
      RssGenerator.new(episodes_dir: @episodes_dir, feed_path: feed, history_path: history).generate
      SiteGenerator.new(config: SiteConfig.new(episodes_dir: @episodes_dir, languages: [{"code" => "en"}],
        history_path: history, title: "Pod", description: "D", site_config: {})).generate
    end
    surfaces = Dir.glob("{episodes,site}/**/*", base: @pod_dir).select { File.file?(File.join(@pod_dir, it)) }
    (surfaces + ["feed.xml"]).sort.to_h { [it, File.binread(File.join(@pod_dir, it))] }
  end
end
