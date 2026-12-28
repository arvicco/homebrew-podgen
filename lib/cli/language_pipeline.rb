# frozen_string_literal: true

require "tmpdir"
require "fileutils"
require "securerandom"
require "uri"

root = File.expand_path("../..", __dir__)

require_relative File.join(root, "lib", "audio_trimmer")
require_relative File.join(root, "lib", "episode_source")
require_relative File.join(root, "lib", "transcription", "engine_manager")
require_relative File.join(root, "lib", "audio_assembler")
require_relative File.join(root, "lib", "agents", "lingq_agent")
require_relative File.join(root, "lib", "agents", "cover_agent")
require_relative File.join(root, "lib", "agents", "description_agent")
require_relative File.join(root, "lib", "youtube_downloader")
require_relative File.join(root, "lib", "vocabulary_annotator")
require_relative File.join(root, "lib", "vocab_ledger")
require_relative File.join(root, "lib", "vocab_cache")
require_relative File.join(root, "lib", "upload_tracker")
require_relative File.join(root, "lib", "timestamp_persister")
require_relative File.join(root, "lib", "subtitle_reconciliation_runner")
require_relative File.join(root, "lib", "subtitle_generator")
require_relative File.join(root, "lib", "video_generator")
require_relative File.join(root, "lib", "url_cleaner")
require_relative File.join(root, "lib", "transcript_discovery")
require_relative File.join(root, "lib", "transcript_parser")
require_relative File.join(root, "lib", "cover_resolver")
require_relative File.join(root, "lib", "auto_cover_resolver")
require_relative File.join(root, "lib", "episode_cover_resolver")
require_relative File.join(root, "lib", "post_pipeline_uploads")
require_relative File.join(root, "lib", "listening_archive")
require_relative File.join(root, "lib", "language_names")
require_relative File.join(root, "lib", "trim_planner")
require_relative File.join(root, "lib", "trim_rating")
require_relative File.join(root, "lib", "trim_feed_profile")
require_relative File.join(root, "lib", "story_screen")
require_relative File.join(root, "lib", "repost_check")
require_relative File.join(root, "lib", "agents", "story_boundary_agent")

module PodgenCLI
  class LanguagePipeline
    # Collected degradations; GenerateCommand reports them in RUN-OUTCOME.
    attr_reader :warnings
    # Why the run stopped when no error was logged (P34-10); RUN-OUTCOME first=.
    attr_reader :refusal

    # Source candidates found gone (404/410) or, unattended, out of the
    # length range before a run gives up (one count for both, Q-120).
    MAX_GONE_PICKS = 3

    # Unattended: the downloaded candidate is outside min/max length; it is
    # skipped for this run only and the next candidate is picked (Q-120).
    class LengthOutOfRange < StandardError; end

    # `x` at the trim or length prompt: the candidate is excluded (P29-5).
    class CandidateExcluded < StandardError; end

    def initialize(config:, options:, logger:, history:, today:)
      @config = config
      @options = options
      @dry_run = options[:dry_run] || false
      @local_file = options[:file]
      @youtube_url = options[:url]
      @rss_filter = options[:rss]
      @file_title = options[:title]
      @logger = logger
      @history = history
      @today = today
      @temp_files = []
      @warnings = []
      @youtube_captions = nil
      @episode_source = EpisodeSource.new(config: config, history: history, logger: logger)
      @staging_dir = File.join(File.dirname(config.episodes_dir), "episodes_staged")
    end

    def run
      @pipeline_start = Time.now
      logger.log("Language pipeline started#{@dry_run ? ' (DRY RUN)' : ''}")

      code = validate_image_options
      return code if code

      code = acquire_transcribed_source
      return code if code

      clean_or_generate_description(@episode, @reconciled_text || @transcription_result[:text])
      trim_outro
      assemble_episode
      persist_timestamps
      reconcile_subtitles
      save_transcript_and_cover
      annotate_vocabulary if @config.vocabulary_level
      commit_episode
      upload_to_lingq(@episode, @reconciled_text || @transcript, @output_path, @base_name) if @options[:lingq]
      upload_to_youtube if @options[:youtube]

      log_completion
      0
    rescue StoryScreen::Rejected => e # fatal: a named file or URL, or the last allowed pick, failed the screening
      logger.error("Source rejected by screening — \"#{@episode[:title]}\" (#{@episode[:audio_url]}): #{e.message}")
      unless @options[:verbosity] == :quiet
        $stderr.puts "\n✗ Source rejected by screening: \"#{@episode[:title]}\""
        e.reasons.each { $stderr.puts "  - #{it}" }
      end
      1
    rescue => e # fatal: anything that escapes a pipeline step means no canonical episode was produced
      logger.error("#{e.class}: #{e.message}")
      logger.error(e.backtrace.first(5).join("\n"))
      $stderr.puts "\n\u2717 Language pipeline failed: #{e.message}" unless @options[:verbosity] == :quiet
      1
    ensure
      cleanup_temp_files
      cleanup_staging
    end

    private

    attr_reader :logger

    # Acquires a source, trims and transcribes it. An RSS pick that fails
    # the screening (P28-5) or repeats a published episode (P28-7: checked
    # on the tale's lines before the cut, and on the final transcript
    # before anything is built from it) is excluded like a skipped
    # duplicate and the next candidate is drawn, at most MAX_GONE_PICKS
    # picks per run; a named file or URL has no next candidate, so its
    # rejection ends the run. Returns nil to go on, or an exit code.
    def acquire_transcribed_source
      code = acquire_episode
      raise CandidateExcluded if code == :excluded
      return code if code

      setup_staging
      raise CandidateExcluded if trim_source_audio == :excluded
      discover_transcript
      transcribe
      reject_repost!(@reconciled_text || @transcription_result[:text])
      nil
    rescue StoryScreen::Rejected => e
      raise if @local_file || @youtube_url
      warn!("Source rejected by screening — \"#{@episode[:title]}\" (#{@episode[:audio_url]}): #{e.message}")
      exclude_current_episode!
      @gone_picks = (@gone_picks || 0) + 1
      raise if @gone_picks >= MAX_GONE_PICKS
      forget_abandoned_pick
      retry
    rescue CandidateExcluded
      # P29-5: `x` at a prompt (already excluded and archived there) offers
      # the next candidate in the same run, within the same pick limit; a
      # named file or URL has none. An exclusion is a normal outcome: exit 0.
      return 0 if @local_file || @youtube_url
      @gone_picks = (@gone_picks || 0) + 1
      if @gone_picks >= MAX_GONE_PICKS
        logger.log("#{MAX_GONE_PICKS} candidates set aside in this run — stopping")
        return 0
      end
      forget_abandoned_pick
      retry
    end

    # Nothing of the abandoned pick reaches the next: its reference text,
    # its trim record and prompt state; its cut file is still cleaned up.
    def forget_abandoned_pick
      logger.log("Picking the next candidate")
      @rss_episode_image = nil
      @temp_files.concat(@trimmer.temp_files) if @trimmer
      @youtube_captions = @trim_method = @listening_prompt = @trim_reject_reason = nil
      @story = nil
      @prepass_transcript = @key_terms_logged = nil
      @transcription_result = @reconciled_text = @comparison_results = @comparison_errors = @groq_words = nil
      @engine_record = nil
    end

    # Raises StoryScreen::Rejected when +text+ repeats an episode already
    # in episodes/ (RepostCheck, P28-7). --force re-processes on purpose
    # and is not checked.
    def reject_repost!(text)
      return if @options[:force] || text.to_s.empty?

      match = repost_check.match(text, except: @base_name)
      return unless match

      raise StoryScreen::Rejected, ["already published as #{match[:basename]} " \
        "(#{(match[:overlap] * 100).round} % of the text is the same; --force to process it anyway)"]
    rescue StoryScreen::Rejected
      raise
    rescue => e # skippable: the check reads published transcripts; the episode goes on unchecked
      warn!("Re-post check failed (#{e.class}: #{e.message}); not checked")
    end

    def repost_check
      @repost_check ||= RepostCheck.new(episodes_dir: @config.episodes_dir)
    end

    def setup_staging
      FileUtils.rm_rf(@staging_dir)
      FileUtils.mkdir_p(@staging_dir)
    end

    # Moves all staged files to episodes/ and writes history atomically.
    def commit_episode
      logger.phase_start("Commit")
      staged_files = Dir.glob(File.join(@staging_dir, "*"))
      staged_files.each do |src|
        dest = File.join(@config.episodes_dir, File.basename(src))
        FileUtils.mv(src, dest)
      end
      @output_path = File.join(@config.episodes_dir, "#{@base_name}.mp3")
      record_history
      logger.log("Committed #{staged_files.length} file(s) to #{@config.episodes_dir}")
      logger.phase_end("Commit")
    end

    # Removes staging dir if it still exists (on failure or after commit).
    def cleanup_staging
      FileUtils.rm_rf(@staging_dir) if @staging_dir && Dir.exist?(@staging_dir)
    end

    # Validates --image option early. Returns exit code on error, nil on success.
    def validate_image_options
      if @options[:image] == "thumb" && !@youtube_url
        @refusal = "--image thumb is only valid with --url (YouTube)"
        $stderr.puts "Error: #{@refusal}"
        return 1
      end

      if @options[:image] == "last"
        screenshot = CoverResolver.latest_screenshot
        unless screenshot
          @refusal = "no screenshots found on ~/Desktop"
          $stderr.puts "Error: #{@refusal}"
          return 1
        end
        @options[:image] = screenshot
        logger.log("Resolved --image last → #{screenshot}")
      end

      nil
    end

    # Acquires episode metadata + source audio from local file, YouTube, or RSS.
    # Sets @episode and @source_audio_path on success.
    # Returns exit code on early exit (dry-run, error, dedup), nil on success.
    def acquire_episode
      if @local_file
        acquire_local_file
      elsif @youtube_url
        acquire_youtube
      else
        acquire_rss
      end
    end

    def acquire_local_file
      logger.phase_start("Local File")
      @episode = @episode_source.build_local(@local_file, @file_title)
      logger.log("Local file: \"#{@episode[:title]}\" (#{@local_file})")
      logger.phase_end("Local File")

      return 1 if @episode_source.already_processed?(@episode, force: @options[:force], dry_run: @dry_run)

      if @dry_run
        log_dry_run("Config validated, local file \"#{@episode[:title]}\" — no API calls")
        return 0
      end

      @source_audio_path = File.expand_path(@local_file)
      nil
    end

    def acquire_youtube
      if @dry_run
        logger.log("[dry-run] YouTube URL: #{@youtube_url}")
        log_dry_run("Config validated, YouTube URL provided — no API calls")
        return 0
      end

      logger.phase_start("YouTube")
      downloader = YouTubeDownloader.new(logger: logger)
      metadata = downloader.fetch_metadata(@youtube_url)
      @episode = @episode_source.build_youtube(metadata, title_override: @file_title)
      logger.log("YouTube video: \"#{@episode[:title]}\" (#{metadata[:duration]}s)")
      logger.phase_end("YouTube")

      return 1 if @episode_source.already_processed?(@episode, force: @options[:force], dry_run: @dry_run)

      logger.phase_start("Download Audio")
      @source_audio_path = downloader.download_audio(@youtube_url)
      @temp_files << @source_audio_path
      logger.log("Downloaded YouTube audio: #{(File.size(@source_audio_path) / (1024.0 * 1024)).round(2)} MB")
      logger.phase_end("Download Audio")

      # Download thumbnail (always — used as fallback or via --image thumb)
      thumb_path = downloader.download_thumbnail(@youtube_url)
      if thumb_path
        @temp_files << thumb_path
        @youtube_thumbnail = thumb_path
      end

      # Fetch captions in target language (non-fatal)
      caption_lang = @config.transcription_language
      if caption_lang
        @youtube_captions = downloader.fetch_captions(@youtube_url, language: caption_lang)
      end

      nil
    end

    def acquire_rss
      logger.phase_start("Fetch Episode")
      duplicate_prompt = @options[:ask_trim] ? method(:ask_duplicate_interactive) : nil
      @episode = @episode_source.fetch_next(force: @options[:force], rss_filter: @rss_filter,
        duplicate_prompt: duplicate_prompt, persist: !@dry_run)
      unless @episode
        logger.error("No new episodes found in RSS feeds")
        return 1
      end
      @episode[:title] = @file_title if @file_title
      ep_info = "\"#{@episode[:title]}\""
      ep_info += " (#{@episode[:duration]})" if @episode[:duration]
      ep_info += " [#{(@episode[:file_size] / (1024.0 * 1024)).round(1)} MB]" if @episode[:file_size]&.positive?
      logger.log("Selected episode: #{ep_info}")
      logger.log("  URL: #{@episode[:audio_url]}")
      # Stash per-feed image config for resolve_episode_cover
      @current_episode_feed_base_image = @episode.delete(:base_image)
      feed_image = @episode.delete(:image)
      @current_episode_image_none = (feed_image == "none")
      # Per-feed image: supports same values as --image (path, "last", "thumb", "none")
      @current_episode_feed_image = @current_episode_image_none ? nil : resolve_feed_image(feed_image)
      @current_episode_feed_cover_opts = CoverResolver::OVERLAY_KEYS.each_with_object({}) do |k, h|
        v = @episode.delete(k)
        h[k] = v unless v.nil?
      end
      episode_image_url = @episode.delete(:image_url)
      @rss_episode_image = nil # a candidate rejected earlier in the run leaves none behind
      logger.phase_end("Fetch Episode")

      if @dry_run
        log_dry_run("Config validated, episode \"#{@episode[:title]}\" — no API calls")
        return 0
      end

      logger.phase_start("Download Audio")
      @source_audio_path = @episode_source.download_audio(@episode)
      @temp_files << @source_audio_path
      logger.log("Downloaded source audio: #{(File.size(@source_audio_path) / (1024.0 * 1024)).round(2)} MB")

      if episode_image_url
        @rss_episode_image = download_episode_image(episode_image_url)
      end
      logger.phase_end("Download Audio")

      verdict = listening_window("length") { enforce_length_post_download }
      return verdict if verdict

      nil
    rescue HttpDownloader::Gone => e
      # Q-100 (P11-1): a 404/410 source URL never comes back — exclude it,
      # count a warning naming it, and pick the next candidate (at most
      # MAX_GONE_PICKS picks per run, then fail with the last status).
      logger.phase_end("Download Audio")
      url = @episode[:audio_url]
      @episode_source.exclude_url!(url)
      warn!("Source episode gone (HTTP #{e.status}), excluded: #{url}")
      @gone_picks = (@gone_picks || 0) + 1
      raise if @gone_picks >= MAX_GONE_PICKS
      retry
    rescue LengthOutOfRange => e
      # Q-120 (P14-5): like Gone, but excluded for this run only — the
      # length range may change, so excluded_urls.yml is not written.
      @episode_source.exclude_for_run!(@episode[:audio_url])
      @gone_picks = (@gone_picks || 0) + 1
      if @gone_picks >= MAX_GONE_PICKS
        logger.error("#{e.message}; aborting")
        return 1
      end
      logger.log("Skipping #{@episode[:audio_url]} for this run; picking the next candidate")
      retry
    end

    # Probes the downloaded audio duration and rejects episodes outside the
    # configured min_length/max_length range. Returns nil to continue, an
    # exit code to abort, or :excluded after an x at the prompt; unattended,
    # an out-of-range episode raises LengthOutOfRange (acquire_rss picks the
    # next candidate).
    def enforce_length_post_download
      duration = AudioAssembler.probe_duration(@source_audio_path)
      @source_duration = duration
      verdict = @episode_source.length_check(duration)
      return nil if verdict == :ok

      reason = verdict == :too_long ? "too long" : "too short"
      min_s = @config.min_length_seconds
      max_s = @config.max_length_seconds
      range = "#{format_length(min_s)}–#{format_length(max_s)}"
      actual = format_length(duration)
      warning = "Episode duration #{actual} is #{reason} (allowed range #{range})"

      if @options[:ask_trim]
        logger.log("Asking: #{warning}") # the owner decides at the prompt; not counted, so no "Warning:" (P34-10)
        prompt = "Episode is #{reason} (#{actual}, allowed #{range}). [t]rim manually / e[x]clude / [a]bort? "
        $stdout.print(prompt)
        $stdout.flush
        choice = ($stdin.gets || "").strip.downcase
        case choice
        when "t", "trim"
          logger.log("Continuing with manual trim despite out-of-range duration")
          return nil
        when "x", "exclude"
          archive_rejection(verdict.to_s, "length")
          @episode_source.exclude_url!(@episode[:audio_url])
          logger.log("Excluded #{@episode[:audio_url]}")
          return :excluded
        else
          archive_rejection("aborted", "length")
          logger.log("Aborted by user")
          @refusal = "aborted at the length prompt (#{actual} is #{reason}, allowed #{range})"
          return 1
        end
      end

      warn!(warning) # Q-101 (P11-4)
      raise LengthOutOfRange, warning
    end

    def format_length(secs)
      return "?" unless secs
      m = (secs / 60).to_i
      s = (secs % 60).round
      "#{m}:#{s.to_s.rjust(2, '0')}"
    end

    def trim_source_audio
      assembler = AudioAssembler.new(logger: logger)
      @trimmer = AudioTrimmer.new(assembler: assembler, logger: logger)

      if @options[:ask_trim]
        result = listening_window("trim") { ask_trim_interactive }
        @trim_method = "manual"
      elsif @options[:ask_nothing] || @options[:ask_review]
        result = story_trim
      end
      if result == :exclude
        archive_rejection(@trim_reject_reason, @listening_prompt)
        exclude_current_episode!
        return :excluded
      end
      skip, cut = result || configured_trim
      snip = @options[:snip]
      archive_kept_pair(skip, cut, snip) if @trim_method
      @prepass_transcript = prepass_transcript(skip, cut, snip)
      @source_audio_path = @trimmer.apply_trim(@source_audio_path, skip: skip, cut: cut, snip: snip)
      fade_story_edges
    end

    # The Scribe transcript of the audio about to be kept, built from the
    # words of the story pre-pass (P28-6), so the transcription step does
    # not request it again. nil (the engine is asked as usual) without a
    # pre-pass, or when the trim keeps more than one piece (a snip).
    def prepass_transcript(skip, cut, snip)
      words = @story && @story[:words]
      return nil unless words&.any? && @source_duration

      total = @source_duration.to_f
      keeps = AudioTrimmer.keep_segments(total, skip: skip, cut: cut, snip: snip)
      return nil if keeps.length > 1

      from, to = keeps.empty? ? [0.0, total] : [keeps.first.from, keeps.first.to]
      Transcription::ElevenlabsEngine.result_from_words(words, from: from, to: to,
        language: @config.transcription_language)
    rescue => e # skippable: the engine is asked for the trimmed audio as before
      logger.log("Pre-pass words not reusable (#{e.class}: #{e.message}); transcribing the trimmed audio")
      nil
    end

    # The skip/cut a flag-less run uses: CLI, then per-feed, then show config.
    def configured_trim
      skip = @options[:no_skip] ? nil : (@options[:skip] || @episode[:skip] || @config.skip)
      cut = @options[:no_cut] ? nil : (@options[:cut] || @episode[:cut] || @config.cut)
      [skip, cut]
    end

    # Story trim (P26-2): one pre-pass transcription of the untrimmed
    # source, STORY_MARKINGS markings, the pause-rule plan and its rating.
    STORY_MARKINGS = 2
    # A cut rated under this is still made, as a counted warning.
    LOW_RATING = 60

    # The source is screened first (StoryScreen, P28-1): not a story, not
    # in the show's language, or an extracted part that is not the bulk of
    # the audio raises StoryScreen::Rejected — the run ends with that error
    # in either mode; no plan is shown or applied and nothing is recorded.
    # --ask-nothing: [skip, cut] of the plan, whatever its rating; nil when
    # the pre-pass or the marker failed (the caller then uses the configured
    # trim, as a flag-less run would). --ask-review N: the same at a rating
    # of N or more; under N, or after a failure, the answer of the review
    # (P26-3) or of the manual prompts ([skip, cut] or :exclude).
    def story_trim
      begin
        duration = AudioAssembler.new(logger: logger).probe_duration(@source_audio_path)
        @source_duration = duration
        @story = plan_story_trim(duration)
      rescue StoryScreen::Rejected
        raise
      rescue => e # skippable: the configured skip/cut (or, attended, the manual prompts) stands in
        return story_trim_failed(e)
      end
      rating = @story[:rating]
      logger.log("Automatic story trim rated #{rating[:cut]} (start #{rating[:start]}, end #{rating[:end]}): " \
        "#{format_clock(@story[:plan][:skip])}–#{format_clock(@story[:plan][:cut_point])}")
      if @options[:ask_review] && review_story?(rating[:cut])
        return listening_window("review", attended: true) { review_story_trim(duration) }
      end
      unreviewed_story_cut(duration)
    end

    # The plan applied with nobody reviewing it (--ask-nothing, a rating
    # at or over N, or EOF at the review prompt), with the low-rating
    # warning.
    def unreviewed_story_cut(duration)
      rating = @story[:rating]
      if rating[:cut] < LOW_RATING
        warn!("Automatic story trim rated #{rating[:cut]} (under #{LOW_RATING}); cut anyway — " \
          "start: #{@story[:marking][:start_note]}; end: #{@story[:marking][:end_note]}")
      end
      @trim_method = "auto"
      plan_pair(@story[:plan], duration)
    end

    # Without a typed threshold, --ask-review uses the show's trim_review.
    DEFAULT_REVIEW_THRESHOLD = 80

    # Under the threshold, and always at REVIEW_ALL (the top rating is 100,
    # so "under 100" alone would let it through unreviewed).
    REVIEW_ALL = 100

    def review_story?(rating) = rating < review_threshold || review_threshold >= REVIEW_ALL

    def review_threshold
      threshold = @options[:ask_review]
      threshold.is_a?(Integer) ? threshold : (@config.trim_review || DEFAULT_REVIEW_THRESHOLD)
    end

    # Where the threshold came from, for the review header (P29-7).
    def review_threshold_source
      return "--ask-review" if @options[:ask_review].is_a?(Integer)

      @config.trim_review ? "the show's trim_review" : "the default threshold"
    end

    # Unattended: a counted warning and the configured trim (nil). Under
    # --ask-review the human is there: one line, then the manual prompts.
    def story_trim_failed(error)
      failure = "Automatic story trim failed (#{error.class}: #{error.message})"
      unless @options[:ask_review]
        warn!("#{failure}; used the configured skip/cut")
        return nil
      end

      logger.log("#{failure}; asking for skip/cut")
      $stderr.puts "#{failure} — enter skip/cut by hand"
      @trim_method = "manual"
      listening_window("trim", attended: true) { ask_trim_interactive }
    end

    # Lines shown either side of each planned edge; the preview starts this
    # many seconds before a cut.
    REVIEW_CONTEXT = 3
    REVIEW_LEAD = 4.0

    # --ask-review under N: the plan printed, the source previewed from just
    # before the start cut, one prompt. Enter accepts (reviewed), `skip cut`
    # corrects (corrected), m asks the manual prompts, x excludes; s / e
    # replay from just before the start / end cut. EOF answers nothing: the
    # plan stands unreviewed (unreviewed_story_cut).
    def review_story_trim(duration)
      plan = @story[:plan]
      print_story_review(duration)
      $stderr.puts "Opening QuickTime preview #{REVIEW_LEAD.to_i} s before the start cut " \
        "(#{format_clock(review_point(plan[:skip]))}); prompt is ready now:"
      start_preview(@source_audio_path)
      preview_seek(review_point(plan[:skip]))
      bad = 0
      loop do
        @listening_prompt = "review"
        $stderr.print "Enter to accept, s/e to replay the start/end cut, `skip cut` to correct " \
          "(skip in seconds or min:sec, cut at min:sec), m for manual, x to exclude: "
        input = $stdin.gets&.strip
        case input&.downcase
        when nil # EOF: nobody reviewed it
          logger.log("No answer at the review prompt (EOF); the plan stands unreviewed")
          return unreviewed_story_cut(duration)
        when ""
          @trim_method = "reviewed"
          return plan_pair(plan, duration)
        when "s" then preview_seek(review_point(plan[:skip]))
        when "e" then preview_seek(review_point(plan[:cut_point]))
        when "x" then return trim_exclusion(:exclude)
        when "m"
          stop_preview
          @trim_method = "manual"
          return ask_trim_interactive
        else
          pair = review_correction(input, duration)
          if pair
            @trim_method = "corrected"
            return pair
          end
          bad += 1
          if bad >= TRIM_ATTEMPTS
            logger.log("No valid review answer after #{TRIM_ATTEMPTS} attempts; excluding the candidate")
            return trim_exclusion(:bad_input)
          end
        end
      end
    ensure
      stop_preview
    end

    def review_point(seconds) = [seconds - REVIEW_LEAD, 0.0].max.round(3)

    # A typed `skip cut` pair (each in ask_time_value's formats, the cut a
    # min:sec point or 0), or nil after saying what is wrong with it.
    def review_correction(input, duration)
      parts = input.split
      unless parts.length == 2
        $stderr.puts "Two values: skip and cut (e.g. 0:12 4:05; 0 for none)"
        return nil
      end
      skip, cut = parts.map { TimeValue.parse(it) }
      # The screen shows absolute cut times; a bare number would be read
      # as seconds from the end (0 stays "no cut").
      if cut.positive? && !cut.absolute?
        $stderr.puts "Enter the cut as min:sec, the point it starts at (e.g. 4:05); 0 for none"
        return nil
      end
      return [skip, cut] if AudioTrimmer.keep_segments(duration, skip: skip, cut: cut, snip: nil).any?

      $stderr.puts "#{trim_pair_text(skip, cut)} leave nothing of #{duration.round(1)}s"
      nil
    rescue ArgumentError
      $stderr.puts "Not a time value: #{input.inspect} (seconds like 30, or min:sec like 1:20)"
      nil
    end

    def print_story_review(duration)
      rating = @story[:rating]
      marking = @story[:marking]
      plan = @story[:plan]
      source = review_threshold_source
      why = (review_threshold >= REVIEW_ALL) ? "#{source} #{REVIEW_ALL} reviews every cut" : "under #{source} #{review_threshold}"
      $stderr.puts "\nAutomatic trim rated #{rating[:cut]} (#{why}): " \
        "start #{rating[:start]}#{feed_input_text(:start)}, end #{rating[:end]}#{feed_input_text(:end)}"
      %i[start end].each do |side|
        agree = {true => ", markings agree", false => ", markings disagree"}[@story[:agree][side]]
        $stderr.puts "  #{side}: #{marking[:"#{side}_confidence"]} confidence#{agree} — #{marking[:"#{side}_note"]}"
      end
      kept = plan[:kept]
      {start: [kept[:first], plan[:skip]], end: [kept[:last], plan[:cut_point]]}.each do |side, (edge, at)|
        $stderr.puts "#{side.to_s.capitalize} cut at #{format_clock(at)}#{" (fade)" if plan[side][:fade]}: " \
          "#{plan[side][:reason]}"
        from = (side == :start) ? edge - REVIEW_CONTEXT : edge - REVIEW_CONTEXT + 1
        (from...(from + 2 * REVIEW_CONTEXT)).each do |i|
          next unless i.between?(0, @story[:lines].length - 1)

          $stderr.puts review_line(i, kept, marking[:labels])
        end
      end
      $stderr.puts "Planned: skip #{format_clock(plan[:skip])}, cut at #{format_clock(plan[:cut_point])} " \
        "(keeps #{format_clock(plan[:cut_point] - plan[:skip])} of #{format_clock(duration)})"
    end

    # One transcript line: kept / dropped, a dropped (or a kept framing)
    # line's soft/hard label.
    def review_line(index, kept, labels)
      line = @story[:lines][index]
      label = labels[index]
      state = if index.between?(kept[:first], kept[:last])
        label ? "keep #{label}" : "keep"
      else
        "drop #{label || "hard"}"
      end
      format("  [%d] %s-%s  %-9s %s", index, format_clock(line[:start]), format_clock(line[:end]), state, line[:text])
    end

    # The one place the story-boundary marking and the rating are called
    # (P26-2): engine lines → marking × STORY_MARKINGS → reconcile → plan →
    # rating. The feed's archived human-checked trims (TrimFeedProfile)
    # give the marker its examples and the rating its range; the feed
    # entry's anchors and the show's min_pause come from the config (P26-4).
    # Raises on any failure (engine, refusal, malformed answer, no lines).
    def plan_story_trim(duration)
      code = @config.transcription_language
      transcript = story_engine.transcribe_lines(@source_audio_path)
      lines = transcript[:lines] || []
      language = LANGUAGE_NAMES[code] || code
      # No speech at all: nothing to mark, the bulk question already fails.
      StoryScreen.check!(lines: lines, markings: [], duration: duration, language: language) if lines.empty?

      feed_key = EpisodeSource.feed_key(@episode[:audio_url])
      history = story_feed_history(feed_key)
      anchors = TrimFeedProfile.anchors_for(@config.sources["rss"], feed_key: feed_key, feed_url: @episode[:feed_url])
      agent = story_agent
      markings = Array.new(STORY_MARKINGS) do
        agent.mark(language: language, title: @episode[:title].to_s, duration: duration,
          lines: lines, events: transcript[:events] || [], examples: history[:examples], anchors: anchors)
      end
      reconciled = TrimPlanner.reconcile(markings)
      marking = reconciled[:marking]
      agree = reconciled[:agree]
      plan = TrimPlanner.plan(lines: lines, marking: marking, duration: duration, min_pause: @config.min_pause)
      StoryScreen.check!(lines: lines, markings: markings, plan: plan, duration: duration, language: language,
        min_length: @config.min_length_seconds)
      reject_repost!(lines[plan[:kept][:first]..plan[:kept][:last]].to_a.map { it[:text] }.join(" "))
      feed_inputs = TrimRating.feed_inputs(lines: lines, plan: plan, duration: duration, profile: history[:profile],
        anchors: anchors)
      rating = TrimRating.rate(**%i[start end].to_h do |side|
        [side, {confidence: marking[:"#{side}_confidence"], agree: agree[side], moved: plan[side][:moved],
                fade: plan[side][:fade], tale: marking[:tale], cuts: TrimRating.cuts?(plan, side, duration),
                **feed_inputs[side]}]
      end)
      {lines: lines, marking: marking, agree: agree, plan: plan, rating: rating, feed_inputs: feed_inputs,
       words: transcript[:words]}
    end

    # { profile:, examples: } of the episode's feed, leaving out any record
    # of this same episode (a re-run must not grade itself). An archive
    # that cannot be read gives no profile and no examples: logged, the
    # plan goes on without them.
    def story_feed_history(feed_key)
      reader = TrimFeedProfile.new(archive_dir: listening_archive_dir)
      own = reader.records.select { it[:record]["audio_url"] == @episode[:audio_url] }.map { it[:basename] }
      reader.inputs(feed_key, exclude: own)
    rescue => e # skippable: the plan is made without the feed's history
      logger.log("Feed trim history unreadable (#{e.class}: #{e.message}); planning without it")
      {profile: nil, examples: []}
    end

    # The feed inputs one edge's rating used, for the review's rating line.
    def feed_input_text(side)
      inputs = @story[:feed_inputs][side]
      parts = []
      parts << (inputs[:in_feed_range] ? "in feed range" : "out of feed range") unless inputs[:in_feed_range].nil?
      parts << "anchor #{inputs[:anchor] ? "ok" : "missed"}" unless inputs[:anchor].nil?
      parts.empty? ? "" : " (#{parts.join(", ")})"
    end

    def story_engine
      require_relative File.join(File.expand_path("../..", __dir__), "lib", "transcription", "elevenlabs_engine")
      require_relative File.join(File.expand_path("../..", __dir__), "lib", "transcription", "key_terms")
      # The same key terms EngineManager gives its engines (P35-3): this
      # prepass result is reused as the "elab" transcript.
      key_terms = Transcription::KeyTerms.from({title: @episode&.dig(:title), description: @episode&.dig(:description)})
      logger.log("Key terms (#{key_terms.size}): #{key_terms.join(", ")}")
      @key_terms_logged = true
      Transcription::ElevenlabsEngine.new(language: @config.transcription_language, logger: logger, key_terms: key_terms)
    end

    def story_agent
      StoryBoundaryAgent.new(logger: logger)
    end

    # The plan as the trimmer's values: skip from the start, the cut an
    # absolute point (none at the file's end).
    def plan_pair(plan, duration)
      skip = plan[:skip].positive? ? TimeValue.new(plan[:skip]) : nil
      cut = plan[:cut_point] < duration ? TimeValue.new(plan[:cut_point], absolute: true) : nil
      [skip, cut]
    end

    # A planned edge with no pause gets a short fade; a typed correction
    # or a manual trim gets none.
    def fade_story_edges
      return unless @story && %w[auto reviewed].include?(@trim_method)

      fade_in = @story[:plan][:start][:fade]
      fade_out = @story[:plan][:end][:fade]
      return unless fade_in || fade_out

      faded = File.join(Dir.tmpdir, "podgen_faded_#{Process.pid}_#{SecureRandom.hex(4)}.mp3")
      @temp_files << faded
      @source_audio_path = AudioAssembler.new(logger: logger)
        .fade_edges(@source_audio_path, faded, fade_in: fade_in, fade_out: fade_out)
    end

    # The automatic plan beside the values that were cut (P26-2): string
    # keys all the way down, so the sidecar stays plain YAML.
    # A manual trim after a review (m) keeps only the plan: the model's
    # edges, rating and agreement do not describe the human's cut.
    def story_record
      return {method: @trim_method} unless @story

      marking = @story[:marking]
      plan = @story[:plan]
      proposed = {"skip" => plan[:skip], "cut_point" => plan[:cut_point]}
      return {method: @trim_method, plan: proposed} if @trim_method == "manual"

      edges = %w[start end].to_h do |side|
        edge = plan[side.to_sym]
        tale_line = @story[:lines][marking[(side == "start") ? :first : :last]]
        [side, {"tale_line" => tale_line[:text], "confidence" => marking[:"#{side}_confidence"],
                "note" => marking[:"#{side}_note"], "rating" => @story[:rating][side.to_sym],
                "moved" => edge[:moved], "fade" => edge[:fade], "pause" => edge[:pause]}]
      end
      {method: @trim_method, rating: @story[:rating][:cut],
       plan: proposed, edges: edges,
       markings_agree: @story[:agree].transform_keys(&:to_s)}
    end

    def format_clock(secs)
      format("%d:%04.1f", (secs / 60).to_i, secs % 60)
    end

    def exclude_current_episode!
      url = UrlCleaner.clean(@episode[:audio_url])
      @episode_source.exclude_url!(url)
      logger.log("Excluded episode: #{url}")
      $stderr.puts "Excluded: \"#{@episode[:title]}\""
    end

    # QuickTime Player preview (P00-7): frontmost + autoplay are native
    # AppleScript verbs — Quick Look could do neither from a spawned
    # process. Launch via `open -a` (avoids the tell-before-registered
    # -600 race); still imports nothing into any library. Both scripts act
    # only on the document for our file — another open document is never
    # played or closed. QuickTime documents expose `file` (no `whose`
    # filter on it), and its POSIX path is the resolved one (/private/...).
    # +at+ (seconds): position the document there before playing (P26-3).
    def preview_play_script(path, at: nil)
      position = at ? "set current time of d to #{at}\n#{" " * 18}" : ""
      <<~APPLESCRIPT
        tell application "QuickTime Player"
          repeat 25 times
            repeat with d in documents
              try
                if POSIX path of ((file of d) as alias) is #{applescript_string(preview_document_path(path))} then
                  #{position}play d
                  return
                end if
              end try
            end repeat
            delay 0.2
          end repeat
        end tell
      APPLESCRIPT
    end

    def preview_close_script(path)
      <<~APPLESCRIPT
        if application "QuickTime Player" is running then
          tell application "QuickTime Player"
            repeat with d in documents
              try
                if POSIX path of ((file of d) as alias) is #{applescript_string(preview_document_path(path))} then
                  close d saving no
                  exit repeat
                end if
              end try
            end repeat
          end tell
        end if
      APPLESCRIPT
    end

    def preview_document_path(path)
      File.realpath(path)
    rescue SystemCallError
      path
    end

    def applescript_string(text)
      %("#{text.gsub(/[\\"]/) { "\\#{it}" }}")
    end

    def preview_open_command(path)
      ["open", "-a", "QuickTime Player", path]
    end

    def start_preview(path)
      return unless system(*preview_open_command(path))
      @preview_started = true
      @preview_path = path
      # Autoplay waits for the document to load — background it so the
      # skip/cut prompts appear immediately.
      pid = spawn("osascript", "-e", preview_play_script(path), [:out, :err] => "/dev/null")
      Process.detach(pid)
    rescue Errno::ENOENT
      @preview_started = false # no osascript/open — prompts still work
    end

    # Re-positions the open preview (backgrounded, like the autoplay).
    def preview_seek(seconds)
      return unless @preview_started

      pid = spawn("osascript", "-e", preview_play_script(@preview_path, at: seconds), [:out, :err] => "/dev/null")
      Process.detach(pid)
    rescue Errno::ENOENT
      nil # no osascript: the printed min:sec still says where to scrub
    end

    def stop_preview
      return unless @preview_started
      system("osascript", "-e", preview_close_script(@preview_path), [:out, :err] => "/dev/null")
      @preview_started = false
    end

    # Re-post guard (Q-88): a candidate whose title matches an earlier
    # episode — asked before any download; anything but k = skip.
    def ask_duplicate_interactive(episode, match)
      kind = match[:same_feed] ? "same feed — likely a re-post" : "other feed — possibly a different telling"
      $stderr.puts "\nCandidate \"#{episode[:title]}\" matches an earlier episode by title."
      $stderr.print "[d]uplicate skip / [a]ll duplicates of this feed / [k]eep (#{kind}; earlier: #{match[:basename]} \"#{match[:title]}\"): "
      $stdin.gets&.strip
    end

    def ask_trim_interactive
      duration = AudioAssembler.new(logger: logger).probe_duration(@source_audio_path)
      $stderr.puts "\nAudio downloaded: #{duration.round(1)}s (#{(duration / 60).to_i}:#{format('%04.1f', duration % 60)})"
      @source_duration = duration
      # A --snip that removes everything leaves no skip/cut answer that
      # could work: a CLI typo fails the run, the candidate is not excluded.
      if @options[:snip] && AudioTrimmer.keep_segments(duration, skip: nil, cut: nil, snip: @options[:snip]).empty?
        message = "snip #{@options[:snip]} leaves nothing of #{duration.round(1)}s"
        $stderr.puts "#{message} — fix --snip and run again"
        raise AudioTrimmer::NothingKept, message
      end
      $stderr.puts "Opening QuickTime preview — auto-plays in front; scrub, read min:sec; prompt is ready now:"
      start_preview(@source_audio_path)

      # The same episode listened to before (a failed run, a regen): its
      # kept pair can be reused with one answer.
      rec = recorded_trim
      $stderr.puts "Recorded for this episode: #{recorded_hint(*rec)} — r to reuse both" if rec

      # A pair that removes everything is asked again (the trimmer would
      # refuse it); TRIM_ATTEMPTS such pairs take the bad-input path.
      TRIM_ATTEMPTS.times do
        @listening_prompt = "skip"
        skip = ask_time_value("skip intro", reuse: !rec.nil?)
        if skip == :reuse
          skip, cut = rec
        else
          return trim_exclusion(skip) if skip.is_a?(Symbol)

          @listening_prompt = "cut"
          cut = ask_time_value("cut outro")
          return trim_exclusion(cut) if cut.is_a?(Symbol)
        end

        return [skip, cut] if AudioTrimmer.keep_segments(duration, skip: skip, cut: cut, snip: @options[:snip]).any?

        $stderr.puts "#{trim_pair_text(skip, cut)} leave nothing of #{duration.round(1)}s — enter again"
      end
      logger.log("No skip/cut pair leaving any audio after #{TRIM_ATTEMPTS} attempts; excluding the candidate")
      trim_exclusion(:bad_input)
    ensure
      stop_preview
    end

    def trim_pair_text(skip, cut)
      cut_text = cut&.absolute? ? "at #{cut.to_f.round(1)}s" : "#{cut.to_f.round(1)}s"
      text = "skip #{skip.to_f.round(1)}s + cut #{cut_text}"
      @options[:snip] ? "#{text} + snip #{@options[:snip]}" : text
    end

    # The record's own pair, without this run's snip; a blank value prints
    # nothing (a blank cut is no cut, not "cut 0.0s").
    def recorded_hint(skip, cut)
      parts = []
      parts << "skip #{skip.to_f.round(1)}s" if skip
      parts << "cut #{cut.absolute? ? "at " : ""}#{cut.to_f.round(1)}s" if cut
      parts.empty? ? "no skip, no cut" : parts.join(" + ")
    end

    # The archived [skip, cut] pair for this episode, or nil; a sidecar that
    # cannot be read (or holds a value that is no time) is a counted
    # warning, never a failed run (the archive is a side record, like its
    # writes).
    def recorded_trim
      rec = listening_archive.recorded(@config.episode_basename(@today), audio_url: @episode[:audio_url])
      rec && recorded_pair(rec)
    rescue => e # skippable: the archive is a side record; the prompts proceed as without one
      archive_failed(e, action: "read")
      nil
    end

    # The archived skip/cut as the answers they were (blank stays nil).
    def recorded_pair(rec)
      skip = rec["skip"] && TimeValue.new(rec["skip"])
      cut = rec["cut"] && TimeValue.new(rec["cut"], absolute: rec["cut_absolute"] == true)
      [skip, cut]
    end

    TRIM_ATTEMPTS = 3

    # One skip/cut answer: a TimeValue, nil (blank), :exclude (x), :reuse
    # (r, only when +reuse+), or :bad_input once a typo has been entered
    # TRIM_ATTEMPTS times (P11-5: a typo used to abort the whole run after
    # the download).
    def ask_time_value(label, reuse: false)
      TRIM_ATTEMPTS.times do
        $stderr.print "Enter #{label} (seconds or min:sec), x to exclude, blank for none: "
        input = $stdin.gets&.strip
        return :exclude if input&.downcase == "x"
        return :reuse if reuse && input&.downcase == "r"
        return nil if input.nil? || input.empty?
        return TimeValue.parse(input)
      rescue ArgumentError
        $stderr.puts "Not a time value: #{input.inspect} (seconds like 30, or min:sec like 1:20)"
      end
      logger.log("No valid #{label} value after #{TRIM_ATTEMPTS} attempts; excluding the candidate")
      :bad_input
    end

    def trim_exclusion(answer)
      @trim_reject_reason = (answer == :bad_input) ? "bad_input" : "listened"
      :exclude
    end

    # Listening archive (P11-0): the owner's interactive decisions kept as
    # labelled examples under output/<pod>/archive/ — written under the trim
    # modes; read back under --ask-trim to offer a kept pair for reuse, and
    # by the automatic trim for the feed's history (story_feed_history).
    def listening_archive
      @listening_archive ||= ListeningArchive.new(root: listening_archive_dir)
    end

    def listening_archive_dir = File.join(File.dirname(@config.episodes_dir), "archive")

    # Ctrl-C inside the interactive window (download done, trim values not
    # yet entered) records the candidate as rejected, then hands the signal
    # to the previous handler (bin/podgen's trap: exit 130) or, with none,
    # re-raises Interrupt. Unattended runs: a plain yield, trap untouched.
    def listening_window(prompt, attended: @options[:ask_trim])
      return yield unless attended

      @listening_prompt = prompt
      previous = Signal.trap("INT") { raise Interrupt }
      restored = false
      begin
        yield
      rescue Interrupt
        archive_rejection("interrupted", @listening_prompt)
        Signal.trap("INT", previous)
        restored = true
        previous.call(Signal.list.fetch("INT")) if previous.respond_to?(:call)
        raise
      ensure
        Signal.trap("INT", previous) unless restored
      end
    end

    # Untrimmed source + the typed values, before the trimmer runs: a later
    # failure still leaves a complete pair.
    def archive_kept_pair(skip, cut, snip)
      @base_name = @config.episode_basename(@today)
      total = @source_duration.to_f
      keeps = AudioTrimmer.keep_segments(total, skip: skip, cut: cut, snip: snip).map { [it.from, it.to] }
      point = AudioTrimmer.cut_point(cut, total)
      listening_archive.keep(@source_audio_path, basename: @base_name, record: listening_record.merge(
        source_duration: total, skip: skip&.to_f, cut: cut&.to_f,
        cut_absolute: cut.nil? ? nil : cut.respond_to?(:absolute?) && cut.absolute?,
        cut_point: (point if point && point > 0 && point < total),
        snip: snip&.intervals&.map { [it.from, it.to] }, kept_segments: keeps,
        final_duration: keeps.empty? ? total : keeps.sum { |from, to| to - from }.round(3)
      ).merge(story_record))
    rescue => e # skippable: the archive is a side record; the episode proceeds without it
      archive_failed(e)
    end

    def archive_rejection(reason, prompt)
      return unless @options[:ask_trim] || @options[:ask_review]

      listening_archive.reject(@source_audio_path, date: @today,
        record: listening_record.merge(duration: @source_duration&.to_f, reason: reason, prompt: prompt))
    rescue => e # skippable: the archive is a side record; the rejection itself stands
      archive_failed(e)
    end

    def listening_record
      url = @episode[:audio_url]
      record = { audio_url: url, title: @episode[:title], feed_key: EpisodeSource.feed_key(url) }
      @episode[:feed_url] ? record.merge(feed_url: @episode[:feed_url]) : record
    end

    def archive_failed(error, action: "write")
      warn!("Listening archive #{action} failed (#{error.class}: #{error.message})",
        "listening archive #{action} failed: #{error.class}: #{error.message}")
    end

    def discover_transcript
      result = TranscriptDiscovery.search(
        rss_item: @episode || {},
        youtube_captions: @youtube_captions,
        logger: logger
      )
      return unless result

      case result[:quality]
      when :high
        # High-quality transcript — use as primary reference alongside STT
        @youtube_captions = result[:text]
        logger.log("Discovered #{result[:source]} transcript (#{result[:quality]} quality, #{result[:text].split(/\s+/).length} words)")
      when :medium, :low
        # Lower quality — use as captions (tiebreaker in reconciliation)
        @youtube_captions ||= result[:text]
        logger.log("Discovered #{result[:source]} transcript (#{result[:quality]} quality, used as reference)")
      end
    end

    def transcribe
      logger.phase_start("Transcription")
      @base_name ||= @config.episode_basename(@today) # the listening archive may have named it already
      @transcription_result = transcribe_audio(@source_audio_path, captions: @youtube_captions)
      logger.phase_end("Transcription")
    end

    def trim_outro
      autotrim = @options[:no_autotrim] ? false : (@options[:autotrim] || @episode[:autotrim] || @config.autotrim)
      if autotrim && @reconciled_text && @groq_words&.any?
        logger.phase_start("Trim Outro")
        tails_dir = File.join(File.dirname(@config.episodes_dir), "tails")
        @source_audio_path = @trimmer.trim_outro(
          @source_audio_path,
          reconciled_text: @reconciled_text,
          groq_words: @groq_words,
          base_name: @base_name,
          tails_dir: tails_dir,
          source: @outro_words_source
        )
        logger.phase_end("Trim Outro")
      elsif autotrim
        logger.log("Skipping outro trim (requires 2+ engines with groq or elab word timings)")
      else
        logger.log("Skipping outro trim (autotrim not enabled)")
      end
    end

    def assemble_episode
      @transcript = @reconciled_text || @transcription_result[:text]

      logger.phase_start("Assembly")
      @output_path = File.join(@staging_dir, "#{@base_name}.mp3")

      intro_music_path = File.join(@config.podcast_dir, "intro.mp3")
      outro_music_path = File.join(@config.podcast_dir, "outro.mp3")

      assembler = AudioAssembler.new(logger: logger)
      assembler.assemble([@source_audio_path], @output_path, intro_path: intro_music_path, outro_path: outro_music_path,
        metadata: { title: @episode[:title], artist: @config.author })
      logger.phase_end("Assembly")
    end

    def persist_timestamps
      segments, engine = TimestampPersister.extract_segments(
        @transcription_result,
        engine_codes: @config.transcription_engines,
        comparison_results: @comparison_results,
        language: @config.transcription_language
      )

      unless segments
        logger.log("No segment timestamps available — skipping timestamp persistence")
        return
      end

      intro_path = File.join(@config.podcast_dir, "intro.mp3")
      intro_duration = File.exist?(intro_path) ? AudioAssembler.probe_duration(intro_path).to_f : 0.0
      source_duration = AudioAssembler.probe_duration(@source_audio_path)&.to_f

      ts_path = File.join(@staging_dir, "#{@base_name}_timestamps.json")
      TimestampPersister.persist(
        segments: segments,
        engine: engine,
        intro_duration: intro_duration,
        output_path: ts_path,
        audio_duration: source_duration
      )
      logger.log("Timestamps saved: #{ts_path} (#{segments.length} segments, engine: #{engine}, intro: #{intro_duration.round(1)}s)")
    end

    # Reconciles the staged STT segments against the in-memory reconciled
    # transcript through the shared runner (P4-2): the transcript file does
    # not exist yet at this point in #run. Single-engine runs (no reconciled
    # text) have nothing to reconcile against and skip silently.
    def reconcile_subtitles
      return unless @reconciled_text

      logger.phase_start("Subtitle Reconciliation")
      ts_path = File.join(@staging_dir, "#{@base_name}_timestamps.json")
      result = SubtitleReconciliationRunner.run(
        ts_path: ts_path,
        transcript_path: nil,
        text: @reconciled_text,
        api_key: ENV["ANTHROPIC_API_KEY"]
      )
      case result.status
      when :reconciled
        logger.log("Subtitles reconciled (#{result.message.delete_prefix("reconciled ")})")
      when :failed # skippable: canonical audio/transcript already produced; raw segments remain usable
        cause = "#{result.error_class}: #{result.message}"
        warn!("Subtitle reconciliation failed (#{cause})",
          "Subtitle reconciliation failed: #{cause} (non-fatal, keeping raw segments)")
      else
        logger.log("Subtitle reconciliation skipped: #{result.message}")
      end
      logger.phase_end("Subtitle Reconciliation")
    end

    def save_transcript_and_cover
      save_transcript(@episode, @transcript, @base_name)

      @current_episode_description = @episode[:description]
      cover_source, cover_desc = resolve_episode_cover(@episode[:title])
      if cover_source
        ext = File.extname(cover_source).downcase
        if [".jpg", ".jpeg"].include?(ext)
          cover_dest = File.join(@staging_dir, "#{@base_name}_cover#{ext}")
          FileUtils.cp(cover_source, cover_dest)
        else
          cover_dest = File.join(@staging_dir, "#{@base_name}_cover.jpg")
          unless system("magick", cover_source, cover_dest) || system("convert", cover_source, cover_dest)
            cover_dest = File.join(@staging_dir, "#{@base_name}_cover#{ext}")
            FileUtils.cp(cover_source, cover_dest)
          end
        end
        logger.log("Episode cover: #{cover_desc} → #{cover_dest}")
      else
        logger.log("No episode cover (no image source resolved)")
      end
    end

    def annotate_vocabulary
      logger.phase_start("Vocabulary")
      transcript_path = File.join(@staging_dir, "#{@base_name}_transcript.md")
      parsed = TranscriptParser.parse_file(transcript_path)

      unless parsed.body && !parsed.body.empty?
        logger.log("No transcript body found, skipping vocabulary annotation")
        logger.phase_end("Vocabulary")
        return
      end

      unless ENV["ANTHROPIC_API_KEY"] && !ENV["ANTHROPIC_API_KEY"].empty?
        warn!("ANTHROPIC_API_KEY not set, skipping vocabulary annotation")
        logger.phase_end("Vocabulary")
        return
      end

      require_relative "../known_vocabulary"
      known = KnownVocabulary.for_config(@config)
      known_lemmas = known.lemma_set(@config.transcription_language)

      annotator = VocabularyAnnotator.new(
        ENV["ANTHROPIC_API_KEY"],
        logger: logger
      )
      marked_body, vocabulary_md = annotator.annotate(
        parsed.body,
        language: @config.transcription_language,
        cutoff: @config.vocabulary_level,
        known_lemmas: known_lemmas,
        max: @config.vocabulary_max,
        filters: @config.vocabulary_filters,
        include_words: @options[:include_words] || Set.new,
        target_languages: @config.vocabulary_target_languages,
        # The staged transcript is not in episodes_dir yet: the whole
        # published back catalogue is this episode's past.
        ledger: VocabLedger.for_config(@config),
        cache: VocabCache.for_config(@config),
        episode: @base_name
      )

      # Rewrite transcript file with marked words + vocabulary appendix
      TranscriptParser.write(transcript_path,
        title: parsed.title,
        description: parsed.description,
        body: marked_body,
        vocabulary: vocabulary_md.empty? ? nil : vocabulary_md)

      logger.log("Vocabulary annotated (#{@config.vocabulary_level}+ cutoff)")
      logger.phase_end("Vocabulary")
    rescue => e # skippable: annotation enriches the transcript; the unannotated episode is still shippable
      warn!("Vocabulary annotation failed (#{e.class}: #{e.message})",
        "Vocabulary annotation failed: #{e.class}: #{e.message} (non-fatal, continuing)")
      logger.log(e.backtrace.first(3).join("\n"))
      logger.phase_end("Vocabulary") rescue nil # skippable: cosmetic phase-timing guard
    end

    def record_history
      @history.record!(
        date: @today,
        title: @episode[:title],
        topics: [@episode[:title]],
        urls: [@episode[:audio_url]],
        duration: AudioAssembler.probe_duration(@output_path),
        timestamp: Time.now.iso8601,
        basename: @base_name
      )
      logger.log("Episode recorded in history: #{@config.history_path}")
    end

    def log_completion
      total_time = (Time.now - @pipeline_start).round(2)
      logger.log("Total pipeline time: #{total_time}s")

      warnings = @warnings + logger.logged_warnings # the union RUN-OUTCOME counts (P34-10)
      if warnings.any?
        msg = "\u26A0 Episode ready (with warnings): #{@output_path}"
        logger.log(msg)
        puts msg unless @options[:verbosity] == :quiet
        warnings.each do |w|
          logger.log("  - #{w}")
          puts "  - #{w}" unless @options[:verbosity] == :quiet
        end
      else
        logger.log("\u2713 Episode ready: #{@output_path}")
        puts "\u2713 Episode ready: #{@output_path}" unless @options[:verbosity] == :quiet
      end
    end

    # --- Helpers ---

    def transcribe_audio(audio_path, captions: nil)
      language = @config.transcription_language
      raise "Language pipeline requires ## Transcription Language in guidelines.md" unless language

      engine_codes = @config.transcription_engines
      held = @prepass_transcript ? {precomputed: {"elab" => @prepass_transcript}} : {}
      held[:log_key_terms] = false if @key_terms_logged # the prepass logged the same terms (P37-9)
      manager = Transcription::EngineManager.new(
        engine_codes: engine_codes,
        language: language,
        target_language: @config.target_language,
        logger: logger,
        **held
      )
      context = {title: @episode&.dig(:title), description: @episode&.dig(:description)}
      result = manager.transcribe(audio_path, captions: captions, context: context)
      @engine_record = Transcription::EngineTranscripts.record(result, engine_codes)

      if engine_codes.length > 1
        # Comparison mode — stash per-engine results for save_transcript and outro trim
        @comparison_results = result[:all]
        @comparison_errors = result[:errors]
        @reconciled_text = result[:reconciled]
        @groq_words = outro_words(result[:all])
        raise "Transcript reconciliation failed — episode not committed" unless @reconciled_text
        result[:primary]
      else
        # Single engine — use cleaned text if available
        @reconciled_text = result[:cleaned]
        result
      end
    end

    # Word timings for the outro trim (P35-2): groq's when it ran, else the
    # Scribe words, so a show without groq keeps its outro trim.
    def outro_words(results)
      code = %w[groq elab].find { results.dig(it, :words)&.any? }
      return nil unless code

      logger.log("Outro trim word timings from #{code}")
      @outro_words_source = code
      results[code][:words]
    end

    def clean_or_generate_description(episode, transcript)
      agent = DescriptionAgent.new(logger: logger)
      lang = @config.transcription_language

      # Clean title (all sources)
      episode[:title] = agent.clean_title(title: episode[:title])

      # Detect generic or wrong-language title → regenerate from transcript
      if generic_title?(episode[:title])
        logger.log("Title is generic or wrong language, generating from transcript")
        generated = agent.generate_title(transcript: transcript, language: @config.target_language || lang)
        episode[:title] = generated if generated
      end

      # Clean or generate description
      if episode[:description].to_s.strip.empty?
        episode[:description] = agent.generate(title: episode[:title], transcript: transcript)
        if episode[:description].to_s.strip.empty?
          # Q-106 (P12-1): never ship an empty description; a failure is
          # already counted by the agent's own warning when it raised; a blank
          # result without an error is only this log line (CRPR nit, Phase 12).
          logger.log("No description could be generated — using the title")
          episode[:description] = episode[:title]
        end
      else
        episode[:description] = agent.clean(title: episode[:title], description: episode[:description])

        # P29-4: cleaning can leave the title alone (the agent is told to
        # return it when nothing describes the content) — no synopsis.
        if only_the_title?(episode[:description], episode[:title])
          logger.log("Description is only the title after cleaning, generating from transcript")
          generated = agent.generate(title: episode[:title], transcript: transcript)
          episode[:description] = generated unless generated.to_s.strip.empty?
        end

        # Detect wrong-language description → regenerate from transcript
        if wrong_language?(episode[:description], lang)
          logger.log("Description language doesn't match transcript (#{lang}), regenerating")
          # The line below counts a failed call too: the agent stays uncounted (Q-107).
          regenerated = agent.generate(title: episode[:title], transcript: transcript, count_failure: false)
          if regenerated.to_s.strip.empty?
            # Q-101 (P11-4): an empty result never wipes the description.
            warn!("Description regeneration returned nothing; kept the existing (wrong-language) description",
              "Description regeneration returned nothing — keeping the existing description")
          else
            episode[:description] = regenerated
          end
        end
      end
    rescue => e # skippable: LLM cleanup is cosmetic; the original title/description stands
      warn!("Description cleanup failed (#{e.class}: #{e.message})",
        "Description processing failed: #{e.class}: #{e.message} (non-fatal, keeping original)")
    end

    def only_the_title?(description, title)
      fold = ->(text) { text.to_s.unicode_normalize(:nfkd).gsub(/\p{Mn}/, "").downcase.gsub(/[^\p{L}\p{N}]+/, " ").strip }
      !fold.call(title).empty? && fold.call(description) == fold.call(title)
    end

    # A degradation the run survived: one log line and one RUN-OUTCOME count.
    def warn!(warning, line = warning)
      logger.log("Warning: #{line}")
      @warnings << warning
    end

    # Title is generic if it matches the podcast name or is in the wrong language.
    def generic_title?(title)
      return false if title.to_s.strip.empty?

      # Matches podcast name (case-insensitive)
      podcast_name = @config.respond_to?(:name) ? @config.name : nil
      if podcast_name && title.strip.casecmp(podcast_name.strip).zero?
        return true
      end

      # Wrong language
      wrong_language?(title, @config.transcription_language)
    end

    # Checks if text language differs from expected language.
    # Returns false for short text where detection is unreliable.
    def wrong_language?(text, expected_lang)
      return false if text.to_s.strip.length < 15

      require_relative File.join(File.expand_path("../..", __dir__), "lib", "tell", "detector")
      detected = Tell::Detector.detect(text)
      return false unless detected # detection failed, assume OK

      detected != expected_lang
    end

    def save_transcript(episode, transcript, base_name)
      # Use reconciled text as primary if available (multi-engine mode)
      primary_text = @reconciled_text || transcript
      transcript_path = File.join(@staging_dir, "#{base_name}_transcript.md")
      write_transcript_file(transcript_path, episode, primary_text)
      if @reconciled_text
        logger.log("Reconciled transcript saved to #{transcript_path}")
      else
        logger.log("Transcript saved to #{transcript_path}")
      end
      save_engine_record(base_name)

      # Save per-engine transcripts only in verbose mode (for comparison/debugging)
      return unless @comparison_results&.any? && @options[:verbosity] == :verbose

      @comparison_results.each do |code, result|
        engine_path = File.join(@staging_dir, "#{base_name}_transcript_#{code}.md")
        write_transcript_file(engine_path, episode, result[:text])
        logger.log("Comparison transcript (#{code}) saved to #{engine_path}")
      end

      if @comparison_errors&.any?
        @comparison_errors.each do |code, error|
          logger.log("Comparison engine '#{code}' failed: #{error}")
        end
      end
    end

    # Each engine's raw text, model id and error, beside episodes/ (P34-1),
    # whatever the verbosity; a failed write costs the record, not the episode.
    def save_engine_record(base_name)
      return unless @engine_record

      path = Transcription::EngineTranscripts.path(@config.episodes_dir, base_name)
      Transcription::EngineTranscripts.write(path, @engine_record)
      logger.log("Engine transcripts saved to #{path}")
    rescue => e # skippable: the record is for measurement; the episode goes on without it
      warn!("Engine transcripts not saved (#{e.class}: #{e.message})")
    end

    def write_transcript_file(path, episode, transcript)
      TranscriptParser.write(path,
        title: episode[:title],
        description: episode[:description],
        body: transcript)
    end

    # Thin delegates over PostPipelineUploads, which owns the post-commit
    # LingQ/YouTube side effects. The pipeline resolves the cover (it owns
    # cover resolution) and merges back accumulated warnings.

    def upload_to_lingq(episode, transcript, audio_path, base_name)
      image_path = nil
      if @config.lingq_enabled? && !@dry_run
        begin
          image_path, = resolve_episode_cover(episode[:title])
        rescue => e # skippable: episode is already committed; upload proceeds without an image
          warn!("cover resolution for LingQ failed: #{e.class}: #{e.message} (uploading without image)")
        end
      end
      uploads = PostPipelineUploads.new(config: @config, logger: logger, dry_run: @dry_run)
      uploads.upload_to_lingq(episode: episode, transcript: transcript,
        audio_path: audio_path, base_name: base_name, image_path: image_path)
      @warnings.concat(uploads.warnings)
    end

    def upload_to_youtube
      uploads = PostPipelineUploads.new(config: @config, logger: logger, dry_run: @dry_run)
      uploads.upload_to_youtube(episode: @episode, base_name: @base_name, output_path: @output_path)
      @warnings.concat(uploads.warnings)
    end

    # Resolves the episode cover image path using the priority chain:
    def resolve_feed_image(value)
      return nil if value.nil? || value == "none"

      if value == "last"
        screenshot = CoverResolver.latest_screenshot
        if screenshot
          logger.log("Resolved per-feed image: last → #{screenshot}")
          return screenshot
        end
        warn!("per-feed image: last but no screenshots found on ~/Desktop")
        return nil
      end

      return value if value == "thumb"
      return value if value == "auto"

      path = File.expand_path(value)
      unless File.exist?(path)
        warn!("per-feed image not found: #{path}")
        return nil
      end
      path
    end

    # Thin delegate over EpisodeCoverResolver, which owns the cover priority
    # chain. Builds the resolver from pipeline state and merges back the
    # temp files / warnings it accumulated.
    def resolve_episode_cover(title)
      resolver = EpisodeCoverResolver.new(
        config: @config,
        logger: logger,
        staging_dir: @staging_dir,
        base_name: @base_name,
        cli_image: @options[:image],
        cli_base_image: @options[:base_image],
        feed_image: @current_episode_feed_image,
        image_none: @current_episode_image_none,
        feed_base_image: @current_episode_feed_base_image,
        feed_cover_opts: @current_episode_feed_cover_opts,
        rss_episode_image: @rss_episode_image,
        youtube_thumbnail: @youtube_thumbnail,
        episode_description: @episode.is_a?(Hash) ? @episode[:description].to_s : ""
      )
      result = resolver.resolve(title)
      @temp_files.concat(resolver.temp_files)
      @warnings.concat(resolver.warnings - @warnings) # resolved twice with LingQ on: one count
      result
    end

    def download_episode_image(url)
      ext = File.extname(URI.parse(url).path)[0..4] rescue ".jpg" # skippable: silent fallback — .jpg for an unparseable URL
      ext = ".jpg" if ext.empty?
      path = File.join(Dir.tmpdir, "podgen_rss_cover_#{Process.pid}#{ext}")
      HttpDownloader.new(logger: logger).download(url, path)
      @temp_files << path
      logger.log("Downloaded episode image: #{(File.size(path) / 1024.0).round(1)} KB")
      path
    rescue => e # skippable: cover chain falls through to the next strategy
      warn!("Failed to download episode image: #{e.class}: #{e.message}")
      nil
    end

    def log_dry_run(summary)
      logger.log("[dry-run] Skipping download, transcription, assembly, and history")
      total_time = (Time.now - @pipeline_start).round(2)
      logger.log("Total pipeline time: #{total_time}s")
      logger.log("[dry-run] #{summary}")
      puts "[dry-run] #{summary}" unless @options[:verbosity] == :quiet
    end

    def cleanup_temp_files
      (@temp_files + (@trimmer&.temp_files || [])).each do |path|
        File.delete(path) if File.exist?(path)
      rescue => e # skippable: a leftover temp file; the episode is already produced
        logger.log("Note: failed to clean up #{path}: #{e.class}: #{e.message}") # not counted, so no "Warning:" (P34-10)
      end
    end
  end
end
