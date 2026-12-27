# frozen_string_literal: true

require_relative "podcast_command"
require_relative "../youtube_uploader"

module PodgenCLI
  # Renews the YouTube consent from a terminal while the stored token still
  # refreshes (P34-7). While the OAuth app is in Google's "Testing" status
  # the refresh token dies 7 days after the consent; `podgen status` warns
  # from day 6 and names this command. Off a terminal the uploader refuses
  # before the stored token is touched.
  class YoutubeAuthCommand
    include PodcastCommand

    def initialize(args, options, uploader: nil)
      @options = options
      reject_leftover_args!(args)
      @uploader = uploader
    end

    def run
      (@uploader || build_uploader).authorize!(force: true)
      puts "YouTube consent renewed; the scheduled uploads use the new token"
      0
    rescue YouTubeUploader::NotInteractive, RuntimeError => e
      $stderr.puts "youtube-auth: #{e.message}"
      1
    rescue => e # fatal: an OAuth error may carry a response body, so only its class is printed
      $stderr.puts "youtube-auth: #{e.class}"
      1
    end

    private

    def build_uploader
      YouTubeUploader.new
    end
  end
end
