# frozen_string_literal: true

require "optparse"
require "json"
require "date"

root = File.expand_path("../..", __dir__)
require_relative File.join(root, "lib", "podcast_config")
require_relative File.join(root, "lib", "validators", "freshness_validator")
require_relative File.join(root, "lib", "cli", "schedule_command")
require_relative File.join(root, "lib", "episode_scanner")
require_relative File.join(root, "lib", "upload_tracker")
require_relative File.join(root, "lib", "run_outcome")
require_relative File.join(root, "lib", "served_feed")
require_relative File.join(root, "lib", "youtube_consent")
require_relative File.join(root, "lib", "production_run")
require_relative File.join(root, "lib", "tell", "hunspell")
require_relative File.join(root, "lib", "trim_feed_profile")
require_relative File.join(root, "lib", "atomic_writer")

module PodgenCLI
  # Read-only content-progress surface (Q-27, P1-14): one verdict per podcast.
  #   OLD  - newest episode older than the cadence threshold (FreshnessValidator)
  #   WARN - last generate run log's RUN-OUTCOME line reports warnings/errors
  #          (P7-0), or it has none and did not finish (Q-118),
  #          or it ended in ERROR / has a warning, or the same warning
  #          repeated across the last N run logs (silent-for-weeks failures),
  #          or the same publish warning in the last PUBLISH_REPEAT scheduled
  #          publishes (shared launchd stderr), or Twitter announcements
  #          stalled behind the newest episode (P3-2), or YouTube/LingQ
  #          uploads stalled the same way or holed mid-range (P10-4), or the upload batch's stderr
  #          names a not-authorized / quota condition (P7-1), or the YouTube
  #          consent is 6+ days old (testing-status OAuth app), or the served
  #          base_url/feed.xml (or a translated feed-<code>.xml, Q-127) of a scheduled show lags the newest local
  #          episode, or cannot be fetched (P7-2; the one network read,
  #          skipped with --offline)
  #   UNPUBLISHED - the served feed answers 404 and the show has no publish
  #          record (Q-155)
  #   DORMANT - no cadence_days key and no episode for over 60 days (Q-155);
  #          its upload findings, and its run-log findings while every log is
  #          over 60 days old, are notes after the newest line, not WARN
  #   OK   - otherwise; a show with no cadence whose newest episode is old is
  #          noted "dormant — no cadence" (P3-4); YouTube behind but uploading
  #          in the batch log's window is noted "catching up", an unscheduled
  #          show's served-feed lag "owner-paced" (P10-3)
  #   Story trims (P26-4): an OK note counting the last 20 automatic trims
  #          accepted vs corrected; WARN when a feed's last 10 hold more than
  #          30 % corrections
  # Exit 0 when every podcast is OK, DORMANT or UNPUBLISHED, 1 otherwise, so a
  # scheduled run can alert.
  # Each finding names what clears it (NEXT_HINTS): a "→ next:" line under
  # its row, the `next` array in --json. The YouTube consent sentence is
  # one condition shared by every YouTube show: printed once after the rows.
  # --changes-since FILE (P31-2) prints only the WARN/OLD findings that are
  # new, changed (same key, other level) or cleared since the findings it
  # saved in FILE last time, and saves the current ones there (atomically).
  # A finding's key is its show plus its text with every digit run as "#",
  # so a growing count or a later date is the same finding. Exit 1 only
  # when a finding is new or changed.
  class StatusCommand
    # DORMANT / UNPUBLISHED (Q-155) are not failures: excluded from the exit
    # status; any WARN or OLD finding outranks them.
    VERDICT_RANK = {"OK" => 0, "DORMANT" => 1, "UNPUBLISHED" => 2, "WARN" => 3, "OLD" => 4}.freeze
    QUIET_VERDICTS = %w[OK DORMANT UNPUBLISHED].freeze
    DEFAULT_RUNS = 3
    LINE_MAX = 100
    WARNING_RE = /Warning:|WARNING/
    # ScriptReviewer findings are logged indented with a bracketed category
    # ("  WARNING: [COVERAGE] ...") - editorial notes, not pipeline warnings.
    REVIEWER_FINDING_RE = /\A(?:\[[^\]]*\] )?\s+WARNING: \[/
    ERROR_RE = /\A(?:\[[^\]]*\]\s*)?ERROR\b/
    STAMP_RE = /\A\[[^\]]*\]\s*/
    GENERATE_START_RE = /\A(?:\[[^\]]*\]\s*)?Podcast Agent started for '/ # GenerateCommand#run
    RUNNING_LOG_SECONDS = 600 # a started run's log written this recently is still running
    STATUS_LABEL = "#{ScheduleCommand::LABEL_PREFIX}.status".freeze
    INSTALL_HINT = "bin/podgen schedule --status-check --time HH:MM" # HH:MM in UTC
    # Shared stderr of the per-podcast launchd jobs (scripts/run.sh). A dated
    # rclone line ("2026/09/20 16:52:04 NOTICE: ...") opens a publish entry;
    # undated "Warning:" lines after it belong to that publish. Generate
    # output ("[2026-10-08 19:19:21] ERROR ...", "Generate failed ...") closes
    # the entry and is ignored here - the run logs already cover it.
    # run.sh now brackets each publish with dated markers ("... podgen publish
    # <pod> begin" / "... end exit=N"): a marked entry is named and owns every
    # "Warning:" line up to its end marker; the legacy rule covers older lines.
    PUBLISH_LOG = File.join("logs", "launchd_stderr.log")
    PUBLISH_REPEAT = 3
    PUBLISH_ENTRY_RE = %r{\A(\d{4})/(\d{2})/(\d{2}) \d{2}:\d{2}:\d{2} }
    PUBLISH_MARKER_RE = %r{\A(\d{4})/(\d{2})/(\d{2}) \d{2}:\d{2}:\d{2} podgen publish (\S+) (begin|end)\b}
    PUBLISH_WARNING_RE = /\AWarning:/
    GENERATE_LINE_RE = /\A(?:\[\d{4}-\d{2}-\d{2}[^\]]*\]|Generate failed)/
    TWITTER_RE = /Twitter/
    DEFAULT_TWEET_SINCE = 7
    SERVED_FEED_SLACK = 1 # days the served feed may trail the newest local episode
    # Upload progress (P7-1): per configured platform, the newest tracked
    # upload vs the newest episode, stalled past UPLOAD_SINCE days. The upload
    # batch's shared stderr (launchd, logs/uploads_stderr.log) is scanned only
    # while written within that window, and only after the latest batch's
    # begin marker (scripts/run_upl*.sh); it names conditions, never bodies.
    UPLOAD_SINCE = 7
    UPLOAD_LOG = File.join("logs", "uploads_stderr.log")
    UPLOAD_MARKER_RE = %r{\A(\d{4})/(\d{2})/(\d{2}) \d{2}:\d{2}:\d{2} podgen uploads \S* begin\b}
    # Q-159 (12): a batch refused because another one held the lock ends
    # exit=3 (UploadsCommand::LOCK_HELD_EXIT) and prints UPLOAD_SKIP_RE to
    # stdout — a skipped tick: its markers neither open a batch nor cut the
    # running batch's stdout block.
    UPLOAD_SKIP_END_RE = %r{\A\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2} podgen uploads \S* end exit=3\b}
    UPLOAD_SKIP_RE = /\Auploads: batch skipped\b/
    UPLOAD_REFUSED_RE = /\Auploads: another uploads batch is running\b/ # stderr, before and since exit=3
    QUOTA_CONDITION = "YouTube upload quota exceeded"
    CONSENT_WARN_DAYS = 6 # a testing-status OAuth app's refresh token dies on day 7
    # Automatic story trims (P26-4, trim_findings).
    TRIM_METHODS = %w[auto reviewed corrected].freeze
    TRIM_MIN = 5
    TRIM_WINDOW = 20
    TRIM_RECENT = 10
    TRIM_CORRECTED_MAX = 0.3r # share of the last TRIM_RECENT; more is WARN
    UPLOAD_CONDITIONS = {
      /not authorized/i => "YouTube not authorized",
      /uploadLimitExceeded|quotaExceeded/ => QUOTA_CONDITION,
      /uploaded without captions/ => "YouTube uploaded without captions" # printed only once the video is up
    }.freeze
    # P34-8: what the latest batch says about one show. The site sync and
    # the LingQ phase name the pod on stderr (UploadsCommand#run_batch); a
    # non-zero end is a show's finding only when no line of the batch names
    # a cause (another show's failure, or the shared authorization).
    UPLOAD_SYNC_FAILED = "R2 sync failed (site not updated; LingQ/YouTube skipped)"
    UPLOAD_POD_FAILURE_RE = /\Auploads: \S+ (?:R2 sync|LingQ upload) FAILED\b|\Auploads ledger missing for |not authorized/i
    UPLOAD_END_RE = %r{\A\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2} podgen uploads \S* end exit=(\d+)\b}
    # Catching up (P10-3): in the batch's stdout (logs/uploads_stdout.log)
    # each batch opens one block ("uploads: <mode> mode across ...") whose
    # summary names "<pod>: yt-uploaded N", dated by the begin marker line
    # before it; blocks from before stdout markers pair with the stderr ones.
    UPLOAD_STDOUT_LOG = File.join("logs", "uploads_stdout.log")
    UPLOAD_BLOCK_RE = /\Auploads: \S+ mode across\b/
    UPLOAD_COUNT_RE = /\A\s+(\S+): yt-uploaded (\d+)\b/
    CONSENT_PREFIX = "youtube consent "
    CONSENT_SEE_BELOW = "youtube consent: see below"
    SHARED_PODCAST = "all shows" # the --changes-since name of a shared condition
    ALERT_LEVELS = %w[WARN OLD].freeze
    # What clears a finding, by its text, first match wins (an OLD finding:
    # next_hint). %{show} is the podcast, %{token} the YouTube token file,
    # %{m} the pattern's first group.
    NEXT_HINTS = [
      [/\A#{CONSENT_PREFIX}|YouTube not authorized/,
        "from a terminal: podgen youtube-auth"],
      [/YouTube upload quota exceeded/, "none: the next uploads batch resumes once the daily YouTube quota resets"],
      [/YouTube uploaded without captions/, "none: the next YouTube upload run adds the owed captions"],
      [/\A(youtube|lingq)(?: uploads |: )/, "podgen publish %{show} --%{m}"],
      [/Twitter/, "top up the X API credits, or remove ## Twitter from guidelines.md"],
      [/\Aannouncements /, "podgen tweet %{show} <episode-id> for each missed episode"],
      [/\Apublish warning /, "read logs/launchd_stderr.log, then podgen publish %{show}"],
      [/install_hunspell_dicts\.rb (\S+)/, "ruby scripts/install_hunspell_dicts.rb %{m}"],
      [/\Ano dictionary mapping/, "add the language to the dictionary map in lib/tell/hunspell.rb"],
      [/\Atrims of /, "podgen generate %{show} --ask-review until the feed's cuts are accepted"],
      [/R2 sync failed \(site not updated/, "read logs/uploads_stderr.log, then podgen publish %{show}"],
      [/LingQ upload failed \(\d+ error/, "read logs/uploads_stderr.log, then podgen publish %{show} --lingq"],
      [/uploads batch ended exit=/, "read logs/uploads_stderr.log for the batch's error"],
      [/\Aserved .*(?:behind local|no dated items|HTTP 404 and no publish)/, "podgen publish %{show}"],
      [/\Aserved .*fetch failed/, "check base_url in guidelines.md and the host, then podgen publish %{show}"],
      [/\Astatus check failed/, "fix the error it names (a status bug or an unreadable file)"],
      [/dated in the future/, "none until that date, or raise freshness_lead_days in ## Podcast"],
      [/history\.yml missing/, "restore output/%{show}/history.yml from a backup (podgen restore)"],
      [/\Ano history/, "podgen generate %{show}"],
      [/history date|no dated episodes/, "fix the dates in output/%{show}/history.yml"],
      [/\.log(?::| ends with )|\Arepeated in last /,
        "read the run log in logs/%{show}/, fix the cause, then podgen generate %{show}"]
    ].freeze

    def initialize(args, options, plist_dir: ScheduleCommand::LAUNCH_AGENTS_DIR, today: Date.today, publish_log: nil,
      uploads_log: nil, served_feed: nil, uploads_stdout_log: nil, youtube_token_file: YouTubeConsent::TOKEN_FILE,
      now: Time.now)
      @options = options
      @now = now
      @youtube_token_file = youtube_token_file
      @plist_dir = plist_dir
      @today = today
      @publish_log = publish_log || File.join(PodcastConfig.root, PUBLISH_LOG)
      @uploads_log = uploads_log || File.join(PodcastConfig.root, UPLOAD_LOG)
      @uploads_stdout_log = uploads_stdout_log || File.join(PodcastConfig.root, UPLOAD_STDOUT_LOG)
      @served_feed = served_feed || ServedFeed.new
      @offline = false
      @json = false
      @hint = false
      @runs = DEFAULT_RUNS
      @changes_since = nil
      OptionParser.new do |opts|
        opts.on("--json", "Machine-readable output") { @json = true }
        opts.on("--runs N", Integer, "Run logs scanned for repeated warnings (default: #{DEFAULT_RUNS})") do |n|
          raise OptionParser::InvalidArgument, "#{n} (at least 1)" if n < 1 # P34-10

          @runs = n
        end
        opts.on("--offline", "Skip the served-feed read-back (the only network call)") { @offline = true }
        opts.on("--install-hint", "Print the owner command that schedules the daily check") { @hint = true }
        opts.on("--changes-since FILE", "Print only findings new, changed or cleared since FILE; update FILE") do |f|
          @changes_since = f
        end
      end.parse!(args)
      @podcast_name = args.shift
      raise OptionParser::ParseError, "unexpected argument(s): #{args.join(" ")}" unless args.empty?
      if @changes_since && (@json || @podcast_name)
        raise OptionParser::ParseError, "--changes-since compares every podcast's board: no --json, no podcast"
      end
    end

    def run
      return print_hint if @hint

      available = PodcastConfig.available
      names = @podcast_name ? [@podcast_name] : available
      if @podcast_name && !available.include?(@podcast_name)
        $stderr.puts "Unknown podcast: #{@podcast_name}"
        return 2
      end

      rows = order(names).map { |name| assess(name) }
      return print_changes(rows) if @changes_since

      if @json
        puts JSON.pretty_generate(rows.map { it.except(:findings) })
      else
        print_table(rows)
      end
      (rows.all? { |r| QUIET_VERDICTS.include?(r[:verdict]) }) ? 0 : 1
    end

    private

    def print_hint
      puts "#{INSTALL_HINT}   # owner-only: installs the daily launchd status check"
      0
    end

    def print_table(rows)
      if rows.empty?
        puts "No podcasts found."
        return
      end
      width = rows.map { |r| r[:podcast].length }.max
      verdict_width = [4, *rows.map { |r| r[:verdict].length }].max
      rows.each do |r|
        detail = r[:reasons].map { consent?(it) ? CONSENT_SEE_BELOW : it }.join("; ")
        puts format("%-#{width}s  %-#{verdict_width}s  %s", r[:podcast], r[:verdict], detail)
        r[:findings].reject { consent?(it[:reason]) }.filter_map { it[:next] }.uniq.each do |hint|
          puts "#{" " * (width + verdict_width + 4)}→ next: #{hint}"
        end
      end
      print_schedules
      consent = rows.flat_map { it[:findings] }.find { consent?(it[:reason]) }
      puts "\n#{consent[:reason]}\n  → next: #{consent[:next]}" if consent
      puts "\nDaily check not scheduled. Owner command: #{INSTALL_HINT}" unless status_check_scheduled?
    end

    def consent?(reason) = reason.start_with?(CONSENT_PREFIX)

    # --changes-since: prints the new, changed and cleared WARN/OLD findings,
    # saves the current ones to the state file, exits 1 when one is new or
    # changed. A shared condition (consent) is one finding of SHARED_PODCAST.
    def print_changes(rows)
      current = {}
      rows.each do |r|
        r[:findings].each do |f|
          next unless ALERT_LEVELS.include?(f[:level])

          podcast = consent?(f[:reason]) ? SHARED_PODCAST : r[:podcast]
          current[change_key(podcast, f[:reason])] ||= f.merge(podcast: podcast)
        end
      end
      previous = read_changes_state
      alert = false
      current.each do |key, f|
        was = previous[key]
        next if was && was["level"] == f[:level]

        alert = true
        puts "#{was ? "CHANGED" : "NEW"} #{f[:podcast]}: #{"(was #{was["level"]}) " if was}" \
          "#{leveled(f[:level], f[:reason])}#{" → next: #{f[:next]}" if f[:next]}"
      end
      previous.each do |key, f|
        puts "CLEARED #{f["podcast"]}: #{leveled(f["level"], f["text"])}" unless current.key?(key)
      end
      state = current.map { |key, f| {key: key, podcast: f[:podcast], level: f[:level], text: f[:reason]} }
      AtomicWriter.write(@changes_since, JSON.pretty_generate({findings: state}) + "\n")
      alert ? 1 : 0
    end

    def leveled(level, text) = text.start_with?(level) ? text : "#{level} #{text}"

    # A finding's identity: the show plus its text with digit runs
    # normalised. The text was clipped upstream (clip at the end,
    # clip_middle in the middle), and a count growing by a digit moves the
    # cut by a character, so the characters next to the cut are left out of
    # the key: the part before it is kept in whole steps of CLIP_STEP short
    # of the cut, the part after it likewise from its end. A growing count
    # then keeps its key (except when it moves the cut across a step, once),
    # and findings that differ anywhere else stay apart.
    CLIP_MARGIN = 8
    CLIP_STEP = 16

    def change_key(podcast, reason)
      head, cut, tail = reason.gsub(/\d+/, "#").partition("...")
      return "#{podcast}|#{head}" if cut.empty?

      kept = ->(text) { [(text.length - CLIP_MARGIN) / CLIP_STEP, 0].max * CLIP_STEP }
      "#{podcast}|#{head[0, kept.call(head)]}...#{tail[tail.length - kept.call(tail)..]}"
    end

    # {key => finding} from the state file; empty when absent or not the
    # shape print_changes writes (every finding then reads as new).
    def read_changes_state
      return {} unless File.exist?(@changes_since)

      JSON.parse(File.read(@changes_since))["findings"]
        .select { |f| %w[key podcast level text].all? { f[it].is_a?(String) } }
        .to_h { [it["key"], it] }
    rescue JSON::ParserError, TypeError, NoMethodError
      {}
    end

    # The fixed "→ next:" hint of a finding, nil when none applies.
    def next_hint(level, reason, name, type)
      return "podgen generate #{name}#{" --ask-trim" if type == "language"}" if level == "OLD"

      pattern, hint = NEXT_HINTS.find { |re, _| reason.match?(re) }
      return nil unless hint

      format(hint, show: name, token: @youtube_token_file.sub(Dir.home, "~"), m: reason[pattern, 1])
    end

    # P25-1: each installed job's UTC time, WARN when its plist no longer
    # fires then (device zone changed, or written before the UTC note).
    def print_schedules
      jobs = ProductionRun.schedules(plist_dir: @plist_dir, now: @now)
      puts unless jobs.empty?
      jobs.each do |job|
        name = job[:label].delete_prefix("#{ScheduleCommand::LABEL_PREFIX}.")
        warning = ProductionRun.schedule_warning(utc: job[:utc], fires_utc: job[:fires_utc])
        puts(warning ? "WARN schedule #{name}: #{warning}" : "schedule #{name}: #{job[:utc]} UTC")
      end
    end

    def status_check_scheduled?
      File.exist?(File.join(@plist_dir, "#{STATUS_LABEL}.plist"))
    end

    def scheduled?(name)
      File.exist?(File.join(@plist_dir, "#{ScheduleCommand::LABEL_PREFIX}.#{name}.plist"))
    end

    def order(names)
      names.partition { |n| scheduled?(n) }.flatten
    end

    def assess(name)
      verdict = "OK"
      reasons = []
      newest = age = note = type = nil
      findings = []
      promote = ->(v) { verdict = v if VERDICT_RANK[v] > VERDICT_RANK[verdict] }
      escalate = ->(v, reason) {
        promote.call(v)
        reasons << reason
        findings << {level: v, reason: reason, next: next_hint(v, reason, name, type)}
      }

      config = PodcastConfig.new(name)
      type = config.type
      if config.freshness_enabled?
        newest, age, note, dormant = freshness(config, escalate)
        promote.call("DORMANT") if dormant # Q-155: shown by the newest line below
      else
        reasons << "(freshness off)"
      end
      inform = ->(reason) { reasons << reason } # an OK-level note, never escalates
      # A dormant show's upload findings and a run log as old as the dormancy
      # are notes after the verdict text, not WARN (Q-164).
      notes = []
      demote = ->(_verdict, reason) { notes << reason }
      log_escalate = (dormant && logs_stale?(config)) ? demote : escalate
      log_findings(config, inform).each { |reason| log_escalate.call("WARN", reason) }
      publish_findings(config).each { |reason| escalate.call("WARN", reason) }
      announcements = announcement_progress(config, escalate)
      uploads = upload_progress(config, dormant ? demote : escalate, inform)
      upload_batch_findings(config.name).each { |reason| (dormant ? demote : escalate).call("WARN", reason) }
      consent = youtube_consent_finding(config)
      escalate.call("WARN", consent) if consent
      dictionary = dictionary_finding(config)
      escalate.call("WARN", dictionary) if dictionary
      trim_findings(config, inform).each { |reason| escalate.call("WARN", reason) }
      served_feed_findings(config, inform, escalate).each { |reason| escalate.call("WARN", reason) }
      if QUIET_VERDICTS.include?(verdict) && newest
        reasons << "newest #{newest} (#{age.negative? ? "scheduled +#{-age}d" : "#{age}d old"}#{"; #{note}" if note})"
      end
      reasons.concat(notes)

      {podcast: name, verdict: verdict, newest: newest&.to_s, age_days: age, reasons: reasons,
       announcements: announcements, uploads: uploads, next: findings.filter_map { it[:next] }.uniq,
       findings: findings}
    rescue => e # skippable: the failed check is itself the finding (WARN); other podcasts still report
      reason = "status check failed: #{e.class}: #{e.message}"[0, LINE_MAX]
      finding = {level: "WARN", reason: reason, next: next_hint("WARN", reason, name, nil)}
      {podcast: name, verdict: "WARN", newest: nil, age_days: nil, reasons: [reason], announcements: nil,
       uploads: nil, next: [finding[:next]], findings: [finding]}
    end

    # A show that annotates vocabulary without its language's hunspell
    # dictionary (P25-2): named until the files exist.
    def dictionary_finding(config)
      lang = config.transcription_language
      return nil unless config.type == "language" && config.vocabulary_level && lang

      Tell::Hunspell.missing_message(lang)
    end

    # Automatic story trims (P26-4): with TRIM_MIN or more archive records
    # whose method is auto, reviewed or corrected, an OK-level note counts
    # the last TRIM_WINDOW as accepted unchanged (auto + reviewed) vs
    # corrected, show-wide and per feed holding TRIM_MIN or more. Returns a
    # WARN reason per such feed whose last TRIM_RECENT hold more than
    # TRIM_CORRECTED_MAX corrections. Nothing at all below TRIM_MIN.
    def trim_findings(config, inform)
      records = TrimFeedProfile.new(archive_dir: File.join(File.dirname(config.episodes_dir), "archive")).records
        .map { it[:record] }.select { TRIM_METHODS.include?(it["method"]) }
      return [] if records.length < TRIM_MIN

      share = ->(group) { "#{group.count { it["method"] != "corrected" }}/#{group.length}" }
      recent = records.last(TRIM_WINDOW)
      feeds = records.group_by { TrimFeedProfile.feed_label(it["feed_key"]) }.select { |_, group| group.length >= TRIM_MIN }
      per_feed = feeds.map { |feed, group| "#{feed} #{share.call(group.last(TRIM_WINDOW))}" }
      inform.call("trims: #{share.call(recent)} accepted unchanged, #{recent.count { it["method"] == "corrected" }} " \
        "corrected#{" (#{per_feed.join(", ")})" unless per_feed.empty?}")
      feeds.filter_map do |feed, group|
        last = group.last(TRIM_RECENT)
        corrected = last.count { it["method"] == "corrected" }
        "trims of #{feed}: #{corrected} of the last #{last.length} corrected" if corrected > last.length * TRIM_CORRECTED_MAX
      end
    end

    # Delegates the staleness rule to Validators::FreshnessValidator.
    def freshness(config, escalate)
      unless File.exist?(config.history_path.to_s)
        on_disk = EpisodeFiltering.all_episodes(config.episodes_dir.to_s).length
        escalate.call("WARN", on_disk.zero? ? "no history (no episodes yet)" : "history.yml missing — #{on_disk} episodes on disk")
        return [nil, nil, nil]
      end

      validator = Validators::FreshnessValidator.new(config, today: @today)
      result = validator.validate
      result[:warnings].each do |w|
        escalate.call(w.include?("OLD") ? "OLD" : "WARN", w.delete_prefix("Freshness: "))
      end
      escalate.call("WARN", "no dated episodes in history") if validator.newest.nil?
      [validator.newest, validator.age_days, validator.note, validator.dormant?]
    end

    # --- run-log findings ---

    # The newest generate log in logs/<pod>/ is older than the dormancy
    # threshold; a render/voice/translate log is no run (P37-7).
    def logs_stale?(config)
      newest = generate_logs(config).map { |f, _| File.mtime(f).to_date }.max
      newest.nil? || (@today - newest).to_i > Validators::FreshnessValidator::DORMANT_STALE_DAYS
    end

    # Generate runs only (Q-118): render/voice/translate log to the same dir
    # but carry neither the start line nor a RUN-OUTCOME line, so they never
    # hide a failed generate nor fill the --runs window.
    def log_findings(config, inform)
      logs = generate_logs(config)
      return [] if logs.empty?

      recent = logs.last(@runs).map(&:last)
      repeated = repeated_warnings(recent)
      outcome_era = logs.any? { |_, lines| lines.any? { |l| RunOutcome.parse(l) } }
      in_progress = -> { run_in_progress?(config, logs.last.first) }
      findings = latest_run_finding(recent.last, File.basename(logs.last.first), repeated, outcome_era, in_progress, inform)
      repeated.each_value { |raw| findings << "repeated in last #{@runs} runs: #{clip(raw)}" }
      findings
    end

    # [path, lines] of each log carrying a generate start or RUN-OUTCOME line,
    # oldest first.
    def generate_logs(config)
      Dir.glob(File.join(config.log_dir, "*.log")).sort_by { |f| [File.mtime(f), f] }
        .map { |f| [f, File.read(f).scrub.lines.map(&:chomp)] }
        .select { |_, lines| lines.any? { |l| l.match?(GENERATE_START_RE) || RunOutcome.parse(l) } }
    end

    # A run is judged from its log's last start line on (a later command may
    # append to the same slot's log): its RUN-OUTCOME line (P7-0) first; an ok
    # outcome, or an older log without one, falls back to the regex scan. Once
    # the show's logs carry outcomes, a started run without one did not finish
    # — unless it is still running: an OK-level note, its log judged later.
    def latest_run_finding(lines, file, repeated, outcome_era, in_progress, inform)
      start = lines.rindex { |l| l.match?(GENERATE_START_RE) }
      run = start ? lines.drop(start) : lines
      last = run.reject { |l| l.strip.empty? }.last
      outcome = run.reverse_each.lazy.filter_map { |l| RunOutcome.parse(l) }.first
      if !outcome && start && in_progress.call
        since = lines[start][/\A\[\d{4}-\d{2}-\d{2} (\d{2}:\d{2})/, 1]
        inform.call("run in progress#{" since #{since}" if since} (started #{file})")
        return []
      elsif outcome
        finding = outcome_finding(outcome, file)
        return [finding] if finding
      elsif last&.match?(ERROR_RE)
        return ["#{file} ends with #{clip(last)}"]
      elsif start && outcome_era
        return ["#{file}: run did not finish (last line: #{clip(last)})"]
      end

      first = run.find { |l| warning?(l) && !repeated.key?(normalize(l)) }
      first ? ["#{file}: #{clip(first)}"] : []
    end

    # The generate holds output/<pod>/run.lock for its whole run
    # (ProductionRun's non-blocking probe, released at once); a log written in
    # the last RUNNING_LOG_SECONDS is the second signal (lock file gone).
    def run_in_progress?(config, log)
      return true if ProductionRun.locked?(File.join(File.dirname(config.episodes_dir), "run.lock"))

      @now - File.mtime(log) < RUNNING_LOG_SECONDS
    end

    def outcome_finding(outcome, file)
      return nil if outcome[:status] == "ok" && outcome[:warnings].zero? && outcome[:errors].zero?

      text = outcome[:first] || "warnings=#{outcome[:warnings]} errors=#{outcome[:errors]}"
      "#{file}: #{"run failed: " if outcome[:status] == "error"}#{clip(text)}"
    end

    # normalized warning => first raw line, for warnings present in every one
    # of the last @runs logs (needs a full window of runs).
    def repeated_warnings(runs)
      return {} if runs.size < @runs || @runs < 2

      per_run = runs.map { |lines| lines.select { |l| warning?(l) }.to_h { |l| [normalize(l), l] } }
      shared = per_run.map(&:keys).reduce(:&)
      shared.to_h { |key| [key, per_run.last[key]] }
    end

    # --- publish findings (shared launchd stderr, P3-2) ---

    # A warning in the latest publish entry that also appears in each of the
    # PUBLISH_REPEAT (or more) consecutive entries before it, counted over the
    # entries named for this podcast plus the unnamed (pre-marker) ones. A
    # named entry's warnings are its podcast's; unnamed entries name no
    # podcast: Twitter warnings go to podcasts with a ## Twitter section,
    # other warnings to podcasts with an installed launchd scheduler. An
    # unnamed latest entry counts only while it is the newest entry in the
    # whole log; once marked publishes follow, a legacy streak is history.
    def publish_findings(config)
      entries = publish_entries.select { |e| e[:podcast].nil? || e[:podcast] == config.name }
      return [] if entries.empty?

      latest = entries.last
      return [] unless latest[:podcast] || latest.equal?(publish_entries.last)
      latest[:warnings].filter_map do |key, raw|
        next unless latest[:podcast] || publish_warning_for?(config, raw)
        streak = entries.reverse.take_while { |e| e[:warnings].key?(key) }
        next if streak.size < PUBLISH_REPEAT

        "publish warning in last #{streak.size} publishes (since #{streak.last[:date]}): #{clip_middle(raw)}"
      end
    end

    def publish_warning_for?(config, raw)
      raw.match?(TWITTER_RE) ? !config.twitter_config.nil? : scheduled?(config.name)
    end

    def publish_entries
      @publish_entries ||= parse_publish_log
    end

    # [{date: "YYYY-MM-DD", podcast: name_or_nil, warnings: {normalized => raw}}],
    # oldest first. A begin marker opens a named entry that owns every
    # "Warning:" line up to its end marker (an end marker naming another
    # podcast does not close it; a missing one closes at generate output or a
    # later day's dated line). Outside markers (legacy lines):
    # contiguous dated lines of the same day are one unnamed publish (rclone
    # may print several); clean publishes on adjacent lines stay separate.
    def parse_publish_log
      return [] unless File.exist?(@publish_log)

      entries = []
      current = nil
      previous_dated = false
      File.foreach(@publish_log) do |raw|
        line = raw.scrub.chomp
        if (m = line.match(PUBLISH_MARKER_RE))
          previous_dated = false
          if m[5] == "begin"
            current = {date: "#{m[1]}-#{m[2]}-#{m[3]}", podcast: m[4], warnings: {}}
            entries << current
          elsif [nil, m[4]].include?(current&.dig(:podcast))
            current = nil
          end
          next
        end
        if current&.dig(:podcast)
          # A named entry whose end marker never came (publish killed) closes
          # on generate output or on a dated line from a later day.
          if line.match?(GENERATE_LINE_RE)
            current = nil
            next
          end
          m = line.match(PUBLISH_ENTRY_RE)
          if m.nil? || "#{m[1]}-#{m[2]}-#{m[3]}" <= current[:date]
            current[:warnings][normalize(line)] ||= line if line.match?(PUBLISH_WARNING_RE)
            next
          end
          current = nil
        end
        if (m = line.match(PUBLISH_ENTRY_RE))
          date = "#{m[1]}-#{m[2]}-#{m[3]}"
          unless previous_dated && current&.dig(:date) == date
            current = {date: date, podcast: nil, warnings: {}}
            entries << current
          end
          previous_dated = true
          next
        end
        previous_dated = false
        if line.match?(GENERATE_LINE_RE)
          current = nil
        elsif current && line.match?(PUBLISH_WARNING_RE)
          current[:warnings][normalize(line)] ||= line
        end
      end
      entries
    end

    # --- announcement progress (Twitter, P3-2) ---

    # Compares the newest episode in the announced languages with the newest
    # tweeted episode (uploads.yml twitter/posts). Stalled when the gap exceeds
    # the Twitter `since` window; never tweeted only counts once an episode is
    # older than that window (a brand-new show is not stalled).
    def announcement_progress(config, escalate)
      tc = config.twitter_config
      return nil unless tc

      since = tc[:since] || DEFAULT_TWEET_SINCE
      dates = announced_episode_dates(config, tc[:languages])
      last = tweeted_dates(config).max
      newest = dates.max
      stalled = progress_stalled?(dates, last, since)
      if stalled
        escalate.call("WARN", last ? "announcements stalled since #{last} (newest episode #{newest})" :
          "announcements never posted (newest episode #{newest})")
      end
      {last_tweeted: last&.to_s, newest_episode: newest&.to_s, stalled: stalled}
    end

    # Stalled when the newest episode is more than `since` days past the last
    # one sent; never sent only counts once an episode is older than `since`
    # (a brand-new show is not stalled).
    def progress_stalled?(dates, last, since)
      newest = dates.max
      if newest.nil?
        false
      elsif last
        (newest - last).to_i > since
      else
        (@today - dates.min).to_i > since
      end
    end

    # --- served feed read-back (P7-2) ---

    # base_url/feed.xml vs the newest local primary-language episode dated
    # today or earlier (feed.xml carries the primary language; pre-generated
    # future episodes are not expected to be served yet). Fetch errors name
    # the exception class or the HTTP code only, never a body. The lag
    # escalates only for a show with an installed launchd scheduler; an
    # unscheduled show is published by the owner's hand (P10-3). Every
    # translated feed (base_url/feed-<code>.xml) is read back by the same rule
    # against that language's newest episode, named in its lines (Q-127);
    # an unpublished show (primary 404, no record) reads no further feed.
    def served_feed_findings(config, inform, escalate)
      return [] if @offline || config.base_url.to_s.strip.empty?

      codes = config.language_codes
      codes = [config.primary_language] if codes.empty?
      codes.each_with_index.flat_map do |code, i|
        findings = served_feed_finding(config, code, i.zero?, inform, escalate)
        return [] if findings == :unpublished

        findings
      end
    end

    def served_feed_finding(config, code, primary, inform, escalate)
      file = config.feed_file_name(code)
      label = primary ? "served feed" : "served #{file}"
      local = announced_episode_dates(config, [code]).select { |d| d <= @today }.max
      return [] unless local

      served = @served_feed.newest_date("#{config.base_url.to_s.chomp("/")}/#{file}")
      return ["#{label} has no dated items (local #{local})"] unless served

      behind = (local - served).to_i
      return [] unless behind > SERVED_FEED_SLACK
      return ["#{label} behind local by #{behind}d (served #{served}, local #{local})"] if scheduled?(config.name)

      inform.call("#{"#{file}: " unless primary}local ahead of served by #{behind}d (owner-paced)")
      []
    rescue => e # skippable: a failed read-back is itself the finding (WARN); the other checks still run
      root = e.cause || e
      if primary && root.is_a?(ServedFeed::StatusError) && root.message == "HTTP 404" && !publish_record?(config)
        escalate.call("UNPUBLISHED", "served feed HTTP 404 and no publish record (uploads.yml empty, no logged publish)")
        return :unpublished
      end
      ["#{label} fetch failed: #{root.is_a?(ServedFeed::StatusError) ? root.message : root.class.name}"]
    end

    # Q-155: evidence the show was ever published — any tracked upload or
    # announcement in uploads.yml, or a scheduled publish of it in the shared
    # launchd stderr (scripts/run.sh markers). A hand-run publish leaves
    # neither, so its 404 reads UNPUBLISHED too.
    def publish_record?(config)
      path = File.join(File.dirname(config.episodes_dir), "uploads.yml") # UploadTracker.for_config
      tracked = File.exist?(path) && UploadTracker.new(path).load.any? do |_platform, groups|
        groups.is_a?(Hash) && groups.any? { |_group, entries| entries.is_a?(Hash) && !entries.empty? }
      end
      tracked || publish_entries.any? { |e| e[:podcast] == config.name }
    end

    # --- upload progress (YouTube, LingQ; P7-1) ---

    # {platform => {last_uploaded:, newest_episode:, stalled:, holes:}} for
    # each platform the podcast configures, nil when none; YouTube adds
    # catching_up:, recent_uploads:, behind: (P10-3), queued_behind: (P10-3b,
    # the pod that progressed while this one waited). Eligible episodes and
    # tracker groups mirror YouTubePublisher / LingQPublisher (every scanned
    # episode; playlist or "default", collection id). YouTube behind on
    # dates but with uploads in the batch log's window is catching up (the
    # backlog drains oldest first): an OK note, the quota stop joined to it.
    def upload_progress(config, escalate, inform)
      platforms = upload_platforms(config)
      return nil if platforms.empty?

      eligible = EpisodeScanner.scan(config.episodes_dir).map { |ep| ep[:base_name] }
      dates = eligible.filter_map { |b| EpisodeFiltering.parse_date(b) }
      newest = dates.max
      conditions = platforms.key?("youtube") ? upload_log_conditions : []
      progress = platforms.to_h do |platform, group|
        tracked = tracked_basenames(config, platform, group)
        last = tracked.filter_map { |b| EpisodeFiltering.parse_date(b) }.max
        stalled = progress_stalled?(dates, last, UPLOAD_SINCE)
        holes = upload_holes(eligible, tracked)
        entry = {last_uploaded: last&.to_s, newest_episode: newest&.to_s, stalled: stalled, holes: holes.size}
        unless holes.empty?
          escalate.call("WARN", "#{platform}: #{holes.size} untracked episode(s) inside the uploaded range, " \
            "oldest #{holes.first}")
        end
        if platform == "youtube"
          recent = recent_youtube_uploads[config.name]
          entry.merge!(catching_up: stalled && recent.positive?, recent_uploads: recent,
            behind: (eligible - tracked).size,
            queued_behind: (batch_leader(config.name) if stalled && recent.zero?))
        end
        if entry[:catching_up]
          entry[:stalled] = false
          quota = conditions.delete(QUOTA_CONDITION) ? "; batch stops at the daily quota" : ""
          inform.call("youtube catching up: #{recent} uploaded in the last #{UPLOAD_SINCE} d, " \
            "#{entry[:behind]} behind#{quota}")
        elsif entry[:queued_behind]
          # P10-3b: another show drained the batch in priority order.
          entry[:stalled] = false
          inform.call("youtube queued behind #{entry[:queued_behind]} (priority mode): 0 uploaded in the last " \
            "#{UPLOAD_SINCE} d, #{entry[:behind]} behind")
        elsif stalled
          escalate.call("WARN", last ? "#{platform} uploads stalled since #{last} (newest episode #{newest})" :
            "#{platform} uploads never made (newest episode #{newest})")
        end
        [platform, entry]
      end
      # P10-3c: the shared quota stop warns only while no YouTube show
      # progressed in the window (the batch is stuck); otherwise it rides the
      # catching-up show's line and is the daily cap, not a failure.
      conditions.delete(QUOTA_CONDITION) if recent_youtube_uploads.values.any?(&:positive?)
      conditions.each { |condition| escalate.call("WARN", "#{File.basename(@uploads_log)}: #{condition}") }
      skipped = platforms.key?("youtube") && latest_upload_batch[1]
      inform.call("uploads batch skipped #{skipped}: another batch was running") if skipped # Q-159 (12): not a failure
      progress
    end

    # Q-102 (P11-2): while the OAuth app is in Google's "Testing" status the
    # refresh token dies 7 days after the consent; warn from day 6 so the
    # owner re-consents before a batch fails. Silenced per podcast by
    # `youtube_app_published: true`.
    def youtube_consent_finding(config)
      return nil unless config.youtube_config && !config.youtube_app_published?
      return nil unless File.exist?(@youtube_token_file) # a leftover sidecar of a deleted token says nothing

      consented = YouTubeConsent.time(@youtube_token_file)
      return nil unless consented

      age = (@today - consented.to_date).to_i
      return nil if age < CONSENT_WARN_DAYS

      "youtube consent #{age} d old — the token expires on day 7 while the OAuth app is in testing; " \
        "re-consent from a terminal: podgen youtube-auth"
    end

    # The other pod with the most YouTube uploads in the batch log's window,
    # nil when none progressed (ties: first by name).
    def batch_leader(name)
      leader = recent_youtube_uploads.reject { |pod, n| pod == name || n.zero? }.min_by { |pod, n| [-n, pod] }
      leader&.first
    end

    # Mid-gap holes (P10-4): eligible episodes dated strictly between the
    # oldest and newest tracked dates, untracked, older than UPLOAD_SINCE
    # days; oldest first. A backlog after the newest tracked date is never one.
    def upload_holes(eligible, tracked)
      tracked_dates = tracked.filter_map { |b| EpisodeFiltering.parse_date(b) }
      return [] if tracked_dates.empty?

      oldest, newest = tracked_dates.minmax
      (eligible - tracked).select do |base_name|
        date = EpisodeFiltering.parse_date(base_name)
        date && date > oldest && date < newest && (@today - date).to_i > UPLOAD_SINCE
      end.sort_by { |b| [EpisodeFiltering.parse_date(b), b] }
    end

    # {pod => YouTube uploads} summed over the stdout blocks dated within
    # UPLOAD_SINCE days; 0 for an absent pod.
    def recent_youtube_uploads
      @recent_youtube_uploads ||= begin
        counts = Hash.new(0)
        dated_upload_blocks.each do |date, block|
          next if date.nil? || (@today - date).to_i > UPLOAD_SINCE

          block.each do |line|
            m = line.match(UPLOAD_COUNT_RE)
            counts[m[1]] += m[2].to_i if m
          end
        end
        counts
      end
    end

    # [[date or nil, block lines]] for the stdout blocks. scripts/run_uploads.sh
    # echoes the dated begin marker to stdout too: a block is dated by the
    # marker right before it (a marker with no block - a batch that died
    # early - dates nothing). Blocks older than the first stdout marker pair
    # with the stderr begin markers older than it, newest backwards.
    def dated_upload_blocks
      return [] unless File.exist?(@uploads_stdout_log)

      legacy = []
      dated = []
      pending = first_stamp = current = previous = previous_pending = nil
      tick = false
      File.foreach(@uploads_stdout_log) do |raw|
        line = raw.scrub
        if (m = line.match(UPLOAD_MARKER_RE)) && refused_tick_stamps.include?(line[0, 19])
          # Q-160 (11): the stderr names this marker a refused tick's (logs
          # from before the skip line have none): it neither cuts nor dates.
          first_stamp ||= line[0, 19]
          tick = true
        elsif m
          tick = false
          previous_pending = pending
          pending = marker_date(m)
          first_stamp ||= line[0, 19]
          previous = current
          current = nil
        elsif line.match?(UPLOAD_SKIP_RE)
          # Q-159 (12): the marker was a skipped tick's; the running batch's
          # block continues, or (stdout buffered to its exit) is still to come
          # under its own marker's date. Already handled when the stderr
          # named the tick.
          unless tick
            current = previous
            pending = previous_pending
          end
          tick = false
        elsif line.match?(UPLOAD_BLOCK_RE)
          current = [line]
          first_stamp ? dated << [pending, current] : legacy << current
          pending = nil
        elsif current
          current << line
        end
      end
      legacy_dates = stderr_upload_markers.filter_map { |stamp, date| date if first_stamp.nil? || stamp < first_stamp }
      legacy.reverse.zip(legacy_dates.reverse).map { |block, date| [date, block] } + dated
    end

    # [["YYYY/MM/DD HH:MM:SS", Date]] for the stderr begin markers of the
    # batches that ran, oldest first (a refused tick wrote no stdout block).
    def stderr_upload_markers
      lines, begins, = upload_stderr_ticks
      begins.map { |i| [lines[i][0, 19], marker_date(lines[i].match(UPLOAD_MARKER_RE))] }
    end

    def marker_date(match) = Date.new(match[1].to_i, match[2].to_i, match[3].to_i)

    def upload_platforms(config)
      platforms = {}
      platforms["youtube"] = (config.youtube_config[:playlist] || "default").to_s if config.youtube_config
      collection = config.lingq_config&.dig(:collection)
      platforms["lingq"] = collection.to_s if collection
      platforms
    end

    # Condition names found in the latest batch of the upload stderr (the
    # lines after its last begin marker), when it was written within
    # UPLOAD_SINCE days. A log with no marker yet (written before run_upl*.sh
    # marked batches) reports nothing: its old lines would outlive a fix.
    # Never the matched line itself.
    def upload_log_conditions
      batch, = latest_upload_batch
      return [] unless batch

      UPLOAD_CONDITIONS.filter_map { |re, condition| condition if batch.any? { |l| l.match?(re) } }
    end

    # P34-8: the latest batch's site sync and LingQ failures for this show,
    # and its non-zero end when nothing in the batch names a cause.
    def upload_batch_findings(name)
      batch, = latest_upload_batch
      return [] unless batch

      log = File.basename(@uploads_log)
      pod = Regexp.escape(name)
      findings = []
      findings << "#{log}: #{UPLOAD_SYNC_FAILED}" if batch.any? { it.match?(/\Auploads: #{pod} R2 sync FAILED\b/) }
      lingq = batch.filter_map { it[/\Auploads: #{pod} LingQ upload FAILED \((\d+) error/, 1] }.last
      findings << "#{log}: LingQ upload failed (#{lingq} error(s))" if lingq
      code = batch.filter_map { it[UPLOAD_END_RE, 1] }.reject { it == "3" }.last
      if code && code != "0" && latest_upload_batch_pods.include?(name) &&
          batch.none? { it.match?(UPLOAD_POD_FAILURE_RE) }
        findings << "#{log}: uploads batch ended exit=#{code}"
      end
      findings
    end

    # The pods named on the latest batch's begin marker.
    def latest_upload_batch_pods
      lines, begins, = upload_stderr_ticks
      return [] if begins.empty?

      lines[begins.last][/ podgen uploads (\S*) begin\b/, 1].to_s.split(",")
    end

    # [lines after the latest batch's begin marker, begin stamp of a skipped
    # tick after it or nil], or [] when the log is absent, stale or unmarked.
    # A skipped tick's begin marker (its end is exit=3) opens no batch.
    def latest_upload_batch
      @latest_upload_batch ||= read_latest_upload_batch
    end

    def read_latest_upload_batch
      return [] unless File.exist?(@uploads_log)
      return [] if (@today - File.mtime(@uploads_log).to_date).to_i > UPLOAD_SINCE

      lines, begins, refused = upload_stderr_ticks
      skipped = refused.last if refused.any? && (begins.empty? || refused.last > begins.last)
      [begins.empty? ? nil : lines.drop(begins.last + 1), skipped && lines[skipped][0, 19]]
    end

    # [stderr lines, begin indices of the batches that ran, begin indices of
    # the refused ticks], oldest first. Any number of ticks may be refused
    # inside one running batch (Q-160 (11)): each one's refusal line (printed
    # before and since the skip line existed) or exit=3 end closes the begin
    # right before it, once.
    def upload_stderr_ticks
      @upload_stderr_ticks ||= begin
        lines = File.exist?(@uploads_log) ? File.readlines(@uploads_log).map(&:scrub) : []
        begins = []
        refused = []
        closed = false
        lines.each_with_index do |l, i|
          if l.match?(UPLOAD_MARKER_RE)
            begins << i
            closed = false
          elsif (l.match?(UPLOAD_REFUSED_RE) || l.match?(UPLOAD_SKIP_END_RE)) && begins.any? && !closed
            refused << begins.pop
            closed = true
          end
        end
        [lines, begins, refused]
      end
    end

    # Begin stamps of the refused ticks, with the second before each: the
    # stdout copy of a marker is echoed first and may read one second earlier.
    def refused_tick_stamps
      @refused_tick_stamps ||= begin
        lines, _, refused = upload_stderr_ticks
        refused.flat_map do |i|
          stamp = lines[i][0, 19]
          y, mo, d, h, mi, s = stamp.scan(/\d+/).map(&:to_i)
          [stamp, (Time.utc(y, mo, d, h, mi, s) - 1).strftime("%Y/%m/%d %H:%M:%S")]
        end.to_set
      end
    end

    def announced_episode_dates(config, languages)
      allowed = EpisodeFiltering.announced_languages(config, languages)
      EpisodeScanner.scan(config.episodes_dir).filter_map do |ep|
        next if allowed && !allowed.include?(config.language_for_episode(ep[:base_name]))
        EpisodeFiltering.parse_date(ep[:base_name])
      end
    end

    # Only reads an existing tracker: UploadTracker#load would otherwise
    # migrate a legacy lingq_uploads.yml, and status never writes.
    def tweeted_dates(config)
      tracked_dates(config, :twitter, "posts")
    end

    def tracked_dates(config, platform, group)
      tracked_basenames(config, platform, group).filter_map { |b| EpisodeFiltering.parse_date(b) }
    end

    def tracked_basenames(config, platform, group)
      path = File.join(File.dirname(config.episodes_dir), "uploads.yml") # UploadTracker.for_config
      return [] unless File.exist?(path)

      UploadTracker.new(path).entries_for(platform, group).keys
    end

    def clip_middle(line)
      text = line.strip
      return text if text.length <= LINE_MAX

      half = (LINE_MAX - 3) / 2
      "#{text[0, half]}...#{text[-(LINE_MAX - 3 - half)..]}"
    end

    # The RUN-OUTCOME line quotes a warning in first=; it is judged as an
    # outcome, never counted as a warning line itself.
    def warning?(line)
      line.match?(WARNING_RE) && !line.match?(REVIEWER_FINDING_RE) && RunOutcome.parse(line).nil?
    end

    def normalize(line)
      line.sub(STAMP_RE, "").gsub(/\d+/, "#").strip
    end

    def clip(line)
      text = line.sub(STAMP_RE, "").strip
      (text.length > LINE_MAX) ? "#{text[0, LINE_MAX - 3]}..." : text
    end
  end
end
