# frozen_string_literal: true

require_relative "../test_helper"
require "r2_publisher"
require "regen_cache"

class TestR2Publisher < Minitest::Test
  ENV_KEYS = %w[R2_ACCESS_KEY_ID R2_SECRET_ACCESS_KEY R2_ENDPOINT R2_BUCKET].freeze

  def setup
    @tmpdir = Dir.mktmpdir("podgen_r2_pub")
    @episodes_dir = File.join(@tmpdir, "episodes")
    FileUtils.mkdir_p(@episodes_dir)
    @uploads_path = File.join(@tmpdir, "uploads.yml")
    RegenCache.reset!

    @saved_env = ENV_KEYS.each_with_object({}) { |k, h| h[k] = ENV[k] }
    ENV_KEYS.each { |k| ENV[k] = "test_value_for_#{k}" }
  end

  def teardown
    FileUtils.rm_rf(@tmpdir)
    RegenCache.reset!
    @saved_env.each { |k, v| ENV[k] = v }
  end

  def test_success_returns_synced_true_and_no_errors
    seed_ep("ep-2026-01-15")
    config = stub_config
    publisher = build_publisher(config: config, runner: ->(*) { true })

    result = nil
    capture_io { result = publisher.run }

    assert result.success?
    assert result.synced
    assert_empty result.errors
  end

  def test_sync_args_bound_deletions
    seed_ep("ep-2026-01-15")
    calls = []
    publisher = build_publisher(config: stub_config, runner: ->(env:, args:) {
      calls << args
      true
    })

    capture_io { publisher.run }

    args = calls.first
    assert_equal "25", args[args.index("--max-delete") + 1]
  end

  # P37-3: a log file gets one stats line per interval, not progress frames.
  def test_no_progress_flag_when_stdout_not_a_tty
    seed_ep("ep-2026-01-15")
    args = sync_args { publisher_for_args.run }

    refute_includes args, "--progress"
    assert_includes args, "--stats-one-line"
    assert_equal "NOTICE", args[args.index("--stats-log-level") + 1]
  end

  def test_progress_flag_when_stdout_is_a_tty
    seed_ep("ep-2026-01-15")
    args = sync_args do
      $stdout.define_singleton_method(:tty?) { true }
      publisher_for_args.run
    end

    assert_includes args, "--progress"
    refute_includes args, "--stats-one-line"
  end

  # P37-3: size + md5 from the bucket listing decide what ships; comparing
  # modification times read one object's metadata per file and re-stamped
  # every rebuilt page.
  def test_sync_compares_by_checksum
    seed_ep("ep-2026-01-15")
    args = sync_args { publisher_for_args.run }

    assert_equal 1, args.count("--checksum")
  end

  def test_quiet_sync_has_neither_progress_nor_stats_flags
    seed_ep("ep-2026-01-15")
    args = sync_args { publisher_for_args(options: {verbosity: :quiet}).run }

    refute_includes args, "--progress"
    refute_includes args, "--stats-one-line"
  end

  def test_sync_args_include_site_thumbnails
    seed_ep("ep-2026-01-15")
    calls = []
    publisher = build_publisher(config: stub_config, runner: ->(env:, args:) {
      calls << args
      true
    })

    capture_io { publisher.run }

    args = calls.first
    assert(args.each_cons(2).include?(["--filter", "+ site/**/*_thumb.*"]), args.inspect)
    assert(args.each_cons(2).include?(["--filter", "+ site/**/*_cover.*"]), args.inspect)
  end

  # P37-5: rclone applies every --include before any --exclude, so an
  # --exclude cannot narrow an include. Ordered --filter rules keep the
  # in-progress `<base>_concat.mp3` and AtomicWriter's `*.tmp.*` names
  # (which the cover/thumb/favicon globs match) out of the bucket: the
  # excludes first, the include globs next, everything else last.
  def test_sync_args_exclude_in_progress_files_before_any_include
    seed_ep("ep-2026-01-15")
    calls = []
    publisher = build_publisher(config: stub_config, runner: ->(env:, args:) {
      calls << args
      true
    })

    capture_io { publisher.run }

    args = calls.first
    refute_includes args, "--include", "no --include: it would win over the excludes"
    rules = args.each_cons(2).filter_map { |flag, value| value if flag == "--filter" }
    assert_equal ["- *_concat.mp3", "- {{#{R2Publisher::TEMP_NAME_REGEX}}}"], rules.first(2), rules.inspect
    assert_equal R2Publisher::INCLUDE_GLOBS.map { |g| "+ #{g}" }, rules[2, R2Publisher::INCLUDE_GLOBS.size]
    assert_equal "- **", rules.last
  end

  # The temp-name rule matches the shapes the writers into the synced
  # directories really produce, and no other name containing `.tmp.`.
  # rclone anchors an unrooted rule at a path-segment start and the end.
  def test_temp_name_rule_matches_writer_temp_shapes_only
    rule = Regexp.new("(\\A|/)#{R2Publisher::TEMP_NAME_REGEX}\\z")
    temp = [
      "feed.xml.tmp.4242.0a1b2c3d",                       # AtomicWriter
      "site/en/episodes/show-2026-01-15.html.tmp.77.deadbeef",
      "episodes/show-2026-01-15.srt.tmp.4242",            # SubtitleGenerator
      "site/en/episodes/show-2026-01-15_thumb.jpg.tmp"    # SiteGenerator thumbnail
    ]
    kept = [
      "site/en/episodes/my.tmp.notes-2026-01-15.html",
      "site/en/episodes/show.tmp.1_cover.jpg",
      "site/en/episodes/show.tmp.2026_thumb.jpg",
      "feed.xml.tmp.4242.0a1b2c3d.html",
      "episodes/show-2026-01-15.mp3"
    ]
    temp.each { |path| assert_match rule, path }
    kept.each { |path| refute_match rule, path }
  end

  def test_sync_args_max_delete_option_overrides_the_bound
    seed_ep("ep-2026-01-15")
    calls = []
    publisher = build_publisher(config: stub_config, runner: ->(env:, args:) {
      calls << args
      true
    },
      options: { max_delete: 400 })

    capture_io { publisher.run }

    args = calls.first
    assert_equal 1, args.count("--max-delete")
    assert_equal "400", args[args.index("--max-delete") + 1]
  end

  def test_refuses_sync_when_local_episodes_fewer_than_history_rows
    seed_ep("ep-2026-01-15")
    write_history(%w[2026-01-14 2026-01-15])
    synced = false
    regen = false
    publisher = build_publisher(config: stub_config, runner: ->(**) { synced = true })
    result = nil

    RegenCache.stub(:ensure_regen, ->(*) { regen = true }) do
      _out, err = capture_io { result = publisher.run }
      assert_includes err, @episodes_dir
      assert_includes err, File.join(@tmpdir, "history.yml")
    end

    refute synced, "no sync may run with episodes missing on disk"
    refute regen, "the feed is not rebuilt from a short scan"
    refute result.synced
    assert_equal :episodes_missing, result.errors.first[:type]
  end

  def test_sync_allowed_when_several_history_rows_share_a_date_with_fewer_mp3s
    seed_ep("ep-2026-01-15")
    write_history(%w[2026-01-15 2026-01-15 2026-01-15])
    publisher = build_publisher(config: stub_config, runner: ->(**) { true })
    result = nil

    capture_io { result = publisher.run }

    assert result.synced
  end

  def test_refuses_sync_when_history_exists_but_is_empty
    seed_ep("ep-2026-01-15")
    File.write(File.join(@tmpdir, "history.yml"), "")
    synced = false
    publisher = build_publisher(config: stub_config, runner: ->(**) { synced = true })
    result = nil

    capture_io { result = publisher.run }

    refute synced
    assert_equal :episodes_missing, result.errors.first[:type]
    assert_includes result.errors.first[:message], "history.yml"
  end

  def test_rclone_failure_sets_rclone_failed_error
    seed_ep("ep-2026-01-15")
    config = stub_config
    publisher = build_publisher(config: config, runner: ->(*) { false })

    result = nil
    capture_io { result = publisher.run }

    refute result.success?
    refute result.synced
    assert_equal :rclone_failed, result.errors.first[:type]
  end

  def test_missing_env_returns_missing_env_error
    ENV["R2_BUCKET"] = nil
    config = stub_config
    publisher = build_publisher(config: config, runner: ->(*) { true })

    result = nil
    capture_io { result = publisher.run }

    refute result.success?
    refute result.synced
    assert_equal :missing_env, result.errors.first[:type]
    assert_includes result.errors.first[:message], "R2_BUCKET"
  end

  def test_rclone_missing_returns_rclone_missing_error
    config = stub_config
    publisher = build_publisher(config: config, runner: ->(*) { true }, rclone_available: false)

    result = nil
    capture_io { result = publisher.run }

    refute result.success?
    assert_equal :rclone_missing, result.errors.first[:type]
  end

  def test_dry_run_does_not_tweet
    seed_ep("ep-#{recent_date(1)}")
    config = stub_config(twitter_enabled: true)
    tweets = []
    publisher = build_publisher(
      config: config,
      runner: ->(*) { true },
      twitter_agent: stub_twitter_agent(tweets),
      options: { dry_run: true }
    )

    capture_io { publisher.run }

    assert_empty tweets
  end

  def test_run_skip_tweets_syncs_without_tweeting
    seed_ep("ep-#{recent_date(1)}")
    config = stub_config(twitter_enabled: true)
    tweets = []
    synced = false
    publisher = build_publisher(
      config: config,
      runner: ->(*) { synced = true },
      twitter_agent: stub_twitter_agent(tweets),
      options: { skip_tweets: true }
    )

    result = nil
    capture_io { result = publisher.run }

    assert synced
    assert result.synced
    assert_empty tweets
  end

  def test_tweets_new_episodes_on_success_when_twitter_enabled
    seed_ep("ep-#{recent_date(1)}")
    config = stub_config(twitter_enabled: true)
    tweets = []
    publisher = build_publisher(
      config: config,
      runner: ->(*) { true },
      twitter_agent: stub_twitter_agent(tweets)
    )

    capture_io { publisher.run }

    assert_equal 1, tweets.length, "should tweet the one new ep"
  end

  # A corrupt uploads.yml used to read as {}: every recent episode looked
  # untweeted, the tweet went out, then the strict record raised — a
  # duplicate tweet live and untracked, repeated every publish.
  def test_tweets_corrupt_ledger_posts_nothing_and_names_the_file
    ["[not: a: map", "- a\n- b\n"].each do |corrupt|
      File.write(@uploads_path, corrupt)
      seed_ep("ep-#{recent_date(1)}")
      tweets = []
      publisher = build_publisher(
        config: stub_config(twitter_enabled: true),
        runner: ->(*) { true },
        twitter_agent: stub_twitter_agent(tweets)
      )

      result = nil
      _out, err = capture_io { result = publisher.run }

      assert_empty tweets, "no tweet may go out against an unreadable ledger (#{corrupt.inspect})"
      assert_includes err, @uploads_path
      assert_equal 0, result.tweets_posted
      assert result.synced, "the sync itself went through"
      # Q-152 point 1: the same error shape LingQ and YouTube return.
      assert_equal [:publisher_crash], result.errors.map { it[:type] }
      assert_includes result.errors.first[:message], @uploads_path
      assert_equal corrupt, File.read(@uploads_path), "the corrupt ledger is never rewritten"
    end
  end

  def test_does_not_tweet_when_twitter_disabled
    seed_ep("ep-#{recent_date(1)}")
    config = stub_config(twitter_enabled: false)
    tweets = []
    publisher = build_publisher(
      config: config,
      runner: ->(*) { true },
      twitter_agent: stub_twitter_agent(tweets)
    )

    capture_io { publisher.run }

    assert_empty tweets
  end

  def test_does_not_tweet_when_rclone_failed
    seed_ep("ep-#{recent_date(1)}")
    config = stub_config(twitter_enabled: true)
    tweets = []
    publisher = build_publisher(
      config: config,
      runner: ->(*) { false },
      twitter_agent: stub_twitter_agent(tweets)
    )

    capture_io { publisher.run }

    assert_empty tweets, "no tweets when sync failed"
  end

  # Regression: --date used to be ignored on the R2 path (same bug as
  # YouTube and LingQ). The rclone sync itself stays wholesale by design,
  # but the Twitter side-effect must respect the filter — otherwise
  # `publish <pod> --date X` would tweet about every untweeted episode.
  def test_episode_id_filters_tweets_to_matching_episode
    target_date = recent_date(2)
    seed_ep("ep-#{recent_date(3)}")
    seed_ep("ep-#{target_date}")
    seed_ep("ep-#{recent_date(1)}")
    config = stub_config(twitter_enabled: true)
    tweets = []
    publisher = build_publisher(
      config: config,
      runner: ->(*) { true },
      twitter_agent: stub_twitter_agent(tweets),
      episode_id: target_date
    )

    capture_io { publisher.run }

    assert_equal 1, tweets.length
    assert_match(/ep-#{target_date}/, tweets.first)
  end

  # Q-159 (2): the sync stays show-wide by design, so an episode id must not
  # read as a scoped upload — the run says what the id scopes.
  def test_run_with_episode_id_says_sync_is_show_wide
    seed_ep("ep-2026-01-15")
    calls = []
    runner = lambda do |env:, args:|
      calls << args
      true
    end
    publisher = build_publisher(config: stub_config, runner: runner, episode_id: "2026-01-15")

    out, = capture_io { publisher.run }

    assert_match(/R2 sync is show-wide .*2026-01-15 scopes the tweets only/, out)
    assert_includes calls.first, "+ episodes/*.mp3"
  end

  # Q-160 point 10: a wrong explicit id is a failed run, as on LingQ and
  # YouTube — refused before the sync, nothing goes up.
  def test_run_with_unmatched_episode_id_refuses_before_sync
    seed_ep("ep-2026-01-15")
    calls = []
    publisher = build_publisher(config: stub_config, runner: ->(**kw) { calls << kw }, episode_id: "2026-01-16")

    result = nil
    _out, err = capture_io { result = publisher.run }

    assert_empty calls, "no sync for an id that matches no episode"
    refute result.synced
    assert_equal [:no_match], result.errors.map { it[:type] }
    assert_includes err, "No episode found matching '2026-01-16'"
  end

  def test_run_without_episode_id_prints_no_scope_line
    seed_ep("ep-2026-01-15")
    out, = capture_io { build_publisher(config: stub_config, runner: ->(*) { true }).run }

    refute_match(/show-wide/, out)
  end

  def test_calls_regen_cache_once_per_pod
    seed_ep("ep-2026-01-15")
    config = stub_config
    regen_calls = 0
    publisher = build_publisher(config: config, runner: ->(*) { true })
    publisher.define_singleton_method(:regenerate!) { regen_calls += 1 }

    capture_io { publisher.run }
    capture_io { build_publisher(config: config, runner: ->(*) { true }).tap { |p| p.define_singleton_method(:regenerate!) { regen_calls += 1 } }.run }

    assert_equal 1, regen_calls, "RegenCache memo must skip regen on second call for same pod"
  end

  # P18-10 pin: the tweet selection (scan_eligible_episodes) and status's
  # tweet-stall dates (StatusCommand#announced_episode_dates) apply one
  # language filter, for every shape of the `## Twitter` languages value.
  def test_announced_language_filter_tweets_and_status_agree_pinned
    require "cli/status_command"
    %w[pod-2026-10-01 pod-2026-10-02-es pod-2026-10-03-it].each do |b|
      File.write(File.join(@episodes_dir, "#{b}.mp3"), "x")
      File.write(File.join(@episodes_dir, "#{b}_transcript.md"), "# T\n")
    end
    config = StubR2Config.new(episodes_dir: @episodes_dir)
    config.define_singleton_method(:language_for_episode) { |b| b[/-(es|it)\z/, 1] || "en" }
    publisher = build_publisher(config: config, runner: ->(*) { true })
    status = PodgenCLI::StatusCommand.new([], {})
    {:all => %w[01 02 03], nil => %w[01], [] => %w[01], %w[es] => %w[02],
     %w[es it] => %w[02 03], "es" => %w[02], "en,es" => %w[01 02]}.each do |langs, days|
      dates = days.map { |d| Date.new(2026, 10, d.to_i) }
      tweeted = publisher.send(:scan_eligible_episodes, Date.new(2026, 1, 1), langs)
      assert_equal dates, tweeted.map { |ep| EpisodeFiltering.parse_date(ep[:base_name]) }, "tweets #{langs.inspect}"
      assert_equal dates, status.send(:announced_episode_dates, config, langs), "status #{langs.inspect}"
    end
  end

  def test_regen_failure_warning_prints_even_when_quiet
    # Pins the PublisherShared consolidation choice: a failed site/feed
    # regen is a skippable failure that must be VISIBLE regardless of
    # verbosity (previously R2/LingQ gated it behind :verbose).
    require "cli/rss_command"
    publisher = build_publisher(config: stub_config, runner: ->(*) { true },
      options: {verbosity: :quiet})

    err = nil
    PodgenCLI::RssCommand.stub(:new, ->(*) { raise "regen exploded" }) do
      _out, err = capture_io { publisher.send(:regenerate!) }
    end

    assert_match(/site\/feed regen failed/, err)
    assert_match(/RuntimeError/, err)
  end

  # P36-6: SRT captions referenced by the feed ship with the bucket.
  def test_sync_includes_srt_captions
    assert_includes R2Publisher::INCLUDE_GLOBS, "episodes/*.srt"
  end

  # P36-6: the regen before a sync writes missing SRTs from the timing
  # files BEFORE the feed is built, so the feed can reference them.
  def test_regenerate_writes_missing_srts_before_the_feed
    require "cli/rss_command"
    require "site_generator"
    seed_ep("ep-2026-01-15")
    File.write(File.join(@episodes_dir, "ep-2026-01-15_timestamps.json"),
      JSON.generate({ "version" => 1, "reconciled" => true, "segments" => [{ "start" => 0.0, "end" => 1.0, "text" => "Hi." }] }))
    srt = File.join(@episodes_dir, "ep-2026-01-15.srt")
    seen_at_feed = nil
    fake_rss = Object.new
    fake_rss.define_singleton_method(:run) do
      seen_at_feed = File.exist?(srt)
      0
    end
    fake_site = Object.new
    fake_site.define_singleton_method(:generate) { nil }

    publisher = build_publisher(config: stub_config, runner: ->(*) { true }, options: {verbosity: :quiet})
    PodgenCLI::RssCommand.stub(:new, ->(*) { fake_rss }) do
      SiteGenerator.stub(:new, ->(**) { fake_site }) do
        capture_io { publisher.send(:regenerate!) }
      end
    end

    assert_equal true, seen_at_feed, "the srt exists when the feed is generated"
  end

  # P37-9: a dry run writes no caption files.
  def test_regenerate_on_a_dry_run_writes_no_srt
    require "cli/rss_command"
    require "site_generator"
    seed_ep("ep-2026-01-15")
    File.write(File.join(@episodes_dir, "ep-2026-01-15_timestamps.json"),
      JSON.generate({ "version" => 1, "reconciled" => true, "segments" => [{ "start" => 0.0, "end" => 1.0, "text" => "Hi." }] }))
    fake_rss = Object.new
    fake_rss.define_singleton_method(:run) { 0 }
    fake_site = Object.new
    fake_site.define_singleton_method(:generate) { nil }

    publisher = build_publisher(config: stub_config, runner: ->(*) { true }, options: {verbosity: :quiet, dry_run: true})
    PodgenCLI::RssCommand.stub(:new, ->(*) { fake_rss }) do
      SiteGenerator.stub(:new, ->(**) { fake_site }) do
        capture_io { publisher.send(:regenerate!) }
      end
    end

    assert_empty Dir.glob(File.join(@episodes_dir, "*.srt*"))
  end

  private

  StubR2Config = Struct.new(:episodes_dir, :name, :base_url, :image,
    :transcription_language, :_twitter, keyword_init: true) do
    def initialize(episodes_dir:, name: "test_pod", base_url: "https://example.com",
                   image: nil, transcription_language: "en", _twitter: nil)
      super
    end
    def twitter_enabled? = !_twitter.nil?
    def twitter_config = _twitter
    def primary_language = transcription_language
    def language_for_episode(_) = transcription_language
    def site_episode_url(b) = "#{base_url}/site/episodes/#{b}.html"
  end

  def stub_config(twitter_enabled: false)
    tw = twitter_enabled ? { since: 30, template: "{title}", languages: :all } : nil
    StubR2Config.new(
      episodes_dir: @episodes_dir,
      name: "test_pod",
      base_url: "https://example.com",
      transcription_language: "en",
      _twitter: tw
    )
  end

  # Tweet eligibility uses a rolling window (Date.today - twitter[:since]),
  # so tweet tests must seed dates relative to today — hardcoded dates age
  # out of the window and turn the assertions into time bombs.
  def recent_date(days_ago)
    (Date.today - days_ago).iso8601
  end

  def write_history(dates)
    File.write(File.join(@tmpdir, "history.yml"), dates.map { |d| { "date" => d, "title" => "t", "topics" => [] } }.to_yaml)
  end

  def seed_ep(base)
    File.write(File.join(@episodes_dir, "#{base}.mp3"), "x" * 100)
    File.write(File.join(@episodes_dir, "#{base}_transcript.md"), "# Title #{base}\n\nDescription text\n\n## Transcript\n\nBody.\n")
  end

  def build_publisher(config:, runner:, twitter_agent: nil, options: {}, rclone_available: true, episode_id: nil)
    R2Publisher.new(
      config: config,
      options: options,
      runner: runner,
      twitter_agent: twitter_agent,
      tracker_path: @uploads_path,
      rclone_available: rclone_available,
      episode_id: episode_id
    )
  end

  # The rclone argv of the run made inside the block (stdout captured, so
  # not a terminal unless the block says otherwise).
  def sync_args
    @sync_calls = []
    capture_io { yield }
    @sync_calls.first
  end

  def publisher_for_args(options: {})
    build_publisher(config: stub_config, options: options, runner: ->(env:, args:) {
      @sync_calls << args
      true
    })
  end

  def stub_twitter_agent(tweets)
    agent = Object.new
    agent.define_singleton_method(:post_episode) do |title:, **_|
      tweets << title
      "tw_#{tweets.length}"
    end
    agent
  end
end
