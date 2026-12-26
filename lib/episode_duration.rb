# frozen_string_literal: true

require_relative "audio_assembler"
require_relative "mp3_duration"

# An episode's length in seconds, by one fallback chain shared by the feed,
# the site and stats: the recorded (history) value, else ffprobe, else an
# estimate from the file itself.
module EpisodeDuration
  ESTIMATE_BITRATE = 192_000 # bits per second, when the file's own header cannot be read

  def self.seconds(path, recorded: nil, size: nil)
    recorded || AudioAssembler.probe_duration(path) || estimate(path, size: size)
  end

  # The MP3's own frame header (P33-6: news mp3s are 128 kbps, language
  # ones 192), else the size at ESTIMATE_BITRATE.
  def self.estimate(path, size: nil)
    Mp3Duration.seconds(path) || (size || File.size(path)) / (ESTIMATE_BITRATE / 8.0)
  end
end
