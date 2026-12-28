# frozen_string_literal: true

require_relative "../test_helper"
require "cli/analytics_command"

class TestAnalyticsCommand < Minitest::Test
  def setup
    @original_worker_dir = PodgenCLI::AnalyticsCommand::WORKER_DIR
    @tmpdir = Dir.mktmpdir("podgen_analytics_test")
    # Point WORKER_DIR to temp dir
    PodgenCLI::AnalyticsCommand.send(:remove_const, :WORKER_DIR)
    PodgenCLI::AnalyticsCommand.const_set(:WORKER_DIR, @tmpdir)
    FileUtils.mkdir_p(File.join(@tmpdir, "src"))
  end

  def teardown
    FileUtils.rm_rf(@tmpdir)
    PodgenCLI::AnalyticsCommand.send(:remove_const, :WORKER_DIR)
    PodgenCLI::AnalyticsCommand.const_set(:WORKER_DIR, @original_worker_dir)
  end

  # --- write_worker_js ---

  def test_worker_js_handles_range_requests
    cmd = PodgenCLI::AnalyticsCommand.new([], {})
    cmd.send(:write_worker_js)

    js = File.read(File.join(@tmpdir, "src", "index.js"))
    assert_includes js, "range"
    assert_includes js, "206"
    assert_includes js, "content-range"
  end

  def test_worker_js_passes_range_to_r2_get
    cmd = PodgenCLI::AnalyticsCommand.new([], {})
    cmd.send(:write_worker_js)

    js = File.read(File.join(@tmpdir, "src", "index.js"))
    # Should pass range option to env.BUCKET.get()
    assert_includes js, "BUCKET.get(key,"
  end

  def test_worker_js_supports_accept_ranges_header
    cmd = PodgenCLI::AnalyticsCommand.new([], {})
    cmd.send(:write_worker_js)

    js = File.read(File.join(@tmpdir, "src", "index.js"))
    assert_includes js, "accept-ranges"
    assert_includes js, "bytes"
  end

  # P36-6: the feed's SRT transcript (and a VTT one) is served with its type.
  def test_worker_js_types_caption_files
    cmd = PodgenCLI::AnalyticsCommand.new([], {})
    cmd.send(:write_worker_js)

    js = File.read(File.join(@tmpdir, "src", "index.js"))
    assert_includes js, 'srt: "application/x-subrip'
    assert_includes js, 'vtt: "text/vtt'
  end

  # P37-1: a download is one GET of an existing object, whole or from byte 0;
  # HEAD, 404, a precondition miss and later ranges write no data point.
  def test_worker_counts_only_full_or_initial_get_of_found_object
    js = worker_js
    write_at = js.index("ANALYTICS.writeDataPoint")
    not_found_at = js.index("status: 404")
    assert write_at > not_found_at, "data point must be written after the R2 lookup"
    count_cond = js[/const counts = [^;]+;/]
    refute_nil count_cond, "a single `counts` condition gates the data point"
    assert_includes count_cond, 'request.method === "GET"'
    assert_includes count_cond, '"body" in object'
    assert_includes count_cond, "startsAtZero"
    assert_match %r{/\^bytes=\\s\*0-/}, js
  end

  # P37-1: a player's two-byte probe (bytes=0-1) precedes its real fetch from
  # byte 0; counting both would double one playback.
  def test_worker_does_not_count_the_two_byte_probe
    js = worker_js
    assert_match %r{const isProbe = [^;]*/\^bytes=\\s\*0-1\$/}, js
    assert_includes js[/const counts = [^;]+;/], "!isProbe"
  end

  # P37-1: site HTML gets the same short cache as feeds.
  def test_worker_html_cache_is_short
    js = worker_js
    assert_includes js, 'if (ext === "xml" || ext === "html")'
    short = js[/if \(ext === "xml" \|\| ext === "html"\) \{\s*headers\.set\("cache-control", "([^"]+)"\)/, 1]
    assert_equal "public, max-age=300", short
  end

  # P37-1: a conditional GET whose ETag matches answers 304 without a body.
  def test_worker_answers_304_to_matching_if_none_match
    js = worker_js
    assert_includes js, "onlyIf: request.headers"
    assert_includes js, 'if (!("body" in object))'
    assert_includes js, "status: strict ? 412 : 304"
    assert_includes js, 'headers.set("etag", object.httpEtag)'
  end

  def test_worker_js_serves_from_r2
    cmd = PodgenCLI::AnalyticsCommand.new([], {})
    cmd.send(:write_worker_js)

    js = File.read(File.join(@tmpdir, "src", "index.js"))
    assert_includes js, "env.BUCKET.get"
    assert_includes js, "audio/mpeg"
    assert_includes js, "ANALYTICS.writeDataPoint"
  end

  private

  def worker_js
    PodgenCLI::AnalyticsCommand.new([], {}).send(:write_worker_js)
    File.read(File.join(@tmpdir, "src", "index.js"))
  end
end
