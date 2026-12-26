# frozen_string_literal: true

require_relative "../test_helper"
require "minitest/mock"
require "episode_duration"

class TestEpisodeDuration < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("episode_duration_test")
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  # --- estimate: the size fallback reads the file's own bitrate (P33-6) ---

  def test_estimate_128_kbps_cbr_file_gives_its_length
    path = write_mp3("news.mp3", cbr_frames(kbps: 128, count: 500), id3: true)

    # 500 frames x 1152 samples at 48 kHz = 12 s (the 192 kbps guess: 8 s)
    assert_in_delta 12.0, EpisodeDuration.estimate(path), 0.01
  end

  def test_estimate_192_kbps_cbr_file_gives_its_length
    path = write_mp3("story.mp3", cbr_frames(kbps: 192, count: 500), id3: true)

    assert_in_delta 12.0, EpisodeDuration.estimate(path), 0.01
  end

  def test_estimate_skips_id3v2_tag_and_id3v1_trailer
    audio = cbr_frames(kbps: 128, count: 500)
    path = write_mp3("tagged.mp3", audio + "TAG".b + ("\0" * 125).b, id3: true, id3_payload: 5_000)

    assert_in_delta 12.0, EpisodeDuration.estimate(path), 0.01
  end

  def test_estimate_uses_info_header_frame_count
    # an Info frame says 1000 frames; the bytes after it hold only 10
    info = frame(kbps: 128, body: info_body(frames: 1000))
    path = write_mp3("info.mp3", info + cbr_frames(kbps: 128, count: 10))

    assert_in_delta 24.0, EpisodeDuration.estimate(path), 0.01
  end

  def test_estimate_mpeg2_frame_header_gives_its_length
    # MPEG-2 Layer III, 64 kbps, 24 kHz: 576 samples per frame, 192 bytes
    header = [0xFF, 0xF3, 0x84, 0xC0].pack("C*")
    data = (header + ("\0" * 188).b) * 500
    path = write_mp3("mpeg2.mp3", data)

    assert_in_delta 12.0, EpisodeDuration.estimate(path), 0.01
  end

  def test_estimate_unreadable_header_falls_back_to_192_kbps
    path = write_mp3("noise.mp3", ("x" * 240_000).b)

    assert_in_delta 10.0, EpisodeDuration.estimate(path), 0.01
  end

  def test_estimate_missing_file_with_size_falls_back_to_192_kbps
    assert_in_delta 10.0, EpisodeDuration.estimate(File.join(@dir, "gone.mp3"), size: 240_000), 0.01
  end

  # --- seconds: recorded, then ffprobe, then the estimate ---

  def test_seconds_prefers_recorded_value_without_probing
    AudioAssembler.stub(:probe_duration, ->(_) { flunk "probed" }) do
      assert_in_delta 61.0, EpisodeDuration.seconds("/none.mp3", recorded: 61.0)
    end
  end

  def test_seconds_uses_estimate_when_probe_fails
    path = write_mp3("news.mp3", cbr_frames(kbps: 128, count: 500))

    AudioAssembler.stub(:probe_duration, nil) do
      assert_in_delta 12.0, EpisodeDuration.seconds(path), 0.01
    end
  end

  private

  # MPEG-1 Layer III, no CRC, 48 kHz, mono: frame length 144 x kbps x 1000 / 48000
  def header(kbps)
    index = {128 => 0x9, 192 => 0xB}.fetch(kbps)
    [0xFF, 0xFB, (index << 4) | 0x04, 0xC0].pack("C*")
  end

  def frame(kbps:, body: "".b)
    length = 144 * kbps * 1000 / 48_000
    header(kbps) + body + ("\0" * (length - 4 - body.bytesize)).b
  end

  def cbr_frames(kbps:, count:)
    frame(kbps: kbps) * count
  end

  # mono MPEG-1: 17 bytes of side information, then the tag
  def info_body(frames:)
    ("\0" * 17).b + "Info".b + [0x1, frames].pack("NN")
  end

  def write_mp3(name, audio, id3: false, id3_payload: 20)
    tag = if id3
      size = [21, 14, 7, 0].map { |shift| (id3_payload >> shift) & 0x7F }
      "ID3".b + [4, 0, 0, *size].pack("C*") + ("\0" * id3_payload).b
    else
      "".b
    end
    path = File.join(@dir, name)
    File.binwrite(path, tag + audio)
    path
  end
end
