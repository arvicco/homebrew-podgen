# frozen_string_literal: true

require "json"
require "fileutils"
require_relative "atomic_writer"
require_relative "yaml_loader"
require_relative "trim_planner"
require_relative "trim_rating"
require_relative "trim_feed_profile"
require_relative "story_screen"

# Replays automatic story-boundary trimming over the listening archive's
# kept pairs (<basename>.source.<ext> + <basename>.trim.yml, see
# ListeningArchive) and compares it with the recorded manual window
# (P26-1). Backs `podgen stats <show> --trim-replay`.
#
# Per episode: transcribe the untrimmed source into lines (engine
# #transcribe_lines, cached per basename under cache_dir when given),
# mark it `markings` times (agent #mark), reconcile the markings, plan
# the cut (TrimPlanner), rate it (TrimRating), then compare with the
# manual window: kept_segments' first start .. last end. A line counts as
# manually kept when at least half of its spoken duration lies inside
# that window.
#
# Feed inputs (P26-4), leave-one-out: the marker gets the examples and the
# rating the feed profile of the episode's feed (TrimFeedProfile#inputs)
# with the episode's own record left out, and the anchors of the feed
# entry the record matches (TrimFeedProfile.anchors_for over +feeds+, the
# show's RSS entries).
#
# Only human-checked records are replayed (TrimFeedProfile#human_checked?):
# a method auto record is no reference and is counted as skipped.
#
# The archive is only read; writes go to cache_dir and the json file.
class TrimReplay
  BUCKETS = [[0, 39], [40, 59], [60, 79], [80, 100]].freeze
  THRESHOLDS = [60, 70, 80, 90].freeze
  KINDS = ["soft kept by manual", "hard kept by manual", "tale dropped by manual", "tale dropped by plan",
    "soft kept by plan", "hard kept by plan"].freeze

  def initialize(archive_dir:, language:, engine:, agent:, markings: 2, cache_dir: nil, only: nil, last: nil,
    out: $stdout, plan_options: {}, feeds: [])
    @archive_dir = archive_dir
    @feeds = Array(feeds)
    @history = TrimFeedProfile.new(archive_dir: archive_dir)
    @unmatched = []
    @language = language
    @engine = engine
    @agent = agent
    @markings = markings
    @cache_dir = cache_dir
    @only = only
    @last = last
    @out = out
    @plan_options = plan_options
  end

  # Prints the planned call counts, then (unless dry_run) one row per
  # episode, a per-feed summary and the totals. Returns the row hashes
  # (the same rows the json file receives); [] on a dry run.
  def run(json_path: nil, dry_run: false)
    records = select_records
    cached = records.count { cached?(it[:basename]) }
    @out.puts "Trim replay: #{records.length} episode(s): #{records.length - cached} transcription(s)" \
      "#{" (#{cached} cached)" if cached.positive?}, #{records.length * @markings} model call(s) " \
      "(+1 per malformed answer)"
    if dry_run
      records.each { @out.puts "  #{it[:basename]}#{" (cached)" if cached?(it[:basename])}" }
      return []
    end

    rows = records.map { |rec| replay(rec).tap { print_row(it) } }
    print_summary(rows)
    if json_path
      FileUtils.mkdir_p(File.dirname(json_path))
      AtomicWriter.write(json_path, JSON.pretty_generate(rows))
    end
    rows
  end

  private

  def select_records
    names = Dir.glob(File.join(@archive_dir, "*.trim.yml")).map { File.basename(it, ".trim.yml") }.sort
    if @only
      (@only - names).each { @out.puts "#{it}: no trim record, skipped" }
      names &= @only
    end
    auto = 0
    names.filter_map do |name|
      record = YamlLoader.load(File.join(@archive_dir, "#{name}.trim.yml"), default: {})
      unless @history.human_checked?(record)
        auto += 1
        next
      end

      source = Dir.glob(File.join(@archive_dir, "#{name}.source.*")).first
      next @out.puts("#{name}: no source file, skipped") unless source

      {basename: name, source: source, record: record}
    end.tap { @out.puts "#{auto} auto record(s) skipped (cut without a human check)" if auto.positive? }
      .then { @last ? it.last(@last) : it }
  end

  def replay(rec)
    record = rec[:record]
    duration = record["source_duration"].to_f
    history = @history.inputs(record["feed_key"], exclude: rec[:basename])
    anchors = anchors_for(record)
    transcript = transcribe(rec)
    lines = transcript[:lines]
    markings = Array.new(@markings) do
      @agent.mark(language: @language, title: record["title"].to_s, duration: duration, lines: lines,
        events: transcript[:events] || [], examples: history[:examples], anchors: anchors)
    end
    compare(rec, lines, markings, duration, history[:profile], anchors)
  rescue => e # skippable: one episode's failure is its row; the replay goes on
    {basename: rec[:basename], feed: feed(record["feed_key"]), error: "#{e.class}: #{e.message}"}
  end

  # The matched feed entry's anchors; nil when none. A record with
  # anchors configured somewhere but no matching entry is listed once.
  def anchors_for(record)
    anchors = TrimFeedProfile.anchors_for(@feeds, feed_key: record["feed_key"], feed_url: record["feed_url"])
    if anchors.nil? && @feeds.any? { it.is_a?(Hash) && (it[:starts_after] || it[:ends_with]) }
      @unmatched |= [feed(record["feed_key"])]
    end
    anchors
  end

  def compare(rec, lines, markings, duration, profile, anchors)
    record = rec[:record]
    reconciled = TrimPlanner.reconcile(markings)
    marking = reconciled[:marking]
    agree = reconciled[:agree]
    plan = TrimPlanner.plan(lines: lines, marking: marking, duration: duration, **@plan_options)
    feed_inputs = TrimRating.feed_inputs(lines: lines, plan: plan, duration: duration, profile: profile,
      anchors: anchors)
    rating = TrimRating.rate(
      start: {confidence: marking[:start_confidence], agree: agree[:start], moved: plan[:start][:moved],
              fade: plan[:start][:fade], tale: marking[:tale], cuts: TrimRating.cuts?(plan, :start, duration),
              **feed_inputs[:start]},
      end: {confidence: marking[:end_confidence], agree: agree[:end], moved: plan[:end][:moved],
            fade: plan[:end][:fade], tale: marking[:tale], cuts: TrimRating.cuts?(plan, :end, duration),
            **feed_inputs[:end]}
    )
    manual = manual_window(record, duration, lines)
    raise "the manual window holds no line" unless manual[:first]

    tag = ->(i) { i.between?(marking[:first], marking[:last]) ? "tale" : marking[:labels].fetch(i, "hard") }
    inside_any = ->(i) { markings.any? { i.between?(it[:first], it[:last]) } }
    inside_all = ->(i) { markings.all? { i.between?(it[:first], it[:last]) } }
    kept = plan[:kept]
    {basename: rec[:basename], title: record["title"], feed: feed(record["feed_key"]), duration: duration,
     lines: lines.length, markings: markings, agree: agree, plan: plan, manual: manual.except(:kept),
     start: edge_diff(kept[:first], manual[:first], plan[:skip] - manual[:start], :start, tag),
     end: edge_diff(kept[:last], manual[:last], plan[:cut_point] - manual[:end], :end, tag),
     plan_drops_tale: lines.each_index.any? { !it.between?(kept[:first], kept[:last]) && inside_any.call(it) },
     manual_drops_tale: lines.each_index.any? { !manual[:kept].include?(it) && inside_all.call(it) },
     rating: rating, confidence: {start: marking[:start_confidence], end: marking[:end_confidence]},
     tale: marking[:tale], feed_inputs: feed_inputs, feed_records: profile[:records],
     screen: StoryScreen.check(lines: lines, markings: markings, plan: plan, duration: duration, language: @language)}
  end

  # Manual window and the lines it keeps (>= half the spoken duration in).
  def manual_window(record, duration, lines)
    segments = Array(record["kept_segments"])
    from = segments.empty? ? 0.0 : segments.first[0].to_f
    to = segments.empty? ? duration : segments.last[1].to_f
    kept = lines.select do |line|
      length = line[:end] - line[:start]
      inside = [[line[:end], to].min - [line[:start], from].max, 0.0].max
      length.positive? ? inside >= length / 2.0 : line[:start].between?(from, to)
    end.map { it[:index] }
    {start: from, end: to, first: kept.min, last: kept.max, kept: kept}
  end

  # "same", or the lines between the two edges, each tagged and attributed
  # to whoever kept it (the side with the edge further out).
  def edge_diff(plan_line, manual_line, time_diff, side, tag)
    lines = if plan_line == manual_line
      "same"
    else
      lo, hi = [plan_line, manual_line].minmax
      range = (side == :start) ? (lo...hi) : ((lo + 1)..hi)
      outer = (side == :start) ? lo : hi
      keeper = (outer == plan_line) ? "plan" : "manual"
      range.map { {line: it, tag: tag.call(it), kept_by: keeper} }
    end
    {lines: lines, time_diff: time_diff.round(3)}
  end

  def transcribe(rec)
    path = @cache_dir && File.join(@cache_dir, "#{rec[:basename]}.lines.json")
    return JSON.parse(File.read(path), symbolize_names: true) if path && File.exist?(path)

    result = @engine.transcribe_lines(rec[:source])
    if path
      FileUtils.mkdir_p(@cache_dir)
      AtomicWriter.write(path, JSON.generate(lines: result[:lines], events: result[:events] || []))
    end
    result
  end

  def cached?(basename)
    @cache_dir && File.exist?(File.join(@cache_dir, "#{basename}.lines.json"))
  end

  def feed(key) = TrimFeedProfile.feed_label(key)

  def print_row(row)
    width = 24
    if row[:error]
      return @out.puts "#{row[:basename].ljust(width)}  ERROR #{row[:error]}"
    end

    flags = []
    flags << "PLAN DROPS TALE" if row[:plan_drops_tale]
    flags << "MANUAL DROPS TALE" if row[:manual_drops_tale]
    flags << "SCREEN REJECTS: #{row[:screen].join("; ")}" if row[:screen].any?
    @out.puts "#{row[:basename].ljust(width)}  #{row[:rating][:cut].to_s.rjust(3)}  " \
      "start #{edge_text(row, :start)}  end #{edge_text(row, :end)}#{"  #{flags.join(" ")}" unless flags.empty?}"
  end

  def edge_text(row, side)
    diff = row[side]
    lines = (diff[:lines] == "same") ? "same" : diff[:lines].map { "#{it[:line]} #{it[:tag]}/#{it[:kept_by]}" }.join(",")
    detail = [format("%+.2fs", diff[:time_diff]), row[:confidence][side]]
    detail << "moved #{row[:plan][side][:moved]}" if row[:plan][side][:moved].positive?
    detail << "fade" if row[:plan][side][:fade]
    detail << "disagree" if row[:agree][side] == false
    inputs = row[:feed_inputs][side]
    detail << "out of feed range" if inputs[:in_feed_range] == false
    detail << "anchor #{inputs[:anchor] ? "ok" : "missed"}" unless inputs[:anchor].nil?
    "#{lines} (#{detail.join(" ")})"
  end

  def print_summary(rows)
    ok = rows.reject { it[:error] }
    errors = rows.length - ok.length
    @out.puts
    @out.puts "feed                             episodes  both start   end"
    ok.group_by { it[:feed] }.sort.each { |feed, group| @out.puts count_line(feed, group) }
    @out.puts count_line("TOTAL", ok)
    @out.puts "errors: #{errors}" if errors.positive?

    kinds = KINDS.to_h { [it, 0] }
    ok.each do |row|
      [:start, :end].each do |side|
        next if row[side][:lines] == "same"

        row[side][:lines].each do |d|
          kinds[difference_kind(d)] += 1
        end
      end
    end
    @out.puts
    @out.puts "differences (lines):"
    kinds.each { |kind, n| @out.puts "  #{"#{kind}:".ljust(24)}#{n}" }
    @out.puts "plan drops tale: #{ok.count { it[:plan_drops_tale] }}   manual drops tale: #{ok.count { it[:manual_drops_tale] }}"
    @out.puts "screen rejects: #{ok.count { it[:screen].any? }} of #{ok.length}"

    agreeing = ok.flat_map { |row| [:start, :end].filter_map { row[it][:time_diff].abs if row[it][:lines] == "same" } }
    mean = agreeing.empty? ? "-" : format("%.2fs", agreeing.sum / agreeing.length)
    @out.puts "mean |time diff| where lines agree: #{mean} over #{agreeing.length} edge(s)"

    @out.puts
    @out.puts "rating   episodes both-same plan-drops-tale"
    BUCKETS.each do |lo, hi|
      group = ok.select { it[:rating][:cut].between?(lo, hi) }
      @out.puts format("%-8s %8d %9d %15d", "#{lo}-#{hi}", group.length, group.count { both_same?(it) },
        group.count { it[:plan_drops_tale] })
    end
    # A cut rated below the threshold goes to review; one at or above it is
    # kept unreviewed, and "with a difference" when its lines differ from
    # the manual cut on either edge.
    THRESHOLDS.each do |n|
      reviewed = ok.count { it[:rating][:cut] < n }
      missed = ok.count { it[:rating][:cut] >= n && !both_same?(it) }
      @out.puts "threshold #{n} → reviewed #{reviewed} of #{ok.length}, unreviewed with a difference #{missed}"
    end
    @unmatched.each { @out.puts "anchors: #{it}: no configured feed matched; none applied" }
  end

  # A tale line kept by one side is a tale line the other side dropped.
  def difference_kind(diff)
    return "#{diff[:tag]} kept by #{diff[:kept_by]}" unless diff[:tag] == "tale"

    "tale dropped by #{(diff[:kept_by] == "plan") ? "manual" : "plan"}"
  end

  def count_line(label, rows)
    format("%-32s %8d %5d %5d %5d", label, rows.length, rows.count { both_same?(it) },
      rows.count { it[:start][:lines] == "same" }, rows.count { it[:end][:lines] == "same" })
  end

  def both_same?(row) = row[:start][:lines] == "same" && row[:end][:lines] == "same"
end
