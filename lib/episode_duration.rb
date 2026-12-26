# frozen_string_literal: true

require_relative "audio_assembler"

# An episode's length in seconds, by one fallback chain shared by the feed,
# the site and stats: the recorded (history) value, else ffprobe, else an
# estimate from the file size.
module EpisodeDuration
  ESTIMATE_BITRATE = 192_000 # bits per second

  def self.seconds(path, recorded: nil, size: nil)
    recorded || AudioAssembler.probe_duration(path) || estimate(path, size: size)
  end

  def self.estimate(path, size: nil)
    (size || File.size(path)) / (ESTIMATE_BITRATE / 8.0)
  end
end
