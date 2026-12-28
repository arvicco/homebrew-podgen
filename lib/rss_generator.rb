# frozen_string_literal: true

require "rexml/document"
require "date"
require "time"
require "fileutils"
require "yaml"
require "open3"
require_relative "loggable"
require_relative "format_helper"
require_relative "episode_duration"
require_relative "episode_filtering"
require_relative "feed_guid_record"
require_relative "transcript_renderer"
require_relative "history_maps"
require_relative "atomic_writer"

class RssGenerator
  include Loggable
  include TranscriptRenderer

  # Converts markdown transcripts/scripts to HTML for podcast apps.
  # Every page is rendered; one is written only when its bytes differ from
  # the file on disk, so a renderer fix reaches old pages while an unchanged
  # page keeps its mtime (a later sync uploads only what changed).
  def self.convert_transcripts(episodes_dir)
    renderer = new_renderer
    Dir.glob(File.join(episodes_dir, "*_{transcript,script}.md")).each do |md_path|
      html_path = md_path.sub(/\.md$/, ".html")
      text = File.read(md_path)
      body = if text.include?("## Transcript")
        text.split("## Transcript", 2).last
      else
        text.sub(/\A#[^\n]*\n+([^\n]*\n+)?/, "")
      end
      content = renderer.render_body_html(body, vocab: false)
      html = "<!DOCTYPE html>\n<html><head><meta charset=\"utf-8\"></head>\n<body>\n#{content}\n</body></html>\n"
      next if File.exist?(html_path) && File.binread(html_path) == html.b

      AtomicWriter.write(html_path, html)
    end
  end

  # Minimal instance for class-method access to TranscriptRenderer
  def self.new_renderer
    allocate
  end

  def initialize(episodes_dir:, feed_path:, title: "Podcast", description: nil, author: "Podcast Agent", language: "en", languages: nil, base_url: nil, image: nil, history_path: nil, logger: nil)
    @logger = logger
    @episodes_dir = episodes_dir
    @feed_path = feed_path
    @title = title
    @description = description
    @author = author
    @language = language
    @languages = languages # configured codes; nil keeps the legacy any-suffix rule
    @base_url = base_url&.chomp("/")
    @image = image
    primary = EpisodeNaming.primary_language(@languages)
    @title_map, @timestamp_map, @duration_map = HistoryMaps.build(
      history_path: history_path,
      podcast_name: File.basename(File.dirname(@episodes_dir)),
      episodes_dir: @episodes_dir,
      languages: @language != primary ? [@language] : [],
      primary: primary
    )
  end

  def generate
    episodes = scan_episodes
    log("Found #{episodes.length} episodes")

    replaced = FeedGuidRecord.guids_in(@feed_path)
    doc = build_feed(episodes)

    formatter = REXML::Formatters::Pretty.new(2)
    formatter.compact = true
    xml = +%(<?xml version="1.0" encoding="UTF-8"?>\n)
    formatter.write(doc.root, xml)
    # Every guid this feed has carried stays on record (P29-3). Recorded
    # before the feed is replaced: a failure in between only reserves a slot.
    FeedGuidRecord.add(File.dirname(@feed_path), replaced + episodes.map { it[:filename] })
    AtomicWriter.write(@feed_path, "#{xml}\n")

    log("Feed written to #{@feed_path}")
    @feed_path
  end

  private

  def scan_episodes
    EpisodeFiltering.episodes_for_language(@episodes_dir, @language, languages: @languages)
      .sort
      .reverse
      .filter_map do |path|
        date = EpisodeFiltering.parse_date(path)
        next unless date

        {
          path: path,
          filename: File.basename(path),
          date: date,
          size: File.size(path)
        }
      end
  end

  def build_feed(episodes)
    doc = REXML::Document.new
    rss = doc.add_element("rss", {
      "version" => "2.0",
      "xmlns:itunes" => "http://www.itunes.com/dtds/podcast-1.0.dtd",
      "xmlns:content" => "http://purl.org/rss/1.0/modules/content/",
      "xmlns:podcast" => "https://podcastindex.org/namespace/1.0"
    })

    channel = rss.add_element("channel")
    add_text(channel, "title", @title)
    add_text(channel, "description", strip_markdown_links(@description || "Podcast by #{@author}"))
    add_text(channel, "link", @base_url) if @base_url
    add_text(channel, "language", @language)
    add_text(channel, "generator", "podgen")
    add_text(channel, "itunes:author", @author)
    if @image && @base_url
      image_url = "#{@base_url}/#{@image}"
      itunes_image = channel.add_element("itunes:image")
      itunes_image.add_attribute("href", image_url)
      rss_image = channel.add_element("image")
      add_text(rss_image, "url", image_url)
      add_text(rss_image, "title", @title)
      add_text(rss_image, "link", @base_url)
    end
    add_text(channel, "itunes:explicit", "false")
    add_text(channel, "lastBuildDate", Time.now.utc.strftime("%a, %d %b %Y %H:%M:%S %z"))

    episodes.each do |ep|
      item = channel.add_element("item")
      ep_title = extract_title_from_episode(ep[:filename]) || @title_map[ep[:filename]]
      title = ep_title || "#{@title} — #{ep[:date].strftime('%B %d, %Y')}"
      add_text(item, "title", title)
      add_text(item, "pubDate", pub_date_for(ep))
      add_text(item, "itunes:author", @author)
      add_text(item, "itunes:duration", format_duration(ep))

      ep_url = @base_url ? "#{@base_url}/episodes/#{ep[:filename]}" : ep[:filename]
      item.add_element("enclosure", {
        "url" => ep_url,
        "length" => ep[:size].to_s,
        "type" => "audio/mpeg"
      })

      # The guid value is the bare filename (frozen); isPermaLink="false"
      # says it is not a URL (P17-1, owner ruling R12-03).
      add_text(item, "guid", ep[:filename]).add_attribute("isPermaLink", "false")

      # Add transcript link if HTML version exists (transcript or script)
      if @base_url
        ep_base = File.basename(ep[:filename], ".mp3")
        transcript_name = %w[_transcript.html _script.html]
          .map { |suffix| ep_base + suffix }
          .find { |name| File.exist?(File.join(@episodes_dir, name)) }
        if transcript_name
          item.add_element("podcast:transcript", {
            "url" => "#{@base_url}/episodes/#{transcript_name}",
            "type" => "text/html"
          })
        end
        # A timed transcript for apps that follow the audio (P36-6):
        # additive, only when the episode's caption file exists.
        if File.exist?(File.join(@episodes_dir, "#{ep_base}.srt"))
          item.add_element("podcast:transcript", {
            "url" => "#{@base_url}/episodes/#{ep_base}.srt",
            "type" => "application/x-subrip"
          })
        end
      end
    end

    doc
  end

  # pubDate in UTC (owner ruling: every time detail in UTC) without moving
  # the instant: the EPISODE date plus the processing timestamp's
  # time-of-day in the timestamp's own offset, then the whole instant
  # converted to UTC (its date may become the next UTC day). Without a
  # timestamp: the episode date at 06:00:00 UTC.
  def pub_date_for(ep)
    date = ep[:date]
    ts = @timestamp_map[ep[:filename]]
    instant = if ts
      t = Time.parse(ts)
      Time.new(date.year, date.month, date.day, t.hour, t.min, t.sec, t.utc_offset)
    else
      Time.utc(date.year, date.month, date.day, 6)
    end
    instant.utc.strftime("%a, %d %b %Y %H:%M:%S %z")
  end

  def strip_markdown_links(text)
    text.gsub(/\[([^\]]+)\]\([^)]+\)/, '\1')
  end

  def extract_title_from_episode(filename)
    basename = File.basename(filename, ".mp3")
    %w[_transcript.md _script.md].each do |suffix|
      path = File.join(@episodes_dir, "#{basename}#{suffix}")
      next unless File.exist?(path)
      first_line = File.foreach(path).first
      title = first_line&.strip&.sub(/^#\s+/, "")
      return title if title && !title.empty?
    end
    nil
  end

  def add_text(parent, name, text)
    el = parent.add_element(name)
    el.text = text
    el
  end

  # Duration from history, falling back to ffprobe, then a size estimate
  def format_duration(ep)
    seconds = EpisodeDuration.seconds(ep[:path], recorded: @duration_map[ep[:filename]], size: ep[:size])
    FormatHelper.format_duration_mmss(seconds)
  end
end
