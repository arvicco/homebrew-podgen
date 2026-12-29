# frozen_string_literal: true

require_relative "../test_helper"
require_relative "../support/fakes"
require "youtube_uploader"
require "socket"
require "stringio"
require "tmpdir"
require "fileutils"

class TestYouTubeUploader < Minitest::Test
  def setup
    @uploader = YouTubeUploader.new
  end

  # --- authorize! ---

  def test_authorize_raises_without_client_id
    ENV.delete("YOUTUBE_CLIENT_ID")
    ENV.delete("YOUTUBE_CLIENT_SECRET")

    assert_raises(RuntimeError, /YOUTUBE_CLIENT_ID/) { @uploader.authorize! }
  end

  def test_authorize_raises_with_empty_client_id
    original_id = ENV["YOUTUBE_CLIENT_ID"]
    original_secret = ENV["YOUTUBE_CLIENT_SECRET"]
    ENV["YOUTUBE_CLIENT_ID"] = ""
    ENV["YOUTUBE_CLIENT_SECRET"] = "test"

    assert_raises(RuntimeError, /YOUTUBE_CLIENT_ID/) { @uploader.authorize! }
  ensure
    ENV["YOUTUBE_CLIENT_ID"] = original_id
    ENV["YOUTUBE_CLIENT_SECRET"] = original_secret
  end

  def test_authorize_deletes_expired_token_and_reprompts
    original_id = ENV["YOUTUBE_CLIENT_ID"]
    original_secret = ENV["YOUTUBE_CLIENT_SECRET"]
    ENV["YOUTUBE_CLIENT_ID"] = "test-id"
    ENV["YOUTUBE_CLIENT_SECRET"] = "test-secret"

    expired_cred = Object.new
    expired_cred.define_singleton_method(:expired?) { true }
    expired_cred.define_singleton_method(:refresh!) { raise Signet::AuthorizationError.new("expired") }

    mock_token_store = Minitest::Mock.new
    mock_token_store.expect(:delete, nil, ["default"])

    mock_authorizer = Minitest::Mock.new
    mock_authorizer.expect(:get_credentials, expired_cred, ["default"])

    # P1-16: consent is a collaborator; here it yields no code. A temp token
    # file: a rejected grant clears the consent record beside it.
    dir = Dir.mktmpdir("podgen_yt_token")
    uploader = YouTubeUploader.new(consent: ->(_authorizer) { [nil, "http://127.0.0.1:1"] },
      token_file: File.join(dir, "youtube_token.json"))
    Google::Auth::UserAuthorizer.stub(:new, mock_authorizer) do
      Google::Auth::Stores::FileTokenStore.stub(:new, mock_token_store) do
        err = assert_raises(RuntimeError) { uploader.authorize! }
        assert_match(/No authorization code/, err.message)
      end
    end
    mock_token_store.verify
    mock_authorizer.verify
  ensure
    ENV["YOUTUBE_CLIENT_ID"] = original_id
    ENV["YOUTUBE_CLIENT_SECRET"] = original_secret
    FileUtils.rm_rf(dir) if dir
  end

  # --- Q-79: a transient refresh failure must not wipe the refresh token ---

  def test_authorize_refresh_socket_error_keeps_token_and_propagates
    store, _logs = refresh_failing_with(SocketError.new("getaddrinfo: nodename nor servname provided")) do |run|
      assert_raises(SocketError) { run.call }
    end

    assert_empty store.deleted, "a DNS blip must leave the stored refresh token intact"
  end

  # googleauth retries a transport error five times, then re-raises it as
  # Google::Auth::AuthorizationError (a Signet::AuthorizationError) with the
  # transport error as its cause — the shape a real outage arrives in.
  def test_authorize_refresh_retries_exhausted_transport_error_keeps_token_and_propagates
    wrapped = googleauth_wrapped(Faraday::ConnectionFailed.new("Failed to open TCP connection"), "Unexpected error: #<Faraday::ConnectionFailed>")
    store, _logs = refresh_failing_with(wrapped) do |run|
      error = assert_raises(Google::Auth::AuthorizationError) { run.call }
      assert_kind_of Faraday::ConnectionFailed, error.cause
    end

    assert_empty store.deleted, "an exhausted retry on a transport error is not a revoked grant"
  end

  def test_authorize_refresh_remote_server_error_keeps_token_and_propagates
    wrapped = googleauth_wrapped(Signet::RemoteServerError.new("Remote server error."), "Unexpected error: #<Signet::RemoteServerError>")
    store, _logs = refresh_failing_with(wrapped) do |run|
      assert_raises(Google::Auth::AuthorizationError) { run.call }
    end

    assert_empty store.deleted, "a Google 5xx must leave the stored refresh token intact"
  end

  def test_authorize_refresh_rejected_grant_deletes_token_and_logs_without_reauthorizing_claim
    message = "Authorization failed.  Server message: invalid_grant"
    wrapped = googleauth_wrapped(Signet::AuthorizationError.new(message), message)
    store, logs = refresh_failing_with(wrapped, interactive: false) do |run|
      assert_raises(YouTubeUploader::NotInteractive) { run.call }
    end

    assert_equal ["default"], store.deleted, "invalid_grant / revoked: the token is dead, clear it"
    refute(logs.any? { |l| l.include?("re-authorizing") }, "no re-authorization happens without a terminal")
    assert(logs.any? { |l| l.include?("rejected") }, "says why the token was cleared")
  end

  # Q-102 (P11-2): the rejection reason is logged, redacted — the error
  # class and the first 80 characters, never token text or query strings.
  def test_authorize_refresh_rejected_grant_logs_redacted_reason
    message = "Authorization failed.  Server message:\n{\n  \"error\": \"invalid_grant\",\n  " \
      "\"error_description\": \"Token has been expired or revoked.\"\n}"
    wrapped = googleauth_wrapped(Signet::AuthorizationError.new(message), message)
    _store, logs = refresh_failing_with(wrapped, interactive: false) do |run|
      assert_raises(YouTubeUploader::NotInteractive) { run.call }
    end

    line = logs.find { |l| l.include?("rejected") }
    assert_includes line, "invalid_grant"
    assert_includes line, "Google::Auth::AuthorizationError"
  end

  def test_authorize_refresh_rejected_grant_reason_carries_no_token_or_query_string
    message = "invalid_grant ya29.A0AfB_byFAKEFAKEFAKE 1//0gFAKEREFRESH https://oauth2.example.com/t?refresh_token=abc"
    wrapped = googleauth_wrapped(Signet::AuthorizationError.new(message), message)
    _store, logs = refresh_failing_with(wrapped, interactive: false) do |run|
      assert_raises(YouTubeUploader::NotInteractive) { run.call }
    end

    line = logs.find { |l| l.include?("rejected") }
    assert_includes line, "invalid_grant"
    %w[ya29 1//0g refresh_token= FAKE].each { |secret| refute_includes line, secret }
  end

  # --- consent age (Q-102, P11-2) ---

  # Pins googleauth 1.16 as read: UserAuthorizer#get_credentials wires
  # on_refresh to store_credentials, so EVERY refresh rewrites the token
  # file — its mtime is the last refresh, not the consent. Hence the
  # consent sidecar.
  def test_googleauth_refresh_rewrites_the_token_file
    dir = Dir.mktmpdir("podgen_yt_token")
    token_file = File.join(dir, "youtube_token.json")
    store = Google::Auth::Stores::FileTokenStore.new(file: token_file)
    client = Google::Auth::ClientId.new("test-id", "test-secret")
    authorizer = Google::Auth::UserAuthorizer.new(client, YouTubeUploader::SCOPE, store)
    store.store("default", JSON.generate(client_id: "test-id", access_token: "old", refresh_token: "r",
      scope: [YouTubeUploader::SCOPE], expiration_time_millis: 0))
    week_ago = Time.now - (8 * 86_400)
    File.utime(week_ago, week_ago, token_file)

    credentials = authorizer.get_credentials("default")
    credentials.define_singleton_method(:fetch_access_token) { |*| {"access_token" => "new", "expires_in" => 3600} }
    credentials.refresh!

    assert_in_delta Time.now, File.mtime(token_file), 60, "a refresh rewrites the token file"
  ensure
    FileUtils.rm_rf(dir) if dir
  end

  def test_authorize_fresh_consent_records_the_consent_time
    dir = Dir.mktmpdir("podgen_yt_token")
    token_file = File.join(dir, "youtube_token.json")
    authorizer = Object.new
    authorizer.define_singleton_method(:get_credentials) { |_| nil }
    authorizer.define_singleton_method(:get_and_store_credentials_from_code) { |**| :creds }
    uploader = YouTubeUploader.new(consent: ->(_a) { ["code", "http://127.0.0.1:1"] }, token_file: token_file)

    with_youtube_env do
      Google::Auth::UserAuthorizer.stub(:new, authorizer) do
        Google::Auth::Stores::FileTokenStore.stub(:new, Object.new) { uploader.authorize! }
      end
    end

    assert_in_delta Time.now, YouTubeConsent.time(token_file), 60
  ensure
    FileUtils.rm_rf(dir) if dir
  end

  # P34-7: a renewal while the stored token still refreshes. Without force
  # the valid token is used as is and the consent page never opens.
  # The real token store throughout: the old grant is replaced only by the
  # exchange's own write, never deleted ahead of it.
  def test_authorize_force_consent_with_valid_token_runs_consent_and_records_time
    consented = 0
    consent = ->(_a) {
      consented += 1
      ["code", "http://127.0.0.1:1"]
    }
    exchanged = []
    exchange = lambda do |store, **kw|
      exchanged << kw
      store.store("default", NEW_GRANT)
      :fresh
    end

    forced_renewal(consent: consent, exchange: exchange) do |run, token_file|
      run.call

      assert_equal 1, consented, "the consent runs although the token is valid"
      assert_equal "code", exchanged.first[:code]
      assert_equal NEW_GRANT, YouTubeUploader::PrivateFileTokenStore.new(file: token_file).load("default"),
        "the new grant replaces the old one"
      assert_in_delta Time.now, YouTubeConsent.time(token_file), 60, "the consent time is rewritten"
    end
  end

  # P34-7: a renewal that does not complete leaves the still-valid grant and
  # its consent record exactly as they were.
  def test_authorize_force_consent_abandoned_without_a_code_keeps_token_and_record
    forced_renewal(consent: ->(_a) { [nil, "http://127.0.0.1:1"] }) do |run, token_file|
      before = renewal_files(token_file)
      assert_raises(RuntimeError) { run.call }
      assert_equal before, renewal_files(token_file)
    end
  end

  def test_authorize_force_consent_interrupted_keeps_token_and_record
    forced_renewal(consent: ->(_a) { raise Interrupt }) do |run, token_file|
      before = renewal_files(token_file)
      assert_raises(Interrupt) { run.call }
      assert_equal before, renewal_files(token_file)
    end
  end

  def test_authorize_force_consent_failed_exchange_keeps_token_and_record
    exchange = ->(_store, **) { raise Signet::AuthorizationError, "invalid_grant" }
    forced_renewal(consent: ->(_a) { ["code", "http://127.0.0.1:1"] }, exchange: exchange) do |run, token_file|
      before = renewal_files(token_file)
      assert_raises(Signet::AuthorizationError) { run.call }
      assert_equal before, renewal_files(token_file)
    end
  end

  def test_authorize_force_consent_without_terminal_refuses_and_keeps_the_token
    dir = Dir.mktmpdir("podgen_yt_token")
    token_file = File.join(dir, "youtube_token.json")
    File.write(token_file, "{}\n")
    at = Time.now - (6 * 86_400)
    YouTubeConsent.record!(token_file, at)
    valid = Object.new
    valid.define_singleton_method(:expired?) { false }
    authorizer = Object.new
    authorizer.define_singleton_method(:get_credentials) { |_| valid }
    store = Object.new
    store.define_singleton_method(:delete) { |_| flunk "a refused renewal must keep the token" }
    consent = Object.new
    consent.define_singleton_method(:interactive?) { false }
    consent.define_singleton_method(:call) { |_| flunk "consent must not run without a terminal" }
    uploader = YouTubeUploader.new(consent: consent, token_file: token_file)

    with_youtube_env do
      Google::Auth::UserAuthorizer.stub(:new, authorizer) do
        Google::Auth::Stores::FileTokenStore.stub(:new, store) do
          assert_raises(YouTubeUploader::NotInteractive) { uploader.authorize!(force: true) }
        end
      end
    end

    assert_equal at.to_i, YouTubeConsent.time(token_file).to_i, "the consent record is untouched"
  ensure
    FileUtils.rm_rf(dir) if dir
  end

  def test_authorize_rejected_grant_clears_the_consent_time
    _store, _logs = refresh_failing_with(Signet::AuthorizationError.new("invalid_grant"), interactive: false,
      consent_at: Time.now - 86_400) do |run, token_file|
      assert_raises(YouTubeUploader::NotInteractive) { run.call }
      assert_nil YouTubeConsent.time(token_file)
    end
  end

  def test_authorize_stored_token_without_consent_record_seeds_it_from_the_token_mtime
    dir = Dir.mktmpdir("podgen_yt_token")
    token_file = File.join(dir, "youtube_token.json")
    File.write(token_file, "{}\n")
    seen = Time.now - (3 * 86_400)
    File.utime(seen, seen, token_file)
    fresh = Object.new
    fresh.define_singleton_method(:expired?) { false }
    authorizer = Object.new
    authorizer.define_singleton_method(:get_credentials) { |_| fresh }
    logger = LineLogger.new
    uploader = YouTubeUploader.new(logger: logger, consent: ->(_a) { flunk "no consent needed" }, token_file: token_file)

    with_youtube_env do
      Google::Auth::UserAuthorizer.stub(:new, authorizer) do
        Google::Auth::Stores::FileTokenStore.stub(:new, Object.new) { uploader.authorize! }
      end
    end

    assert_in_delta seen, YouTubeConsent.time(token_file), 1
    assert_includes logger.lines,
      "[YouTubeUploader] YouTube consent date seeded from the token file time; the real consent may be older"
  ensure
    FileUtils.rm_rf(dir) if dir
  end

  # The token file holds a refresh token: every store write (the consent
  # exchange and each refresh) leaves it readable by its owner only.
  def test_stored_token_file_is_mode_0600
    dir = Dir.mktmpdir("podgen_yt_token")
    token_file = File.join(dir, "youtube_token.json")
    token = JSON.generate(client_id: "test-id", access_token: "a", refresh_token: "r")
    store = nil
    authorizer = Object.new
    authorizer.define_singleton_method(:get_credentials) { |_| nil }
    authorizer.define_singleton_method(:get_and_store_credentials_from_code) do |**|
      store.store("default", token)
      :creds
    end
    build = lambda do |_client, _scope, token_store|
      store = token_store
      authorizer
    end
    uploader = YouTubeUploader.new(consent: ->(_a) { ["code", "http://127.0.0.1:1"] }, token_file: token_file)

    with_youtube_env do
      Google::Auth::UserAuthorizer.stub(:new, build) { uploader.authorize! }
    end
    assert_equal 0o600, File.stat(token_file).mode & 0o777, "the consent exchange writes a private file"

    File.chmod(0o644, token_file)
    store.store("default", token)
    assert_equal 0o600, File.stat(token_file).mode & 0o777, "a refresh rewrite leaves the file private"
  ensure
    FileUtils.rm_rf(dir) if dir
  end

  # The first read creates the file: it is private from that moment, and a
  # file left readable by an earlier version is closed when the store opens.
  def test_token_file_is_private_from_its_first_read
    dir = Dir.mktmpdir("podgen_yt_token")
    token_file = File.join(dir, "youtube_token.json")

    YouTubeUploader::PrivateFileTokenStore.new(file: token_file).load("default")
    assert_equal 0o600, File.stat(token_file).mode & 0o777, "created by the first read"

    File.chmod(0o644, token_file)
    YouTubeUploader::PrivateFileTokenStore.new(file: token_file)
    assert_equal 0o600, File.stat(token_file).mode & 0o777, "an existing readable file is closed on open"
  ensure
    FileUtils.rm_rf(dir) if dir
  end

  def test_consent_token_file_is_the_uploaders
    assert_equal YouTubeUploader::TOKEN_FILE, YouTubeConsent::TOKEN_FILE
  end

  def test_authorize_refresh_rejected_grant_interactive_logs_reauthorizing
    _store, logs = refresh_failing_with(Signet::AuthorizationError.new("expired"), interactive: true) do |run|
      err = assert_raises(RuntimeError) { run.call }
      assert_match(/No authorization code/, err.message)
    end

    assert(logs.any? { |l| l.include?("re-authorizing") })
  end

  # --- P1-16: loopback consent replaces the discontinued OOB flow ---

  def test_authorize_exchanges_the_code_against_the_loopback_redirect
    original_id = ENV["YOUTUBE_CLIENT_ID"]
    original_secret = ENV["YOUTUBE_CLIENT_SECRET"]
    ENV["YOUTUBE_CLIENT_ID"] = "test-id"
    ENV["YOUTUBE_CLIENT_SECRET"] = "test-secret"

    exchanged = nil
    mock_authorizer = Object.new
    mock_authorizer.define_singleton_method(:get_credentials) { |_| nil }
    mock_authorizer.define_singleton_method(:get_and_store_credentials_from_code) do |**kw|
      exchanged = kw
      :creds
    end
    consent = ->(_authorizer) { ["code-abc", "http://127.0.0.1:4242"] }

    # A temp token file: a fresh consent records its time beside it.
    dir = Dir.mktmpdir("podgen_yt_token")
    uploader = YouTubeUploader.new(consent: consent, token_file: File.join(dir, "youtube_token.json"))
    Google::Auth::UserAuthorizer.stub(:new, mock_authorizer) do
      Google::Auth::Stores::FileTokenStore.stub(:new, Object.new) do
        uploader.authorize!
      end
    end

    assert_equal "code-abc", exchanged[:code]
    assert_equal "http://127.0.0.1:4242", exchanged[:base_url], "code must be exchanged against the SAME redirect it was issued for"
    assert_equal "default", exchanged[:user_id]
    refute defined?(YouTubeUploader::OOB_URI), "OOB flow is gone"
  ensure
    ENV["YOUTUBE_CLIENT_ID"] = original_id
    ENV["YOUTUBE_CLIENT_SECRET"] = original_secret
    FileUtils.rm_rf(dir) if dir
  end

  # --- Q-77 / I-9: no browser, no port, no wait without a terminal ---

  def test_loopback_consent_refuses_without_a_terminal_before_opening_a_port
    out = StringIO.new
    authorizer = Object.new
    authorizer.define_singleton_method(:get_authorization_url) { |base_url:| flunk "URL must not be built" }
    consent = YouTubeUploader::LoopbackConsent.new(io: out, open_browser: false, interactive: false)

    assert_raises(YouTubeUploader::NotInteractive) { consent.call(authorizer) }

    assert_nil consent.port, "no listener may be opened"
    assert_empty out.string, "nothing printed to a log nobody reads"
  end

  def test_loopback_consent_interactive_probe_needs_stdin_and_stderr_ttys
    consent = YouTubeUploader::LoopbackConsent.new(io: StringIO.new, open_browser: false)

    $stdin.stub(:tty?, false) do
      $stderr.stub(:tty?, true) { refute consent.interactive?, "launchd: no stdin tty" }
    end
    $stdin.stub(:tty?, true) do
      $stderr.stub(:tty?, false) { refute consent.interactive?, "stderr redirected to a log" }
      $stderr.stub(:tty?, true) { assert consent.interactive?, "a terminal session" }
    end
  end

  def test_authorize_raises_not_interactive_before_consent_when_no_terminal
    original_id = ENV["YOUTUBE_CLIENT_ID"]
    original_secret = ENV["YOUTUBE_CLIENT_SECRET"]
    ENV["YOUTUBE_CLIENT_ID"] = "test-id"
    ENV["YOUTUBE_CLIENT_SECRET"] = "test-secret"

    mock_authorizer = Minitest::Mock.new
    mock_authorizer.expect(:get_credentials, nil, ["default"])

    consent = Object.new
    consent.define_singleton_method(:interactive?) { false }
    consent.define_singleton_method(:call) { |_authorizer| flunk "consent must not run without a terminal" }
    token_file = File.join(Dir.mktmpdir("podgen_yt_token"), "youtube_token.json")
    File.write(token_file, "{}\n")
    uploader = YouTubeUploader.new(consent: consent, token_file: token_file)

    error = nil
    Google::Auth::UserAuthorizer.stub(:new, mock_authorizer) do
      Google::Auth::Stores::FileTokenStore.stub(:new, Object.new) do
        error = assert_raises(YouTubeUploader::NotInteractive) { uploader.authorize! }
      end
    end
    mock_authorizer.verify

    assert_includes error.message, "#{token_file}: 3 bytes, modified", "names the token file and its state"
    assert_match(/from a terminal/, error.message, "tells the owner where to authorize")
  ensure
    ENV["YOUTUBE_CLIENT_ID"] = original_id
    ENV["YOUTUBE_CLIENT_SECRET"] = original_secret
    FileUtils.rm_rf(File.dirname(token_file)) if token_file
  end

  def test_not_interactive_message_survives_an_unreadable_token_file
    original_id = ENV["YOUTUBE_CLIENT_ID"]
    original_secret = ENV["YOUTUBE_CLIENT_SECRET"]
    ENV["YOUTUBE_CLIENT_ID"] = "test-id"
    ENV["YOUTUBE_CLIENT_SECRET"] = "test-secret"

    mock_authorizer = Minitest::Mock.new
    mock_authorizer.expect(:get_credentials, nil, ["default"])
    consent = Object.new
    consent.define_singleton_method(:interactive?) { false }
    dir = Dir.mktmpdir("podgen_yt_token")
    token_file = File.join(dir, "gone", "youtube_token.json") # parent created by authorize!, file never written
    uploader = YouTubeUploader.new(consent: consent, token_file: token_file)

    error = nil
    Google::Auth::UserAuthorizer.stub(:new, mock_authorizer) do
      Google::Auth::Stores::FileTokenStore.stub(:new, Object.new) do
        error = assert_raises(YouTubeUploader::NotInteractive) { uploader.authorize! }
      end
    end

    assert_includes error.message, "#{token_file}: missing or unreadable"
  ensure
    ENV["YOUTUBE_CLIENT_ID"] = original_id
    ENV["YOUTUBE_CLIENT_SECRET"] = original_secret
    FileUtils.rm_rf(dir) if dir
  end

  def test_loopback_consent_serves_the_callback_and_returns_code_and_redirect
    out = StringIO.new
    authorizer = Object.new
    authorizer.define_singleton_method(:get_authorization_url) { |base_url:| "https://accounts.example/auth?redirect_uri=#{base_url}" }
    consent = YouTubeUploader::LoopbackConsent.new(io: out, open_browser: false, interactive: true)

    result = nil
    t = Thread.new { result = consent.call(authorizer) }
    sleep 0.05 until consent.port # listener is up
    sock = TCPSocket.new("127.0.0.1", consent.port)
    sock.write("GET /?state=x&code=4%2Fthe-code HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
    response = sock.read
    sock.close
    t.join(5)

    code, redirect = result
    assert_equal "4/the-code", code, "code is URL-decoded"
    assert_equal "http://127.0.0.1:#{consent.port}", redirect
    assert response.start_with?("HTTP/1.1 200"), "callback must answer 200"
    assert_includes response, "authorized"
    assert_includes out.string, "https://accounts.example/auth?redirect_uri=http://127.0.0.1:#{consent.port}"
  end

  def test_loopback_consent_skips_an_idle_preconnect_socket_and_takes_the_real_callback
    out = StringIO.new
    authorizer = Object.new
    authorizer.define_singleton_method(:get_authorization_url) { |base_url:| "https://x/#{base_url}" }
    consent = YouTubeUploader::LoopbackConsent.new(io: out, open_browser: false, interactive: true, idle_timeout: 0.2)

    result = nil
    t = Thread.new { result = consent.call(authorizer) }
    sleep 0.05 until consent.port
    idle = TCPSocket.new("127.0.0.1", consent.port) # browser pre-connect: opens, sends nothing
    sleep 0.3
    real = TCPSocket.new("127.0.0.1", consent.port)
    real.write("GET /?code=real-code HTTP/1.1\r\n\r\n")
    real.read
    real.close
    idle.close
    t.join(5)

    assert_equal "real-code", result.first
  end

  def test_loopback_consent_gives_up_after_the_overall_wait
    authorizer = Object.new
    authorizer.define_singleton_method(:get_authorization_url) { |base_url:| "https://x/#{base_url}" }
    consent = YouTubeUploader::LoopbackConsent.new(io: StringIO.new, open_browser: false, interactive: true, wait: 0.2)

    code, redirect = consent.call(authorizer)

    assert_nil code
    assert_match(/\Ahttp:\/\/127\.0\.0\.1:\d+\z/, redirect)
  end

  def test_loopback_consent_returns_nil_code_when_callback_has_no_code
    authorizer = Object.new
    authorizer.define_singleton_method(:get_authorization_url) { |base_url:| "https://x/#{base_url}" }
    consent = YouTubeUploader::LoopbackConsent.new(io: StringIO.new, open_browser: false, interactive: true)

    result = nil
    t = Thread.new { result = consent.call(authorizer) }
    sleep 0.05 until consent.port
    sock = TCPSocket.new("127.0.0.1", consent.port)
    sock.write("GET /?error=access_denied HTTP/1.1\r\n\r\n")
    sock.read
    sock.close
    t.join(5)

    assert_nil result.first
  end

  # --- upload_video ---

  def test_upload_video_without_service_triggers_authorize
    original_id = ENV.delete("YOUTUBE_CLIENT_ID")
    original_secret = ENV.delete("YOUTUBE_CLIENT_SECRET")

    uploader = YouTubeUploader.new
    # ensure_authorized! calls authorize! which fails without env vars
    assert_raises(RuntimeError, /YOUTUBE_CLIENT_ID/) { uploader.upload_video("/tmp/test.mp4", title: "Test") }
  ensure
    ENV["YOUTUBE_CLIENT_ID"] = original_id if original_id
    ENV["YOUTUBE_CLIENT_SECRET"] = original_secret if original_secret
  end

  # --- upload_video metadata limits (P37-5) ---

  # Captures the snippet insert_video is called with.
  def snippet_sent(title:, description:)
    sent = nil
    service = Object.new
    service.define_singleton_method(:insert_video) do |_part, metadata, **|
      sent = metadata.snippet
      Struct.new(:id).new("vid_1")
    end
    @uploader.instance_variable_set(:@service, service)
    capture_io { @uploader.upload_video("/tmp/x.mp4", title: title, description: description) }
    sent
  end

  def test_upload_video_clips_title_to_100_chars_without_angle_brackets
    snippet = snippet_sent(title: "<Breaking> " + ("č" * 120), description: "")

    assert_equal "Breaking " + ("č" * 91), snippet.title
    assert_equal 100, snippet.title.length
  end

  def test_upload_video_clips_description_to_5000_bytes_on_a_char_boundary
    snippet = snippet_sent(title: "T", description: "a" + ("č" * 3000))

    assert_operator snippet.description.bytesize, :<=, 5000
    assert snippet.description.valid_encoding?
    assert_equal "a" + ("č" * 2499), snippet.description
  end

  # The API rejects < and > in snippet.description too; they are removed
  # before the byte clip, so the clip keeps the full 5000 bytes of text.
  def test_upload_video_strips_angle_brackets_from_description_before_clipping
    snippet = snippet_sent(title: "T", description: "<b>" + ("a" * 5000) + "</b>")

    refute_match(/[<>]/, snippet.description)
    assert_equal "b" + ("a" * 4999), snippet.description
  end

  def test_upload_video_leaves_metadata_within_limits_unchanged
    snippet = snippet_sent(title: "A title — with dash", description: "Line one.\n\nLine two.")

    assert_equal "A title — with dash", snippet.title
    assert_equal "Line one.\n\nLine two.", snippet.description
  end

  # --- delete_video ---

  def test_delete_video_handles_404_gracefully
    mock_service = Minitest::Mock.new
    error = Google::Apis::ClientError.new("Not Found", status_code: 404)
    mock_service.expect(:delete_video, nil) { raise error }

    @uploader.instance_variable_set(:@service, mock_service)

    result = @uploader.delete_video("nonexistent")
    assert_equal :not_found, result, "404: already gone, distinct from a refused delete"
    mock_service.verify
  end

  def test_delete_video_handles_403_gracefully
    mock_service = Minitest::Mock.new
    error = Google::Apis::ClientError.new("Forbidden", status_code: 403)
    mock_service.expect(:delete_video, nil) { raise error }

    @uploader.instance_variable_set(:@service, mock_service)

    result = @uploader.delete_video("forbidden")
    refute result, "Should return false for 403"
    mock_service.verify
  end

  def test_delete_video_reraises_other_errors
    mock_service = Minitest::Mock.new
    error = Google::Apis::ClientError.new("Bad Request", status_code: 400)
    mock_service.expect(:delete_video, nil) { raise error }

    @uploader.instance_variable_set(:@service, mock_service)

    assert_raises(Google::Apis::ClientError) { @uploader.delete_video("bad") }
    mock_service.verify
  end

  # --- verify_playlist! ---

  def test_verify_playlist_succeeds_when_playlist_exists
    mock_service = Minitest::Mock.new
    snippet = Struct.new(:title).new("My Playlist")
    item = Struct.new(:id, :snippet).new("PLtest123", snippet)
    response = Struct.new(:items).new([item])
    mock_service.expect(:list_playlists, response, ["snippet"], id: "PLtest123", max_results: 1)

    @uploader.instance_variable_set(:@service, mock_service)
    @uploader.verify_playlist!("PLtest123") # should not raise
    mock_service.verify
  end

  def test_verify_playlist_raises_when_playlist_not_found
    mock_service = Minitest::Mock.new
    response = Struct.new(:items).new([])
    mock_service.expect(:list_playlists, response, ["snippet"], id: "PLbadid", max_results: 1)

    @uploader.instance_variable_set(:@service, mock_service)

    error = assert_raises(RuntimeError) { @uploader.verify_playlist!("PLbadid") }
    assert_includes error.message, "PLbadid"
    assert_includes error.message, "not found"
    mock_service.verify
  end

  def test_verify_playlist_raises_when_items_nil
    mock_service = Minitest::Mock.new
    response = Struct.new(:items).new(nil)
    mock_service.expect(:list_playlists, response, ["snippet"], id: "PLnone", max_results: 1)

    @uploader.instance_variable_set(:@service, mock_service)

    assert_raises(RuntimeError) { @uploader.verify_playlist!("PLnone") }
    mock_service.verify
  end

  # --- constants ---

  def test_token_dir_is_under_home
    assert YouTubeUploader::TOKEN_DIR.start_with?(Dir.home)
  end

  def test_scope_is_youtube
    assert_includes YouTubeUploader::SCOPE.to_s, "youtube"
  end

  private

  class RecordingTokenStore
    attr_reader :deleted

    def initialize = @deleted = []
    def delete(id) = @deleted << id
  end

  OLD_GRANT = JSON.generate(client_id: "test-id", access_token: "a0", refresh_token: "r-old")
  NEW_GRANT = JSON.generate(client_id: "test-id", access_token: "a1", refresh_token: "r-new")

  # authorize!(force: true) over a real PrivateFileTokenStore holding
  # OLD_GRANT and a consent record six days old; the stored credentials are
  # valid. exchange stands in for the code exchange (it gets the store).
  # Yields [runner, token_file].
  def forced_renewal(consent:, exchange: ->(_store, **) { :fresh })
    dir = Dir.mktmpdir("podgen_yt_token")
    token_file = File.join(dir, "youtube_token.json")
    YouTubeUploader::PrivateFileTokenStore.new(file: token_file).store("default", OLD_GRANT)
    YouTubeConsent.record!(token_file, Time.now - (6 * 86_400))
    valid = Object.new
    valid.define_singleton_method(:expired?) { false }
    store = nil
    authorizer = Object.new
    authorizer.define_singleton_method(:get_credentials) { |_| valid }
    authorizer.define_singleton_method(:get_and_store_credentials_from_code) { |**kw| exchange.call(store, **kw) }
    build = lambda do |_client, _scope, token_store|
      store = token_store
      authorizer
    end
    uploader = YouTubeUploader.new(consent: consent, token_file: token_file)

    with_youtube_env do
      Google::Auth::UserAuthorizer.stub(:new, build) do
        yield(-> { uploader.authorize!(force: true) }, token_file)
      end
    end
  ensure
    FileUtils.rm_rf(dir) if dir
  end

  # The bytes of the token file and of its consent record (nil when gone).
  def renewal_files(token_file)
    [token_file, YouTubeConsent.path(token_file)].map { |f| File.exist?(f) ? File.binread(f) : nil }
  end

  def with_youtube_env
    original_id = ENV["YOUTUBE_CLIENT_ID"]
    original_secret = ENV["YOUTUBE_CLIENT_SECRET"]
    ENV["YOUTUBE_CLIENT_ID"] = "test-id"
    ENV["YOUTUBE_CLIENT_SECRET"] = "test-secret"
    yield
  ensure
    ENV["YOUTUBE_CLIENT_ID"] = original_id
    ENV["YOUTUBE_CLIENT_SECRET"] = original_secret
  end

  # Raises error_class.new(message) from inside a rescue of cause, as
  # googleauth's retry_with_error does, so #cause is set the real way.
  def googleauth_wrapped(cause, message)
    raise cause
  rescue
    begin
      raise Google::Auth::AuthorizationError, message
    rescue Google::Auth::AuthorizationError => e
      e
    end
  end

  # Stored credentials are expired and refresh! raises error; consent yields
  # no code. Yields a runner for authorize!; returns [token_store, log lines].
  def refresh_failing_with(error, interactive: true, consent_at: nil)
    original_id = ENV["YOUTUBE_CLIENT_ID"]
    original_secret = ENV["YOUTUBE_CLIENT_SECRET"]
    ENV["YOUTUBE_CLIENT_ID"] = "test-id"
    ENV["YOUTUBE_CLIENT_SECRET"] = "test-secret"
    dir = Dir.mktmpdir("podgen_yt_token")
    token_file = File.join(dir, "youtube_token.json")
    YouTubeConsent.record!(token_file, consent_at) if consent_at

    expired_cred = Object.new
    expired_cred.define_singleton_method(:expired?) { true }
    expired_cred.define_singleton_method(:refresh!) { raise error }
    authorizer = Object.new
    authorizer.define_singleton_method(:get_credentials) { |_| expired_cred }
    consent = Object.new
    consent.define_singleton_method(:interactive?) { interactive }
    consent.define_singleton_method(:call) { |_| [nil, "http://127.0.0.1:1"] }
    store = RecordingTokenStore.new
    logger = LineLogger.new
    uploader = YouTubeUploader.new(logger: logger, consent: consent, token_file: token_file)

    Google::Auth::UserAuthorizer.stub(:new, authorizer) do
      Google::Auth::Stores::FileTokenStore.stub(:new, store) do
        yield(-> { uploader.authorize! }, token_file)
      end
    end
    [store, logger.lines]
  ensure
    ENV["YOUTUBE_CLIENT_ID"] = original_id
    ENV["YOUTUBE_CLIENT_SECRET"] = original_secret
    FileUtils.rm_rf(dir) if dir
  end
end
