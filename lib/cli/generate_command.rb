# frozen_string_literal: true

require "yaml"
require "date"
require "fileutils"
require "optparse"
require "json"

root = File.expand_path("../..", __dir__)

require_relative File.join(root, "lib", "time_value")
require_relative File.join(root, "lib", "connectivity")
require_relative File.join(root, "lib", "snip_interval")
require_relative File.join(root, "lib", "cli", "podcast_command")
require_relative File.join(root, "lib", "cli", "generate_options")
require_relative File.join(root, "lib", "logger")
require_relative File.join(root, "lib", "run_outcome")
require_relative File.join(root, "lib", "agents", "topic_agent")
require_relative File.join(root, "lib", "source_manager")
require_relative File.join(root, "lib", "agents", "script_agent")
require_relative File.join(root, "lib", "agents", "script_reviewer")
require_relative File.join(root, "lib", "agents", "tts_agent")
require_relative File.join(root, "lib", "agents", "translation_agent")
require_relative File.join(root, "lib", "audio_assembler")
require_relative File.join(root, "lib", "episode_history")
require_relative File.join(root, "lib", "atomic_writer")
require_relative File.join(root, "lib", "yaml_loader")
require_relative File.join(root, "lib", "url_cleaner")
require_relative File.join(root, "lib", "priority_links")
require_relative File.join(root, "lib", "script_artifact")
require_relative File.join(root, "lib", "voicer")
require_relative File.join(root, "lib", "cli", "language_pipeline")

module PodgenCLI
  class GenerateCommand
    include PodcastCommand

    def initialize(args, options)
      @options = options

      args.replace(GenerateOptions.normalize(args))
      OptionParser.new { GenerateOptions.define(it, @options) }.parse!(args)

      @dry_run = @options[:dry_run] || false

      @podcast_name = args.shift
      reject_leftover_args!(args)
    end

    def run
      code = setup_pipeline
      if code
        # A refusal after the log opened ends it with RUN-OUTCOME too, and
        # a refusal after the lock was taken releases it (P26-4).
        begin
          return @logger ? finish_run(code) : code
        ensure
          @lock_file.close if @lock_file && !@lock_file.closed?
        end
      end

      begin
        @logger.log("Podcast Agent started for '#{@podcast_name}'#{@dry_run ? ' (DRY RUN)' : ''}")
        @pipeline_start = Time.now

        preflight_type!
        verify_ffmpeg!(@logger) unless @dry_run
        preflight_network!(@logger) unless @dry_run
        preflight_owner_data!

        return finish_run(run_language_pipeline) if @config.type == "language"

        @logger.log("Pipeline type: news")

        if @options[:from_script]
          @logger.log("--from-script is deprecated. Prefer: podgen voice #{@podcast_name} [--lang LANG]")
          $stderr.puts "Note: --from-script is deprecated. Prefer: podgen voice #{@podcast_name} [--lang LANG]" unless @options[:verbosity] == :quiet
          script = load_script_for_resume
          research_data = []
          priority_urls = []
          @logger.log("--from-script: skipping topics/research/script/review/translation phases")
          output_paths = produce_episodes(script, research_data)
          finalize(output_paths, script, research_data, priority_urls)
        else
          topics = generate_topics
          research_data = research_topics(topics)
          research_data, priority_urls = inject_priority_links(research_data)
          script = generate_script(topics, research_data, priority_urls)
          script = review_script(script, research_data, priority_urls) unless @dry_run

          if @dry_run
            log_dry_run_summary(topics, research_data, script)
          else
            output_paths = produce_episodes(script, research_data)
            finalize(output_paths, script, research_data, priority_urls)
          end
        end

        finish_run(0)
      rescue => e # fatal: top-level handler; logs the class and fails the run
        @logger.error("#{e.class}: #{e.message}")
        @logger.error(e.backtrace.first(5).join("\n"))
        $stderr.puts "\n\u2717 Pipeline failed: #{e.message}" unless @options[:verbosity] == :quiet
        finish_run(1)
      rescue SignalException, SystemExit => e # fatal: a killed run (bin/podgen's INT/TERM trap exits 130/143) still ends its log (Q-118); re-raised
        @logger.error("Run killed: #{e.class}#{" #{e.status}" if e.is_a?(SystemExit)}")
        finish_run(e.is_a?(SystemExit) ? e.status : 128 + e.signo)
        raise
      ensure
        @lock_file.flock(File::LOCK_UN)
        @lock_file.close
      end
    end

    private

    # Returns exit code on failure, nil on success.
    # Config typos otherwise surface only via `podgen validate`, which the
    # daily scheduled run never executes — warn at generate time too.
    def surface_guidelines_warnings(config)
      config.parser_warnings.each { |w| $stderr.puts "Warning: guidelines.md: #{w}" }
    end

    def setup_pipeline
      code = require_podcast!("generate")
      return code if code

      @config = load_config!
      @config.ensure_directories!
      guidelines = File.exist?(@config.guidelines_path) # missing: refused below, once the log is open (Q-118)
      surface_guidelines_warnings(@config) if guidelines

      lock_path = File.join(File.dirname(@config.episodes_dir), "run.lock")
      @lock_file = File.open(lock_path, File::RDWR | File::CREAT, 0o644)
      unless @lock_file.flock(File::LOCK_EX | File::LOCK_NB)
        $stderr.puts "Another instance is already running for '#{@podcast_name}' (lockfile: #{lock_path})"
        @lock_file.close
        return 1
      end

      @today = @options[:date] || Date.today
      if @options[:date] && !@options[:force]
        date_str = @today.strftime("%Y-%m-%d")
        # Only the BARE slot blocks `--date X` — suffixed variants and
        # language variants share the day but not the slot, so they shouldn't
        # cause a false collision after `podgen move` or similar.
        bare_mp3 = File.join(@config.episodes_dir, "#{@config.name}-#{date_str}.mp3")
        if File.exist?(bare_mp3)
          $stderr.puts "Error: episode already exists for #{date_str}: #{File.basename(bare_mp3)}"
          $stderr.puts "Use --force to allocate the next free suffix slot, or `podgen scrap` first."
          return 1
        end
      end
      # The episode slot reads the guidelines' languages; without them, the bare date's log.
      log_path = guidelines ? @config.log_path(@today) : File.join(@config.log_dir, "#{@config.name}-#{@today}.log")
      @logger = PodcastAgent::Logger.new(log_path: log_path, verbosity: @options[:verbosity])
      PodcastAgent.logger = @logger
      # The stderr lines above predate the logger; the run log counts them (Q-117).
      # On an interactive terminal they were already shown there: log, no echo.
      echo = !($stderr.tty? && $stdout.tty?)
      @config.parser_warnings.each { |w| @logger.warning("Warning: guidelines.md: #{w}", echo: echo) } if guidelines
      @history = EpisodeHistory.new(@config.history_path, excluded_urls_path: @config.excluded_urls_path)
      @warnings = []

      unless guidelines
        @logger.error("Missing guidelines: #{@config.guidelines_path}")
        return 1
      end

      @guidelines = @config.guidelines
      @logger.log("Loaded guidelines (#{@guidelines.length} chars)")

      if @options[:file] && @config.type != "language"
        return refuse("--file is only supported for language pipeline podcasts (type: language)")
      end
      if @options[:url] && @config.type != "language"
        return refuse("--url is only supported for language pipeline podcasts (type: language)")
      end
      if @options[:rss] && @config.type != "language"
        return refuse("--rss is only supported for language pipeline podcasts (type: language)")
      end
      if @options[:file] && @options[:url]
        return refuse("--file and --url are mutually exclusive")
      end
      if @options[:rss] && (@options[:file] || @options[:url])
        return refuse("--rss is mutually exclusive with --file and --url")
      end
      %w[skip cut autotrim].each do |flag|
        if @options[flag.to_sym] && @options[:"no_#{flag}"]
          return refuse("--#{flag} and --no-#{flag} are mutually exclusive")
        end
      end
      trim_modes = TRIM_MODES.filter_map { |key, flag| flag if @options[key] }
      if trim_modes.length > 1
        return refuse("#{trim_modes.join(" and ")} are mutually exclusive")
      end
      mode = trim_modes.first
      if mode && (@options[:skip] || @options[:no_skip] || @options[:cut] || @options[:no_cut])
        return refuse("#{mode} is mutually exclusive with --skip/--no-skip/--cut/--no-cut")
      end
      if mode && mode != "--ask-trim" && @options[:snip]
        return refuse("--snip combines only with --ask-trim, not with #{mode}")
      end
      other_pipeline_option_refusal
    end

    # Options only the language pipeline reads (P29-6). Given to a news
    # podcast they were parsed and ignored; --from-script on a language
    # podcast set force and so turned off dedup and the re-post guard.
    LANGUAGE_ONLY_OPTIONS = {
      title: "--title", skip: "--skip", cut: "--cut", snip: "--snip", autotrim: "--autotrim",
      no_autotrim: "--no-autotrim", no_skip: "--no-skip", no_cut: "--no-cut", ask_trim: "--ask-trim",
      ask_nothing: "--ask-nothing", ask_review: "--ask-review", image: "--image", base_image: "--base-image",
      lingq: "--lingq", youtube: "--youtube", include_words: "--include"
    }.freeze

    # The refusal for the first option that belongs to the other pipeline,
    # or nil. An unknown type is refused later, by preflight_type!.
    def other_pipeline_option_refusal
      case @config.type
      when "news"
        flag = LANGUAGE_ONLY_OPTIONS.find { |key, _| @options[key] }&.last
        refuse("#{flag} is only supported for language pipeline podcasts (type: language)") if flag
      when "language"
        refuse("--from-script is only supported for news pipeline podcasts (type: news)") if @options[:from_script]
      end
    end

    # The language pipeline's trim modes: at most one per run.
    TRIM_MODES = {ask_trim: "--ask-trim", ask_nothing: "--ask-nothing", ask_review: "--ask-review"}.freeze

    # A setup refusal once the log is open: the stderr line as before, and
    # the reason named by the run's RUN-OUTCOME line (Q-118).
    def refuse(message)
      $stderr.puts "Error: #{message}"
      @refusal = message
      1
    end

    # Ends the run log with its one machine-readable RUN-OUTCOME line (P7-0)
    # and passes the exit code through. The language pipeline keeps its own
    # warnings; the logger counts ERROR entries and library warnings
    # (Loggable#log_warning) for both pipelines.
    def finish_run(code)
      warnings = (@language_pipeline ? @language_pipeline.warnings : @warnings) + @logger.logged_warnings
      @logger.log(RunOutcome.line(code: code, warnings: warnings, errors: @logger.error_count,
        first_error: @logger.first_error || @refusal || @language_pipeline&.refusal, lost: Array(@lost_languages), rewrites: @review_rewrites.to_i))
      code
    end

    def run_language_pipeline
      @logger.log("Pipeline type: language")
      pipeline = @language_pipeline = LanguagePipeline.new(config: @config, options: @options, logger: @logger, history: @history, today: @today)
      pipeline.run
    end

    def generate_topics
      @logger.phase_start("Topics")
      topics = if @dry_run
        t = queue_topics!
        @logger.log("[dry-run] Using queue.yml topics: #{t.join(', ')}")
        t
      else
        begin
          topic_agent = TopicAgent.new(guidelines: @guidelines, recent_topics: @history.recent_topics_summary, logger: @logger, date: @today)
          t = topic_agent.generate
          @hn_queries = topic_agent.hn_queries
          @logger.log("Generated #{t.length} topics from guidelines")
          t
        rescue => e # skippable: queue.yml topics stand in for generated ones
          @logger.log("Topic generation failed (#{e.class}: #{e.message}), falling back to queue.yml")
          @warnings << "Topic generation failed (#{e.class}: #{e.message}), fell back to queue.yml"
          t = queue_topics!
          @logger.log("Loaded #{t.length} fallback topics: #{t.join(', ')}")
          t
        end
      end
      @logger.phase_end("Topics")
      topics
    end

    # A missing queue.yml reads as nil (Q-160 point 1): fail the run with
    # one clear message instead of a NoMethodError on nil.
    def queue_topics!
      @config.queue_topics || raise("no queue.yml topics to use (file missing); add queue.yml with a `topics:` list")
    end

    def research_topics(topics)
      @logger.phase_start("Research")
      research_data = if @dry_run
        topics.map do |topic|
          {
            topic: topic,
            findings: [
              { title: "Example article about #{topic}", url: "https://example.com/#{topic.downcase.gsub(/\s+/, '-')}", summary: "This is a stub finding for dry-run testing of '#{topic}'." }
            ]
          }
        end.tap { @logger.log("[dry-run] Generated #{topics.length} synthetic research topics") }
      else
        cache_dir = File.join(File.dirname(@config.episodes_dir), "research_cache")
        source_manager = SourceManager.new(
          source_config: @config.sources,
          exclude_urls: @history.recent_urls,
          logger: @logger,
          cache_dir: cache_dir,
          hn_queries: @hn_queries || {},
          date: @today
        )
        source_manager.research(topics)
      end
      total_findings = research_data.sum { |r| r[:findings].length }
      @logger.log("Research complete: #{total_findings} findings across #{research_data.length} topics")
      research_data = drop_topics_without_findings(topics, research_data)
      @logger.phase_end("Research")
      raise "no research findings for any topic" if research_data.empty?

      research_data
    end

    # A script from model memory is worse than no episode (P8-1, Q-69): a
    # topic with no findings (all sources failed, or a revoked key) is
    # dropped as a run warning; with none left research_topics fails, after
    # closing the phase, before any ScriptAgent call. Dropped topics stay out of history, so they remain
    # eligible on a later day; queue.yml is read-only, nothing to re-queue.
    def drop_topics_without_findings(topics, research_data)
      kept = research_data.select { |r| r[:findings].any? }
      kept_topics = kept.map { |r| r[:topic] }
      (topics | research_data.map { |r| r[:topic] }).each do |topic|
        next if kept_topics.include?(topic)

        msg = "Warning: topic '#{topic}' dropped — no research findings"
        @logger.log(msg)
        @warnings << msg
      end
      kept
    end

    def inject_priority_links(research_data)
      priority_links = PriorityLinks.new(@config.links_path)
      priority_urls = []
      unless priority_links.empty? || @dry_run
        @logger.phase_start("Priority Links")
        @logger.log("Fetching #{priority_links.count} priority link(s)...")
        priority_findings = priority_links.fetch_all(logger: @logger)
        priority_urls = priority_findings.map { |f| f[:url] }
        # Dead links are consumed at finalize but never injected (P8-4).
        @dead_priority_urls = priority_links.dead_urls
        # No empty topic when every link failed (it would reach the prompt and history).
        research_data.unshift({ topic: "Priority links", findings: priority_findings }) unless priority_findings.empty?
        @logger.log("Injected #{priority_findings.length} priority link(s) into research data")
        @logger.phase_end("Priority Links")
      end
      [research_data, priority_urls]
    end

    def generate_script(topics, research_data, priority_urls)
      @logger.phase_start("Script")
      script = if @dry_run
        {
          title: "Dry Run Episode — #{@today}",
          segments: [
            { name: "Opening", text: "Welcome to this dry-run episode. Today we explore #{topics.first}." },
            { name: topics.first.to_s, text: "Here is segment one covering #{topics.first} in detail with synthetic content for testing purposes." },
            { name: topics.last.to_s, text: "Here is segment two covering #{topics.last} with more synthetic content." },
            { name: "Wrap-Up", text: "Thanks for listening to this dry-run episode. Until next time." }
          ],
          sources: [
            { title: "Example source for #{topics.first}", url: "https://example.com/#{topics.first.to_s.downcase.gsub(/\s+/, '-')}" }
          ]
        }.tap { |s| @logger.log("[dry-run] Synthetic script generated: \"#{s[:title]}\"") }
      else
        script_agent = ScriptAgent.new(
          guidelines: @guidelines,
          script_path: @config.script_path(@today),
          logger: @logger,
          priority_urls: priority_urls,
          links_config: @config.links_enabled? ? @config.links_config : nil,
          recent_episodes: recent_script_summaries,
          date: @today
        )
        script_agent.generate(research_data)
      end
      @logger.log("Script generated: \"#{script[:title]}\" (#{script[:segments].length} segments)")
      @logger.phase_end("Script")
      script
    end

    # The last episodes' titles, segment names and closings for the script
    # prompt (EpisodeHistory#recent_scripts), read once per run.
    def recent_script_summaries
      @recent_script_summaries ||= @history.recent_scripts(@config.episodes_dir, @config.name)
    rescue => e # skippable: the prompt goes without its recent-episodes block
      msg = "Warning: recent episodes not read for the script prompt: #{e.class}: #{e.message}"
      @logger.log(msg)
      @warnings << msg
      @recent_script_summaries = []
    end

    MAX_REVIEW_RETRIES = 2

    def review_script(script, research_data, priority_urls)
      @logger.phase_start("Review")

      reviewer = ScriptReviewer.new(
        date: @today,
        research_data: research_data,
        priority_urls: priority_urls,
        guidelines: @guidelines,
        logger: @logger
      )

      attempt = 0

      loop do
        result = reviewer.review(script)

        # Log all issues
        result[:issues].each do |issue|
          fixed = issue[:auto_fixed] ? " [auto-fixed]" : ""
          @logger.log("  #{issue[:severity]}: [#{issue[:check]}] #{issue[:message]}#{fixed}")
        end

        # Use the corrected script (deterministic fixes applied)
        script = result[:script]

        # Check for unfixed blockers
        unfixed_blockers = result[:issues].select { |i| i[:severity] == ScriptReviewer::BLOCKER && !i[:auto_fixed] }

        if unfixed_blockers.empty?
          total = result[:issues].length
          @logger.log("Script review passed#{total > 0 ? " (#{total} issue(s), none blocking)" : ""}")
          break
        end

        save_review_bundle(script, research_data, priority_urls, result[:issues]) if attempt.zero?
        attempt += 1
        if attempt > MAX_REVIEW_RETRIES
          @warnings << "Script review: #{unfixed_blockers.length} unresolved blocker(s) after #{MAX_REVIEW_RETRIES} retries"
          unfixed_blockers.each { |b| @logger.log("  unresolved blocker: #{b[:message]}") } # one count, detail in the log (Q-107)
          @logger.log("Script review: proceeding with #{unfixed_blockers.length} unresolved blocker(s)")
          break
        end

        @logger.log("Script review: #{unfixed_blockers.length} blocker(s) found, re-generating (attempt #{attempt}/#{MAX_REVIEW_RETRIES})")
        feedback = unfixed_blockers.map { |b| "- #{b[:message]}" }.join("\n")
        @review_rewrites = attempt
        script = regenerate_script_with_feedback(research_data, priority_urls, feedback)
      end

      @logger.phase_end("Review")
      script
    end

    # Q-158 (P19-8): a first review with unfixed BLOCKERs keeps its input as
    # output/<pod>/debug/<basename>_review_attempt1.json, the bundle shape
    # scripts/reviewer_recall.rb reads; script is the one the AI review saw
    # (deterministic fixes applied). Measurement artifact only.
    def save_review_bundle(script, research_data, priority_urls, issues)
      name = @config.episode_basename(@today)
      path = File.join(File.dirname(@config.episodes_dir), "debug", "#{name}_review_attempt1.json")
      bundle = {
        name: name,
        date: @today.strftime("%Y-%m-%d"),
        script: script.slice(:title, :segments, :sources),
        research_data: research_data,
        priority_urls: Array(priority_urls),
        default_issues: issues.map { |i| i.slice(:severity, :check, :segment, :message) }
      }
      AtomicWriter.write(path, JSON.pretty_generate(bundle))
      @logger.log("Review bundle saved: #{path}")
    rescue => e # skippable: a measurement artifact; the review loop goes on
      msg = "Warning: review bundle not saved: #{e.class}: #{e.message}"
      @logger.log(msg)
      @warnings << msg
    end

    def regenerate_script_with_feedback(research_data, priority_urls, feedback)
      script_agent = ScriptAgent.new(
        guidelines: @guidelines,
        script_path: @config.script_path(@today),
        logger: @logger,
        priority_urls: priority_urls,
        links_config: @config.links_enabled? ? @config.links_config : nil,
        recent_episodes: recent_script_summaries,
        date: @today
      )
      augmented_data = research_data + [{
        topic: "REVIEWER FEEDBACK — You MUST fix these issues in the new script",
        findings: [{ title: "Issues to fix", url: "n/a", summary: feedback }]
      }]
      script_agent.generate(augmented_data)
    end

    def produce_episodes(script, research_data)
      languages = @config.languages
      @logger.log("Target languages: #{languages.map { |l| l['code'] }.join(', ')}")

      # Compute basename ONCE before the loop — otherwise, after the English MP3
      # is written to disk, episode_basename would see it and increment the suffix.
      @base_name = @config.episode_basename(@today)
      intro_path = File.join(@config.podcast_dir, "intro.mp3")
      outro_path = File.join(@config.podcast_dir, "outro.mp3")
      output_paths = []
      # A configured language without an episode makes the run's outcome an
      # error (P31-1); the exit code is untouched, the others still ship.
      @lost_languages = []
      not_served = Hash.new { |h, k| h[k] = [] }
      renderings = start_renderings(script, languages, @base_name)

      languages.each do |lang|
        lang_code = lang["code"]
        begin
          output_path = produce_single_language(script, lang, @base_name, intro_path, outro_path, renderings[lang_code])
          output_paths << output_path
          @logger.log("\u2713 Episode ready (#{lang_code}): #{output_path}")
          puts "\u2713 Episode ready (#{lang_code}): #{output_path}" unless @options[:verbosity] == :quiet
        rescue ModelNotServedError => e # skippable per-language: named once below, for every language it cost
          @lost_languages << lang_code
          not_served[e.message] << lang_code
        rescue => e # skippable per-language: other languages still ship; all failing raises below
          @lost_languages << lang_code
          @logger.error("Language #{lang_code} failed: #{e.class}: #{e.message}")
          @logger.error(e.backtrace.first(5).join("\n"))
          msg = "Language #{lang_code} failed: #{e.message}"
          @warnings << msg
          $stderr.puts "\u2717 #{msg}" unless @options[:verbosity] == :quiet
        end
      end

      report_models_not_served(not_served)

      raise "All languages failed — no episodes produced" if output_paths.empty?
      output_paths
    ensure
      stop_renderings(renderings) if renderings
    end

    # The renderings into the non-primary languages, all started at once on
    # their own threads: { code => Rendering }. Each logs into its own buffer,
    # replayed when the language is reached, so its block stays contiguous.
    Rendering = Struct.new(:thread, :buffer)

    def start_renderings(script, languages, base_name)
      languages.reject { |lang| lang["code"] == @config.primary_language }.to_h do |lang|
        buffer = LogBuffer.new
        thread = Thread.new do
          Thread.current.report_on_exception = false
          render_language_script(script, lang, "#{base_name}-#{lang['code']}", buffer)
        end
        [lang["code"], Rendering.new(thread, buffer)]
      end
    end

    # The language's script once its rendering has finished; its buffered
    # lines reach the log first. A failed rendering raises here, in the
    # language's turn, exactly as the serial loop did.
    def join_rendering(rendering)
      rendering.thread.value
    ensure
      rendering.buffer.replay_to(@logger)
    end

    # Every rendering is stopped and joined before produce_episodes returns
    # or raises: a run leaving early (a kill, an error outside the
    # per-language rescue, even mid-join) leaves none still running. A
    # finished thread is untouched by the kill.
    def stop_renderings(renderings)
      renderings.each_value do |rendering|
        rendering.thread.kill.join
      rescue # skippable: that rendering's own failure, counted in its language's turn (or the run is ending)
        nil
      ensure
        rendering.buffer.replay_to(@logger)
      end
    end

    def render_language_script(script, lang, lang_basename, logger)
      lang_code = lang["code"]
      translated_path = File.join(@config.episodes_dir, "#{lang_basename}_script.md")
      translated_script, translated_source = ScriptArtifact.read_with_fallback(translated_path)
      if @options[:from_script] && translated_script
        logger.log("--from-script: loaded translated script for #{lang_code} from #{translated_path} (#{translated_source == :json ? 'JSON' : 'legacy markdown'})")
        translated_script
      else
        logger.log("--from-script: no saved #{lang_code} script, translating from English") if @options[:from_script]
        logger.phase_start("Translation (#{lang_code})")
        translator = TranslationAgent.new(
          target_language: lang_code,
          backend: lang["translator"] || "claude",
          model_override: lang["translation_model"],
          glossary: @config.translation_glossary_for(lang_code),
          logger: logger
        )
        translated = translator.translate(script)
        logger.phase_end("Translation (#{lang_code})")
        translated
      end
    end

    # A logger for one thread: holds every line until replay_to hands them,
    # in order, to the run's logger. Phase lines carry their own elapsed time.
    class LogBuffer
      def initialize
        @entries = []
        @started = {}
        @replayed = false
      end

      def log(message) = @entries << [:log, message]
      def warning(message) = @entries << [:warning, message]
      def error(message) = @entries << [:error, message]

      def phase_start(name)
        @started[name] = Time.now
        log("START #{name}")
      end

      def phase_end(name)
        elapsed = @started[name] ? Time.now - @started[name] : 0
        log("END #{name} (#{elapsed.round(2)}s)")
      end

      def replay_to(logger)
        return if @replayed

        @replayed = true
        @entries.each do |kind, message|
          kind = :log if kind == :warning && !logger.respond_to?(:warning)
          logger.public_send(kind, message)
        end
      end
    end

    # One line per model the vendor does not serve, naming the languages it
    # cost and the setting to change: no trace, the request itself was sound.
    def report_models_not_served(not_served)
      not_served.each do |reason, codes|
        msg = "No episode for #{codes.join(", ")}: #{reason}"
        @logger.error(msg)
        @warnings << msg
        $stderr.puts "✗ #{msg}" unless @options[:verbosity] == :quiet
      end
    end

    def produce_single_language(script, lang, base_name, intro_path, outro_path, rendering)
      lang_code = lang["code"]
      voice_id = lang["voice_id"]
      primary = lang_code == @config.primary_language
      lang_basename = primary ? base_name : "#{base_name}-#{lang_code}"

      lang_script = primary ? script : join_rendering(rendering)
      lang_script = check_language_script(lang_script, lang_code) unless primary

      # TranslationAgent#carry_over_sources already attaches English sources
      # (top-level + per-segment) to the translated script — they're URL+title
      # pairs that don't need translation.
      lang_script_path = File.join(@config.episodes_dir, "#{lang_basename}_script.md")
      save_script_debug(lang_script, lang_script_path, @logger,
                        links_config: @config.links_enabled? ? @config.links_config : nil)

      output_path = File.join(@config.episodes_dir, "#{lang_basename}.mp3")
      Voicer.new(logger: @logger).voice(
        segments: lang_script[:segments],
        output_path: output_path,
        voice_id: voice_id,
        title: lang_script[:title],
        author: @config.author,
        tts_model_id: @config.tts_model_id,
        pronunciation_pls_path: @config.pronunciation_pls_path_for(lang_code),
        intro_path: intro_path,
        outro_path: outro_path,
        lang_code: lang_code
      )
      output_path
    end

    # The reviewer's language-neutral mechanical fixes (no API call) on a
    # non-primary language script before it is saved and voiced. Findings
    # are logged; none of them holds the language back.
    def check_language_script(lang_script, lang_code)
      ScriptReviewer.check_language_script(lang_script, lang_code: lang_code, logger: @logger)
    end

    # Resumes from a previously-saved English script. Prefers the canonical
    # JSON artifact (preserves per-segment sources); falls back to the
    # markdown view (legacy, lossy) for older runs.
    def load_script_for_resume
      @base_name ||= @config.episode_basename(@today)
      md_path = File.join(@config.episodes_dir, "#{@base_name}_script.md")
      script, source = ScriptArtifact.read_with_fallback(md_path)

      unless script
        raise "--from-script: expected #{md_path} or its .json sibling but neither exists. " \
              "Run a full pipeline first, or pass --date YYYY-MM-DD to resume an older run."
      end

      @logger.log("--from-script: loaded English script from #{md_path} (#{source == :json ? 'JSON' : 'legacy markdown'})")
      script
    end

    def finalize(output_paths, script, research_data, priority_urls)
      languages_meta = output_paths.each_with_object({}) do |path, h|
        # Filename: <basename>.mp3 (primary) or <basename>-<lang>.mp3
        match = File.basename(path, ".mp3").match(/-([a-z]{2})\z/)
        code = match ? match[1] : @config.primary_language
        h[code] = {
          "duration" => AudioAssembler.probe_duration(path),
          "voiced_at" => Time.now.iso8601
        }
      end

      @history.record!(
        date: @today,
        title: script[:title],
        topics: research_data.map { |r| r[:topic] },
        urls: research_data.flat_map { |r| r[:findings].map { |f| f[:url] } },
        duration: AudioAssembler.probe_duration(output_paths.first),
        timestamp: Time.now.iso8601,
        languages: languages_meta,
        basename: @base_name
      )
      @logger.log("Episode recorded in history: #{@config.history_path}")

      consumed = priority_urls + Array(@dead_priority_urls)
      unless consumed.empty?
        priority_links = PriorityLinks.new(@config.links_path)
        priority_links.consume!(consumed)
        @logger.log("#{consumed.length} priority link(s) consumed")
      end

      total_time = (Time.now - @pipeline_start).round(2)
      @logger.log("Total pipeline time: #{total_time}s")

      warnings = @warnings + @logger.logged_warnings # the union RUN-OUTCOME counts (P34-10)
      if warnings.any?
        msg = "\u26A0 #{output_paths.length} episode(s) produced (with warnings)"
        @logger.log(msg)
        puts msg unless @options[:verbosity] == :quiet
        warnings.each do |w|
          @logger.log("  - #{w}")
          puts "  - #{w}" unless @options[:verbosity] == :quiet
        end
      else
        @logger.log("\u2713 #{output_paths.length} episode(s) produced")
      end
    end

    def log_dry_run_summary(topics, research_data, script)
      languages = @config.languages
      languages.each do |lang|
        @logger.log("[dry-run] Would synthesize + assemble for language: #{lang['code']}")
      end
      @logger.log("[dry-run] Skipping history.record!")

      total_findings = research_data.sum { |r| r[:findings].length }
      total_time = (Time.now - @pipeline_start).round(2)
      @logger.log("Total pipeline time: #{total_time}s")
      summary = "[dry-run] Config validated, #{topics.length} topics, #{total_findings} stub findings, #{script[:segments].length} segments, #{languages.length} language(s) — no API calls made"
      @logger.log(summary)
      puts summary unless @options[:verbosity] == :quiet
    end

    # An unknown `type:` never runs the paid news pipeline by default
    # (Q-133); refused inside the run so its log ends in a RUN-OUTCOME line.
    def preflight_type!
      type_error = PodcastConfig.type_error(@config.type)
      return unless type_error

      raise "guidelines.md: #{type_error}"
    end

    # Strict reads before any paid or written step: the commit writes
    # history.yml strictly, and a language run writes excluded_urls.yml
    # mid-run, so a corrupt file stops the run here rather than after the
    # episode is produced and moved into place (Q-140).
    def preflight_owner_data!
      YamlLoader.load(@config.history_path, default: [], raise_on_error: true, empty: :raise)
      YamlLoader.load(@config.excluded_urls_path, default: [], raise_on_error: true) if @config.type == "language"
    end

    # One DNS lookup before any phase: a dead network fails here in seconds
    # with a single line instead of hours of stacked retries (P1-13).
    def preflight_network!(logger)
      Connectivity.preflight!
    rescue Connectivity::PreflightError => e
      logger.error(e.message)
      raise
    end

    def verify_ffmpeg!(logger)
      require "open3"
      _out, _err, status = Open3.capture3("ffmpeg", "-version")
      unless status.success?
        logger.error("ffmpeg is not working correctly. Install with: brew install ffmpeg")
        raise "ffmpeg is not working correctly"
      end
    rescue Errno::ENOENT
      logger.error("ffmpeg is not installed or not on $PATH. Install with: brew install ffmpeg")
      raise "ffmpeg is not installed or not on $PATH. Install with: brew install ffmpeg"
    end

    def save_script_debug(script, path, logger, links_config: nil)
      ScriptArtifact.save(path, script, links_config: links_config)
      logger.log("Script saved to #{path}")
    end
  end
end
