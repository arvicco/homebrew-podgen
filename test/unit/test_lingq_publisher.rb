# frozen_string_literal: true

require_relative "../test_helper"
require "lingq_publisher"
require "regen_cache"

class TestLingQPublisher < Minitest::Test
  def setup
    @tmpdir = Dir.mktmpdir("podgen_lingq_pub")
    @episodes_dir = File.join(@tmpdir, "episodes")
    FileUtils.mkdir_p(@episodes_dir)
    @uploads_path = File.join(@tmpdir, "uploads.yml")
    RegenCache.reset!
  end

  def teardown
    FileUtils.rm_rf(@tmpdir)
    RegenCache.reset!
  end

  def test_returns_not_configured_when_lingq_disabled
    config = stub_config(lingq_enabled: false)
    publisher = build_publisher(config: config)

    result = nil
    capture_io { result = publisher.run }

    refute result.success?
    assert_equal :not_configured, result.errors.first[:type]
    assert_equal 0, result.uploaded
  end

  def test_returns_no_language_when_transcription_language_missing
    config = stub_config(lingq_enabled: true, transcription_language: nil)
    publisher = build_publisher(config: config)

    result = nil
    capture_io { result = publisher.run }

    refute result.success?
    assert_equal :no_language, result.errors.first[:type]
  end

  def test_drains_all_pending_episodes
    seed_ep("ep-2026-01-15")
    seed_ep("ep-2026-01-16")
    config = stub_config(lingq_enabled: true)
    agent = stub_agent { |a| a.upload_returns "lesson_123" }
    publisher = build_publisher(config: config, agent: agent)

    result = nil
    capture_io { result = publisher.run }

    assert result.success?
    assert_equal 2, result.uploaded
    assert_equal 2, agent.uploads.length
  end

  def test_per_episode_failure_continues_batch
    seed_ep("ep-2026-01-15")
    seed_ep("ep-2026-01-16")
    config = stub_config(lingq_enabled: true)
    call = 0
    agent = stub_agent do |a|
      a.upload_with do |**_kw|
        call += 1
        raise "transient" if call == 1
        "lesson_#{call}"
      end
    end
    publisher = build_publisher(config: config, agent: agent)

    result = nil
    capture_io { result = publisher.run }

    assert_equal 1, result.uploaded
    assert_equal 1, result.errors.length
    assert_equal :upload, result.errors.first[:type]
  end

  # A corrupt uploads.yml used to read as {}: every episode looked
  # unuploaded, the lesson went up, then the strict record raised — a
  # duplicate lesson live and untracked, repeated every tick.
  def test_run_corrupt_ledger_uploads_nothing_and_names_the_file
    ["[not: a: map", "- a\n- b\n"].each do |corrupt|
      File.write(@uploads_path, corrupt)
      seed_ep("ep-2026-01-15")
      agent = stub_agent { |a| a.upload_returns "lesson_dup" }
      publisher = build_publisher(config: stub_config(lingq_enabled: true), agent: agent)

      result = nil
      _out, err = capture_io { result = publisher.run }

      assert_empty agent.uploads, "no lesson may go up against an unreadable ledger (#{corrupt.inspect})"
      assert_includes err, "uploads ledger unreadable, uploading nothing"
      assert_includes err, @uploads_path
      assert_equal 0, result.uploaded
      assert_equal :publisher_crash, result.errors.first[:type]
      assert_equal corrupt, File.read(@uploads_path), "the corrupt ledger is never rewritten"
    end
  end

  def test_dry_run_skips_uploads
    seed_ep("ep-2026-01-15")
    config = stub_config(lingq_enabled: true)
    agent = stub_agent
    publisher = build_publisher(config: config, agent: agent, options: { dry_run: true })

    capture_io { publisher.run }

    assert_empty agent.uploads
  end

  def test_records_in_upload_tracker
    seed_ep("ep-2026-01-15")
    config = stub_config(lingq_enabled: true)
    agent = stub_agent { |a| a.upload_returns "lesson_xyz" }
    publisher = build_publisher(config: config, agent: agent)

    capture_io { publisher.run }

    require "yaml"
    assert File.exist?(@uploads_path)
    data = YAML.load_file(@uploads_path)
    assert_equal "lesson_xyz", data["lingq"]["mycollection"]["ep-2026-01-15"]
  end

  # Q-81: LingQ refuses a second lesson for the same originalUrl and names
  # the one it already has; that is a tracking success, not a failure.
  # Drives the real agent with HTTParty stubbed at the boundary.

  def test_upload_loop_lesson_already_exists_records_lesson_id_and_is_not_an_error
    seed_ep("my_show-2026-05-14", title: "The Test Story")
    body = { "originalUrl" => [
      "A lesson with the same URL already exists", " the test story",
      "https://www.lingq.com/en/learn/it/web/editor/7654321"
    ] }.to_json
    publisher = build_publisher(config: stub_config(lingq_enabled: true), agent: real_agent)

    result = nil
    out, _err = HTTParty.stub(:post, Struct.new(:code, :body).new(400, body)) do
      capture_io { result = publisher.run }
    end

    assert result.success?, "not an error: #{result.errors.inspect}"
    assert_equal 1, result.attempted
    assert_equal 0, result.uploaded, "nothing new was uploaded"
    data = YAML.load_file(@uploads_path)
    assert_equal({"lingq" => {"mycollection" => {"my_show-2026-05-14" => 7654321}}}, data)
    assert_includes out, "LingQ: lesson already exists (7654321) — recorded"
  end

  # A reused basename sends the URL of another episode's lesson: LingQ
  # names that lesson, whose title differs. It is not this episode's.
  def test_publish_lesson_exists_with_other_title_records_nothing
    seed_ep("my_show-2026-05-14", title: "This story")
    agent = stub_agent do |a|
      a.upload_with do |**_kw|
        raise LingQAgent::LessonExists.new("A lesson with the same URL already exists", lesson_id: 7, title: "Other story")
      end
    end
    publisher = build_publisher(config: stub_config(lingq_enabled: true), agent: agent)

    result = nil
    out, err = capture_io { result = publisher.run }

    refute File.exist?(@uploads_path), "no ledger row for another episode's lesson"
    assert_equal 1, result.errors.length
    error = result.errors.first
    assert_equal :upload, error[:type]
    assert_equal "my_show-2026-05-14", error[:base]
    assert_equal 'LingQ already holds lesson 7 "Other story" for this URL; this episode is "This story", not recorded',
      error[:message]
    assert_includes err, error[:message]
    refute_includes out, "recorded"
  end

  def test_publish_lesson_exists_without_title_records_nothing
    seed_ep("my_show-2026-05-14", title: "This story")
    body = { "originalUrl" => [
      "A lesson with the same URL already exists", "https://www.lingq.com/en/learn/it/web/editor/7654321"
    ] }.to_json
    publisher = build_publisher(config: stub_config(lingq_enabled: true), agent: real_agent)

    result = nil
    HTTParty.stub(:post, Struct.new(:code, :body).new(400, body)) do
      capture_io { result = publisher.run }
    end

    refute File.exist?(@uploads_path), "an unnamed lesson cannot be matched to this episode"
    assert_equal [:upload], result.errors.map { |e| e[:type] }
    assert_equal "LingQ already holds lesson 7654321 (no title in the answer) for this URL; " \
                 'this episode is "This story", not recorded', result.errors.first[:message]
  end

  def test_upload_loop_other_400_is_still_an_upload_error_and_records_nothing
    seed_ep("my_show-2026-05-14")
    body = { "originalUrl" => ["Enter a valid URL."] }.to_json
    publisher = build_publisher(config: stub_config(lingq_enabled: true), agent: real_agent)

    result = nil
    HTTParty.stub(:post, Struct.new(:code, :body).new(400, body)) do
      capture_io { result = publisher.run }
    end

    refute result.success?
    assert_equal [:upload], result.errors.map { |e| e[:type] }
    refute File.exist?(@uploads_path), "a failed upload records nothing"
  end

  def test_skips_already_uploaded_episodes
    seed_ep("ep-2026-01-15")
    seed_ep("ep-2026-01-16")
    require "yaml"
    File.write(@uploads_path, { "lingq" => { "mycollection" => { "ep-2026-01-15" => "old_lesson" } } }.to_yaml)

    config = stub_config(lingq_enabled: true)
    agent = stub_agent { |a| a.upload_returns "lesson_new" }
    publisher = build_publisher(config: config, agent: agent)

    result = nil
    capture_io { result = publisher.run }

    assert_equal 1, result.uploaded, "should skip ep-2026-01-15 already in tracker"
    assert_equal 1, agent.uploads.length
  end

  def test_force_reuploads_already_uploaded
    seed_ep("ep-2026-01-15")
    require "yaml"
    File.write(@uploads_path, { "lingq" => { "mycollection" => { "ep-2026-01-15" => "old_lesson" } } }.to_yaml)

    config = stub_config(lingq_enabled: true)
    agent = stub_agent { |a| a.upload_returns "lesson_re" }
    publisher = build_publisher(config: config, agent: agent, options: { force: true })

    result = nil
    capture_io { result = publisher.run }

    assert_equal 1, result.uploaded
  end

  def test_calls_regen_cache_once_per_pod
    seed_ep("ep-2026-01-15")
    config = stub_config(lingq_enabled: true)
    regen_calls = 0

    publisher = build_publisher(config: config, agent: stub_agent)
    publisher.define_singleton_method(:regenerate!) { regen_calls += 1 }
    capture_io { publisher.run }

    publisher2 = build_publisher(config: config, agent: stub_agent)
    publisher2.define_singleton_method(:regenerate!) { regen_calls += 1 }
    capture_io { publisher2.run }

    assert_equal 1, regen_calls
  end

  def test_returns_zero_uploaded_when_nothing_pending
    config = stub_config(lingq_enabled: true)
    agent = stub_agent
    publisher = build_publisher(config: config, agent: agent)

    result = nil
    capture_io { result = publisher.run }

    assert result.success?
    assert_equal 0, result.uploaded
    assert_empty agent.uploads
  end

  # Regression: --date used to be ignored on the LingQ path (same bug as
  # YouTube). Combined with --force, that re-uploaded the whole catalog.
  def test_episode_id_filters_uploads_to_matching_episode
    seed_ep("ep-2026-01-14")
    seed_ep("ep-2026-01-15")
    seed_ep("ep-2026-01-16")

    config = stub_config(lingq_enabled: true)
    agent = stub_agent { |a| a.upload_returns "lesson_x" }
    publisher = build_publisher(config: config, agent: agent, episode_id: "2026-01-15")

    result = nil
    capture_io { result = publisher.run }

    assert_equal 1, result.uploaded
    assert_equal 1, agent.uploads.length
    assert_match(/ep-2026-01-15/, agent.uploads.first[:title])
  end

  # Q-132 (P18-3): an explicit id that matches nothing is a failed run.
  def test_episode_id_matching_nothing_is_an_error
    seed_ep("ep-2026-01-14")
    config = stub_config(lingq_enabled: true)
    publisher = build_publisher(config: config, agent: stub_agent, episode_id: "2026-01-15")

    result = nil
    _out, err = capture_io { result = publisher.run }

    assert_equal [:no_match], result.errors.map { |e| e[:type] }
    assert_includes err, "No episode found matching '2026-01-15'"
  end

  def test_no_episode_id_and_nothing_pending_is_no_error
    config = stub_config(lingq_enabled: true)
    publisher = build_publisher(config: config, agent: stub_agent)

    result = nil
    capture_io { result = publisher.run }

    assert_empty result.errors
  end

  def test_episode_id_with_force_does_not_pull_in_other_episodes
    seed_ep("ep-2026-01-14")
    seed_ep("ep-2026-01-15")
    seed_ep("ep-2026-01-16")

    require "yaml"
    File.write(@uploads_path, YAML.dump(
      "lingq" => { "mycollection" => {
        "ep-2026-01-14" => 1,
        "ep-2026-01-15" => 2,
        "ep-2026-01-16" => 3
      } }
    ))

    config = stub_config(lingq_enabled: true)
    agent = stub_agent { |a| a.upload_returns "lesson_new" }
    publisher = build_publisher(
      config: config, agent: agent,
      episode_id: "2026-01-15", options: { force: true }
    )

    result = nil
    capture_io { result = publisher.run }

    assert_equal 1, result.uploaded
    assert_equal 1, agent.uploads.length
    assert_match(/ep-2026-01-15/, agent.uploads.first[:title])
  end

  # Q-56 / P6-3: a URL `image:` is fetched into output/<pod>/cache and the
  # cached path is what LingQ receives (it used to be silently dropped).
  def test_url_static_image_is_cached_and_uploaded
    seed_ep("ep-2026-01-15")
    seed_ep("ep-2026-01-16")
    url = "https://cdn.example.com/cover.png"
    config = stub_config(lingq_enabled: true, static_image: url)
    agent = stub_agent
    fetched = []
    fetcher = ->(u) { (fetched << u) && { status: 200, content_type: "image/png", body: "\x89PNG\r\n\x1A\n".b } }
    publisher = build_publisher(config: config, agent: agent, image_fetcher: fetcher)

    capture_io { publisher.run }

    paths = agent.uploads.map { |u| u[:image_path] }
    assert_equal 2, paths.length
    assert paths.all? { |p| p.start_with?(File.join(@tmpdir, "cache", "lingq_image_")) && p.end_with?(".png") }, paths.inspect
    assert File.exist?(paths.first), "cached image must survive the upload loop"
    assert_equal [url], fetched
  end

  def test_url_static_image_fetch_failure_warns_and_uploads_without_image
    seed_ep("ep-2026-01-15")
    url = "https://cdn.example.com/cover.png"
    config = stub_config(lingq_enabled: true, static_image: url)
    agent = stub_agent
    fetcher = ->(_u) { { status: 500, content_type: "text/html", body: "<html>internal trace</html>" } }
    publisher = build_publisher(config: config, agent: agent, image_fetcher: fetcher)

    result = nil
    _out, err = capture_io { result = publisher.run }

    assert result.success?
    assert_equal 1, result.uploaded
    assert_nil agent.uploads.first[:image_path]
    assert_includes err, "RemoteImageCache::FetchError"
    assert_includes err, "HTTP 500"
    refute_includes err, "internal trace"
  end

  def test_file_static_image_is_passed_through_unchanged
    seed_ep("ep-2026-01-15")
    path = File.join(@tmpdir, "static.png")
    config = stub_config(lingq_enabled: true, static_image: path)
    agent = stub_agent
    fetcher = ->(_u) { flunk "file paths must not be fetched" }
    publisher = build_publisher(config: config, agent: agent, image_fetcher: fetcher)

    capture_io { publisher.run }

    assert_equal path, agent.uploads.first[:image_path]
  end

  # P37-5: the ledger write after a live lesson fails; the lesson id is
  # reported as an untracked upload and the run uploads nothing further.
  def test_record_failure_after_upload_reports_untracked_lesson_id_and_stops
    seed_ep("ep-2026-01-15")
    seed_ep("ep-2026-01-16")
    ledger = @uploads_path
    agent = stub_agent do |a|
      a.upload_with do |**|
        File.write(ledger, "- not a hash\n")
        9876
      end
    end

    result = nil
    _out, err = capture_io { result = build_publisher(config: stub_config(lingq_enabled: true), agent: agent).run }

    assert_equal 1, agent.uploads.length, "no further upload after an untracked one"
    assert_equal 1, result.errors.length
    error = result.errors.first
    assert_equal :untracked_upload, error[:type]
    assert_equal 9876, error[:lesson_id]
    assert_equal "ep-2026-01-15", error[:base]
    assert_includes error[:message], "9876"
    assert_includes err, "9876"
  end

  private

  StubLingQConfig = Struct.new(:episodes_dir, :name, :transcription_language,
    :_lingq, :base_url, :_static_image, keyword_init: true) do
    def initialize(episodes_dir:, name: "test_pod", transcription_language: "en",
                   _lingq: nil, base_url: "https://example.com", _static_image: nil)
      super
    end
    def lingq_enabled? = !_lingq.nil?
    def lingq_config = _lingq
    def cover_generation_enabled? = false
    def cover_static_image = _static_image
    def cover_base_image = nil
    def cover_options = {}
  end

  def stub_config(lingq_enabled:, transcription_language: "en", static_image: nil)
    lq = lingq_enabled ? { collection: "mycollection", token: "k", level: 2, tags: ["t"], status: 0 } : nil
    StubLingQConfig.new(
      episodes_dir: @episodes_dir,
      name: "test_pod",
      transcription_language: transcription_language,
      _lingq: lq,
      _static_image: static_image
    )
  end

  def seed_ep(base, title: "Title #{base}")
    File.write(File.join(@episodes_dir, "#{base}.mp3"), "x" * 100)
    File.write(File.join(@episodes_dir, "#{base}_transcript.md"),
               "# #{title}\n\nDescription.\n\n## Transcript\n\nBody text.\n")
  end

  def build_publisher(config:, agent: nil, options: {}, episode_id: nil, image_fetcher: nil)
    LingQPublisher.new(
      config: config,
      options: options,
      agent: agent,
      tracker_path: @uploads_path,
      episode_id: episode_id,
      image_fetcher: image_fetcher
    )
  end

  def real_agent
    require "agents/lingq_agent"
    LingQAgent.new(api_key: "test-key")
  end

  def stub_agent
    a = StubLingQAgent.new
    yield(a) if block_given?
    a
  end

  class StubLingQAgent
    attr_reader :uploads
    def initialize
      @uploads = []
      @upload_block = ->(**_kw) { "lesson_default" }
    end
    def upload_returns(id) = @upload_block = ->(**_kw) { id }
    def upload_with(&blk) = @upload_block = blk
    def upload(**kw)
      @uploads << kw
      @upload_block.call(**kw)
    end
  end
end
