# frozen_string_literal: true

require "optparse"
require "date"

root = File.expand_path("../..", __dir__)

require_relative File.join(root, "lib", "format_helper")
require_relative File.join(root, "lib", "yaml_loader")
require_relative File.join(root, "lib", "podcast_config")
require_relative File.join(root, "lib", "episode_duration")
require_relative File.join(root, "lib", "episode_filtering")
require_relative File.join(root, "lib", "episode_naming")
require_relative File.join(root, "lib", "history_maps")
require_relative File.join(root, "lib", "word_stats")
require_relative File.join(root, "lib", "vocab_health")
require_relative File.join(root, "lib", "language_names")
require_relative File.join(root, "lib", "cli", "podcast_command")

module PodgenCLI
  class StatsCommand
    include PodcastCommand

    def initialize(args, options)
      @options = options
      @all = false
      @downloads = false
      @days = 30
      @words = false
      @top = 50
      @sort = "body"
      OptionParser.new do |opts|
        opts.on("--all", "Show stats for all podcasts") { @all = true }
        opts.on("--downloads", "Show download analytics from Cloudflare") { @downloads = true }
        opts.on("--days N", Integer, "Lookback period for downloads (default 30)") { |n| @days = n }
        opts.on("--today", "Downloads for today (shortcut for --days 1)") { @downloads = true; @days = 1 }
        opts.on("--week", "Downloads for last 7 days") { @downloads = true; @days = 7 }
        opts.on("--month", "Downloads for last 30 days") { @downloads = true; @days = 30 }
        opts.on("--words", "Vocabulary frequency across all episodes") { @words = true }
        opts.on("--top N", Integer, "Limit --words to top N rows (default 50, 0 = all)") { |n| @top = n }
        opts.on("--sort COL", %w[body vocab], "Sort --words by 'body' (default) or 'vocab' frequency") { |s| @sort = s }
        opts.on("--vocab-health", "Vocabulary census: repeats, levels, key-term misses, drift") { @vocab_health = true }
        opts.on("--spend", "Per-step API tokens, Claude dollars and TTS characters from the run logs") { @spend = true }
        opts.on("--last N", Integer, "Limit --vocab-health / --trim-replay / --spend to the latest N") do |n|
          raise OptionParser::InvalidArgument, "--last #{n} (must be positive)" unless n.positive?
          @last = n
        end
        opts.on("--split DATE", "Compare --vocab-health before / from DATE (YYYY-MM-DD)") do |d|
          raise Date::Error unless d.match?(/\A\d{4}-\d{2}-\d{2}\z/)
          @split = Date.iso8601(d)
        rescue Date::Error
          raise OptionParser::InvalidArgument, "--split #{d} (expected YYYY-MM-DD)"
        end
        opts.on("--seed N", Integer, "Sample seed for --split (default 1)") { |n| @seed = n }
        opts.on("--trim-replay", "Replay automatic story trimming over the listening archive (paid API calls)") do
          @trim_replay = true
        end
        opts.on("--only LIST", Array, "Limit --trim-replay to these basenames (comma-separated)") { |l| @only = l }
        opts.on("--cache DIR", "Transcript cache for --trim-replay") { |d| @cache = d }
        opts.on("--json FILE", "Write --trim-replay rows as JSON") { |f| @json = f }
        opts.on("--markings N", Integer, "Independent markings per episode for --trim-replay (default 2)") do |n|
          raise OptionParser::InvalidArgument, "--markings #{n} (must be positive)" unless n.positive?
          @markings = n
        end
        opts.on("--dry-run", "With --trim-replay: list episodes and call counts, make no calls") { @dry_run = true }
      end.parse!(args)
      @podcast_name = args.shift
      unless args.empty?
        raise OptionParser::ParseError, "unexpected argument(s): #{args.join(' ')}"
      end
    end

    def run
      # P34-10, P35-4: an unknown name exits 2 in every mode that reads local
      # data, no backtrace; --downloads asks the analytics service by name.
      downloads_only = @downloads && !(@trim_replay || @vocab_health || @words || @spend)
      if @podcast_name && !downloads_only && (code = require_podcast!("stats"))
        return code
      end

      if @trim_replay
        return run_trim_replay
      elsif @spend
        return run_spend
      elsif @vocab_health
        return run_vocab_health
      elsif @words
        return run_words
      elsif @downloads
        run_downloads
      elsif @all
        run_all
      elsif @podcast_name
        run_single(@podcast_name)
      else
        available = PodcastConfig.available
        $stderr.puts "Usage: podgen stats <podcast_name>"
        $stderr.puts "       podgen stats --all"
        $stderr.puts "       podgen stats --downloads [podcast] [--days N]"
        $stderr.puts "       podgen stats --today|--week|--month [podcast]"
        $stderr.puts "       podgen stats <podcast> --spend [--last N]"
        $stderr.puts
        if available.any?
          $stderr.puts "Available podcasts:"
          available.each { |name| $stderr.puts "  - #{name}" }
        end
        return 2
      end
    end

    private

    def run_words
      unless @podcast_name
        $stderr.puts "Usage: podgen stats <podcast> --words [--top N]"
        return 2
      end

      config = PodcastConfig.new(@podcast_name)
      stats = WordStats.new(config: config, logger: nil).build(top: @top)
      if stats.empty?
        puts "#{@podcast_name}: no vocabulary data found"
        return 0
      end

      sorted = case @sort
               when "vocab" then stats.sort_by { |s| [-s.vocab_count, -s.body_count, s.lemma] }
               else              stats.sort_by { |s| [-s.body_count, -s.vocab_count, s.lemma] }
               end
      sorted = sorted.first(@top) if @top.positive?

      puts "Vocabulary frequency for '#{@podcast_name}' (#{stats.length} unique lemma(s)):"
      puts
      printf "  %5s  %5s  %-22s  %-10s  %s\n", "BODY", "VOCAB", "LEMMA", "POS", "DEFINITION"
      printf "  %5s  %5s  %-22s  %-10s  %s\n", "─────", "─────", "─" * 22, "─" * 10, "─" * 30
      sorted.each do |s|
        printf "  %5d  %5d  %-22s  %-10s  %s\n",
               s.body_count, s.vocab_count,
               truncate(s.lemma, 22),
               truncate(s.pos.to_s, 10),
               truncate(s.definition.to_s, 50)
      end
      0
    end

    def run_vocab_health
      names = if @all
        PodcastConfig.available.select { |name| PodcastConfig.new(name).vocabulary_level }
      elsif @podcast_name
        [@podcast_name]
      else
        $stderr.puts "Usage: podgen stats --vocab-health <podcast> | --all [--last N | --split YYYY-MM-DD [--seed N]]"
        return 2
      end
      if @split && @last
        $stderr.puts "stats: --split and --last cannot be combined"
        return 2
      end

      names.each_with_index do |name, i|
        puts if i.positive?
        config = PodcastConfig.new(name)
        durations = build_duration_map(config).transform_keys { |f| File.basename(f, ".mp3") }
        health = VocabHealth.new(episodes_dir: config.episodes_dir, cutoff: config.vocabulary_level,
          durations: durations)
        lines = @split ? health.split_lines(name, split: @split, seed: @seed || 1) : health.lines(name, last: @last)
        lines.each { |line| puts line }
      end
      0
    end

    # P37-4: per-step spend drivers summed from the show's run logs (read only).
    def run_spend
      unless @podcast_name
        $stderr.puts "Usage: podgen stats <podcast> --spend [--last N]"
        return 2
      end

      require_relative "../spend_report"
      report = SpendReport.new(log_dir: PodcastConfig.new(@podcast_name).log_dir, last: @last)
      scope = @last ? "last #{report.runs.length} of #{report.total_runs}" : report.total_runs.to_s
      puts "Spend for #{@podcast_name}: #{scope} run(s) in #{report.files.length} log file(s)"
      puts

      fmt = "  %-20s %-20s %6s %9s %9s %9s %9s %10s %10s\n"
      printf fmt, "STEP", "MODEL", "CALLS", "INPUT", "OUTPUT", "CACHE W", "CACHE R", "CLAUDE $", "TTS CHARS"
      report.rows.each_value do |r|
        tokens = r.tts? ? %w[- - - -] : [r.input, r.output, r.cache_write, r.cache_read]
        dollars = if r.dollars then format("$%.4f", r.dollars)
        elsif r.tts? || r.model != SpendReport::NO_MODEL && !r.model.start_with?("claude") then "-"
        else "?"
        end
        printf fmt, truncate(r.step, 20), truncate(r.model || "-", 20), r.calls, *tokens, dollars,
          r.tts? ? r.chars : "-"
      end
      printf fmt, (report.unpriced.zero? && report.unparsed.zero?) ? "Total" : "Total (priced only)", "", "", "", "", "", "", format("$%.4f", report.total_dollars), report.total_chars
      puts
      puts "  Unparsed usage lines: #{report.unparsed}"
      puts "  Usage lines without a priced Claude model: #{report.unpriced}"
      0
    end

    # P26-1: automatic story trimming replayed against the manual trims in
    # output/<show>/archive/ (read only). Paid calls; no prompt, so it runs
    # unattended; --dry-run lists what it would do.
    def run_trim_replay
      unless @podcast_name
        $stderr.puts "Usage: podgen stats <podcast> --trim-replay [--only a,b] [--last N] [--cache DIR] " \
          "[--json FILE] [--markings N] [--dry-run]"
        return 2
      end

      config = PodcastConfig.new(@podcast_name)
      code = config.transcription_language
      unless code
        $stderr.puts "stats: --trim-replay needs a transcription language (## Audio language:) for #{@podcast_name}"
        return 2
      end
      config.load_env!

      require_relative "../trim_replay"
      replay = TrimReplay.new(archive_dir: File.join(File.dirname(config.episodes_dir), "archive"),
        language: LANGUAGE_NAMES[code] || code,
        engine: (trim_replay_engine(code) unless @dry_run), agent: (trim_replay_agent unless @dry_run),
        markings: @markings || 2, cache_dir: @cache, only: @only, last: @last,
        feeds: config.sources["rss"], plan_options: {min_pause: config.min_pause})
      replay.run(json_path: @json, dry_run: @dry_run)
      0
    end

    def trim_replay_engine(code)
      require_relative "../transcription/elevenlabs_engine"
      Transcription::ElevenlabsEngine.new(language: code)
    end

    def trim_replay_agent
      require_relative "../agents/story_boundary_agent"
      StoryBoundaryAgent.new
    end

    def truncate(str, width)
      return str if str.length <= width
      str[0, width - 1] + "…"
    end

    def run_downloads
      require_relative "../analytics_client"
      client = AnalyticsClient.new

      unless client.configured?
        $stderr.puts "Download analytics not configured."
        $stderr.puts "Set CLOUDFLARE_API_TOKEN and CLOUDFLARE_ACCOUNT_ID in .env"
        $stderr.puts "See docs/cloudflare.md for setup."
        return 2
      end

      if @podcast_name
        show_podcast_downloads(client, @podcast_name)
      else
        show_all_downloads(client)
      end

      0
    rescue => e # fatal: the command exits 1
      $stderr.puts "Analytics query failed: #{e.class}: #{e.message}"
      1
    end

    def show_all_downloads(client)
      totals = client.podcast_totals(days: @days)

      if totals.empty?
        puts "No download data for the last #{@days} days."
        return
      end

      valid = PodcastConfig.available
      totals.select! { |r| valid.include?(r[:podcast]) }
      return puts "No download data for known podcasts." if totals.empty?

      podcasts = totals.map { |r| r[:podcast] }
      total_dl = totals.sum { |r| r[:downloads] }

      puts "Downloads (last #{@days} days): #{total_dl} total"
      totals.each do |row|
        avg = row[:days] > 0 ? (row[:downloads].to_f / row[:days]).round(1) : 0
        puts "  #{row[:podcast]}: #{row[:downloads]} (#{avg}/day)"
      end

      # Fetch per-podcast breakdowns
      apps = {}
      countries = {}
      daily = {}
      episodes = {}
      podcasts.each do |name|
        apps[name] = client.app_breakdown(podcast: name, days: @days)
        countries[name] = client.country_breakdown(podcast: name, days: @days)
        daily[name] = client.daily_breakdown(podcast: name, days: @days)
        episodes[name] = client.episode_downloads(podcast: name, days: @days)
      end

      puts
      print_pivoted_table("Apps", podcasts, apps, :app, :downloads)

      puts
      print_pivoted_table("Countries", podcasts, countries, :country, :downloads)

      puts
      print_pivoted_table("Daily", podcasts, daily, :date, :downloads, sort: :key_desc)

      # Episodes: side-by-side per podcast (names differ across podcasts)
      episode_columns = podcasts.filter_map do |name|
        eps = episodes[name]
        next if eps.empty?
        name_w = [eps.map { |r| r[:episode].length }.max, 20].max
        lines = eps.map { |r| format("  %-#{name_w}s %6d", r[:episode], r[:downloads]) }
        { header: "Episodes (#{name}):", lines: lines }
      end

      if episode_columns.any?
        puts
        print_side_by_side(episode_columns)
      end
    end

    def show_podcast_downloads(client, podcast)
      episodes = client.episode_downloads(podcast: podcast, days: @days)
      countries = client.country_breakdown(podcast: podcast, days: @days)
      apps = client.app_breakdown(podcast: podcast, days: @days)
      daily = client.daily_breakdown(podcast: podcast, days: @days)

      total = episodes.sum { |r| r[:downloads] }
      avg = daily.any? ? (total.to_f / daily.length).round(1) : 0

      puts "Downloads for #{podcast} (last #{@days} days): #{total} total, #{avg}/day avg"

      if apps.any?
        puts
        puts "  Apps:"
        apps.each do |row|
          puts "    %-24s %6d" % [row[:app], row[:downloads]]
        end
      end

      # Episodes / Countries / Daily: three columns side by side
      columns = []

      if episodes.any?
        name_w = [episodes.map { |r| r[:episode].length }.max, 20].max
        lines = episodes.map { |r| format("  %-#{name_w}s %6d", r[:episode], r[:downloads]) }
        columns << { header: "Episodes:", lines: lines }
      end

      if countries.any?
        lines = countries.map { |r| format("  %-6s %6d", r[:country], r[:downloads]) }
        columns << { header: "Countries:", lines: lines }
      end

      if daily.any?
        lines = daily.map { |r| format("  %-12s %6d", r[:date], r[:downloads]) }
        columns << { header: "Daily:", lines: lines }
      end

      if columns.any?
        puts
        print_side_by_side(columns)
      end
    end

    def run_all
      podcasts = PodcastConfig.available
      if podcasts.empty?
        puts "No podcasts found."
        return 0
      end

      rows = podcasts.map { |name| gather_stats(name) }

      # Header
      fmt = "%-16s %-9s %8s %9s %9s %5s %5s %3s"
      puts format(fmt, "Podcast", "Type", "Episodes", "Duration", "Size", "Feed", "Cover", "URL")
      rows.each do |r|
        puts format(fmt,
          truncate(r[:name], 16),
          r[:type],
          r[:episode_count],
          r[:duration],
          r[:size],
          r[:feed_count] || "-",
          r[:has_cover] ? "yes" : "no",
          r[:has_url] ? "yes" : "no"
        )
      end
      0
    end

    def run_single(name)
      config = PodcastConfig.new(name)
      config.load_env!

      stats = gather_stats(name)
      verbose = @options[:verbosity] == :verbose

      puts "#{name} — #{config.title}"
      puts "  Type:       #{config.type}"
      puts "  Episodes:   #{stats[:episode_count]}#{stats[:date_range]}"
      puts "  Duration:   #{stats[:duration]}"
      puts "  Size:       #{stats[:size]}"
      puts "  Languages:  #{config.languages.map { |l| l['code'] }.join(', ')}"
      puts "  Sources:    #{format_sources(config.sources)}"

      if stats[:feed_count]
        feed_mtime = begin
          File.mtime(config.feed_path).strftime("%b %d")
        rescue Errno::ENOENT
          nil
        end
        feed_info = "feed.xml (#{stats[:feed_count]} episodes"
        feed_info += ", built #{feed_mtime}" if feed_mtime
        feed_info += ")"
        puts "  Feed:       #{feed_info}"
      else
        puts "  Feed:       not generated"
      end

      if stats[:cover_path]
        cover_size = format_size(File.size(stats[:cover_path]))
        puts "  Cover:      #{File.basename(stats[:cover_path])} (#{cover_size})"
      else
        puts "  Cover:      none"
      end

      if config.base_url
        puts "  Base URL:   #{config.base_url}"
      end

      if verbose
        puts
        puts "  Episodes:"
        stats[:episodes].each do |ep|
          puts "    #{ep[:filename]}  #{ep[:size_str]}  #{ep[:duration_str]}"
        end

        # Research cache
        cache_dir = File.join(File.dirname(config.episodes_dir), "research_cache")
        if Dir.exist?(cache_dir)
          cache_files = Dir.glob(File.join(cache_dir, "*"))
          cache_size = cache_files.sum { |f| file_size(f) }
          puts
          puts "  Research cache: #{cache_files.length} files (#{format_size(cache_size)})"
        end

        # Tails directory (language pipeline)
        tails_dir = File.join(File.dirname(config.episodes_dir), "tails")
        if Dir.exist?(tails_dir)
          tail_files = Dir.glob(File.join(tails_dir, "*.mp3"))
          tail_size = tail_files.sum { |f| file_size(f) }
          puts "  Tails:          #{tail_files.length} files (#{format_size(tail_size)})"
        end

        # History stats
        entries = YamlLoader.load(config.history_path, default: nil)
        if entries.is_a?(Array)
          topics = entries.flat_map { |e| e["topics"] || [] }.uniq
          puts
          puts "  History:    #{entries.length} entries, #{topics.length} unique topics"
        end
      end

      0
    end

    def gather_stats(name)
      config = PodcastConfig.new(name)
      config.load_env!

      episodes_dir = config.episodes_dir
      mp3s = EpisodeFiltering.all_episodes(episodes_dir).sort

      # Build duration map from history to avoid ffprobe calls where possible
      duration_map = build_duration_map(config)

      total_size = mp3s.sum { |f| file_size(f) }
      total_seconds = mp3s.sum { |f|
        EpisodeDuration.seconds(f, recorded: duration_map[File.basename(f)])
      }

      # Date range from filenames
      dates = mp3s.filter_map { |f| EpisodeNaming.parse_date(f) }.uniq.sort

      date_range = if dates.length >= 2
        " (#{dates.first.strftime('%b %d')} – #{dates.last.strftime('%b %d, %Y')})"
      elsif dates.length == 1
        " (#{dates.first.strftime('%b %d, %Y')})"
      else
        ""
      end

      # Feed episode count
      feed_count = File.exist?(config.feed_path) ? count_feed_items(config.feed_path) : nil

      # Cover
      output_dir = File.dirname(config.episodes_dir)
      cover_path = nil
      if config.image
        candidate = File.join(output_dir, config.image)
        cover_path = candidate if File.exist?(candidate)
        unless cover_path
          candidate = File.join(config.podcast_dir, config.image)
          cover_path = candidate if File.exist?(candidate)
        end
      end

      # Per-episode details (for verbose)
      episode_details = mp3s.map do |path|
        fname = File.basename(path)
        size = file_size(path)
        secs = EpisodeDuration.seconds(path, recorded: duration_map[fname], size: size)
        {
          filename: fname,
          size_str: format_size(size),
          duration_str: format_duration_short(secs)
        }
      end

      {
        name: name,
        type: config.type,
        episode_count: mp3s.length,
        duration: format_duration(total_seconds),
        size: format_size(total_size),
        date_range: date_range,
        feed_count: feed_count,
        has_cover: !cover_path.nil?,
        cover_path: cover_path,
        has_url: !config.base_url.nil?,
        episodes: episode_details
      }
    end

    # Returns nil (with a visible warning) on malformed XML — a wrong count
    # must not be reported silently.
    def count_feed_items(feed_path)
      require "rexml/document"
      doc = REXML::Document.new(File.read(feed_path))
      doc.elements.to_a("//item").length
    rescue REXML::ParseException => e
      $stderr.puts "Warning: could not parse #{File.basename(feed_path)}: #{e.message.lines.first&.strip}"
      nil
    rescue Errno::ENOENT
      nil # feed deleted between the exist? check and the read
    end

    # File.size that treats a file vanishing mid-scan as 0 instead of crashing.
    def file_size(path)
      File.size(path)
    rescue Errno::ENOENT
      0
    end

    # Primary-episode filename → duration via HistoryMaps (P4-9, Q-44):
    # explicit history basenames win. No language variants: a translated
    # mp3 is not the English episode's length, so those fall back to
    # ffprobe (P4-9, CRPR round 1).
    def build_duration_map(config)
      podcast_name = File.basename(File.dirname(config.episodes_dir))
      HistoryMaps.build(history_path: config.history_path, podcast_name: podcast_name,
        episodes_dir: config.episodes_dir)[2]
    end

    # Renders pre-formatted text columns side by side.
    # columns: [{ header: String, lines: [String] }]
    def print_side_by_side(columns, gap: 3)
      return if columns.empty?

      widths = columns.map do |col|
        ([col[:header].length] + col[:lines].map(&:length)).max
      end

      max_rows = columns.map { |c| c[:lines].length }.max || 0

      header = columns.each_with_index.map { |col, i|
        format("%-#{widths[i]}s", col[:header])
      }.join(" " * gap)
      puts "  #{header.rstrip}"

      max_rows.times do |r|
        line = columns.each_with_index.map { |col, i|
          text = col[:lines][r] || ""
          format("%-#{widths[i]}s", text)
        }.join(" " * gap)
        puts "  #{line.rstrip}"
      end
    end

    # Renders a table with shared row labels and one value column per podcast.
    # per_podcast: { name => [{ label_key => x, value_key => y }] }
    def print_pivoted_table(title, podcasts, per_podcast, label_key, value_key, sort: :value)
      totals = Hash.new(0)
      per_podcast.each_value do |rows|
        rows.each { |r| totals[r[label_key]] += r[value_key] }
      end
      return if totals.empty?

      labels = case sort
               when :value then totals.sort_by { |_, v| -v }.map(&:first)
               when :key_desc then totals.keys.sort.reverse
               else totals.keys.sort
               end

      lookups = per_podcast.transform_values do |rows|
        rows.each_with_object({}) { |r, h| h[r[label_key]] = r[value_key] }
      end

      label_w = ["#{title}:".length, *labels.map { |l| l.to_s.length }].max
      val_ws = podcasts.map do |p|
        vals = labels.filter_map { |l| lookups.dig(p, l)&.to_s&.length }
        [p.length, *vals].max
      end

      line = format("  %-#{label_w}s", "#{title}:")
      podcasts.each_with_index { |p, i| line += format("  %#{val_ws[i]}s", p) }
      puts line

      labels.each do |label|
        line = format("  %-#{label_w}s", label.to_s)
        podcasts.each_with_index do |p, i|
          val = lookups.dig(p, label)
          line += val ? format("  %#{val_ws[i]}d", val) : (" " * (val_ws[i] + 2))
        end
        puts line
      end
    end

    def format_sources(sources)
      sources.map do |key, value|
        if value.is_a?(Array)
          "#{key} (#{value.length} #{value.length == 1 ? 'feed' : 'feeds'})"
        else
          key
        end
      end.join(", ")
    end

    def format_duration(seconds)
      hours = (seconds / 3600).to_i
      mins = ((seconds % 3600) / 60).to_i
      if hours > 0
        "#{hours}h #{mins}m"
      else
        "#{mins}m"
      end
    end

    def format_duration_short(seconds)
      FormatHelper.format_duration_mmss(seconds)
    end

    def format_size(bytes)
      FormatHelper.format_size(bytes, mb_precision: 0)
    end
  end
end
