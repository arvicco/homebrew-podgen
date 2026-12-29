# frozen_string_literal: true

require "open3"
require "date"
require_relative "regen_cache"
require_relative "upload_tracker"
require_relative "transcript_parser"
require_relative "episode_filtering"
require_relative "yaml_loader"
require_relative "episode_scanner"
require_relative "publisher_shared"

# Syncs a podcast's public-facing files (mp3s, feed, site) to Cloudflare R2
# and posts tweets for newly-uploaded episodes (when Twitter is configured).
#
# Extracted from PublishCommand#publish_to_r2 + #tweet_new_episodes so that
# UploadsCommand can drive R2/LingQ/YT through a uniform Result-returning
# interface and so RegenCache memoization works across them in-process.
class R2Publisher
  include PublisherShared

  # Deletions one sync may make before rclone stops and exits non-zero: an
  # ordinary publish deletes a handful of files (a scrapped episode and its
  # pages); an emptied or moved output tree would delete the whole mirror.
  # `options[:max_delete]` overrides it for a deliberate bulk change.
  MAX_DELETE = 25

  # NB: scan_episodes (PublisherShared) scopes only tweet_new_episodes (and
  # refuses an episode id that matches nothing) — the rclone sync runs
  # against INCLUDE_GLOBS wholesale and is intentionally not episode-scoped.
  REQUIRED_ENV = %w[R2_ACCESS_KEY_ID R2_SECRET_ACCESS_KEY R2_ENDPOINT R2_BUCKET].freeze
  INCLUDE_GLOBS = [
    "episodes/*.mp3",
    "episodes/*.html",
    "episodes/*.srt",
    "feed.xml",
    "feed-*.xml",
    "site/*.html",
    "site/**/*.html",
    "site/**/*_cover.*",
    "site/**/*_thumb.*",
    "site/style.css",
    "site/custom.css",
    "site/favicon.*"
  ].freeze
  # Files written in place while a generate or regen runs (P37-5): the
  # temp names AtomicWriter (`.tmp.<pid>.<8 hex>`), SubtitleGenerator
  # (`.tmp.<pid>`) and the site thumbnail (`.tmp`) write next to their
  # target, as an rclone regex (a glob cannot say "digits only").
  TEMP_NAME_REGEX = '[^/]*\.tmp(\.[0-9]+(\.[0-9a-f]{8})?)?'
  EXCLUDE_GLOBS = ["*_concat.mp3", "{{#{TEMP_NAME_REGEX}}}"].freeze

  Result = Struct.new(:synced, :tweets_posted, :errors, keyword_init: true) do
    def success? = errors.empty?
    def failed? = !success?
  end

  # `runner:` invoked as `runner.call(env: Hash, args: Array)` returning truthy on success;
  #   defaults to a real `system(env, *args)` call.
  # `twitter_agent:` injectable for tests; in production lazy-loaded from agents/twitter_agent.
  # `rclone_available:` injectable boolean; nil means "actually probe via Open3".
  def initialize(config:, options: {}, runner: nil, twitter_agent: nil, tracker_path: nil, rclone_available: nil, episode_id: nil)
    @config = config
    @options = options
    @runner = runner
    @twitter_agent = twitter_agent
    @tracker_path = tracker_path
    @rclone_available_override = rclone_available
    @episode_id = episode_id
  end

  def run
    unless rclone_available?
      msg = "rclone is not installed. Install with: brew install rclone"
      $stderr.puts msg
      return Result.new(synced: false, tweets_posted: 0,
                        errors: [{ type: :rclone_missing, message: msg }])
    end

    missing = REQUIRED_ENV.select { |var| ENV[var].nil? || ENV[var].empty? }
    unless missing.empty?
      msg = "Missing required environment variables: #{missing.join(', ')}"
      $stderr.puts msg
      $stderr.puts "Set them in .env or podcasts/#{@config.name}/.env"
      return Result.new(synced: false, tweets_posted: 0,
                        errors: [{ type: :missing_env, message: msg }])
    end

    if @episode_id && scan_episodes.empty?
      msg = "No episode found matching '#{@episode_id}'"
      $stderr.puts msg
      return Result.new(synced: false, tweets_posted: 0, errors: [{ type: :no_match, message: msg }]) # a wrong id is a failed run, as on LingQ/YouTube
    end

    if (msg = missing_episodes_message)
      $stderr.puts msg
      return Result.new(synced: false, tweets_posted: 0, errors: [{ type: :episodes_missing, message: msg }])
    end

    RegenCache.ensure_regen(@config) { regenerate! }

    success = run_rclone_sync
    unless success
      $stderr.puts "rclone failed."
      return Result.new(synced: false, tweets_posted: 0,
                        errors: [{ type: :rclone_failed, message: "rclone sync exited non-zero" }])
    end

    print_urls

    @tweet_errors = []
    # skip_tweets: the uploads batch syncs files for a pod whose uploads.yml
    # is missing, but posts nothing that ledger would have deduplicated.
    tweets_posted = (@options[:dry_run] || @options[:skip_tweets]) ? 0 : tweet_new_episodes

    Result.new(synced: true, tweets_posted: tweets_posted, errors: @tweet_errors)
  end

  private

  def rclone_available?
    return @rclone_available_override unless @rclone_available_override.nil?
    _out, _err, status = Open3.capture3("rclone", "--version")
    status.success?
  rescue Errno::ENOENT
    false
  end

  # The feed is rebuilt from the local mp3 scan before the sync, so an
  # episodes dir that lost files would publish a shorter feed and delete
  # the mirror's copies. Compared by distinct dates: several history rows
  # can share one date. A history.yml that is unreadable or empty refuses
  # too; a missing one (a new show) does not.
  def missing_episodes_message
    history_path = File.join(File.dirname(@config.episodes_dir), "history.yml")
    rows = YamlLoader.load(history_path, default: [], raise_on_error: true, empty: :raise)
    history_dates = rows.filter_map { |r| r["date"].to_s if r.is_a?(Hash) && r["date"] }.uniq
    mp3_dates = EpisodeFiltering.all_episodes(@config.episodes_dir)
      .filter_map { |f| File.basename(f)[/\d{4}-\d{2}-\d{2}/] }.uniq
    return nil if mp3_dates.size >= history_dates.size

    "R2 sync refused: #{@config.episodes_dir} holds mp3s for #{mp3_dates.size} episode dates but " \
      "#{history_path} lists #{history_dates.size} — restore the episodes before publishing"
  rescue RuntimeError => e # fatal for the sync: YamlLoader's strict-read error (corrupt or emptied history.yml)
    "R2 sync refused: #{e.message}"
  end

  def run_rclone_sync
    source_dir = File.dirname(@config.episodes_dir) # output/<podcast>/
    dest = "r2:#{ENV['R2_BUCKET']}/#{@config.name}/"

    includes = INCLUDE_GLOBS.dup
    includes << @config.image if @config.respond_to?(:image) && @config.image

    args = ["rclone", "sync", source_dir, dest]
    # P37-5: rclone applies every --include before any --exclude, so the
    # in-progress `<base>_concat.mp3` and the writers' temp names are
    # kept out by ordered --filter rules: these excludes, the includes, then
    # everything else. rclone neither sends nor deletes an excluded name, so
    # one already in the bucket stays until removed by hand.
    EXCLUDE_GLOBS.each { |f| args.push("--filter", "- #{f}") }
    includes.each { |f| args.push("--filter", "+ #{f}") }
    args.push("--filter", "- **")
    args.push("--max-delete", (@options[:max_delete] || MAX_DELETE).to_s)
    # P37-3: size + md5 (the listing's ETag) decide what ships. A modtime
    # compare read every object's metadata with its own request, and the
    # site, rebuilt before each sync, re-stamped every unchanged page.
    args.push("--checksum")
    args.push("--dry-run") if @options[:dry_run]
    args.push("-v") if @options[:verbosity] == :verbose
    # P37-3: progress frames only on a terminal; into a log file they were
    # nearly all of its bytes. Elsewhere one stats line per interval.
    unless @options[:verbosity] == :quiet
      args.push(*($stdout.tty? ? ["--progress"] : ["--stats-one-line", "--stats-log-level", "NOTICE"]))
    end

    env = {
      "RCLONE_CONFIG_R2_TYPE" => "s3",
      "RCLONE_CONFIG_R2_PROVIDER" => "Cloudflare",
      "RCLONE_CONFIG_R2_ACCESS_KEY_ID" => ENV["R2_ACCESS_KEY_ID"],
      "RCLONE_CONFIG_R2_SECRET_ACCESS_KEY" => ENV["R2_SECRET_ACCESS_KEY"],
      "RCLONE_CONFIG_R2_ENDPOINT" => ENV["R2_ENDPOINT"],
      "RCLONE_CONFIG_R2_ACL" => "private"
    }

    puts "Syncing #{source_dir} → #{dest}" unless quiet?
    puts "(dry run)" if @options[:dry_run] && !quiet?
    # Q-159 (2): an episode id never narrows the mirror (feed and site list
    # every episode); say so rather than let the id read as a scoped upload.
    puts "R2 sync is show-wide (feed and site list every episode); #{@episode_id} scopes the tweets only" if @episode_id && !quiet?

    if @runner
      @runner.call(env: env, args: args)
    else
      system(env, *args)
    end
  end

  def print_urls
    return if quiet?
    if @config.respond_to?(:base_url) && @config.base_url
      puts "Feed URL: #{@config.base_url}/feed.xml"
      puts "Site URL: #{@config.base_url}/site/index.html"
    else
      puts "Done. Set base_url in guidelines.md to see feed URL."
    end
  end

  def tweet_new_episodes
    return 0 unless @config.twitter_enabled?

    tc = @config.twitter_config
    cutoff = Date.today - (tc[:since] || 7)
    template = tc[:template]

    begin
      eligible = scan_eligible_episodes(cutoff, tc[:languages])
    rescue => e # fatal for the tweets: an unreadable ledger read as {} would re-tweet everything
      $stderr.puts "uploads ledger unreadable, tweeting nothing: #{e.message}"
      @tweet_errors << { type: :publisher_crash, error_class: e.class.name, message: e.message }
      return 0
    end
    return 0 if eligible.empty?

    agent = active_twitter_agent
    posted = 0
    eligible.each do |ep|
      title, description, = parse_transcript(ep[:transcript_path])
      mp3_url = @config.base_url ? "#{@config.base_url}/episodes/#{File.basename(ep[:mp3_path])}" : ""
      site_url = @config.site_episode_url(ep[:base_name]) || ""

      tweet_id = agent.post_episode(title: title, description: description, site_url: site_url, mp3_url: mp3_url, template: template)
      tracker.record(:twitter, "posts", ep[:base_name], tweet_id) if tweet_id
      posted += 1
      puts "Tweeted: #{title}" unless quiet?
    end
    posted
  rescue => e # skippable: social side effect; tracker-based retry on next publish
    $stderr.puts "Warning: Twitter posting failed: #{e.class}: #{e.message} (non-fatal)"
    0
  end

  def scan_eligible_episodes(cutoff, allowed_langs)
    episodes = scan_episodes
    tweeted = tracker.entries_for(:twitter, "posts", strict: true) # a corrupt ledger read as {} would re-tweet everything
    episodes = episodes.reject { |ep| tweeted.key?(ep[:base_name]) }

    episodes.select! do |ep|
      date = EpisodeFiltering.parse_date(ep[:base_name])
      date && date >= cutoff
    end

    allowed = EpisodeFiltering.announced_languages(@config, allowed_langs)
    episodes.select! { |ep| allowed.include?(@config.language_for_episode(ep[:base_name])) } if allowed
    episodes
  end

  def active_twitter_agent
    return @twitter_agent if @twitter_agent
    require_relative "agents/twitter_agent"
    TwitterAgent.new(logger: nil)
  end
end
