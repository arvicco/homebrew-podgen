# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../support/fakes"
require "stringio"
require "optparse"

# Load CLI dispatcher + all commands
require "cli"
require "cli/generate_command"
require "cli/publish_command"
require "cli/translate_command"
require "cli/stats_command"
require "cli/validate_command"
require "cli/scrap_command"
require "cli/rss_command"

class TestCLIOptions < Minitest::Test
  def setup
    @tmpdir = Dir.mktmpdir("podgen_cli_test")
    build_test_podcast(@tmpdir)
    ENV["PODGEN_ROOT"] = @tmpdir
  end

  def teardown
    ENV.delete("PODGEN_ROOT")
    FileUtils.rm_rf(@tmpdir)
  end

  # ── P1-1: owner-action guard (second layer behind settings.json denies) ──
  # The command class is stubbed so a red run can never execute a real
  # publish/upload/schedule (lesson 2026-10-11: an unstubbed red run hung on one).
  def guarded_run(*argv)
    PodgenCLI.stub(:const_get, FakeCommand) { run_cli(*argv) }
  end

  def test_owner_actions_refused_inside_a_claude_code_session
    ENV["CLAUDECODE"] = "1"
    %w[publish unpublish uploads tweet schedule analytics].each do |cmd|
      code, _, err = guarded_run(cmd, "test_pod")
      assert_equal 2, code, "#{cmd} must be refused"
      assert_includes err, "owner action", cmd
      assert_includes err, "PODGEN_OWNER=1", cmd
    end
  ensure
    ENV.delete("CLAUDECODE")
  end

  def test_generate_upload_flags_refused_inside_a_claude_code_session
    ENV["CLAUDECODE"] = "1"
    [%w[generate test_pod --youtube], %w[generate test_pod --lingq], %w[--lingq generate test_pod]].each do |argv|
      code, _, err = guarded_run(*argv)
      assert_equal 2, code, argv.join(" ")
      assert_includes err, "owner action", argv.join(" ")
    end
  ensure
    ENV.delete("CLAUDECODE")
  end

  def test_dry_run_and_owner_override_pass_the_guard
    ENV["CLAUDECODE"] = "1"
    code, _, err = guarded_run("publish", "test_pod", "--dry-run")
    assert_equal 0, code
    refute_includes err, "owner action", "--dry-run is harmless and stays usable"
    ENV["PODGEN_OWNER"] = "1"
    code, _, err = guarded_run("tweet", "test_pod", "x")
    assert_equal 0, code
    refute_includes err, "owner action"
  ensure
    ENV.delete("CLAUDECODE")
    ENV.delete("PODGEN_OWNER")
  end

  def test_guard_is_inert_outside_claude_code
    ENV.delete("CLAUDECODE")
    code, _, err = guarded_run("publish", "test_pod")
    assert_equal 0, code
    refute_includes err, "owner action"
  end

  # ── Invalid options should fail with exit 2 ──────────────────────

  def test_generate_rejects_unknown_option
    code, _, err = run_cli("generate", "test_pod", "--bogus")
    assert_equal 2, code
    assert_includes err, "invalid option: --bogus"
  end

  def test_publish_rejects_unknown_option
    code, _, err = run_cli("publish", "test_pod", "--lingk")
    assert_equal 2, code
    assert_includes err, "invalid option: --lingk"
  end

  def test_translate_rejects_unknown_option
    code, _, err = run_cli("translate", "test_pod", "--langs")
    assert_equal 2, code
    assert_includes err, "invalid option: --langs"
  end

  def test_stats_rejects_unknown_option
    code, _, err = run_cli("stats", "test_pod", "--everything")
    assert_equal 2, code
    assert_includes err, "invalid option: --everything"
  end

  def test_validate_rejects_unknown_option
    code, _, err = run_cli("validate", "test_pod", "--verbose-all")
    assert_equal 2, code
    assert_includes err, "invalid option: --verbose-all"
  end

  def test_rss_rejects_unknown_option
    code, _, err = run_cli("rss", "test_pod", "--format")
    assert_equal 2, code
    assert_includes err, "invalid option: --format"
  end

  def test_rss_rejects_missing_argument
    code, _, err = run_cli("rss", "test_pod", "--base-url")
    assert_equal 2, code
    assert_includes err, "missing argument: --base-url"
  end

  def test_global_rejects_unknown_option
    code, _, err = run_cli("--bogus", "generate", "test_pod")
    assert_equal 2, code
    assert_includes err, "invalid option: --bogus"
  end

  # ── Malformed long options / unexpected positional args ─────────
  # OptionParser does unique-prefix matching from short-option syntax to
  # long options: `-rss babi` becomes `--rss=ss` with `babi` left over as
  # a positional. Without a leftover-args check, that residue is silently
  # dropped. These tests pin the loud-fail behavior.

  def test_generate_rejects_single_dash_long_option
    code, _, err = run_cli("generate", "test_pod", "-rss", "babi")
    assert_equal 2, code
    assert_includes err, "babi"
  end

  def test_generate_rejects_unexpected_positional_arg
    code, _, err = run_cli("generate", "test_pod", "extra_arg")
    assert_equal 2, code
    assert_includes err, "extra_arg"
  end

  def test_publish_rejects_third_positional_arg
    # publish accepts <podcast> [episode_id] — a 3rd positional is leftover.
    code, _, err = run_cli("publish", "test_pod", "2026-01-15", "extra_arg")
    assert_equal 2, code
    assert_includes err, "extra_arg"
  end

  def test_rss_rejects_unexpected_positional_arg
    code, _, err = run_cli("rss", "test_pod", "extra_arg")
    assert_equal 2, code
    assert_includes err, "extra_arg"
  end

  # ── Typos near valid options should fail ─────────────────────────

  def test_publish_lingq_typo
    code, _, err = run_cli("publish", "test_pod", "--lingk")
    assert_equal 2, code
    assert_includes err, "invalid option"
  end

  def test_generate_dry_run_typo
    code, _, err = run_cli("generate", "test_pod", "--dryrun")
    assert_equal 2, code
    assert_includes err, "invalid option"
  end

  # ── Mutual exclusivity guards ───────────────────────────────────

  def test_generate_rejects_ask_trim_with_skip
    code, _, err = run_cli("generate", "test_pod", "--ask-trim", "--skip", "10")
    assert_equal 1, code
    assert_includes err, "--ask-trim is mutually exclusive"
  end

  def test_generate_rejects_ask_trim_with_no_skip
    code, _, err = run_cli("generate", "test_pod", "--ask-trim", "--no-skip")
    assert_equal 1, code
    assert_includes err, "--ask-trim is mutually exclusive"
  end

  def test_generate_rejects_ask_trim_with_cut
    code, _, err = run_cli("generate", "test_pod", "--ask-trim", "--cut", "30")
    assert_equal 1, code
    assert_includes err, "--ask-trim is mutually exclusive"
  end

  def test_generate_rejects_ask_trim_with_no_cut
    code, _, err = run_cli("generate", "test_pod", "--ask-trim", "--no-cut")
    assert_equal 1, code
    assert_includes err, "--ask-trim is mutually exclusive"
  end

  def test_generate_rejects_ask_skip_alias_with_skip
    # --ask-skip is an alias for --ask-trim
    code, _, err = run_cli("generate", "test_pod", "--ask-skip", "--skip", "10")
    assert_equal 1, code
    assert_includes err, "--ask-trim is mutually exclusive"
  end

  # ── --date duplicate episode guard ─────────────────────────────

  def test_generate_date_rejects_existing_episode
    # Create a fake episode mp3 for the target date
    episodes_dir = File.join(@tmpdir, "output", "test_pod", "episodes")
    File.write(File.join(episodes_dir, "test_pod-2026-01-15.mp3"), "fake")

    code, _, err = run_cli("generate", "test_pod", "--date", "2026-01-15")
    assert_equal 1, code
    assert_includes err, "episode already exists for 2026-01-15"
  end

  def test_generate_date_allows_with_force
    episodes_dir = File.join(@tmpdir, "output", "test_pod", "episodes")
    File.write(File.join(episodes_dir, "test_pod-2026-01-15.mp3"), "fake")

    # --force + --dry-run so it doesn't actually run the pipeline
    _code, _, err = run_cli("generate", "test_pod", "--date", "2026-01-15", "--force", "--dry-run")
    refute_includes err, "episode already exists"
  end

  # Regression: after `podgen move` frees the bare slot, generate --date X
  # should succeed (using the freed bare slot) — not error because of an
  # unrelated suffixed variant left behind on the same day.
  def test_generate_date_allows_when_only_suffixed_variant_exists
    episodes_dir = File.join(@tmpdir, "output", "test_pod", "episodes")
    # Bare slot is free; only the "a" variant exists.
    File.write(File.join(episodes_dir, "test_pod-2026-01-15a.mp3"), "fake")

    code, _, err = run_cli("generate", "test_pod", "--date", "2026-01-15", "--dry-run")
    refute_includes err, "episode already exists"
    refute_equal 1, code, "should not block when only suffixed variant exists for the date"
  end

  def test_generate_date_allows_when_language_variant_exists
    episodes_dir = File.join(@tmpdir, "output", "test_pod", "episodes")
    # Language variant of a previously-moved episode on the same day.
    File.write(File.join(episodes_dir, "test_pod-2026-01-15-jp.mp3"), "fake")

    code, _, err = run_cli("generate", "test_pod", "--date", "2026-01-15", "--dry-run")
    refute_includes err, "episode already exists"
    refute_equal 1, code, "language variants must not trigger the bare-slot collision check"
  end

  def test_generate_date_invalid_raises_invalid_argument_naming_value
    error = assert_raises(OptionParser::InvalidArgument) do
      PodgenCLI::GenerateCommand.new(%w[test_pod --date 2026-10-32], {})
    end
    assert_includes error.message, "2026-10-32"
  end

  def test_generate_date_valid_parses_to_date
    cmd = PodgenCLI::GenerateCommand.new(%w[test_pod --date 2026-10-05], {dry_run: true})
    assert_equal Date.new(2026, 10, 5), cmd.instance_variable_get(:@options)[:date]
  end

  # P29-5: generate takes the date forms every other episode command takes.
  def test_generate_date_short_forms_match_the_other_commands
    today = Date.today
    {"1114" => Date.new(today.year, 11, 14), "11-14" => Date.new(today.year, 11, 14),
     "14" => Date.new(today.year, today.month, 14), "20261114" => Date.new(2026, 11, 14)}.each do |raw, date|
      cmd = PodgenCLI::GenerateCommand.new(["test_pod", "--date", raw], {dry_run: true})
      assert_equal date, cmd.instance_variable_get(:@options)[:date], raw
    end
  end

  def test_generate_date_with_a_slot_suffix_is_refused
    code, _, err = run_cli("generate", "test_pod", "--date", "2026-11-14b")
    assert_equal 2, code
    assert_includes err, "2026-11-14b"
    assert_includes err, "slot"
  end

  def test_generate_date_invalid_exits_2_with_one_stderr_line
    code, _, err = run_cli("generate", "test_pod", "--date", "2026-10-32")
    assert_equal 2, code
    lines = err.lines
    assert_equal 1, lines.size, err
    assert lines.first.start_with?("generate:"), err
    assert_includes lines.first, "2026-10-32"
  end

  def test_generate_bad_trim_values_raise_invalid_argument_naming_value
    [%w[--skip abc], %w[--skip-intro 1:75], %w[--cut abc], %w[--cut-outro 1:75], %w[--snip abc]].each do |flag, value|
      error = assert_raises(OptionParser::InvalidArgument, "#{flag} #{value}") do
        PodgenCLI::GenerateCommand.new(["test_pod", flag, value], {})
      end
      assert_includes error.message, value
    end
  end

  def test_generate_bad_skip_exits_2_with_one_stderr_line
    code, _, err = run_cli("generate", "test_pod", "--skip", "abc")
    assert_equal 2, code
    lines = err.lines
    assert_equal 1, lines.size, err
    assert lines.first.start_with?("generate:"), err
    assert_includes lines.first, "abc"
  end

  # ── Valid options should be accepted ─────────────────────────────

  def test_generate_accepts_dry_run
    code, _, _ = run_cli("--dry-run", "generate", "test_pod")
    assert_equal 0, code
  end

  # ── P32-4: the global --dry-run is honoured or refused, never ignored ──

  def test_global_dry_run_refused_by_move_and_files_untouched
    out_dir = File.join(@tmpdir, "output", "test_pod")
    mp3 = File.join(out_dir, "episodes", "test_pod-2026-05-16.mp3")
    history = File.join(out_dir, "history.yml")
    File.write(mp3, "ID3 audio")
    history_yaml = YAML.dump([{"date" => "2026-05-16", "title" => "T", "basename" => "test_pod-2026-05-16", "topics" => [], "urls" => []}])
    File.write(history, history_yaml)

    code, out, err = run_cli("--dry-run", "move", "test_pod", "2026-05-16", "2026-05-20")

    assert_equal 2, code
    assert_equal "", out
    assert_equal "--dry-run is not honoured by move\n", err
    assert_equal "ID3 audio", File.read(mp3)
    refute File.exist?(File.join(out_dir, "episodes", "test_pod-2026-05-20.mp3"))
    assert_equal history_yaml, File.read(history)
  end

  def test_global_dry_run_refusal_never_builds_the_command
    built = false
    fake = ->(*) {
      built = true
      FakeCommand
    }

    code, _, err = PodgenCLI.stub(:const_get, fake) { run_cli("--dry-run", "backup") }

    assert_equal 2, code
    assert_equal "--dry-run is not honoured by backup\n", err
    refute built
  end

  def test_every_command_is_in_exactly_one_dry_run_list
    honoured = PodgenCLI::DRY_RUN_HONOURED
    ignored = PodgenCLI::DRY_RUN_IGNORED

    PodgenCLI::COMMANDS.each_key do |name|
      assert_equal 1, [honoured, ignored].select { it.include?(name) }.size, name
    end
    assert_empty (honoured + ignored) - PodgenCLI::COMMANDS.keys
  end

  def test_commands_that_ignore_dry_run_run_without_it
    code, _, err = PodgenCLI.stub(:const_get, FakeCommand) { run_cli("move", "test_pod", "2026-05-16", "2026-05-20") }

    assert_equal 0, code
    assert_equal "", err
  end

  def test_generate_accepts_skip_and_cut
    cmd = PodgenCLI::GenerateCommand.new(
      ["--skip", "5", "--cut", "10", "test_pod"],
      { dry_run: true }
    )
    assert_in_delta 5.0, cmd.instance_variable_get(:@options)[:skip]
    assert_in_delta 10.0, cmd.instance_variable_get(:@options)[:cut]
  end

  def test_generate_accepts_long_form_skip_and_cut
    cmd = PodgenCLI::GenerateCommand.new(
      ["--skip-intro", "3", "--cut-outro", "7", "test_pod"],
      { dry_run: true }
    )
    assert_in_delta 3.0, cmd.instance_variable_get(:@options)[:skip]
    assert_in_delta 7.0, cmd.instance_variable_get(:@options)[:cut]
  end

  def test_generate_accepts_minsec_skip
    cmd = PodgenCLI::GenerateCommand.new(
      ["--skip", "1:20", "test_pod"],
      { dry_run: true }
    )
    skip_val = cmd.instance_variable_get(:@options)[:skip]
    assert_in_delta 80.0, skip_val
    assert skip_val.absolute?
  end

  def test_generate_accepts_minsec_cut
    cmd = PodgenCLI::GenerateCommand.new(
      ["--cut", "11:20", "test_pod"],
      { dry_run: true }
    )
    cut_val = cmd.instance_variable_get(:@options)[:cut]
    assert_in_delta 680.0, cut_val
    assert cut_val.absolute?
  end

  def test_publish_accepts_lingq
    cmd = PodgenCLI::PublishCommand.new(["--lingq", "test_pod"], {})
    assert_equal true, cmd.instance_variable_get(:@options)[:lingq]
  end

  def test_publish_accepts_dry_run
    cmd = PodgenCLI::PublishCommand.new(["--dry-run", "test_pod"], {})
    assert_equal true, cmd.instance_variable_get(:@options)[:dry_run]
  end

  def test_translate_accepts_last_and_lang
    cmd = PodgenCLI::TranslateCommand.new(
      ["--last", "3", "--lang", "it", "test_pod"], {}
    )
    assert_equal 3, cmd.instance_variable_get(:@last_n)
    assert_equal "it", cmd.instance_variable_get(:@lang_filter)
  end

  def test_translate_accepts_dry_run
    cmd = PodgenCLI::TranslateCommand.new(["--dry-run", "test_pod"], {})
    assert_equal true, cmd.instance_variable_get(:@options)[:dry_run]
  end

  def test_stats_accepts_all
    cmd = PodgenCLI::StatsCommand.new(["--all"], {})
    assert_equal true, cmd.instance_variable_get(:@all)
  end

  def test_stats_today_sets_days_1
    cmd = PodgenCLI::StatsCommand.new(["--today", "test_pod"], {})
    assert_equal 1, cmd.instance_variable_get(:@days)
    assert_equal true, cmd.instance_variable_get(:@downloads)
  end

  def test_stats_week_sets_days_7
    cmd = PodgenCLI::StatsCommand.new(["--week", "test_pod"], {})
    assert_equal 7, cmd.instance_variable_get(:@days)
    assert_equal true, cmd.instance_variable_get(:@downloads)
  end

  def test_stats_month_sets_days_30
    cmd = PodgenCLI::StatsCommand.new(["--month", "test_pod"], {})
    assert_equal 30, cmd.instance_variable_get(:@days)
    assert_equal true, cmd.instance_variable_get(:@downloads)
  end

  def test_validate_accepts_all
    cmd = PodgenCLI::ValidateCommand.new(["--all"], {})
    assert_equal true, cmd.instance_variable_get(:@all)
  end

  def test_validate_accepts_allow_missing_dictionary
    cmd = PodgenCLI::ValidateCommand.new(["--allow-missing-dictionary", "test_pod"], {})
    assert_equal true, cmd.instance_variable_get(:@allow_missing_dictionary)
  end

  def test_rss_accepts_base_url
    cmd = PodgenCLI::RssCommand.new(["--base-url", "https://example.com", "test_pod"], {})
    assert_equal "https://example.com", cmd.instance_variable_get(:@options)[:base_url]
  end

  # ── Generate language pipeline flags ─────────────────────────────

  def test_generate_accepts_file_flag
    cmd = PodgenCLI::GenerateCommand.new(["--file", "/tmp/test.mp3", "test_pod"], {})
    assert_equal "/tmp/test.mp3", cmd.instance_variable_get(:@options)[:file]
  end

  def test_generate_accepts_url_flag
    cmd = PodgenCLI::GenerateCommand.new(["--url", "https://youtube.com/watch?v=abc", "test_pod"], {})
    assert_equal "https://youtube.com/watch?v=abc", cmd.instance_variable_get(:@options)[:url]
  end

  def test_generate_accepts_title_flag
    cmd = PodgenCLI::GenerateCommand.new(["--title", "My Episode", "test_pod"], {})
    assert_equal "My Episode", cmd.instance_variable_get(:@options)[:title]
  end

  def test_generate_accepts_image_flags
    cmd = PodgenCLI::GenerateCommand.new(
      ["--image", "/tmp/cover.jpg", "--base-image", "/tmp/base.jpg", "test_pod"], {}
    )
    assert_equal "/tmp/cover.jpg", cmd.instance_variable_get(:@options)[:image]
    assert_equal "/tmp/base.jpg", cmd.instance_variable_get(:@options)[:base_image]
  end

  def test_generate_accepts_lingq_flag
    cmd = PodgenCLI::GenerateCommand.new(["--lingq", "test_pod"], {})
    assert_equal true, cmd.instance_variable_get(:@options)[:lingq]
  end

  def test_generate_accepts_autotrim_flag
    cmd = PodgenCLI::GenerateCommand.new(["--autotrim", "test_pod"], {})
    assert_equal true, cmd.instance_variable_get(:@options)[:autotrim]
  end

  def test_generate_accepts_force_flag
    cmd = PodgenCLI::GenerateCommand.new(["--force", "test_pod"], {})
    assert_equal true, cmd.instance_variable_get(:@options)[:force]
  end

  def test_generate_accepts_snip
    cmd = PodgenCLI::GenerateCommand.new(["--snip", "1:20-2:30", "test_pod"], {})
    snip = cmd.instance_variable_get(:@options)[:snip]
    assert_instance_of SnipInterval, snip
    assert_equal 1, snip.intervals.length
    assert_in_delta 80.0, snip.intervals[0].from
    assert_in_delta 150.0, snip.intervals[0].to
  end

  def test_generate_accepts_multi_snip
    cmd = PodgenCLI::GenerateCommand.new(["--snip", "10-20,1:00+30", "test_pod"], {})
    snip = cmd.instance_variable_get(:@options)[:snip]
    assert_instance_of SnipInterval, snip
    assert_equal 2, snip.intervals.length
    assert_in_delta 10.0, snip.intervals[0].from
    assert_in_delta 20.0, snip.intervals[0].to
    assert_in_delta 60.0, snip.intervals[1].from
    assert_in_delta 90.0, snip.intervals[1].to
  end

  # ── Unknown command should fail ──────────────────────────────────

  def test_unknown_command_fails
    code, _, err = run_cli("frobnicate", "test_pod")
    assert_equal 2, code
    assert_includes err, "Unknown command: frobnicate"
  end

  def test_no_command_shows_help
    code, out, _ = run_cli
    assert_equal 2, code
    assert_includes out, "Usage:"
  end

  # ── P4-6: help generated from COMMANDS; list rejects leftovers ──

  def test_help_every_command_line_carries_its_commands_description
    code, out, = run_cli("--help")
    assert_equal 0, code

    lines = out.lines.map(&:rstrip)
    drifted = PodgenCLI::COMMANDS.filter_map do |name, (desc, *)|
      matching = lines.select { |l| l.start_with?("  #{name} ") || l == "  #{name}" }
      assert_equal 1, matching.size, "#{name} must appear on exactly one help line"
      name unless matching.first.end_with?(" #{desc}")
    end
    assert_empty drifted, "help lines lacking their COMMANDS description"
  end

  def test_list_with_leftover_arg_exits_two_with_leftover_error
    code, out, err = run_cli("list", "extra")
    assert_equal 2, code
    assert_equal "", out
    assert_equal "list: parse error: unexpected argument(s): extra\n", err
  end

  private

  def run_cli(*args)
    old_stdout, old_stderr = $stdout, $stderr
    $stdout = StringIO.new
    $stderr = StringIO.new
    code = PodgenCLI.run(args.flatten)
    [code, $stdout.string, $stderr.string]
  ensure
    $stdout = old_stdout
    $stderr = old_stderr
  end

  def build_language_podcast(dir)
    pod = File.join(dir, "podcasts", "lang_pod")
    out = File.join(dir, "output", "lang_pod", "episodes")
    FileUtils.mkdir_p([pod, out])

    File.write(File.join(pod, "guidelines.md"), <<~MD)
      ## Podcast
      - name: Lang Pod
      - type: language

      ## Audio
      - language: it
      - engine:
        - open
    MD
  end

  def build_test_podcast(dir)
    pod = File.join(dir, "podcasts", "test_pod")
    out = File.join(dir, "output", "test_pod", "episodes")
    FileUtils.mkdir_p([pod, out])

    File.write(File.join(pod, "guidelines.md"), <<~MD)
      ## Podcast
      - name: Test Pod

      ## Format
      - Short episodes

      ## Tone
      Casual.

      ## Topics
      - Testing
    MD

    File.write(File.join(pod, "queue.yml"), YAML.dump("topics" => ["testing"]))
  end
end
