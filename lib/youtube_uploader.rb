# frozen_string_literal: true

require "google/apis/youtube_v3"
require "googleauth"
require "googleauth/stores/file_token_store"
require "fileutils"
require "json"
require "socket"
require "cgi"
require_relative "youtube_consent"

# Uploads videos and captions to YouTube via the Data API v3.
# Handles OAuth2 authentication with persistent token storage.
class YouTubeUploader
  SCOPE = Google::Apis::YoutubeV3::AUTH_YOUTUBE_FORCE_SSL
  TOKEN_DIR = File.join(Dir.home, ".config", "podgen")
  TOKEN_FILE = File.join(TOKEN_DIR, "youtube_token.json")
  # YouTube's snippet limits (P37-5): a longer title or description, or
  # either holding < or >, is rejected and would fail every batch.
  TITLE_MAX_CHARS = 100
  DESCRIPTION_MAX_BYTES = 5000

  # A fresh authorization needs a human at a terminal. Under launchd or
  # cron there is none, so the consent flow refuses before it opens a
  # port or a browser (Q-77, I-9) instead of waiting for a click that
  # cannot come.
  class NotInteractive < StandardError; end

  # Loopback-redirect consent (P1-16, Q-07): Google shut off the out-of-band
  # flow, so a fresh authorization listens on an ephemeral 127.0.0.1 port,
  # sends the owner to the consent URL, and reads the code from the browser's
  # callback. Returns [code, redirect_uri]; code is nil when the callback
  # carried none (denied consent). Injected into YouTubeUploader so tests
  # never open a browser or a real port.
  class LoopbackConsent
    attr_reader :port

    # wait: overall seconds to wait for the browser callback; idle_timeout:
    # seconds a connection may stay silent before it is dropped — browsers
    # open speculative pre-connect sockets that never send a request.
    # interactive: nil probes the ttys at call time; true/false overrides.
    def initialize(io: $stderr, open_browser: true, wait: 300, idle_timeout: 5, interactive: nil)
      @io = io
      @open_browser = open_browser
      @wait = wait
      @idle_timeout = idle_timeout
      @interactive = interactive
      @port = nil
    end

    # A human can complete the consent only when stdin AND stderr are
    # terminals: launchd has neither, a log redirect loses the URL.
    def interactive?
      @interactive.nil? ? ($stdin.tty? && $stderr.tty?) : @interactive
    end

    def call(authorizer)
      raise NotInteractive, "no terminal to complete the YouTube consent" unless interactive?

      server = TCPServer.new("127.0.0.1", 0)
      @port = server.addr[1]
      redirect = "http://127.0.0.1:#{@port}"
      url = authorizer.get_authorization_url(base_url: redirect)
      @io.puts "Open the following URL in your browser and authorize the application:"
      @io.puts url
      system("open", url, out: File::NULL, err: File::NULL) if @open_browser && RUBY_PLATFORM.include?("darwin")

      [await_callback(server), redirect]
    ensure
      server&.close
    end

    private

    # Accepts connections until one carries a callback (code= or error=) or
    # the overall wait is exhausted; silent connections are dropped.
    def await_callback(server)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + @wait
      loop do
        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        return nil if remaining <= 0 || IO.select([server], nil, nil, remaining).nil?

        client = server.accept
        request_line = IO.select([client], nil, nil, @idle_timeout) ? client.gets.to_s : ""
        if request_line.match?(/[?&](code|error)=/)
          code = code_from(request_line)
          respond(client, code)
          return code
        end
        client.close
      end
    end

    def respond(client, code)
      body = code ? "<html><body><p>podgen: YouTube authorized. You can close this tab.</p></body></html>" :
                    "<html><body><p>podgen: no authorization code received.</p></body></html>"
      client.write "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}"
      client.close
    end

    def code_from(request_line)
      query = request_line[/\AGET \S*\?(\S*) /, 1] or return nil
      CGI.parse(query)["code"]&.first
    end
  end

  # The token file holds a refresh token. googleauth creates it on the
  # first read and writes it with the process umask (0644 by default); it
  # is set to 0600 when the store opens and after every read and write
  # (the consent exchange and each refresh alike).
  class PrivateFileTokenStore < Google::Auth::Stores::FileTokenStore
    def initialize(options = {})
      super
      @path = options[:file]
      close_mode
    end

    def load(id) = super.tap { close_mode }

    def store(id, token) = super.tap { close_mode }

    private

    def close_mode
      File.chmod(0o600, @path) if File.exist?(@path)
    end
  end

  # token_file: injectable so tests never touch the owner's real token.
  def initialize(logger: nil, consent: nil, token_file: TOKEN_FILE)
    @logger = logger
    @service = nil
    @consent = consent || LoopbackConsent.new
    @token_file = token_file
  end

  # Authorize and return a configured YouTube service.
  # On first run, opens a browser for OAuth2 consent. force: true consents
  # afresh although the stored grant still refreshes (P34-7: the
  # testing-status refresh token dies on day 7 whether or not it was used);
  # the stored grant is replaced only by a completed exchange, and off a
  # terminal it refuses before the consent page opens.
  def authorize!(force: false)
    client_id = ENV["YOUTUBE_CLIENT_ID"]
    client_secret = ENV["YOUTUBE_CLIENT_SECRET"]
    raise "YOUTUBE_CLIENT_ID not set" unless client_id && !client_id.empty?
    raise "YOUTUBE_CLIENT_SECRET not set" unless client_secret && !client_secret.empty?

    FileUtils.mkdir_p(File.dirname(@token_file))

    client_id_obj = Google::Auth::ClientId.new(client_id, client_secret)
    token_store = PrivateFileTokenStore.new(file: @token_file)
    authorizer = Google::Auth::UserAuthorizer.new(client_id_obj, SCOPE, token_store)

    credentials = authorizer.get_credentials("default")
    if force
      raise NotInteractive, "a YouTube consent renewal needs a terminal; the stored token is kept" unless interactive_consent?

      # Nothing is deleted ahead of the flow: the code exchange overwrites
      # the "default" grant and record! the consent time, so a flow that
      # fails or is abandoned leaves the old grant and its record usable.
      credentials = nil
    end
    # A token consented before the consent record existed (transition only,
    # Q-102): the file's mtime is the last refresh, so it is a LOWER bound on
    # the consent's age — a token consented 5 days ago and refreshed today
    # seeds as today and dies on day 7 without a WARN.
    if credentials && YouTubeConsent.time(@token_file).nil? && File.exist?(@token_file)
      YouTubeConsent.record!(@token_file, File.mtime(@token_file))
      log("YouTube consent date seeded from the token file time; the real consent may be older")
    end

    # If token is expired, try to refresh. Only a grant Google rejected
    # (invalid_grant / revoked) clears the token; a transport error or 5xx
    # propagates with the token intact so the next run can refresh (Q-79).
    if credentials && credentials.expired?
      begin
        credentials.refresh!
      rescue Signet::AuthorizationError => e # fatal: a rejected grant clears the token; retryable: a transient failure re-raises with the token kept
        raise if transient_refresh_failure?(e)

        reason = rejection_reason(e)
        log(interactive_consent? ? "Stored YouTube token rejected (#{reason}) — re-authorizing" :
                                   "Stored YouTube token rejected by Google (#{reason}) — cleared; a terminal consent is needed")
        token_store.delete("default")
        YouTubeConsent.clear!(@token_file)
        credentials = nil
      end
    end

    if credentials.nil?
      raise NotInteractive, not_interactive_message unless interactive_consent?

      code, redirect = @consent.call(authorizer)
      raise "No authorization code provided" if code.nil? || code.empty?
      credentials = authorizer.get_and_store_credentials_from_code(
        user_id: "default", code: code, base_url: redirect
      )
      YouTubeConsent.record!(@token_file, Time.now)
    end

    @service = Google::Apis::YoutubeV3::YouTubeService.new
    @service.authorization = credentials
    log("YouTube API authorized")
    @service
  end

  # Upload a video to YouTube.
  # Returns the video_id.
  def upload_video(video_path, title:, description: "", language: "en",
                   privacy: "unlisted", category: "27", tags: [])
    ensure_authorized!
    title = title.to_s.delete("<>")[0, TITLE_MAX_CHARS]
    description = clip_bytes(description.to_s.delete("<>"), DESCRIPTION_MAX_BYTES)

    metadata = Google::Apis::YoutubeV3::Video.new(
      snippet: Google::Apis::YoutubeV3::VideoSnippet.new(
        title: title,
        description: description,
        tags: tags,
        category_id: category,
        default_language: language,
        default_audio_language: language
      ),
      status: Google::Apis::YoutubeV3::VideoStatus.new(
        privacy_status: privacy,
        self_declared_made_for_kids: false
      )
    )

    log("Uploading video: #{title}")
    result = @service.insert_video(
      "snippet,status",
      metadata,
      upload_source: video_path,
      content_type: "video/mp4"
    )

    video_id = result.id
    log("Video uploaded: https://youtu.be/#{video_id}")
    video_id
  end

  # Upload captions (SRT) for a video.
  def upload_captions(video_id, srt_path, language:)
    ensure_authorized!

    caption = Google::Apis::YoutubeV3::Caption.new(
      snippet: Google::Apis::YoutubeV3::CaptionSnippet.new(
        video_id: video_id,
        language: language,
        name: ""
      )
    )

    log("Uploading captions for #{video_id} (#{language})")
    @service.insert_caption(
      "snippet",
      caption,
      upload_source: srt_path,
      content_type: "application/x-subrip"
    )
    log("Captions uploaded")
  end

  # Verify that a playlist exists and is accessible.
  # Raises RuntimeError if the playlist is not found.
  def verify_playlist!(playlist_id)
    ensure_authorized!

    response = @service.list_playlists("snippet", id: playlist_id, max_results: 1)
    if response.items.nil? || response.items.empty?
      raise "YouTube playlist not found: #{playlist_id} — check the playlist ID in your guidelines.md"
    end

    log("Playlist verified: #{playlist_id} (#{response.items.first.snippet.title})")
  end

  # Add a video to a playlist.
  def add_to_playlist(video_id, playlist_id)
    ensure_authorized!

    item = Google::Apis::YoutubeV3::PlaylistItem.new(
      snippet: Google::Apis::YoutubeV3::PlaylistItemSnippet.new(
        playlist_id: playlist_id,
        resource_id: Google::Apis::YoutubeV3::ResourceId.new(
          kind: "youtube#video",
          video_id: video_id
        )
      )
    )

    log("Adding #{video_id} to playlist #{playlist_id}")
    @service.insert_playlist_item("snippet", item)
    log("Added to playlist")
  end

  # Remove a video from a playlist. Non-fatal on failure.
  def remove_from_playlist(video_id, playlist_id)
    ensure_authorized!

    log("Removing #{video_id} from playlist #{playlist_id}")
    item_id = find_playlist_item_id(video_id, playlist_id)
    unless item_id
      log("Video #{video_id} not found in playlist #{playlist_id}")
      return false
    end

    @service.delete_playlist_item(item_id)
    log("Removed from playlist")
    true
  rescue Google::Apis::ClientError => e
    log("Failed to remove #{video_id} from playlist: #{e.message}")
    false
  end

  # Delete a video. Non-fatal on 404 or 403 (not owned / restricted).
  # Returns true when deleted, :not_found when already gone (404), false
  # when refused (403) — the caller keeps tracking a refused video.
  def delete_video(video_id)
    ensure_authorized!

    log("Deleting video #{video_id}")
    @service.delete_video(video_id)
    log("Video deleted")
    true
  rescue Google::Apis::ClientError => e
    case e.status_code
    when 404
      log("Video #{video_id} already deleted (404)")
      :not_found
    when 403
      log("Video #{video_id} cannot be deleted — forbidden (403)")
      false
    else
      raise
    end
  end

  private

  # Consent collaborators without the probe (lambdas in tests) count as
  # interactive; LoopbackConsent answers for itself.
  def interactive_consent?
    @consent.respond_to?(:interactive?) ? @consent.interactive? : true
  end

  # googleauth retries any non-authorization error five times, then re-raises
  # it as Google::Auth::AuthorizationError with the original as its cause
  # (Faraday::ConnectionFailed/TimeoutError, Signet::RemoteServerError, ...).
  # A rejected grant (400/401/403) arrives with a Signet::AuthorizationError
  # cause, or none.
  def transient_refresh_failure?(error)
    !error.cause.nil? && !error.cause.is_a?(Signet::AuthorizationError)
  end

  # Why Google rejected the grant, safe for a log (Q-102): the error class and
  # the first 80 characters of its whitespace-squeezed message, with URLs
  # carrying a query string and token-shaped text (access "ya29.", refresh
  # "1//", any long opaque run) masked before the cut.
  def rejection_reason(error)
    text = error.message.to_s.gsub(/\s+/, " ")
      .gsub(%r{https?://\S*\?\S*}, "<url>")
      .gsub(%r{\b(?:ya29\.|1//)\S+}, "[redacted]")
      .gsub(%r{[A-Za-z0-9_\-./+=]{32,}}, "[redacted]")
    "#{error.class}: #{text.strip[0, 80]}"
  end

  # One line a log reader can act on: which file, what state, what to run.
  def not_interactive_message
    state = begin
      "#{File.size(@token_file)} bytes, modified #{File.mtime(@token_file).strftime("%Y-%m-%d")}"
    rescue SystemCallError
      "missing or unreadable"
    end
    "YouTube token missing or expired (#{@token_file}: #{state}) and no terminal to authorize " \
      "— run `podgen publish <podcast> --youtube` from a terminal once"
  end

  def ensure_authorized!
    authorize! unless @service
  end

  # At most +max+ bytes, cut on a character boundary.
  def clip_bytes(text, max)
    (text.bytesize <= max) ? text : text.byteslice(0, max).scrub("")
  end

  def find_playlist_item_id(video_id, playlist_id)
    page_token = nil
    loop do
      response = @service.list_playlist_items(
        "snippet", playlist_id: playlist_id,
        max_results: 50, page_token: page_token
      )
      response.items&.each do |item|
        return item.id if item.snippet.resource_id.video_id == video_id
      end
      page_token = response.next_page_token
      break unless page_token
    end
    nil
  end

  def log(msg)
    if @logger
      @logger.log("[YouTubeUploader] #{msg}")
    else
      $stderr.puts "[YouTubeUploader] #{msg}"
    end
  end
end
