# frozen_string_literal: true

require_relative "../test_helper"
require "cli/generate_command"
require "script_artifact"

class TestGenerateCommand < Minitest::Test
  def setup
    @tmpdir = Dir.mktmpdir("podgen_gen_test")
    @episodes_dir = File.join(@tmpdir, "episodes")
    FileUtils.mkdir_p(@episodes_dir)
  end

  def teardown
    ENV.delete("PODGEN_ROOT")
    FileUtils.rm_rf(@tmpdir)
  end

  # --- save_script_debug ---

  def test_save_script_debug_basic
    cmd = build_command
    script = {
      title: "Test Episode",
      segments: [
        { name: "Opening", text: "Welcome to the show." },
        { name: "Topic", text: "Today we discuss AI." }
      ],
      sources: []
    }
    path = File.join(@episodes_dir, "test_script.md")
    logger = StubGenLogger.new

    cmd.send(:save_script_debug, script, path, logger)

    content = File.read(path)
    assert_includes content, "# Test Episode"
    assert_includes content, "## Opening"
    assert_includes content, "Welcome to the show."
    assert_includes content, "## Topic"
  end

  def test_save_script_debug_bottom_links
    cmd = build_command
    script = {
      title: "Episode",
      segments: [{ name: "Main", text: "Content." }],
      sources: [
        { title: "Example Article", url: "https://example.com/article?utm_source=twitter" }
      ]
    }
    path = File.join(@episodes_dir, "test_script.md")
    logger = StubGenLogger.new

    cmd.send(:save_script_debug, script, path, logger, links_config: { show: true })

    content = File.read(path)
    assert_includes content, "## More info"
    assert_includes content, "[Example Article]"
    refute_includes content, "utm_source"
    assert_includes content, "https://example.com/article"
  end

  def test_save_script_debug_bottom_links_custom_title
    cmd = build_command
    script = {
      title: "Episode",
      segments: [{ name: "Main", text: "Content." }],
      sources: [{ title: "Source", url: "https://example.com" }]
    }
    path = File.join(@episodes_dir, "test_script.md")
    logger = StubGenLogger.new

    cmd.send(:save_script_debug, script, path, logger, links_config: { show: true, title: "Read more" })

    content = File.read(path)
    assert_includes content, "## Read more"
    refute_includes content, "## More info"
  end

  def test_save_script_debug_bottom_links_with_max
    cmd = build_command
    script = {
      title: "Episode",
      segments: [{ name: "Main", text: "Content." }],
      sources: [
        { title: "Source 1", url: "https://example.com/1" },
        { title: "Source 2", url: "https://example.com/2" },
        { title: "Source 3", url: "https://example.com/3" }
      ]
    }
    path = File.join(@episodes_dir, "test_script.md")
    logger = StubGenLogger.new

    cmd.send(:save_script_debug, script, path, logger, links_config: { show: true, max: 2 })

    content = File.read(path)
    assert_includes content, "Source 1"
    assert_includes content, "Source 2"
    refute_includes content, "Source 3"
  end

  def test_save_script_debug_inline_links
    cmd = build_command
    script = {
      title: "Episode",
      segments: [
        { name: "AI News", text: "GPT-5 launched.", sources: [{ title: "GPT-5", url: "https://example.com/gpt5" }] },
        { name: "Wrap-Up", text: "Thanks for listening." }
      ],
      sources: [{ title: "GPT-5", url: "https://example.com/gpt5" }]
    }
    path = File.join(@episodes_dir, "test_script.md")
    logger = StubGenLogger.new

    cmd.send(:save_script_debug, script, path, logger, links_config: { show: true, position: "inline" })

    content = File.read(path)
    # Links appear after their segment, not in a bottom section
    assert_includes content, "[GPT-5]"
    refute_includes content, "## More info"
    # Links should be after the segment text, before the next segment
    ai_pos = content.index("GPT-5 launched.")
    link_pos = content.index("[GPT-5]")
    wrapup_pos = content.index("## Wrap-Up")
    assert link_pos > ai_pos
    assert link_pos < wrapup_pos
  end

  def test_save_script_debug_inline_links_with_max
    cmd = build_command
    script = {
      title: "Episode",
      segments: [{
        name: "News", text: "Content.",
        sources: [
          { title: "S1", url: "https://example.com/1" },
          { title: "S2", url: "https://example.com/2" },
          { title: "S3", url: "https://example.com/3" }
        ]
      }],
      sources: []
    }
    path = File.join(@episodes_dir, "test_script.md")
    logger = StubGenLogger.new

    cmd.send(:save_script_debug, script, path, logger, links_config: { show: true, position: "inline", max: 1 })

    content = File.read(path)
    assert_includes content, "S1"
    refute_includes content, "S2"
  end

  def test_save_script_debug_inline_skips_segments_without_sources
    cmd = build_command
    script = {
      title: "Episode",
      segments: [
        { name: "Opening", text: "Welcome." },
        { name: "News", text: "Content.", sources: [{ title: "S1", url: "https://example.com" }] }
      ],
      sources: []
    }
    path = File.join(@episodes_dir, "test_script.md")
    logger = StubGenLogger.new

    cmd.send(:save_script_debug, script, path, logger, links_config: { show: true, position: "inline" })

    content = File.read(path)
    # Only one link list, after News segment
    assert_equal 1, content.scan(/\[S1\]/).length
  end

  def test_save_script_debug_without_links
    cmd = build_command
    script = {
      title: "Episode",
      segments: [{ name: "Main", text: "Content." }],
      sources: [{ title: "Source", url: "https://example.com" }]
    }
    path = File.join(@episodes_dir, "test_script.md")
    logger = StubGenLogger.new

    cmd.send(:save_script_debug, script, path, logger, links_config: nil)

    content = File.read(path)
    refute_includes content, "## More info"
    refute_includes content, "example.com"
  end

  def test_save_script_debug_creates_directory
    cmd = build_command
    script = { title: "Test", segments: [], sources: [] }
    path = File.join(@episodes_dir, "sub", "dir", "script.md")
    logger = StubGenLogger.new

    cmd.send(:save_script_debug, script, path, logger)

    assert File.exist?(path)
  end

  # --- surface_guidelines_warnings ---

  def test_surface_guidelines_warnings_prints_to_stderr
    cmd = build_command
    config = Struct.new(:parser_warnings).new(["Transcription Engine: unknown engine code 'whisper'"])

    _out, err = capture_io { cmd.send(:surface_guidelines_warnings, config) }

    assert_match(/guidelines\.md/, err)
    assert_match(/whisper/, err)
  end

  def test_surface_guidelines_warnings_silent_when_clean
    cmd = build_command
    config = Struct.new(:parser_warnings).new([])

    _out, err = capture_io { cmd.send(:surface_guidelines_warnings, config) }

    assert_empty err
  end

  def test_surface_guidelines_warnings_reaches_stderr_with_real_config
    # End-to-end through PodcastConfig → GuidelinesParser: warnings are
    # appended during lazy section parsing, so this fails if the surfacing
    # point reads them before the sections are primed.
    podcast_dir = File.join(@tmpdir, "podcasts", "warnpod")
    FileUtils.mkdir_p(podcast_dir)
    File.write(File.join(podcast_dir, "guidelines.md"), <<~MD)
      ## Podcast
      - name: Warn Pod

      ## Transcription Engine
      - whisper
    MD
    prev_root = ENV["PODGEN_ROOT"]
    ENV["PODGEN_ROOT"] = @tmpdir
    require "podcast_config"
    config = PodcastConfig.new("warnpod")

    _out, err = capture_io { build_command.send(:surface_guidelines_warnings, config) }

    assert_match(/whisper/, err)
    assert_match(/guidelines\.md/, err)
  ensure
    prev_root ? ENV["PODGEN_ROOT"] = prev_root : ENV.delete("PODGEN_ROOT")
  end

  # Q-141 (P19-5): one truth for a queue.yml of the wrong shape — `podgen
  # validate` reports an ERROR and generate aborts, with the same message
  # (today: validate warns "unexpected format" while generate dies).
  def test_queue_wrong_shape_is_the_same_error_in_validate_and_generate
    require "validators/guidelines_validator"
    prev_root = ENV["PODGEN_ROOT"]
    ENV["PODGEN_ROOT"] = @tmpdir
    podcast_dir = File.join(@tmpdir, "podcasts", "qpod")
    FileUtils.mkdir_p(podcast_dir)
    File.write(File.join(podcast_dir, "guidelines.md"), "## Format\nf\n## Tone\nt\n## Topics\nx\n")
    require "podcast_config"

    ["- AI\n", "a: 1\n", "topics: AI\n"].each do |body|
      File.write(File.join(podcast_dir, "queue.yml"), body)
      config = PodcastConfig.new("qpod")

      result = Validators::GuidelinesValidator.new(config).validate
      queue_errors = result[:errors].grep(/queue\.yml/)
      assert_equal 1, queue_errors.size, "#{body.inspect}: #{result.inspect}"
      refute(result[:warnings].any? { it.include?("queue.yml") }, "#{body.inspect}: #{result[:warnings].inspect}")

      cmd = runnable_command("news")
      cmd.singleton_class.send(:remove_method, :generate_topics)
      cmd.instance_variable_set(:@config, config)
      cmd.instance_variable_set(:@dry_run, true)
      code = nil
      capture_io { code = cmd.run }

      assert_equal 1, code, body.inspect
      message = last_log_line[/first=RuntimeError: (.*)\z/, 1]
      assert_equal "Guidelines: #{message}", queue_errors.first, body.inspect
    end
  ensure
    prev_root ? ENV["PODGEN_ROOT"] = prev_root : ENV.delete("PODGEN_ROOT")
  end

  # Q-133 (P19-6): an unknown `type:` is an error in validate and generate
  # refuses — never silently the paid news pipeline (today: `langauge` or
  # `Language` runs news, no warning anywhere).
  def test_unknown_type_is_a_validate_error_and_generate_refuses
    require "podcast_validator"
    prev_root = ENV["PODGEN_ROOT"]
    ENV["PODGEN_ROOT"] = @tmpdir
    podcast_dir = File.join(@tmpdir, "podcasts", "typod")
    FileUtils.mkdir_p(podcast_dir)
    require "podcast_config"

    %w[langauge Language].each do |type|
      File.write(File.join(podcast_dir, "guidelines.md"), "## Podcast\n- type: #{type}\n## Format\nf\n## Tone\nt\n")
      config = PodcastConfig.new("typod")

      result = PodcastValidator.validate(config)
      type_errors = result.errors.grep(/unknown type/)
      assert_equal ["Guidelines: unknown type '#{type}' (known: news, language)"], type_errors, type
      refute(result.passes.any? { it.start_with?("News:") }, "#{type}: news checks ran: #{result.passes.inspect}")

      cmd = PodgenCLI::GenerateCommand.new(["typod"], {verbosity: :normal})
      cmd.define_singleton_method(:verify_ffmpeg!) { |_| nil } # no network/tools if the refusal regresses
      cmd.define_singleton_method(:preflight_network!) { |_| nil }
      cmd.define_singleton_method(:run_language_pipeline) { raise "language pipeline ran for type #{type}" }
      cmd.define_singleton_method(:generate_topics) { raise "news pipeline ran for type #{type}" }
      code = nil
      _, err = capture_io { code = cmd.run }

      assert_equal 1, code, type
      # Q-160 point 17: the refusal prints what any failed run prints (the
      # logged ERROR and the failure line), no extra "Error:" line first.
      refusal = "guidelines.md: unknown type '#{type}' (known: news, language)"
      lines = err.lines(chomp: true).grep(/unknown type/)
      assert_equal 2, lines.size, "#{type}: #{lines.inspect}"
      assert_match(/\A\[[^\]]*\] ERROR RuntimeError: #{Regexp.escape(refusal)}\z/, lines[0], type)
      assert_equal "✗ Pipeline failed: #{refusal}", lines[1], type
      # The scheduled run's log ends in the refusal, not the previous run's outcome.
      log_path = config.log_path(Date.today)
      assert File.exist?(log_path), "#{type}: no run log"
      assert_match(/\ARUN-OUTCOME status=error .*unknown type '#{type}' \(known: news, language\)\z/,
        File.readlines(log_path, chomp: true).last.sub(/\A\[[^\]]*\] /, ""), type)
    end
  ensure
    prev_root ? ENV["PODGEN_ROOT"] = prev_root : ENV.delete("PODGEN_ROOT")
  end

  # Q-117: a guidelines parser warning is printed before the logger exists;
  # it is re-emitted through the run logger, so RUN-OUTCOME counts it.
  def test_guidelines_bare_key_warning_counts_in_run_outcome
    prev_root = ENV["PODGEN_ROOT"]
    ENV["PODGEN_ROOT"] = @tmpdir
    podcast_dir = File.join(@tmpdir, "podcasts", "bkpod")
    FileUtils.mkdir_p(podcast_dir)
    File.write(File.join(podcast_dir, "guidelines.md"), "## Podcast\n- type: news\n- author\n## Format\nf\n## Tone\nt\n")
    require "podcast_config"
    log_path = PodcastConfig.new("bkpod").log_path(Date.today)

    cmd = PodgenCLI::GenerateCommand.new(["bkpod"], {verbosity: :quiet})
    cmd.define_singleton_method(:verify_ffmpeg!) { |_| nil }
    cmd.define_singleton_method(:preflight_network!) { |_| nil }
    cmd.define_singleton_method(:generate_topics) { ["t"] }
    cmd.define_singleton_method(:research_topics) { |_| [] }
    cmd.define_singleton_method(:inject_priority_links) { |r| [r, []] }
    cmd.define_singleton_method(:generate_script) { |*| {title: "T", segments: []} }
    cmd.define_singleton_method(:review_script) { |s, *| s }
    cmd.define_singleton_method(:produce_episodes) { |*| ["/x/pod.mp3"] }
    cmd.define_singleton_method(:finalize) { |*| nil }
    code = nil
    _, err = capture_io { code = cmd.run }

    assert_equal 0, code
    assert_includes err, "Warning: guidelines.md: Podcast: '- author' is missing a value"
    assert_equal "RUN-OUTCOME status=warn warnings=1 errors=0 first=Warning: guidelines.md: Podcast: " \
      "'- author' is missing a value (expected '- author: <value>'); ignored",
      File.readlines(log_path, chomp: true).last.sub(/\A\[[^\]]*\] /, "")
  ensure
    prev_root ? ENV["PODGEN_ROOT"] = prev_root : ENV.delete("PODGEN_ROOT")
  end

  # Q-164(12): on an interactive terminal the pre-logger stderr line is the
  # one the owner sees; the run log still records and counts it.
  def test_guidelines_warning_shows_once_on_an_interactive_terminal
    prev_root = ENV["PODGEN_ROOT"]
    ENV["PODGEN_ROOT"] = @tmpdir
    podcast_dir = File.join(@tmpdir, "podcasts", "bkpod")
    FileUtils.mkdir_p(podcast_dir)
    File.write(File.join(podcast_dir, "guidelines.md"), "## Podcast\n- type: news\n- author\n## Format\nf\n## Tone\nt\n")
    require "podcast_config"
    log_path = PodcastConfig.new("bkpod").log_path(Date.today)

    cmd = PodgenCLI::GenerateCommand.new(["bkpod"], {})
    cmd.define_singleton_method(:verify_ffmpeg!) { |_| nil }
    cmd.define_singleton_method(:preflight_network!) { |_| nil }
    cmd.define_singleton_method(:generate_topics) { ["t"] }
    cmd.define_singleton_method(:research_topics) { |_| [] }
    cmd.define_singleton_method(:inject_priority_links) { |r| [r, []] }
    cmd.define_singleton_method(:generate_script) { |*| {title: "T", segments: []} }
    cmd.define_singleton_method(:review_script) { |s, *| s }
    cmd.define_singleton_method(:produce_episodes) { |*| ["/x/pod.mp3"] }
    cmd.define_singleton_method(:finalize) { |*| nil }
    out, err = capture_io do
      [$stdout, $stderr].each { |io| io.define_singleton_method(:tty?) { true } }
      cmd.run
    end

    line = "Warning: guidelines.md: Podcast: '- author' is missing a value"
    shown = (out + err).lines.reject { |l| l.include?("RUN-OUTCOME") }
    assert_equal 1, shown.grep(/#{Regexp.escape(line)}/).size
    assert_includes err, line
    assert_equal 1, File.readlines(log_path).reject { |l| l.include?("RUN-OUTCOME") }.grep(/#{Regexp.escape(line)}/).size
    assert_match(/RUN-OUTCOME status=warn warnings=1 /, File.readlines(log_path).last)
  ensure
    prev_root ? ENV["PODGEN_ROOT"] = prev_root : ENV.delete("PODGEN_ROOT")
  end

  # --- verify_ffmpeg! ---

  def test_verify_ffmpeg_success
    cmd = build_command
    logger = StubGenLogger.new

    # Should not raise if ffmpeg is available
    if system("which ffmpeg > /dev/null 2>&1")
      cmd.send(:verify_ffmpeg!, logger) # no error
    else
      assert_raises(RuntimeError) { cmd.send(:verify_ffmpeg!, logger) }
    end
  end

  # --- preflight_network! (P1-13) ---

  def test_preflight_network_raises_before_any_phase_when_network_is_dead
    cmd = build_command
    logger = StubGenLogger.new

    Connectivity.stub(:preflight!, ->(**) { raise Connectivity::PreflightError, "no network: cannot resolve x" }) do
      err = assert_raises(Connectivity::PreflightError) { cmd.send(:preflight_network!, logger) }
      assert_includes err.message, "no network"
    end
  end

  def test_preflight_network_passes_when_connectivity_ok
    cmd = build_command
    logger = StubGenLogger.new

    Connectivity.stub(:preflight!, nil) do
      assert_nil cmd.send(:preflight_network!, logger)
    end
  end

  # --- inject_priority_links ---

  def test_inject_priority_links_returns_unchanged_when_no_links_file
    cmd = build_command
    cmd.instance_variable_set(:@dry_run, false)
    cmd.instance_variable_set(:@logger, StubGenLogger.new)

    # Point to nonexistent file — PriorityLinks will be empty
    config = Struct.new(:links_path).new(File.join(@tmpdir, "nonexistent_links.md"))
    cmd.instance_variable_set(:@config, config)

    research = [{ topic: "AI", findings: [{ title: "Article", url: "https://example.com" }] }]
    result_data, priority_urls = cmd.send(:inject_priority_links, research)

    assert_equal 1, result_data.length
    assert_equal "AI", result_data.first[:topic]
    assert_empty priority_urls
  end

  # CRPR r2 W1: a dead link (404) reaches neither research_data nor
  # priority_urls, and finalize consumes it; a transient one (502) stays.
  def test_priority_links_dead_link_consumed_without_injection_transient_stays
    cmd = build_command
    cmd.instance_variable_set(:@dry_run, false)
    cmd.instance_variable_set(:@logger, StubGenLogger.new)
    links_path = File.join(@tmpdir, "links.yml")
    config = Struct.new(:links_path, :primary_language, :history_path).new(links_path, "en", File.join(@tmpdir, "history.yml"))
    cmd.instance_variable_set(:@config, config)
    links = PriorityLinks.new(links_path)
    %w[https://live.example.com/a https://dead.example.com/b https://flaky.example.com/c].each { |u| links.add(u) }
    responses = {
      "live.example.com" => Struct.new(:code, :body) { def [](_) = nil }.new("200", "<title>Live</title>"),
      "dead.example.com" => Struct.new(:code, :body) { def [](_) = nil }.new("404", ""),
      "flaky.example.com" => Struct.new(:code, :body) { def [](_) = nil }.new("502", "")
    }

    research_data, priority_urls = Net::HTTP.stub(:start, ->(host, *_a, **_k) { responses.fetch(host) }) do
      cmd.send(:inject_priority_links, [])
    end

    assert_equal ["https://live.example.com/a"], priority_urls
    assert_equal ["https://live.example.com/a"], research_data.flat_map { |r| r[:findings].map { |f| f[:url] } }

    cmd.instance_variable_set(:@history, Object.new.tap { |h| h.define_singleton_method(:record!) { |**| nil } })
    cmd.instance_variable_set(:@base_name, "pod-2026-10-16")
    cmd.instance_variable_set(:@pipeline_start, Time.now)
    cmd.instance_variable_set(:@warnings, [])
    script = {title: "T", segments: [], sources: []}
    AudioAssembler.stub(:probe_duration, 60.0) do
      capture_io { cmd.send(:finalize, [File.join(@tmpdir, "pod-2026-10-16.mp3")], script, research_data, priority_urls) }
    end

    assert_equal ["https://flaky.example.com/c"], PriorityLinks.new(links_path).all.map { |e| e["url"] }
  end

  # CRPR r3 nit: when every queued link fails, no empty "Priority links"
  # topic reaches the script prompt or the history's covered topics.
  def test_inject_priority_links_all_failed_adds_no_topic
    cmd = build_command
    cmd.instance_variable_set(:@dry_run, false)
    cmd.instance_variable_set(:@logger, StubGenLogger.new)
    links_path = File.join(@tmpdir, "links.yml")
    cmd.instance_variable_set(:@config, Struct.new(:links_path).new(links_path))
    links = PriorityLinks.new(links_path)
    %w[https://dead.example.com/b https://flaky.example.com/c].each { |u| links.add(u) }
    responses = {
      "dead.example.com" => Struct.new(:code, :body) { def [](_) = nil }.new("404", ""),
      "flaky.example.com" => Struct.new(:code, :body) { def [](_) = nil }.new("502", "")
    }
    research = [{topic: "AI", findings: []}]

    research_data, priority_urls = Net::HTTP.stub(:start, ->(host, *_a, **_k) { responses.fetch(host) }) do
      cmd.send(:inject_priority_links, research)
    end

    assert_equal ["AI"], research_data.map { |r| r[:topic] }
    assert_empty priority_urls
  end

  # CRPR r3 nit: dead links are consumed only by finalize; a run that fails
  # before it leaves them queued.
  def test_run_failure_before_finalize_leaves_dead_link_queued
    cmd = runnable_command("news")
    cmd.singleton_class.remove_method(:inject_priority_links)
    links_path = File.join(@tmpdir, "links.yml")
    cmd.instance_variable_set(:@config, Struct.new(:type, :links_path).new("news", links_path))
    PriorityLinks.new(links_path).add("https://dead.example.com/b")
    cmd.singleton_class.send(:remove_method, :produce_episodes)
    cmd.define_singleton_method(:produce_episodes) { |*| raise "TTS quota" }
    dead = Struct.new(:code, :body) { def [](_) = nil }.new("404", "")

    code = nil
    Net::HTTP.stub(:start, ->(*_a, **_k) { dead }) { capture_io { code = cmd.run } }

    assert_equal 1, code
    # The link was fetched and classified dead — not merely never fetched.
    assert_equal ["https://dead.example.com/b"], cmd.instance_variable_get(:@dead_priority_urls)
    assert_equal ["https://dead.example.com/b"], PriorityLinks.new(links_path).all.map { |e| e["url"] }
  end

  def test_inject_priority_links_skips_on_dry_run
    cmd = build_command
    cmd.instance_variable_set(:@dry_run, true)
    cmd.instance_variable_set(:@logger, StubGenLogger.new)

    links_path = File.join(@tmpdir, "links.md")
    File.write(links_path, "- [Test](https://example.com) note\n")
    config = Struct.new(:links_path).new(links_path)
    cmd.instance_variable_set(:@config, config)

    research = [{ topic: "AI", findings: [] }]
    result_data, priority_urls = cmd.send(:inject_priority_links, research)

    assert_equal 1, result_data.length
    assert_empty priority_urls
  end

  # --- recent episodes reach the script prompt ---

  RECENT = [{ date: "2026-12-24", title: "T", segments: ["Closing"], closing: "Bye." }].freeze

  def script_step_command(history)
    cmd = build_command
    cmd.instance_variable_set(:@dry_run, false)
    cmd.instance_variable_set(:@today, Date.new(2026, 12, 25))
    cmd.instance_variable_set(:@guidelines, "G")
    cmd.instance_variable_set(:@warnings, [])
    cmd.instance_variable_set(:@logger, StubGenLogger.new)
    cmd.instance_variable_set(:@history, history)
    config = Object.new
    episodes_dir = @episodes_dir
    config.define_singleton_method(:episodes_dir) { episodes_dir }
    config.define_singleton_method(:name) { "show" }
    config.define_singleton_method(:script_path) { |_d| File.join(episodes_dir, "show-2026-12-25_script.md") }
    config.define_singleton_method(:links_enabled?) { false }
    cmd.instance_variable_set(:@config, config)
    cmd
  end

  def recent_history(recent)
    Object.new.tap { |h| h.define_singleton_method(:recent_scripts) { |dir, name| (dir && name == "show") ? recent : [] } }
  end

  def test_generate_script_passes_recent_episodes_to_script_agent
    cmd = script_step_command(recent_history(RECENT))
    calls = []
    fake_agent = Object.new.tap { |a| a.define_singleton_method(:generate) { |_data| { title: "T", segments: [] } } }

    ScriptAgent.stub(:new, ->(**kw) { (calls << kw) && fake_agent }) do
      cmd.send(:generate_script, ["Topic"], [], [])
      cmd.send(:regenerate_script_with_feedback, [], [], "- fix")
    end

    assert_equal [RECENT, RECENT], calls.map { |kw| kw[:recent_episodes] }
  end

  def test_run_date_reaches_topic_research_and_script_steps
    history = recent_history(RECENT)
    history.define_singleton_method(:recent_topics_summary) { nil }
    history.define_singleton_method(:recent_urls) { Set.new }
    cmd = script_step_command(history)
    config = cmd.instance_variable_get(:@config)
    config.define_singleton_method(:sources) { { "exa" => true } }
    kwargs = Hash.new { |h, k| h[k] = [] }
    topic_agent = Struct.new(:generate, :hn_queries).new(["Topic"], {})
    manager = Object.new.tap { |m| m.define_singleton_method(:research) { |ts| ts.map { |t| { topic: t, findings: [{ url: "https://e.x/1" }] } } } }
    script_agent = Object.new.tap { |a| a.define_singleton_method(:generate) { |_data| { title: "T", segments: [] } } }

    TopicAgent.stub(:new, ->(**kw) { (kwargs[:topic] << kw) && topic_agent }) do
      SourceManager.stub(:new, ->(**kw) { (kwargs[:research] << kw) && manager }) do
        ScriptAgent.stub(:new, ->(**kw) { (kwargs[:script] << kw) && script_agent }) do
          topics = cmd.send(:generate_topics)
          data = cmd.send(:research_topics, topics)
          cmd.send(:generate_script, topics, data, [])
          cmd.send(:regenerate_script_with_feedback, data, [], "- fix")
        end
      end
    end

    run_date = Date.new(2026, 12, 25)
    assert_equal [run_date], kwargs[:topic].map { |kw| kw[:date] }
    assert_equal [run_date], kwargs[:research].map { |kw| kw[:date] }
    assert_equal [run_date, run_date], kwargs[:script].map { |kw| kw[:date] }
  end

  def test_recent_script_summaries_unreadable_history_is_a_warning_not_a_failure
    history = Object.new.tap { |h| h.define_singleton_method(:recent_scripts) { |*| raise Psych::SyntaxError.new("h", 1, 1, 0, "bad", "ctx") } }
    cmd = script_step_command(history)

    assert_equal [], cmd.send(:recent_script_summaries)
    assert_equal 1, cmd.instance_variable_get(:@warnings).length
    assert_includes cmd.instance_variable_get(:@warnings).first, "recent episodes not read"
  end

  # --- P3-1: TopicAgent hn_queries reach the HN source ---

  def test_generate_then_research_threads_topic_agent_hn_queries_to_source_manager
    cmd = build_command
    cmd.instance_variable_set(:@dry_run, false)
    cmd.instance_variable_set(:@logger, StubGenLogger.new)
    cmd.instance_variable_set(:@history, Struct.new(:recent_topics_summary, :recent_urls).new(nil, Set.new))
    config = Struct.new(:episodes_dir, :sources).new(@episodes_dir, { "hackernews" => true })
    cmd.instance_variable_set(:@config, config)

    keywords = { "Long research topic October 2026" => "research topic" }
    fake_agent = Struct.new(:generate, :hn_queries).new(["Long research topic October 2026"], keywords)
    manager_kwargs = nil
    fake_manager = Object.new
    fake_manager.define_singleton_method(:research) { |topics| topics.map { |t| { topic: t, findings: [{ url: "https://e.x/1" }] } } }

    TopicAgent.stub(:new, fake_agent) do
      SourceManager.stub(:new, ->(**kw) { (manager_kwargs = kw) && fake_manager }) do
        topics = cmd.send(:generate_topics)
        cmd.send(:research_topics, topics)
      end
    end

    assert_equal keywords, manager_kwargs[:hn_queries]
  end

  # --- P7-0: every run ends its log with one RUN-OUTCOME line ---

  def test_run_news_with_warnings_ends_log_with_warn_outcome
    cmd = runnable_command("news")
    cmd.singleton_class.send(:remove_method, :produce_episodes)
    cmd.define_singleton_method(:produce_episodes) do |_script, _research|
      @logger.error("Language es failed: RuntimeError: x")
      @warnings << "Language es failed: RuntimeError: x"
      ["/x/pod-2026-10-10.mp3"]
    end
    code = nil
    capture_io { code = cmd.run }

    assert_equal 0, code
    assert_equal "RUN-OUTCOME status=warn warnings=1 errors=1 first=Language es failed: RuntimeError: x", last_log_line
  end

  # --- P31-1: a configured language without an episode ---

  def test_run_news_with_a_lost_language_exits_zero_with_an_error_outcome
    cmd = runnable_command("news")
    cmd.singleton_class.send(:remove_method, :produce_episodes)
    cmd.define_singleton_method(:produce_episodes) do |_script, _research|
      @lost_languages = ["es"]
      @logger.error("No episode for es: model m is not served by openai — change translation_model in guidelines.md")
      @warnings << "No episode for es: model m is not served by openai — change translation_model in guidelines.md"
      ["/x/pod-2026-10-10.mp3"]
    end
    code = nil
    capture_io { code = cmd.run }

    assert_equal 0, code, "the built episodes still ship"
    assert_equal "RUN-OUTCOME status=error warnings=1 errors=1 first=No episode for es: model m is not served by openai — " \
      "change translation_model in guidelines.md", last_log_line
  end

  def test_produce_episodes_names_a_model_not_served_once_without_a_trace
    cmd, = build_sl_en_command
    fake_voicer = Object.new
    fake_voicer.define_singleton_method(:voice) { |**| nil }
    not_served = ModelNotServedError.new(model: "gpt-5", vendor: "openai", fix: "change translation_model in guidelines.md")
    translator_new = ->(**) { Object.new.tap { |t| t.define_singleton_method(:translate) { |_| raise not_served } } }

    paths = nil
    Voicer.stub(:new, ->(**) { fake_voicer }) do
      TranslationAgent.stub(:new, translator_new) { capture_io { paths = cmd.send(:produce_episodes, sl_script, []) } }
    end

    line = "No episode for en: model gpt-5 is not served by openai — change translation_model in guidelines.md"
    assert_equal ["mypod-2026-01-15.mp3"], paths.map { |p| File.basename(p) }
    assert_equal [line], cmd.instance_variable_get(:@warnings)
    assert_equal ["en"], cmd.instance_variable_get(:@lost_languages)
    logged = cmd.instance_variable_get(:@logger).messages
    assert_equal 1, logged.count(line)
    assert_empty logged.grep(/\.rb:\d+:in /), "no trace for a sound request"
  end

  def test_produce_episodes_counts_any_failed_language_as_lost
    cmd, = build_sl_en_command
    fake_voicer = Object.new
    fake_voicer.define_singleton_method(:voice) { |**| nil }
    translator_new = ->(**) { Object.new.tap { |t| t.define_singleton_method(:translate) { |_| raise "boom" } } }

    Voicer.stub(:new, ->(**) { fake_voicer }) do
      TranslationAgent.stub(:new, translator_new) { capture_io { cmd.send(:produce_episodes, sl_script, []) } }
    end

    assert_equal ["Language en failed: boom"], cmd.instance_variable_get(:@warnings)
    assert_equal ["en"], cmd.instance_variable_get(:@lost_languages)
  end

  # --- P37-2: the renderings into the other languages run together ---

  def test_translations_start_concurrently_and_join_before_each_tts
    cmd, = build_four_language_command
    in_flight = {}
    voiced = []
    voicing = 0
    fake_voicer = Object.new
    fake_voicer.define_singleton_method(:voice) do |segments:, lang_code:, **|
      voicing += 1
      raise "two voicings at once" if voicing > 1
      voiced << [lang_code, segments.first[:text]]
      voicing -= 1
    end

    paths = nil
    Voicer.stub(:new, ->(**) { fake_voicer }) do
      TranslationAgent.stub(:new, latch_translator_new(3, in_flight, failing: "it")) do
        capture_io { paths = cmd.send(:produce_episodes, english_script, []) }
      end
    end

    assert_equal({"es" => true, "it" => true, "fr" => true}, in_flight, "all three in flight before any returns")
    assert_equal [["en", "Hello."], ["es", "x es"], ["fr", "x fr"]], voiced, "serial TTS, config order, rendered text"
    assert_equal ["mypod-2026-01-15.mp3", "mypod-2026-01-15-es.mp3", "mypod-2026-01-15-fr.mp3"],
      paths.map { |p| File.basename(p) }
    assert_equal ["Language it failed: boom it"], cmd.instance_variable_get(:@warnings)
    assert_equal ["it"], cmd.instance_variable_get(:@lost_languages)
  end

  def test_produce_episodes_keeps_each_language_log_block_contiguous
    cmd, = build_four_language_command
    log_path = File.join(@tmpdir, "run.log")
    cmd.instance_variable_set(:@logger, PodcastAgent::Logger.new(log_path: log_path, verbosity: :quiet))
    fake_voicer = Object.new
    fake_voicer.define_singleton_method(:voice) { |**| nil }
    in_flight = {}

    Voicer.stub(:new, ->(**) { fake_voicer }) do
      TranslationAgent.stub(:new, latch_translator_new(3, in_flight)) do
        capture_io { cmd.send(:produce_episodes, english_script, []) }
      end
    end

    fake_lines = File.readlines(log_path, chomp: true).grep(/\[Fake\]/).map { |l| l.sub(/\A\[[^\]]+\] /, "") }
    assert_equal({"es" => true, "it" => true, "fr" => true}, in_flight)
    assert_equal ["[Fake] start es", "[Fake] done es", "[Fake] start it", "[Fake] done it",
      "[Fake] start fr", "[Fake] done fr"], fake_lines
    log = File.read(log_path)
    assert_operator log.index("[Fake] done es"), :<, log.index("Episode ready (es)"), "es block before es is voiced"
    assert_operator log.index("Episode ready (es)"), :<, log.index("[Fake] start it"), "it block after es is voiced"
  end

  def test_produce_episodes_leaves_no_rendering_running_when_a_kill_escapes
    cmd, = build_four_language_command
    fake_voicer = Object.new
    fake_voicer.define_singleton_method(:voice) { |**| raise Interrupt }
    hung = ->(**) { Object.new.tap { |t| t.define_singleton_method(:translate) { |_| sleep } } }
    before = Thread.list

    Voicer.stub(:new, ->(**) { fake_voicer }) do
      TranslationAgent.stub(:new, hung) do
        assert_raises(Interrupt) { capture_io { cmd.send(:produce_episodes, english_script, []) } }
      end
    end

    assert_empty (Thread.list - before).select(&:alive?), "no rendering thread outlives the run"
  end

  def test_run_news_clean_ends_log_with_ok_outcome
    cmd = runnable_command("news")
    capture_io { cmd.run }

    assert_equal "RUN-OUTCOME status=ok warnings=0 errors=0", last_log_line
  end

  def test_run_news_failure_ends_log_with_error_outcome
    cmd = runnable_command("news")
    cmd.singleton_class.send(:remove_method, :generate_script)
    cmd.define_singleton_method(:generate_script) { |*| raise "TTS quota" }
    code = nil
    capture_io { code = cmd.run }

    assert_equal 1, code
    assert_equal "RUN-OUTCOME status=error warnings=0 errors=2 first=RuntimeError: TTS quota", last_log_line
  end

  def test_run_language_pipeline_outcome_counts_pipeline_warnings
    cmd = runnable_command("language")
    fake = Struct.new(:warnings, :refusal) { def run = 0 }.new(["Vocabulary annotation failed (RuntimeError: v)"])
    code = nil
    PodgenCLI::LanguagePipeline.stub(:new, fake) { capture_io { code = cmd.run } }

    assert_equal 0, code
    assert_equal "RUN-OUTCOME status=warn warnings=1 errors=0 first=Vocabulary annotation failed (RuntimeError: v)",
      last_log_line
  end

  # P34-10 (2): a pipeline exit without a logged error names its reason.
  def test_run_language_pipeline_refusal_is_named_by_the_outcome
    cmd = runnable_command("language")
    fake = Struct.new(:warnings, :refusal) { def run = 1 }.new([], "--image thumb is only valid with --url (YouTube)")
    code = nil
    PodgenCLI::LanguagePipeline.stub(:new, fake) { capture_io { code = cmd.run } }

    assert_equal 1, code
    assert_equal "RUN-OUTCOME status=error warnings=0 errors=0 first=--image thumb is only valid with --url (YouTube)",
      last_log_line
  end

  # Q-118 (P20-1): a generate killed by bin/podgen's INT/TERM trap (exit
  # 130/143 raises SystemExit) still ends its log with RUN-OUTCOME, so the
  # board does not read the killed run as OK; the exit is re-raised.
  def test_run_killed_by_term_trap_ends_log_with_error_outcome_and_reraises
    cmd = runnable_command("news")
    cmd.singleton_class.send(:remove_method, :generate_script) # no redefinition warning
    cmd.define_singleton_method(:generate_script) { |*| exit 143 }
    error = nil
    capture_io { error = assert_raises(SystemExit) { cmd.run } }

    assert_equal 143, error.status
    assert_equal "RUN-OUTCOME status=error warnings=0 errors=1 first=Run killed: SystemExit 143", last_log_line
  end

  def test_run_interrupt_without_trap_ends_log_with_error_outcome_and_reraises
    cmd = runnable_command("news")
    cmd.singleton_class.send(:remove_method, :research_topics)
    cmd.define_singleton_method(:research_topics) { |_| raise Interrupt }
    capture_io { assert_raises(Interrupt) { cmd.run } }

    assert_equal "RUN-OUTCOME status=error warnings=0 errors=1 first=Run killed: Interrupt", last_log_line
  end

  # Q-118 (P20-1): refusals in setup_pipeline after the logger exists end the
  # log with RUN-OUTCOME status=error (today: an option error exits 1 with no
  # outcome line, a missing guidelines.md raises ENOENT before any log; the
  # board keeps reading the previous run).
  def test_run_missing_guidelines_ends_log_with_error_outcome
    config = setup_refusal_pod("noguide", guidelines: nil)
    code = nil
    capture_io { code = PodgenCLI::GenerateCommand.new(["noguide"], {verbosity: :quiet}).run }

    assert_equal 1, code
    # Without guidelines the slot is unknowable (it reads the languages): the bare date's log.
    log_path = File.join(config.log_dir, "noguide-#{Date.today}.log")
    assert File.exist?(log_path), "no run log"
    assert_match(/\ARUN-OUTCOME status=error warnings=0 errors=1 first=Missing guidelines: /,
      File.readlines(log_path, chomp: true).last.sub(/\A\[[^\]]*\] /, ""))
  end

  def test_run_option_error_ends_log_with_error_outcome
    config = setup_refusal_pod("newsopt", guidelines: "## Podcast\n- type: news\n## Format\nf\n## Tone\nt\n")
    code = nil
    _, err = capture_io { code = PodgenCLI::GenerateCommand.new(["newsopt"], {verbosity: :quiet, file: "/x.mp3"}).run }

    assert_equal 1, code
    assert_includes err, "Error: --file is only supported for language pipeline podcasts (type: language)"
    assert_match(/\ARUN-OUTCOME status=error warnings=0 errors=0 first=--file is only supported for language /,
      refusal_log_last_line(config))
  end

  # P29-6: an option of the other pipeline is refused before any API call,
  # never silently ignored.
  def test_run_language_only_options_on_a_news_pod_are_refused
    {youtube: "--youtube", lingq: "--lingq", skip: "--skip", image: "--image", include_words: "--include",
     ask_trim: "--ask-trim", title: "--title", base_image: "--base-image", autotrim: "--autotrim"}.each_with_index do |(key, flag), i|
      config = setup_refusal_pod("newsonly#{i}", guidelines: "## Podcast\n- type: news\n## Format\nf\n## Tone\nt\n")
      code = nil
      _, err = capture_io { code = PodgenCLI::GenerateCommand.new(["newsonly#{i}"], {:verbosity => :quiet, key => true}).run }

      assert_equal 1, code, flag
      assert_includes err, "Error: #{flag} is only supported for language pipeline podcasts (type: language)"
      assert_match(/\ARUN-OUTCOME status=error warnings=0 errors=0 first=#{Regexp.escape(flag)} is only supported/, refusal_log_last_line(config))
    end
  end

  def test_run_from_script_on_a_language_pod_is_refused_before_the_pipeline
    config = setup_refusal_pod("langscript", guidelines: "## Podcast\n- type: language\n## Format\nf\n## Tone\nt\n")
    built = false
    code = nil
    cmd = PodgenCLI::GenerateCommand.new(["langscript"], {verbosity: :quiet, from_script: true, force: true})
    cmd.define_singleton_method(:run_language_pipeline) { (built = true) && 0 }
    _, err = capture_io { code = cmd.run }

    assert_equal 1, code
    refute built, "the language pipeline is never built"
    assert_includes err, "Error: --from-script is only supported for news pipeline podcasts (type: news)"
    assert_match(/\ARUN-OUTCOME status=error warnings=0 errors=0 first=--from-script is only supported/, refusal_log_last_line(config))
  end

  # --- trim modes (P26-2/P26-3) ---

  # One pod per refusal (a refusal releases its run lock: see
  # test_run_refusal_twice_for_the_same_pod_releases_the_run_lock).
  def trim_mode_refusal(argv)
    name = "trimopt#{@trim_pods = (@trim_pods || 0) + 1}"
    setup_refusal_pod(name, guidelines: "## Podcast\n- type: news\n## Format\nf\n## Tone\nt\n")
    code = nil
    _, err = capture_io { code = PodgenCLI::GenerateCommand.new([name, *argv], {verbosity: :quiet}).run }
    [code, err]
  end

  def test_initialize_ask_nothing_sets_the_option
    assert PodgenCLI::GenerateOptions.dry_parse(%w[pod --ask-nothing])[:ask_nothing]
  end

  def test_run_ask_nothing_with_a_skip_cut_flag_or_ask_trim_is_refused
    {
      %w[--ask-nothing --skip 10] => "--ask-nothing is mutually exclusive with --skip/--no-skip/--cut/--no-cut",
      %w[--ask-nothing --no-cut] => "--ask-nothing is mutually exclusive with --skip/--no-skip/--cut/--no-cut",
      %w[--ask-nothing --ask-trim] => "--ask-trim and --ask-nothing are mutually exclusive",
      %w[--ask-nothing --snip 1:00-1:10] => "--snip combines only with --ask-trim, not with --ask-nothing"
    }.each do |argv, message|
      code, err = trim_mode_refusal(argv)
      assert_equal 1, code, argv.join(" ")
      assert_includes err, "Error: #{message}", argv.join(" ")
    end
  end

  def test_initialize_ask_review_takes_an_integer_from_0_to_100
    assert_equal 80, PodgenCLI::GenerateOptions.dry_parse(%w[pod --ask-review 80])[:ask_review]
    assert_equal 0, PodgenCLI::GenerateOptions.dry_parse(%w[pod --ask-review 0])[:ask_review]
    assert_equal 100, PodgenCLI::GenerateOptions.dry_parse(%w[pod --ask-review 100])[:ask_review]
    [
      %w[pod --ask-review 101], %w[pod --ask-review -1], %w[pod --ask-review high], %w[pod --ask-review 7.5]
    ].each do |argv|
      assert_nil PodgenCLI::GenerateOptions.dry_parse(argv), argv.join(" ")
    end
  end

  def test_initialize_ask_review_without_n_sets_the_mode_with_the_show_default
    assert_equal true, PodgenCLI::GenerateOptions.dry_parse(%w[pod --ask-review])[:ask_review]
    assert_equal true, PodgenCLI::GenerateOptions.dry_parse(%w[pod --ask-review --force])[:ask_review]
  end

  # P29-7: --ask-review with no number in front of the show name does not
  # take the name as its number.
  def test_initialize_ask_review_before_the_show_name_without_n
    assert_equal true, PodgenCLI::GenerateOptions.dry_parse(%w[--ask-review pod])[:ask_review]
    assert_equal true, PodgenCLI::GenerateOptions.dry_parse(%w[--force --ask-review pod --date 2026-11-14])[:ask_review]
    assert_equal 70, PodgenCLI::GenerateOptions.dry_parse(%w[--ask-review 70 pod])[:ask_review]
    cmd = PodgenCLI::GenerateCommand.new(%w[--ask-review pod], {dry_run: true})
    assert_equal "pod", cmd.instance_variable_get(:@podcast_name)
    assert_equal true, cmd.instance_variable_get(:@options)[:ask_review]
    # After the show name a word in the number's place stays an error.
    assert_nil PodgenCLI::GenerateOptions.dry_parse(%w[pod --ask-review high])
  end

  def test_run_ask_review_without_n_and_another_mode_is_refused
    code, err = trim_mode_refusal(%w[--ask-nothing --ask-review])
    assert_equal 1, code
    assert_includes err, "Error: --ask-nothing and --ask-review are mutually exclusive"
  end

  def test_initialize_ask_review_out_of_range_is_a_usage_error
    error = assert_raises(OptionParser::InvalidArgument) do
      PodgenCLI::GenerateCommand.new(%w[pod --ask-review 101], {})
    end
    assert_includes error.message, "--ask-review 101 (an integer 0-100)"
  end

  def test_run_ask_review_with_another_mode_or_a_trim_flag_is_refused
    {
      %w[--ask-review 80 --ask-nothing] => "--ask-nothing and --ask-review are mutually exclusive",
      %w[--ask-trim --ask-review 80] => "--ask-trim and --ask-review are mutually exclusive",
      %w[--ask-review 80 --skip 10] => "--ask-review is mutually exclusive with --skip/--no-skip/--cut/--no-cut",
      %w[--ask-review 0 --no-skip] => "--ask-review is mutually exclusive with --skip/--no-skip/--cut/--no-cut",
      %w[--ask-review 80 --snip 1:00-1:10] => "--snip combines only with --ask-trim, not with --ask-review"
    }.each do |argv, message|
      code, err = trim_mode_refusal(argv)
      assert_equal 1, code, argv.join(" ")
      assert_includes err, "Error: #{message}", argv.join(" ")
    end
  end

  def test_run_refusal_twice_for_the_same_pod_releases_the_run_lock
    setup_refusal_pod("relock", guidelines: "## Podcast\n- type: news\n## Format\nf\n## Tone\nt\n")
    2.times do |i|
      code = nil
      _, err = capture_io do
        code = PodgenCLI::GenerateCommand.new(%w[relock --ask-nothing --skip 10], {verbosity: :quiet}).run
      end
      assert_equal 1, code, "refusal #{i + 1}"
      assert_includes err, "Error: --ask-nothing is mutually exclusive", "refusal #{i + 1}"
      refute_includes err, "is in progress on 'relock'", "refusal #{i + 1}"
    end
  end

  # P37-9: revocab and vocab edit hold the same lock, so the refusal names
  # every possible holder, not a running generate alone.
  def test_run_refused_by_a_held_run_lock_names_every_holder
    config = setup_refusal_pod("heldlock", guidelines: "## Podcast\n- type: news\n## Format\nf\n## Tone\nt\n")
    config.ensure_directories!
    lock_path = File.join(File.dirname(config.episodes_dir), "run.lock")
    code = nil
    err = nil
    File.open(lock_path, File::RDWR | File::CREAT) do |lock|
      lock.flock(File::LOCK_EX)
      _, err = capture_io { code = PodgenCLI::GenerateCommand.new(%w[heldlock], {verbosity: :quiet}).run }
    end

    assert_equal 1, code
    assert_includes err, "generate refused: a generate run, or revocab / vocab edit / vocab clear, " \
      "is in progress on 'heldlock' (it holds #{lock_path})"
  end

  def test_run_ask_trim_refusal_message_is_unchanged
    code, err = trim_mode_refusal(%w[--ask-trim --cut 10])
    assert_equal 1, code
    assert_includes err, "Error: --ask-trim is mutually exclusive with --skip/--no-skip/--cut/--no-cut"
  end

  # Q-140 (P19-4): the commit writes history.yml strictly; a corrupt file
  # stops the run before any paid step, not after the episode is produced
  # and moved into place (today: the run proceeds and reads it as empty).
  def test_run_news_corrupt_history_fails_before_any_phase
    cmd = owner_data_command("news")
    File.write(cmd.instance_variable_get(:@config).history_path, "not: a list\n")
    cmd.singleton_class.send(:remove_method, :generate_topics)
    cmd.define_singleton_method(:generate_topics) { raise "topics ran against an unreadable history" }
    code = nil
    capture_io { code = cmd.run }

    assert_equal 1, code
    assert_match(/RUN-OUTCOME status=error .*history\.yml: expected Array, got Hash/, last_log_line)
  end

  # Q-140 (P19-4): a language run also writes excluded_urls.yml mid-run (a
  # gone source, an [x] at the listening prompt) after archiving and
  # downloading; a corrupt file stops it before the pipeline starts.
  def test_run_language_corrupt_excluded_urls_fails_before_the_pipeline
    cmd = owner_data_command("language")
    File.write(cmd.instance_variable_get(:@config).excluded_urls_path, "not: a list\n")
    built = false
    code = nil
    PodgenCLI::LanguagePipeline.stub(:new, ->(**) { (built = true) and Struct.new(:warnings, :refusal) { def run = 0 }.new([]) }) do
      capture_io { code = cmd.run }
    end

    assert_equal 1, code
    refute built, "language pipeline started against an unreadable excluded_urls.yml"
    assert_match(/excluded_urls\.yml: expected Array, got Hash/, last_log_line)
  end

  # Only the ledgers refuse an existing empty file: a hand-emptied
  # excluded_urls.yml is a list with nothing in it.
  def test_run_language_empty_excluded_urls_passes_preflight
    cmd = owner_data_command("language")
    File.write(cmd.instance_variable_get(:@config).excluded_urls_path, "")
    built = false
    PodgenCLI::LanguagePipeline.stub(:new, ->(**) { (built = true) and Struct.new(:warnings, :refusal) { def run = 0 }.new([]) }) do
      capture_io { cmd.run }
    end

    assert built, "an empty excluded_urls.yml stopped the run"
  end

  def test_run_empty_history_fails_preflight
    cmd = owner_data_command("news")
    File.write(cmd.instance_variable_get(:@config).history_path, "")
    code = nil
    capture_io { code = cmd.run }

    assert_equal 1, code
    assert_match(/history\.yml exists but is empty/, last_log_line)
  end

  def test_run_news_clean_owner_data_passes_preflight
    cmd = owner_data_command("news")
    File.write(cmd.instance_variable_get(:@config).excluded_urls_path, "not: a list\n") # news never writes it
    capture_io { cmd.run }

    assert_equal "RUN-OUTCOME status=ok warnings=0 errors=0", last_log_line
  end

  def test_run_outcome_counts_logged_library_warnings
    cmd = runnable_command("news")
    cmd.singleton_class.send(:remove_method, :research_topics)
    cmd.define_singleton_method(:research_topics) do |_|
      @logger.warning("[ResearchAgent] Warning: Failed to research 'x' after 3 attempts: 401")
      []
    end
    capture_io { cmd.run }

    assert_equal "RUN-OUTCOME status=warn warnings=1 errors=0 " \
      "first=[ResearchAgent] Warning: Failed to research 'x' after 3 attempts: 401", last_log_line
  end

  def test_generate_topics_fallback_to_queue_is_a_run_warning
    cmd = build_command
    cmd.instance_variable_set(:@dry_run, false)
    cmd.instance_variable_set(:@logger, StubGenLogger.new)
    cmd.instance_variable_set(:@warnings, [])
    cmd.instance_variable_set(:@history, Struct.new(:recent_topics_summary).new(nil))
    cmd.instance_variable_set(:@config, Struct.new(:queue_topics).new(["q1"]))

    topics = TopicAgent.stub(:new, ->(**) { raise "401 revoked" }) { cmd.send(:generate_topics) }

    assert_equal ["q1"], topics
    assert_equal ["Topic generation failed (RuntimeError: 401 revoked), fell back to queue.yml"],
      cmd.instance_variable_get(:@warnings)
  end

  def test_generate_topics_missing_queue_is_one_counted_error
    [true, false].each do |dry_run|
      cmd = runnable_command("news")
      cmd.singleton_class.send(:remove_method, :generate_topics)
      cmd.instance_variable_set(:@dry_run, dry_run)
      cmd.instance_variable_set(:@guidelines, "g")
      cmd.instance_variable_set(:@history, Struct.new(:recent_topics_summary).new(nil))
      cmd.instance_variable_set(:@config, Struct.new(:type, :queue_topics).new("news", nil))
      code = nil
      TopicAgent.stub(:new, ->(**) { raise "401 revoked" }) { capture_io { code = cmd.run } }

      assert_equal 1, code, "dry_run=#{dry_run}"
      assert_match(/status=error .* first=RuntimeError: no queue\.yml topics/, last_log_line, "dry_run=#{dry_run}")
    end
  end

  # --- P8-1: minimum-research guard (Q-69) ---

  def test_run_news_topic_without_findings_dropped_from_script_input_with_warning
    cmd = researching_command({ "t1" => [{ title: "A", url: "https://e.x/a", summary: "s" }], "t2" => [] })
    script_input = nil
    cmd.singleton_class.send(:remove_method, :generate_script)
    cmd.define_singleton_method(:generate_script) { |_t, research, _p| (script_input = research) && { title: "T", segments: [] } }
    code = run_with_fake_sources(cmd)

    assert_equal 0, code
    assert_equal ["t1"], script_input.map { |r| r[:topic] }
    assert_includes cmd.instance_variable_get(:@warnings), "Warning: topic 't2' dropped — no research findings"
    assert_match(/\ARUN-OUTCOME status=warn warnings=1 /, last_log_line)
  end

  def test_run_news_topic_missing_from_research_counts_as_dropped
    cmd = researching_command({ "t1" => [{ title: "A", url: "https://e.x/a", summary: "s" }] }, topics: %w[t1 t2])
    run_with_fake_sources(cmd)

    assert_includes cmd.instance_variable_get(:@warnings), "Warning: topic 't2' dropped — no research findings"
  end

  def test_run_news_no_findings_for_any_topic_fails_before_script_agent
    cmd = researching_command({ "t1" => [], "t2" => [] })
    script_called = false
    cmd.singleton_class.send(:remove_method, :generate_script)
    cmd.define_singleton_method(:generate_script) { |*| (script_called = true) && { title: "T", segments: [] } }
    code = run_with_fake_sources(cmd)

    assert_equal 1, code
    refute script_called, "ScriptAgent must not run without research findings"
    assert File.read(@log_path).match?(/END Research \(/), "the Research phase is closed before the fatal"
    assert_match(/\ARUN-OUTCOME status=error .*first=RuntimeError: no research findings for any topic/, last_log_line)
  end

  def test_language_pipeline_warnings_reader_exposes_collected_warnings
    pipeline = PodgenCLI::LanguagePipeline.allocate
    pipeline.instance_variable_set(:@warnings, ["w1"])
    assert_equal ["w1"], pipeline.warnings
  end

  # parse_saved_script + strip_trailing_link_list extracted into LegacyScriptParser;
  # see test_legacy_script_parser.rb

  # --- save_script_debug writes JSON alongside markdown ---

  def test_save_script_debug_writes_canonical_json_alongside_md
    cmd = build_command
    script = {
      title: "Episode",
      segments: [
        { name: "News", text: "Big story.", sources: [{ title: "S1", url: "https://example.com/1" }] },
        { name: "Wrap-Up", text: "Thanks." }
      ],
      sources: [{ title: "S1", url: "https://example.com/1" }]
    }
    md_path = File.join(@episodes_dir, "ep_script.md")
    cmd.send(:save_script_debug, script, md_path, StubGenLogger.new,
             links_config: { show: true, position: "inline" })

    json_path = ScriptArtifact.json_path_for(md_path)
    assert File.exist?(json_path), "Expected JSON written next to markdown"

    parsed = ScriptArtifact.read(json_path)
    assert_equal "Episode", parsed[:title]
    # Per-segment sources preserved in JSON (not stripped like markdown round-trip)
    assert_equal [{ title: "S1", url: "https://example.com/1" }], parsed[:segments][0][:sources]
  end

  # P18-10 pin: the saved pair is exactly the renderer's markdown (with the
  # links config) and the artifact's pretty JSON; the save is logged.
  def test_save_script_debug_pair_bytes_and_log_pinned
    cmd = build_command
    script = {
      title: "Episode",
      segments: [{ name: "News", text: "Big story.", sources: [{ title: "S1", url: "https://example.com/1" }] }],
      sources: [{ title: "S1", url: "https://example.com/1" }]
    }
    links = { show: true, position: "inline" }
    md_path = File.join(@tmpdir, "fresh", "ep_script.md")
    logger = StubGenLogger.new
    cmd.send(:save_script_debug, script, md_path, logger, links_config: links)

    assert_equal ScriptRenderer.render(script, links_config: links), File.read(md_path)
    assert_equal JSON.pretty_generate(ScriptArtifact.serialize(script)),
                 File.read(ScriptArtifact.json_path_for(md_path))
    assert_equal ["Script saved to #{md_path}"], logger.messages
  end

  # write_sources extracted into ScriptRenderer; see test_script_renderer.rb

  # --- primary language from config (P7-6) ---

  def test_produce_episodes_sl_primary_names_sl_bare_and_en_suffixed
    cmd, config = build_sl_en_command
    voiced = []
    translated_to = []
    fake_voicer = Object.new
    fake_voicer.define_singleton_method(:voice) { |output_path:, lang_code:, **| voiced << [File.basename(output_path), lang_code] }
    translator_new = lambda do |target_language:, **|
      translated_to << target_language
      Object.new.tap { |t| t.define_singleton_method(:translate) { |s| s.merge(title: "EN #{s[:title]}") } }
    end

    paths = nil
    Voicer.stub(:new, ->(**) { fake_voicer }) do
      TranslationAgent.stub(:new, translator_new) do
        capture_io { paths = cmd.send(:produce_episodes, sl_script, []) }
      end
    end

    assert_equal [["mypod-2026-01-15.mp3", "sl"], ["mypod-2026-01-15-en.mp3", "en"]], voiced
    assert_equal ["en"], translated_to, "the primary (sl) script is voiced as-is; only en is translated"
    assert_equal %w[mypod-2026-01-15.mp3 mypod-2026-01-15-en.mp3], paths.map { |p| File.basename(p) }
    assert File.exist?(File.join(config.episodes_dir, "mypod-2026-01-15-en_script.md"))
  end

  # A non-primary language script gets the reviewer's language-neutral
  # mechanical fixes before it is voiced; findings are logged, the language
  # still ships and the primary script is untouched.
  def test_produce_episodes_language_script_gets_mechanical_fixes_before_voicing
    cmd, = build_sl_en_command
    voiced = {}
    fake_voicer = Object.new
    fake_voicer.define_singleton_method(:voice) { |segments:, lang_code:, **| voiced[lang_code] = segments.map { |s| s[:text] } }
    translator_new = lambda do |**|
      Object.new.tap do |t|
        t.define_singleton_method(:translate) { |s| s.merge(segments: [{ name: "Intro", text: "Good **day**. [pause] Hello." }]) }
      end
    end
    primary = { title: "Naslov", segments: [{ name: "Uvod", text: "Dober **dan**." }], sources: [] }

    Voicer.stub(:new, ->(**) { fake_voicer }) do
      TranslationAgent.stub(:new, translator_new) { capture_io { cmd.send(:produce_episodes, primary, []) } }
    end

    assert_equal ["Good day. Hello."], voiced["en"]
    assert_equal ["Dober **dan**."], voiced["sl"], "the primary script is the review's business, not this check's"
    assert_empty cmd.instance_variable_get(:@lost_languages)
    messages = cmd.instance_variable_get(:@logger).messages
    assert_includes messages, "  WARNING (en): [markdown] Markdown formatting stripped from segment text [auto-fixed]"
    assert_includes messages, "  WARNING (en): [stage_direction] Stage direction removed from segment text [auto-fixed]"
  end

  def test_non_primary_language_uses_its_own_pls_when_present
    cmd, config = build_sl_en_command
    File.write(File.join(config.podcast_dir, "pronunciation.pls"), "<lexicon/>")
    File.write(File.join(config.podcast_dir, "pronunciation-en.pls"), "<lexicon/>")
    File.write(File.join(config.podcast_dir, "pronunciation-sl.pls"), "<lexicon/>")

    assert_equal({ "sl" => "pronunciation.pls", "en" => "pronunciation-en.pls" }, voiced_pls_files(cmd))
  end

  def test_non_primary_language_without_its_own_pls_uses_the_configured_file
    cmd, config = build_sl_en_command
    File.write(File.join(config.podcast_dir, "pronunciation.pls"), "<lexicon/>")

    assert_equal({ "sl" => "pronunciation.pls", "en" => "pronunciation.pls" }, voiced_pls_files(cmd))
  end

  def voiced_pls_files(cmd)
    pls = {}
    fake_voicer = Object.new
    fake_voicer.define_singleton_method(:voice) { |pronunciation_pls_path:, lang_code:, **| pls[lang_code] = File.basename(pronunciation_pls_path.to_s) }
    translator = Object.new.tap { |t| t.define_singleton_method(:translate) { |s| s } }
    Voicer.stub(:new, ->(**) { fake_voicer }) do
      TranslationAgent.stub(:new, ->(**) { translator }) do
        capture_io { cmd.send(:produce_episodes, sl_script, []) }
      end
    end
    pls
  end

  def test_finalize_sl_primary_records_sl_and_en_language_keys
    cmd, config = build_sl_en_command
    recorded = nil
    history = Object.new
    history.define_singleton_method(:record!) { |**kw| recorded = kw }
    cmd.instance_variable_set(:@history, history)
    cmd.instance_variable_set(:@base_name, "mypod-2026-01-15")
    cmd.instance_variable_set(:@pipeline_start, Time.now)
    cmd.instance_variable_set(:@warnings, [])
    paths = %w[mypod-2026-01-15 mypod-2026-01-15-en].map { |b| File.join(config.episodes_dir, "#{b}.mp3") }

    AudioAssembler.stub(:probe_duration, 61.0) do
      capture_io { cmd.send(:finalize, paths, sl_script, [], []) }
    end

    assert_equal %w[sl en], recorded[:languages].keys
  end

  # P34-10 (3): the summary and RUN-OUTCOME count the same warnings; a
  # library warning (Logger#warning) alone used to leave the summary at ✓.
  def test_finalize_with_only_library_warnings_reports_with_warnings
    cmd, config = build_sl_en_command
    logger = cmd.instance_variable_get(:@logger)
    logger.define_singleton_method(:logged_warnings) { ["Source x down"] }
    cmd.instance_variable_set(:@history, Object.new.tap { |h| h.define_singleton_method(:record!) { |**| nil } })
    cmd.instance_variable_set(:@base_name, "mypod-2026-01-15")
    cmd.instance_variable_set(:@pipeline_start, Time.now)
    cmd.instance_variable_set(:@warnings, [])
    paths = %w[mypod-2026-01-15 mypod-2026-01-15-en].map { |b| File.join(config.episodes_dir, "#{b}.mp3") }

    AudioAssembler.stub(:probe_duration, 61.0) { capture_io { cmd.send(:finalize, paths, sl_script, [], []) } }

    assert_includes logger.messages, "\u26A0 2 episode(s) produced (with warnings)"
    assert_includes logger.messages, "  - Source x down"
    refute_includes logger.messages, "\u2713 2 episode(s) produced"
  end

  # --- P19-8 (Q-158): the first-attempt review bundle ---

  BLOCKER_ISSUE = {severity: "BLOCKER", check: "fact", segment: "Uvod", message: "Wrong date", auto_fixed: false}.freeze
  RESEARCH = [{topic: "t", findings: [{title: "A", url: "https://ex.com/a", summary: "s"}]}].freeze

  # reviews: one issues list per review call; each review returns the script
  # it was given (the reviewer reports, it does not rewrite).
  def review_with(cmd, reviews)
    calls = 0
    reviewer = Object.new
    reviewer.define_singleton_method(:review) do |script|
      issues = reviews[calls] || []
      calls += 1
      {script: script, issues: issues, passed: issues.none? { |i| i[:severity] == "BLOCKER" }}
    end
    regenerated = 0
    cmd.define_singleton_method(:regenerate_script_with_feedback) do |*|
      regenerated += 1
      {title: "Retry #{regenerated}", segments: [{name: "Uvod", text: "Znova."}], sources: []}
    end
    ScriptReviewer.stub(:new, ->(**) { reviewer }) do
      cmd.send(:review_script, sl_script, RESEARCH, ["https://ex.com/p"])
    end
  end

  def bundle_path(config)
    File.join(File.dirname(config.episodes_dir), "debug", "mypod-2026-01-15_review_attempt1.json")
  end

  def test_review_script_unfixed_blocker_on_first_attempt_writes_recall_bundle
    require_relative "../../scripts/reviewer_recall"
    cmd, config = build_sl_en_command

    review_with(cmd, [[BLOCKER_ISSUE], []])

    path = bundle_path(config)
    bundle = JSON.parse(File.read(path))
    assert_equal %w[name date script research_data priority_urls default_issues], bundle.keys
    assert_equal "mypod-2026-01-15", bundle["name"]
    assert_equal "2026-01-15", bundle["date"]
    assert_equal "Naslov", bundle["script"]["title"]
    assert_equal ["https://ex.com/p"], bundle["priority_urls"]
    assert_equal [{"severity" => "BLOCKER", "check" => "fact", "segment" => "Uvod", "message" => "Wrong date"}],
      bundle["default_issues"]
    loaded = ReviewerRecall.load_bundle(path)
    assert_equal 1, ReviewerRecall.blockers(loaded[:default_issues])
    assert_equal "https://ex.com/a", loaded[:research_data].first[:findings].first[:url]
    assert_includes cmd.instance_variable_get(:@logger).messages, "Review bundle saved: #{path}"
  end

  # Q-107 (P20-7): unresolved blockers are one degradation, one counted
  # line; each blocker's message is in the log, not in the count.
  def test_review_script_unresolved_blockers_count_one_warning
    cmd, _config = build_sl_en_command
    two = [BLOCKER_ISSUE, BLOCKER_ISSUE.merge(message: "Wrong weekday")]

    review_with(cmd, [two, two, two])

    assert_equal ["Script review: 2 unresolved blocker(s) after 2 retries"], cmd.instance_variable_get(:@warnings)
    messages = cmd.instance_variable_get(:@logger).messages
    assert_includes messages, "  unresolved blocker: Wrong date"
    assert_includes messages, "  unresolved blocker: Wrong weekday"
  end

  # P31-3: the outcome line counts the times the review sent the script back.
  def test_review_script_counts_its_rewrites_for_the_outcome_line
    cmd, _config = build_sl_en_command

    review_with(cmd, [[BLOCKER_ISSUE], [BLOCKER_ISSUE], []])

    assert_equal 2, cmd.instance_variable_get(:@review_rewrites)
  end

  def test_run_news_outcome_line_carries_the_rewrite_count
    cmd = runnable_command("news")
    cmd.singleton_class.send(:remove_method, :review_script)
    cmd.define_singleton_method(:review_script) do |s, *|
      @review_rewrites = 1
      s
    end
    capture_io { cmd.run }

    assert_equal "RUN-OUTCOME status=ok warnings=0 errors=0 rewrites=1", last_log_line
  end

  def test_review_script_bundle_save_failure_counts_one_warning
    cmd, _config = build_sl_en_command

    AtomicWriter.stub(:write, ->(*) { raise Errno::EACCES, "debug" }) do
      review_with(cmd, [[BLOCKER_ISSUE], []])
    end

    msg = "Warning: review bundle not saved: Errno::EACCES: Permission denied - debug"
    assert_equal [msg], cmd.instance_variable_get(:@warnings)
    assert_equal 1, cmd.instance_variable_get(:@logger).messages.count(msg)
  end

  def test_review_script_clean_first_review_writes_no_bundle
    cmd, config = build_sl_en_command

    review_with(cmd, [[]])

    refute File.exist?(File.dirname(bundle_path(config))), "a clean review leaves no debug artifact"
  end

  def test_review_script_second_blocker_attempt_keeps_the_first_bundle
    cmd, config = build_sl_en_command

    review_with(cmd, [[BLOCKER_ISSUE], [BLOCKER_ISSUE.merge(message: "Still wrong")], []])

    bundle = JSON.parse(File.read(bundle_path(config)))
    assert_equal "Naslov", bundle["script"]["title"], "attempt 1's script, not the retry's"
    assert_equal ["Wrong date"], bundle["default_issues"].map { |i| i["message"] }
    assert_equal ["mypod-2026-01-15_review_attempt1.json"], Dir.children(File.dirname(bundle_path(config)))
  end

  private

  def sl_script
    { title: "Naslov", segments: [{ name: "Uvod", text: "Dober dan." }], sources: [] }
  end

  def english_script
    { title: "Title", segments: [{ name: "Intro", text: "Hello." }], sources: [] }
  end

  def build_four_language_command
    require "podcast_config"
    FileUtils.mkdir_p(File.join(@tmpdir, "podcasts", "mypod"))
    File.write(File.join(@tmpdir, "podcasts", "mypod", "guidelines.md"),
      "## Podcast\n- name: mypod\n- language:\n  - en\n  - es\n  - it\n  - fr\n")
    ENV["PODGEN_ROOT"] = @tmpdir
    config = PodcastConfig.new("mypod")
    FileUtils.mkdir_p(config.episodes_dir)
    cmd = build_command
    cmd.instance_variable_set(:@config, config)
    cmd.instance_variable_set(:@logger, StubGenLogger.new)
    cmd.instance_variable_set(:@options, {verbosity: :quiet})
    cmd.instance_variable_set(:@today, Date.new(2026, 1, 15))
    cmd.instance_variable_set(:@warnings, [])
    [cmd, config]
  end

  # A fake TranslationAgent.new whose translate waits (up to a second) until
  # `expected` renderings have started; in_flight[code] records whether they
  # all had. Each logs one line before and one after the wait.
  def latch_translator_new(expected, in_flight, failing: nil)
    mutex = Mutex.new
    arrived = ConditionVariable.new
    started = []
    lambda do |target_language:, logger:, **|
      Object.new.tap do |agent|
        agent.define_singleton_method(:translate) do |_script|
          logger.log("[Fake] start #{target_language}")
          all = mutex.synchronize do
            started << target_language
            arrived.broadcast
            deadline = Time.now + 1
            arrived.wait(mutex, deadline - Time.now) while started.size < expected && Time.now < deadline
            started.size >= expected
          end
          in_flight[target_language] = all
          logger.log("[Fake] done #{target_language}")
          raise "boom #{target_language}" if target_language == failing

          {title: "T #{target_language}", segments: [{name: "S", text: "x #{target_language}"}], sources: []}
        end
      end
    end
  end

  def build_sl_en_command
    require "podcast_config"
    FileUtils.mkdir_p(File.join(@tmpdir, "podcasts", "mypod"))
    File.write(File.join(@tmpdir, "podcasts", "mypod", "guidelines.md"),
      "## Podcast\n- name: mypod\n- language:\n  - sl\n  - en\n")
    ENV["PODGEN_ROOT"] = @tmpdir
    config = PodcastConfig.new("mypod")
    FileUtils.mkdir_p(config.episodes_dir)
    cmd = build_command
    cmd.instance_variable_set(:@config, config)
    cmd.instance_variable_set(:@logger, StubGenLogger.new)
    cmd.instance_variable_set(:@options, {verbosity: :quiet})
    cmd.instance_variable_set(:@today, Date.new(2026, 1, 15))
    cmd.instance_variable_set(:@warnings, [])
    [cmd, config]
  end

  class StubGenLogger
    attr_reader :messages

    def initialize = @messages = []
    def log(msg) = @messages << msg
    def error(msg) = @messages << msg
    def phase_start(_) = nil
    def phase_end(_) = nil
    def logged_warnings = []
  end

  def build_command
    PodgenCLI::GenerateCommand.allocate
  end

  # A command past setup_pipeline whose phases are stubbed: run's own control
  # flow (and its RUN-OUTCOME line) is what's exercised.
  def runnable_command(type)
    cmd = build_command
    @log_path = File.join(@tmpdir, "run.log")
    cmd.instance_variable_set(:@options, {verbosity: :quiet})
    cmd.instance_variable_set(:@dry_run, false)
    cmd.instance_variable_set(:@podcast_name, "pod")
    cmd.instance_variable_set(:@config, Struct.new(:type).new(type))
    cmd.instance_variable_set(:@logger, PodcastAgent::Logger.new(log_path: @log_path, verbosity: :quiet))
    cmd.instance_variable_set(:@lock_file, File.open(File.join(@tmpdir, "run.lock"), File::RDWR | File::CREAT))
    cmd.instance_variable_set(:@warnings, [])
    cmd.define_singleton_method(:setup_pipeline) { nil }
    cmd.define_singleton_method(:verify_ffmpeg!) { |_| nil }
    cmd.define_singleton_method(:preflight_network!) { |_| nil }
    cmd.define_singleton_method(:preflight_owner_data!) { nil }
    cmd.define_singleton_method(:generate_topics) { ["t"] }
    cmd.define_singleton_method(:research_topics) { |_| [] }
    cmd.define_singleton_method(:inject_priority_links) { |r| [r, []] }
    cmd.define_singleton_method(:generate_script) { |*| {title: "T", segments: []} }
    cmd.define_singleton_method(:review_script) { |s, *| s }
    cmd.define_singleton_method(:produce_episodes) { |*| ["/x/pod-2026-10-10.mp3"] }
    cmd.define_singleton_method(:finalize) { |*| nil }
    cmd
  end

  # runnable_command with the real owner-data preflight over temp files.
  def owner_data_command(type)
    cmd = runnable_command(type)
    cmd.singleton_class.send(:remove_method, :preflight_owner_data!)
    config = Struct.new(:type, :history_path, :excluded_urls_path)
      .new(type, File.join(@tmpdir, "history.yml"), File.join(@tmpdir, "excluded_urls.yml"))
    cmd.instance_variable_set(:@config, config)
    cmd
  end

  # runnable_command with the real research_topics; run it inside
  # run_with_fake_sources so SourceManager.new yields a fake
  # returning `findings_by_topic` (a topic absent from the hash is absent
  # from the research data, as when every source failed).
  def run_with_fake_sources(cmd)
    code = nil
    SourceManager.stub(:new, ->(**) { @fake_sources }) { capture_io { code = cmd.run } }
    code
  end

  def researching_command(findings_by_topic, topics: findings_by_topic.keys)
    cmd = runnable_command("news")
    cmd.singleton_class.send(:remove_method, :research_topics)
    cmd.singleton_class.send(:remove_method, :generate_topics)
    cmd.define_singleton_method(:generate_topics) { topics }
    cmd.instance_variable_set(:@config, Struct.new(:type, :episodes_dir, :sources).new("news", @episodes_dir, {}))
    cmd.instance_variable_set(:@history, Struct.new(:recent_urls).new(Set.new))
    manager = Object.new
    manager.define_singleton_method(:research) { |_| findings_by_topic.map { |t, f| { topic: t, findings: f } } }
    @fake_sources = manager
    cmd
  end

  # A podcast dir under a temp PODGEN_ROOT (teardown deletes the variable).
  def setup_refusal_pod(name, guidelines:)
    ENV["PODGEN_ROOT"] = @tmpdir
    podcast_dir = File.join(@tmpdir, "podcasts", name)
    FileUtils.mkdir_p(podcast_dir)
    File.write(File.join(podcast_dir, "guidelines.md"), guidelines) if guidelines
    require "podcast_config"
    PodcastConfig.new(name)
  end

  def refusal_log_last_line(config)
    log_path = config.log_path(Date.today)
    assert File.exist?(log_path), "no run log"
    File.readlines(log_path, chomp: true).last.sub(/\A\[[^\]]*\] /, "")
  end

  def last_log_line
    File.readlines(@log_path, chomp: true).last.sub(/\A\[[^\]]*\] /, "")
  end
end
