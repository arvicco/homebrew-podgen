# frozen_string_literal: true

require_relative "../test_helper"
require "stringio"
require "cli"
require "cli/youtube_auth_command"

# P34-7: `podgen youtube-auth` renews the YouTube consent from a terminal
# while the stored token still refreshes. The uploader is a fake: no OAuth
# flow, browser or port is ever opened here.
class TestYoutubeAuthCommand < Minitest::Test
  class FakeUploader
    attr_reader :calls

    def initialize(&on_authorize)
      @calls = []
      @on_authorize = on_authorize
    end

    def authorize!(**kw)
      @calls << kw
      @on_authorize&.call
      :service
    end
  end

  def test_run_forces_a_fresh_consent_and_exits_zero
    uploader = FakeUploader.new
    code, out, err = run_command([], uploader)

    assert_equal 0, code
    assert_equal [{force: true}], uploader.calls
    assert_match(/YouTube consent renewed/, out)
    assert_equal "", err
  end

  def test_run_without_terminal_prints_the_refusal_and_exits_one
    uploader = FakeUploader.new { raise YouTubeUploader::NotInteractive, "a YouTube consent renewal needs a terminal" }
    code, out, err = run_command([], uploader)

    assert_equal 1, code
    assert_equal "", out
    assert_equal "youtube-auth: a YouTube consent renewal needs a terminal\n", err
  end

  def test_run_unexpected_error_names_only_its_class
    uploader = FakeUploader.new { raise Signet::AuthorizationError, "secret-bearing body" }
    code, _, err = run_command([], uploader)

    assert_equal 1, code
    assert_equal "youtube-auth: Signet::AuthorizationError\n", err
  end

  def test_new_rejects_leftover_arguments
    assert_raises(OptionParser::ParseError) { PodgenCLI::YoutubeAuthCommand.new(%w[pod], {}) }
  end

  def test_dispatcher_refuses_it_inside_an_agent_session
    previous = ENV.to_h.slice("CLAUDECODE", "PODGEN_OWNER")
    ENV["CLAUDECODE"] = "1"
    ENV.delete("PODGEN_OWNER")
    built = false
    code, _, err = capture { PodgenCLI.stub(:const_get, ->(*) { built = true }) { PodgenCLI.run(%w[youtube-auth]) } }

    assert_equal 2, code
    assert_match(/'youtube-auth' is an owner action; refusing inside an agent session/, err)
    refute built, "a refused command is never built"
  ensure
    %w[CLAUDECODE PODGEN_OWNER].each { previous.key?(it) ? ENV[it] = previous[it] : ENV.delete(it) }
  end

  private

  def run_command(argv, uploader)
    capture { PodgenCLI::YoutubeAuthCommand.new(argv, {}, uploader: uploader).run }
  end

  def capture
    old_stdout, old_stderr = $stdout, $stderr
    $stdout = StringIO.new
    $stderr = StringIO.new
    code = yield
    [code, $stdout.string, $stderr.string]
  ensure
    $stdout = old_stdout
    $stderr = old_stderr
  end
end
