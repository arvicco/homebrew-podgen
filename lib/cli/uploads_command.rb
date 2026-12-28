# frozen_string_literal: true

require "optparse"
require "fileutils"

root = File.expand_path("../..", __dir__)

require_relative File.join(root, "lib", "podcast_config")
require_relative File.join(root, "lib", "upload_tracker")
require_relative File.join(root, "lib", "r2_publisher")
require_relative File.join(root, "lib", "lingq_publisher")
require_relative File.join(root, "lib", "youtube_publisher")
require_relative File.join(root, "lib", "episode_filtering")
require_relative File.join(root, "lib", "production_run")

module PodgenCLI
  # Per-tick batch upload across multiple podcasts.
  #
  # Two phases per tick:
  #   1. Per-pod sequential: regen RSS+site (cached), R2 sync, LingQ.
  #      R2 failure is hard — pod is skipped from phase 2.
  #      LingQ failure is logged but pod still reaches phase 2 (LingQ retries
  #      next tick on its own pending list).
  #   2. YouTube batch across surviving pods: priority (drain pod by pod) or
  #      round-robin (one ep per pod per round), capped by --max if set.
  #      Rate-limit halts the YT phase but is an EXPECTED daily occurrence
  #      and does NOT contribute to a non-zero overall exit code.
  #      "Not authorized" (no token, no terminal — Q-77) halts the YT phase
  #      after ONE pod and DOES exit non-zero: it needs the owner.
  class UploadsCommand
    MODES = %i[priority round_robin].freeze
    LOCK_HELD_EXIT = 3 # another batch holds output/uploads.lock: this tick was skipped (Q-159 (12))

    def initialize(args, options)
      @options = options
      @log = options[:log] || ->(msg) { $stderr.puts msg }
      @mode = :priority
      @max = nil
      @warnings = [] # distinct warnings this tick, each logged once

      OptionParser.new do |opts|
        opts.banner = "Usage: podgen uploads <pod1,pod2,...> [--mode priority|round-robin] [--max N]"
        opts.on("--mode MODE", "priority (default) or round-robin") do |m|
          @mode = m.tr("-", "_").to_sym
        end
        opts.on("--max N", Integer, "Cap TOTAL YT uploads across the tick (default: no cap)") do |n|
          @max = n
        end
      end.parse!(args)

      # Validate before any side effect (R2 sync, tweets) runs in #run.
      unless MODES.include?(@mode)
        raise OptionParser::InvalidArgument, "--mode #{@mode.to_s.tr('_', '-')} (expected priority or round-robin)"
      end

      @pods_arg = args.shift
      unless args.empty?
        raise OptionParser::ParseError, "unexpected argument(s): #{args.join(' ')}"
      end
    end

    def run
      pods = parse_pods(@pods_arg)
      if pods.empty?
        $stderr.puts "Usage: podgen uploads <pod1,pod2,...> [--mode priority|round-robin] [--max N]"
        return 2
      end

      $stdout.sync = true # stdout is a launchd log file: lines land in time order with stderr's markers (Q-159 (12))
      with_uploads_lock { run_batch(pods) }
    end

    private

    # P18-5 (Q-128): the batch holds output/uploads.lock for its lifetime so
    # the dev-loop's production-run yield (ProductionRun.yield_reason,
    # scripts/prod_guard.sh) covers it — its YouTube code loads lazily. A
    # second batch refuses before any upload. Three tries ride over a yield
    # probe's own momentary LOCK_NB at the instant the batch starts.
    def with_uploads_lock
      path = File.join(PodcastConfig.root, "output", ProductionRun::UPLOADS_LOCK)
      FileUtils.mkdir_p(File.dirname(path))
      lock = File.open(path, File::RDWR | File::CREAT, 0o644)
      acquired = 3.times.any? do |i|
        sleep(0.1) if i.positive?
        lock.flock(File::LOCK_EX | File::LOCK_NB)
      end
      unless acquired
        # Q-159 (12): a skipped tick, not a failed batch — its own exit code
        # and a stdout line `podgen status` reads (STATUS UPLOAD_SKIP_RE).
        puts "uploads: batch skipped: another batch was running"
        $stderr.puts "uploads: another uploads batch is running (lockfile: #{path})"
        return LOCK_HELD_EXIT
      end

      begin
        yield
      ensure
        lock.flock(File::LOCK_UN)
      end
    ensure
      lock&.close
    end

    def run_batch(pods)
      max_msg = @max ? " (yt-max #{@max})" : ""
      puts "uploads: #{@mode} mode across #{pods.join(', ')}#{max_msg}"

      # Phase 1: per-pod regen + R2 + LingQ. Track failures.
      surviving_pods = []
      failures = []  # any non-rate-limit failure → non-zero exit

      pods.each do |pod|
        puts "─── #{pod} ───"
        next if skip_running_pod?(pod)

        if (refusal = missing_ledger_refusal(pod))
          # The file sync never reads the ledger (the R2 refusals and
          # --max-delete still guard the bucket); every step that reads it
          # and could post again is skipped.
          r2 = run_r2_for(pod, tweets: false)
          if r2.failed?
            $stderr.puts "uploads: #{pod} R2 sync FAILED"
            failures << { pod: pod, phase: :r2, errors: r2.errors }
          end
          $stderr.puts refusal
          failures << { pod: pod, phase: :ledger, errors: [{ type: :ledger_missing, message: refusal }] }
          next
        end
        r2 = run_r2_for(pod)
        if r2.failed? && !r2.synced
          $stderr.puts "uploads: #{pod} R2 sync FAILED — skipping LingQ + YT for this pod"
          failures << { pod: pod, phase: :r2, errors: r2.errors }
          next
        end
        # Synced, but the tweets refused an unreadable ledger: counted.
        failures << { pod: pod, phase: :r2, errors: r2.errors } if r2.failed?

        lingq = run_lingq_for(pod)
        # :not_configured isn't a failure — pod just doesn't use LingQ.
        if lingq.failed? && lingq.errors.none? { |e| e[:type] == :not_configured }
          $stderr.puts "uploads: #{pod} LingQ upload FAILED (#{lingq.errors.length} error(s))" # read by podgen status (P34-8)
          failures << { pod: pod, phase: :lingq, errors: lingq.errors }
        end
        # P37-5: a live lesson the ledger lacks stops the show: its YouTube
        # record would meet the same failing ledger write.
        next if lingq.errors.any? { |e| e[:type] == :untracked_upload }

        surviving_pods << pod
      end

      # Phase 2: YouTube batch across surviving pods. A generate started
      # since the pod's phase 1 also skips it (P37-5).
      surviving_pods.reject! { |pod| skip_running_pod?(pod) }
      tick = case @mode
             when :priority    then run_priority(surviving_pods)
             when :round_robin then run_round_robin(surviving_pods)
             end

      print_summary(tick, failures)

      # Rate limit is expected/daily, not a failure.
      # Any other failure (R2, LingQ non-:not_configured, YouTube not
      # authorized) → exit 1.
      failures.empty? && tick.not_authorized.nil? && tick.untracked.empty? ? 0 : 1
    end

    Tick = Struct.new(:per_pod, :rate_limited, :not_authorized, :untracked, keyword_init: true)

    def run_priority(pods)
      remaining = @max
      per_pod = Hash.new { |h, k| h[k] = { uploaded: 0, errors: 0 } }
      rate_limited = false
      not_authorized = nil
      untracked = []

      pods.each do |pod|
        break if remaining == 0
        next if pending_count_for(pod) == 0
        next if skip_running_pod?(pod) # a run started during an earlier pod's uploads (P37-5)

        result = run_yt_for(pod, max: remaining)
        per_pod[pod][:uploaded] += result.uploaded
        per_pod[pod][:errors] += counted_errors(result)
        remaining -= result.uploaded if remaining
        untracked.concat(untracked_uploads(pod, result))

        if (not_authorized = not_authorized_message(result))
          break
        end
        if result.rate_limited
          rate_limited = true
          break
        end
      end

      Tick.new(per_pod: per_pod, rate_limited: rate_limited, not_authorized: not_authorized, untracked: untracked)
    end

    def run_round_robin(pods)
      remaining = @max
      per_pod = Hash.new { |h, k| h[k] = { uploaded: 0, errors: 0 } }
      rate_limited = false
      drained = {}
      owed_tried = {} # pod => true once its owed captions/playlist steps were tried this tick
      not_authorized = nil
      untracked = []
      last_failure = {} # pod => [label, message] of the previous round's failure (P3-3)
      # Runaway guard: every round that continues uploaded >= 1 item, so more
      # rounds than the initial pending total can only mean a drifting count.
      rounds_left = pods.sum { |pod| pending_count_for(pod) }

      catch(:stop) do
        loop do
          break if rounds_left <= 0
          rounds_left -= 1
          uploaded_this_round = 0
          pods.each do |pod|
            throw :stop if remaining == 0
            next if drained[pod]
            if pending_count_for(pod) == 0
              drained[pod] = true
              next
            end
            # P37-5: a run started since the last check uploads its own new
            # episode; the batch would upload the same mp3 again. The show is
            # dropped from the remaining rounds, its skip line printed once.
            if skip_running_pod?(pod)
              drained[pod] = true
              next
            end

            # Owed captions/playlist steps are tried on the pod's first round
            # only; a step that fails again would otherwise be retried every
            # round and spend quota each time.
            result = run_yt_for(pod, max: 1, finish_owed: !owed_tried[pod])
            owed_tried[pod] = true unless result.errors.any? { |e| e[:type] == :publisher_crash } # a crash tried nothing
            per_pod[pod][:uploaded] += result.uploaded
            per_pod[pod][:errors] += counted_errors(result)
            remaining -= result.uploaded if remaining
            uploaded_this_round += result.uploaded

            if (not_authorized = not_authorized_message(result))
              throw :stop
            end
            if result.rate_limited
              rate_limited = true
              throw :stop
            end

            # P37-5: a live video the ledger lacks: another round would
            # upload the same episode again.
            unless (live = untracked_uploads(pod, result)).empty?
              untracked.concat(live)
              drained[pod] = true
              next
            end

            permanent_skip_only = result.uploaded == 0 &&
                                  result.errors.any? &&
                                  result.errors.all? { |e| e[:type] == :missing_cover }
            if pending_count_for(pod) == 0 || permanent_skip_only
              drained[pod] = true
              if permanent_skip_only
                @log.call "uploads: #{pod} permanently skipped for this tick (missing_cover; items remain pending)"
              end
              next
            end

            # P3-3: the same error two rounds running (keyed on the error
            # class when present, else the error type) will not clear this
            # tick — stop retrying the pod and say so once.
            failure = failure_signature(result)
            if failure && last_failure[pod] && last_failure[pod][0] == failure[0]
              drained[pod] = true
              @log.call "uploads: #{pod} permanently skipped — #{failure[0]}: #{failure[1]} (same error 2 rounds running)"
            end
            last_failure[pod] = failure
          end
          break if uploaded_this_round == 0
        end
      end

      Tick.new(per_pod: per_pod, rate_limited: rate_limited, not_authorized: not_authorized, untracked: untracked)
    end

    # Q-77: the message of a :not_authorized error, logged once; nil
    # otherwise. Every later pod would hit the same wall, so the YouTube
    # phase ends here.
    def not_authorized_message(result)
      error = result.errors.find { |e| e[:type] == :not_authorized } or return nil

      @log.call "uploads: YouTube not authorized — skipping the YouTube phase for the remaining pods (#{error[:message]})"
      error[:message]
    end

    # P37-5: [pod, error] of each upload that is live but not recorded.
    def untracked_uploads(pod, result)
      result.errors.select { |e| e[:type] == :untracked_upload }.map { |e| [pod, e] }
    end

    # Errors for the per-pod summary. The quota stop is reported by the
    # STOPPED line, so the episode it interrupted is not an error.
    def counted_errors(result)
      result.errors.count { |e| e[:type] != :rate_limit }
    end

    # [error class or type label, message] of a round that uploaded nothing,
    # else nil.
    def failure_signature(result)
      return nil unless result.uploaded == 0 && result.errors.any?

      error = result.errors.first
      [(error[:error_class] || error[:type]).to_s, error[:message]]
    end

    # P37-5: a show whose generate holds output/<pod>/run.lock (or whose
    # scheduled job holds job.lock, probed first so a held one answers
    # without touching run.lock) is left alone this tick: its run uploads
    # and writes the ledger itself. Not a failure; the next tick picks it up.
    def skip_running_pod?(pod)
      show_dir = File.join(PodcastConfig.root, "output", pod)
      running = ProductionRun.locked?(File.join(show_dir, ProductionRun::JOB_LOCK)) ||
                ProductionRun.locked?(File.join(show_dir, "run.lock"))
      return false unless running

      puts "uploads: #{pod} skipped: production run active"
      true
    end

    def parse_pods(arg)
      return [] if arg.nil? || arg.empty?
      arg.split(",").map(&:strip).reject(&:empty?)
    end

    # An absent uploads.yml reads as "nothing uploaded yet", so every
    # publisher would upload (and tweet) the whole catalogue again. Videos
    # or captions in the episodes dir may mean earlier uploads (they are
    # also written before a first upload and by regen): the unattended batch
    # then syncs the pod's R2 files only; a new show (no such files) runs as
    # before.
    def missing_ledger_refusal(pod)
      config = PodcastConfig.new(pod)
      tracker = UploadTracker.for_config(config)
      return nil if tracker.on_disk?
      return nil if Dir.glob(File.join(config.episodes_dir, "*.{mp4,srt}")).empty?

      ledger = File.join(File.dirname(config.episodes_dir), "uploads.yml")
      "uploads ledger missing for #{pod} — YouTube, LingQ and tweets skipped (R2 file sync only); " \
        "restore it or run the first upload interactively " \
        "(#{ledger}; podgen publish #{pod} --youtube / --lingq from a terminal)"
    rescue # skippable: a pod whose config does not load fails in its publishers below, as before
      nil
    end

    # Phase-1 hooks (override-able in tests)

    def run_r2_for(pod, tweets: true)
      config = PodcastConfig.new(pod)
      R2Publisher.new(config: config, options: { verbosity: @options[:verbosity], skip_tweets: !tweets }).run
    rescue => e # skippable per-podcast: recorded as a publisher_crash error; other podcasts continue
      $stderr.puts "uploads: R2 publisher crash for #{pod} (#{e.class}: #{e.message})"
      R2Publisher::Result.new(synced: false, tweets_posted: 0,
                              errors: [{ type: :publisher_crash, message: e.message }])
    end

    def run_lingq_for(pod)
      config = PodcastConfig.new(pod)
      LingQPublisher.new(config: config, options: { verbosity: @options[:verbosity] }).run
    rescue => e # skippable per-podcast: recorded as a publisher_crash error; other podcasts continue
      $stderr.puts "uploads: LingQ publisher crash for #{pod} (#{e.class}: #{e.message})"
      LingQPublisher::Result.new(uploaded: 0, attempted: 0,
                                 errors: [{ type: :publisher_crash, error_class: e.class.name, message: e.message }])
    end

    def run_yt_for(pod, max:, finish_owed: true)
      config = PodcastConfig.new(pod)
      YouTubePublisher.new(
        config: config,
        options: { max: max, verbosity: @options[:verbosity], finish_owed: finish_owed }
      ).run
    rescue => e # skippable per-podcast: recorded as a publisher_crash error; other podcasts continue
      $stderr.puts "uploads: YT publisher crash for #{pod} (#{e.class}: #{e.message})"
      YouTubePublisher::Result.new(uploaded: 0, attempted: 0, rate_limited: false,
                                   errors: [{ type: :publisher_crash, error_class: e.class.name, message: e.message }])
    end

    def pending_count_for(pod)
      config = PodcastConfig.new(pod)
      return 0 unless config.youtube_enabled?

      playlist = config.youtube_config[:playlist] || "default"
      yt_pending_count(UploadTracker.for_config(config), playlist, config.episodes_dir)
    rescue => e # skippable: the pending count is informational
      $stderr.puts "uploads: skipping YT count for #{pod} (#{e.class}: #{e.message})"
      0
    end

    # Episodes not yet uploaded plus tracked videos that still owe a
    # captions/playlist step — otherwise a caught-up pod whose last upload
    # failed on captions is never reached by the batch again (CRPR, P14-1).
    # A corrupt ledger counts 0 (the publisher uploads nothing against it)
    # with one warning naming the file.
    def yt_pending_count(tracker, playlist, episodes_dir)
      begin
        uploaded = tracker.entries_for(:youtube, playlist, strict: true)
        owed_bases = tracker.pending_steps(:youtube, playlist, strict: true).keys
      rescue RuntimeError => e # skippable (YamlLoader's strict-read error only): the pod's YT phase is skipped; the status board names the corrupt file too
        warning = "uploads: uploads ledger unreadable, counting 0 pending: #{e.message}"
        unless @warnings.include?(warning)
          @warnings << warning
          @log.call warning
        end
        return 0
      end
      episodes = mp3_basenames_with_transcripts(episodes_dir)
      owed = owed_bases.count { |b| uploaded.key?(b) }
      episodes.count { |b| !uploaded.key?(b) } + owed
    end

    def mp3_basenames_with_transcripts(episodes_dir)
      return [] unless Dir.exist?(episodes_dir)

      EpisodeFiltering.all_episodes(episodes_dir).filter_map do |mp3|
        base = File.basename(mp3, ".mp3")
        has_text = %w[_transcript.md _script.md].any? do |suffix|
          File.exist?(File.join(episodes_dir, "#{base}#{suffix}"))
        end
        base if has_text
      end
    end

    def print_summary(tick, failures)
      puts "─── summary ───"
      tick.per_pod.each do |pod, v|
        puts "  #{pod}: yt-uploaded #{v[:uploaded]}#{v[:errors] > 0 ? " (#{v[:errors]} yt-errors)" : ''}"
      end
      total = tick.per_pod.values.sum { |v| v[:uploaded] }
      puts "uploads: total YT uploaded #{total}#{tick.rate_limited ? ' — STOPPED on YouTube rate limit' : ''}"
      puts "uploads: YouTube NOT AUTHORIZED — #{tick.not_authorized}" if tick.not_authorized
      tick.untracked.each { |pod, e| puts "uploads: #{pod} untracked_upload: video #{e[:video_id]} (#{e[:message]})" }
      puts "uploads: #{@warnings.length} warning(s): #{@warnings.join('; ')}" unless @warnings.empty?
      unless failures.empty?
        puts "uploads: #{failures.length} pod(s) had non-YT failures:"
        failures.each { |f| puts "  - #{f[:pod]}: #{f[:phase]} (#{f[:errors].first&.[](:message)})" }
      end
    end
  end
end
