# frozen_string_literal: true

# An MP3's length read from its own bytes, without a subprocess: the frame
# count of a Xing/Info header when the first frame carries one (LAME and
# ffmpeg write it, for CBR files too), else the first frame's bitrate over
# the audio bytes (exact for CBR). nil when no MPEG Layer III frame header
# is found near the start of the file.
module Mp3Duration
  SCAN_LIMIT = 64 * 1024
  # kbps by bitrate index (0 = free format, 15 = invalid)
  BITRATES = {
    1 => [nil, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320], # MPEG-1 Layer III
    2 => [nil, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160] # MPEG-2/2.5 Layer III
  }.freeze
  # Hz by the header's version bits (3 = MPEG-1, 2 = MPEG-2, 0 = MPEG-2.5)
  SAMPLE_RATES = {3 => [44_100, 48_000, 32_000], 2 => [22_050, 24_000, 16_000], 0 => [11_025, 12_000, 8_000]}.freeze
  XING_TAGS = %w[Xing Info].freeze

  def self.seconds(path)
    File.open(path, "rb") do |f|
      size = f.size
      start = id3v2_end(f.read(10))
      f.seek(start)
      buf = f.read(SCAN_LIMIT) || "".b
      offset, frame = first_frame(buf)
      return nil unless frame

      frames = xing_frames(buf, offset, frame)
      return frames * frame[:samples] / frame[:rate].to_f if frames

      audio = size - start - offset - id3v1_size(f, size)
      audio * 8.0 / frame[:bitrate]
    end
  rescue SystemCallError, IOError # skippable: silent fallback — nil (caller estimates)
    nil
  end

  def self.id3v2_end(head)
    return 0 unless head&.bytesize == 10 && head.start_with?("ID3")

    bytes = head.bytes
    size = bytes[6..9].reduce(0) { |sum, b| (sum << 7) | (b & 0x7F) }
    footer = bytes[5].anybits?(0x10) ? 10 : 0
    10 + size + footer
  end

  def self.id3v1_size(file, size)
    return 0 if size < 128

    file.seek(size - 128)
    (file.read(3) == "TAG") ? 128 : 0
  end

  # The first offset holding a valid header whose next frame (when it lies
  # inside the buffer) is a header of the same stream.
  def self.first_frame(buf)
    i = 0
    while (i = buf.index("\xFF".b, i))
      frame = parse_header(buf, i)
      if frame
        nxt = i + frame[:length]
        follow = (nxt + 4 > buf.bytesize) ? frame : parse_header(buf, nxt)
        return [i, frame] if follow && follow.values_at(:version, :rate) == frame.values_at(:version, :rate)
      end
      i += 1
    end
    nil
  end

  def self.parse_header(buf, i)
    return nil if i + 4 > buf.bytesize

    b0, b1, b2, b3 = buf.byteslice(i, 4).bytes
    return nil unless b0 == 0xFF && (b1 & 0xE0) == 0xE0

    version = (b1 >> 3) & 3
    layer = (b1 >> 1) & 3
    return nil if version == 1 || layer != 1 # reserved version; Layer III only

    kbps = BITRATES[(version == 3) ? 1 : 2][b2 >> 4]
    rate = SAMPLE_RATES[version][(b2 >> 2) & 3]
    return nil unless kbps && rate

    samples = (version == 3) ? 1152 : 576
    {version: version, rate: rate, bitrate: kbps * 1000, samples: samples,
     mono: (b3 >> 6) == 3, length: samples / 8 * kbps * 1000 / rate + ((b2 >> 1) & 1)}
  end

  def self.xing_frames(buf, offset, frame)
    side = if frame[:version] == 3
      frame[:mono] ? 17 : 32
    else
      frame[:mono] ? 9 : 17
    end
    pos = offset + 4 + side
    return nil unless XING_TAGS.include?(buf.byteslice(pos, 4))

    flags, count = buf.byteslice(pos + 4, 8)&.unpack("NN")
    return nil unless flags&.anybits?(0x1) && count&.positive?

    count
  end
  private_class_method :id3v2_end, :id3v1_size, :first_frame, :parse_header, :xing_frames
end
