# frozen_string_literal: true

require_relative "../test_helper_browser"
require "minitest/mock"
require "json"

# P36-1: a click on a timed transcript sentence plays the page's audio from
# the sentence's start and highlights it. The page is the real generator
# output for a fixture episode with a reconciled timing file.
class FollowAlongTest < BrowserTest
  POD_DIR = File.join(FIXTURE_DIR, "follow")
  EPISODES_DIR = File.join(POD_DIR, "episodes")
  PAGE = "/follow/site/episodes/pod-2026-01-15.html"

  Config = Struct.new(:episodes_dir, :languages, :base_url, :history_path, :title, :description, :image, keyword_init: true)

  def setup
    FileUtils.mkdir_p(EPISODES_DIR)
    File.binwrite(File.join(EPISODES_DIR, "pod-2026-01-15.mp3"), silent_wav(seconds: 20))
    File.write(File.join(EPISODES_DIR, "pod-2026-01-15_transcript.md"), <<~MD)
      # Ep Title

      ## Transcript

      The fox was very **curious** and kind. One day it left home.

      ## Vocabulary

      - **curious** (B1 adj.) — wanting to know things
    MD
    File.write(File.join(EPISODES_DIR, "pod-2026-01-10_transcript.md"), <<~MD)
      # Earlier

      ## Transcript

      A **kind** word.

      ## Vocabulary

      - **kind** (B1 adj.) — friendly
    MD
    File.write(File.join(EPISODES_DIR, "pod-2026-01-15_timestamps.json"), JSON.generate(
      "version" => 1, "engine" => "groq", "intro_duration" => 0.0, "reconciled" => true,
      "segments" => [
        {"start" => 0.5, "end" => 4.0, "text" => "The fox was very curious and kind."},
        {"start" => 5.25, "end" => 8.0, "text" => "One day it left home."}
      ]
    ))
    config = Config.new(episodes_dir: EPISODES_DIR, languages: [{"code" => "en"}],
      history_path: File.join(POD_DIR, "history.yml"), title: "Pod", description: nil, image: nil)
    AudioAssembler.stub(:probe_duration, nil) { SiteGenerator.new(config: config).generate }
  end

  def teardown
    super
    FileUtils.rm_rf(POD_DIR)
  end

  def current_time
    evaluate_script("document.querySelector('.episode-header audio').currentTime")
  end

  def test_click_on_timed_sentence_sets_audio_current_time
    visit PAGE

    find('[data-t="5.25"]').click

    assert_selector '[data-t="5.25"].speaking'
    assert_in_delta 5.25, current_time, 0.5
  end

  def test_click_on_vocabulary_word_in_timed_sentence_does_not_seek
    visit PAGE

    find('[data-t="0.50"] .vocab-word:not(.taught-word)').click

    assert_equal 0, current_time
    assert_no_selector ".speaking"
  end

  def test_click_on_earlier_explained_word_in_timed_sentence_does_not_seek
    visit PAGE

    find('[data-t="0.50"] .taught-word').click

    assert_equal 0, current_time
    assert_no_selector ".speaking"
  end

  private

  # A mono 8 kHz 8-bit PCM WAV of silence: decodable audio with no network.
  def silent_wav(seconds:)
    rate = 8000
    data = "\x80".b * (rate * seconds)
    ["RIFF", 36 + data.bytesize, "WAVE", "fmt ", 16, 1, 1, rate, rate, 1, 8, "data", data.bytesize].pack("a4Va4a4VvvVVvva4V") + data
  end
end
