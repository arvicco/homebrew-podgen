# frozen_string_literal: true

require_relative "../test_helper"
require "open3"
require "rbconfig"

# P35-4: the gate's browser-tier probe (Rakefile, test:browser_if_available)
# names a BROWSER_PATH that points at nothing instead of "no Chrome found".
class TestRakefileBrowserTier < Minitest::Test
  ROOT = File.expand_path("../..", __dir__)
  PROBE = 'require "rake"; load "Rakefile"; Rake::Task["test:browser_if_available"].invoke'

  def run_probe(require_browser:)
    Dir.mktmpdir("browser_tier") do |dir|
      env = {"BROWSER_PATH" => File.join(dir, "gone", "chrome"),
             "PODGEN_REQUIRE_BROWSER" => (require_browser ? "1" : nil)}
      _out, err, status = Open3.capture3(env, RbConfig.ruby, "-rbundler/setup", "-e", PROBE, chdir: ROOT)
      [err, status, env["BROWSER_PATH"]]
    end
  end

  def test_browser_if_available_stale_browser_path_skip_names_it
    err, status, path = run_probe(require_browser: false)

    assert status.success?, err
    assert_includes err, "BROWSER_PATH=#{path} is not an executable"
  end

  def test_browser_if_available_stale_browser_path_required_fails_naming_it
    err, status, path = run_probe(require_browser: true)

    refute status.success?
    assert_includes err, "BROWSER_PATH=#{path} is not an executable"
  end
end
