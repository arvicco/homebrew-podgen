# frozen_string_literal: true

root = File.expand_path("../..", __dir__)

require "optparse"
require "date"
require "fileutils"
require_relative File.join(root, "lib", "cli", "podcast_command")
require_relative File.join(root, "lib", "cli", "episode_selector")
require_relative File.join(root, "lib", "logger")
require_relative File.join(root, "lib", "script_artifact")
require_relative File.join(root, "lib", "voicer")
require_relative File.join(root, "lib", "episode_history")
require_relative File.join(root, "lib", "audio_assembler")

module PodgenCLI
  # Voice (or re-voice) one or more languages of an existing episode from
  # its script artifact (JSON preferred, legacy markdown accepted). Use to
  # recover from a TTS failure without re-running script generation or
  # translation, or to batch-re-voice older episodes after a voice change.
  #
  # Examples:
  #   podgen voice fulgur_news --lang jp
  #   podgen voice fulgur_news 2026-04-26 --lang jp --force   # positional date
  #   podgen voice fulgur_news --date 0426                    # short form
  #   podgen voice fulgur_news --last 5 --lang jp             # 5 most recent
  class VoiceCommand
    include PodcastCommand
    include EpisodeSelector

    def initialize(args, options)
      @options = options
      @lang_filter = nil
      @force = false

      OptionParser.new do |opts|
        opts.banner = "Usage: podgen voice <podcast> [<date>] [--date DATE | --last N] [--lang LANG] [--force]"
        add_episode_selection_options!(opts)
        opts.on("--lang LANG", "Only voice this language") { |l| @lang_filter = l.downcase }
        opts.on("--force", "Re-voice even if MP3 already exists") { @force = true }
      end.parse!(args)

      @podcast_name = args.shift
      extract_positional_date!(args)
      reject_leftover_args!(args)
      validate_episode_selection!
    end

    def run
      code = require_podcast!("voice <podcast>")
      return code if code

      config = load_config!
      logger = PodcastAgent::Logger.new(log_path: config.log_path(episode_date || Date.today), verbosity: @options[:verbosity])
      PodcastAgent.logger = logger

      basenames = resolve_basenames(config)
      if basenames.empty?
        msg = last_n ? "No episodes found in #{config.episodes_dir}" : "No script found for #{(episode_date || Date.today)} in #{config.episodes_dir}"
        $stderr.puts msg unless @options[:verbosity] == :quiet
        logger.log(msg)
        return 1
      end

      languages = config.languages
      languages = languages.select { |l| l["code"] == @lang_filter } if @lang_filter

      if languages.empty?
        msg = @lang_filter ? "Language '#{@lang_filter}' not configured for #{@podcast_name}" : "No languages configured"
        $stderr.puts msg
        return 2
      end

      intro_path = File.join(config.podcast_dir, "intro.mp3")
      outro_path = File.join(config.podcast_dir, "outro.mp3")
      history = EpisodeHistory.new(config.history_path, excluded_urls_path: config.excluded_urls_path)
      return 1 unless history_readable?(config, logger)

      voiced = 0
      skipped = 0
      failed = 0
      history_failed = 0

      basenames.each do |base_name|
        languages.each do |lang|
          lang_code = lang["code"]
          lang_basename = lang_code == config.primary_language ? base_name : "#{base_name}-#{lang_code}"
          md_path = File.join(config.episodes_dir, "#{lang_basename}_script.md")
          output_path = File.join(config.episodes_dir, "#{lang_basename}.mp3")

          if File.exist?(output_path) && !@force
            logger.log("Skipping #{base_name}/#{lang_code}: MP3 exists (use --force to overwrite)")
            skipped += 1
            next
          end

          script, source = ScriptArtifact.read_with_fallback(md_path)
          unless script
            logger.error("Skipping #{base_name}/#{lang_code}: no script artifact at #{md_path} or its .json")
            failed += 1
            next
          end
          logger.log("Loaded #{base_name}/#{lang_code} from #{source == :json ? 'JSON' : 'legacy markdown'}")

          begin
            Voicer.new(logger: logger).voice(
              segments: script[:segments],
              output_path: output_path,
              voice_id: lang["voice_id"],
              title: script[:title],
              author: config.author,
              tts_model_id: config.tts_model_id,
              pronunciation_pls_path: config.pronunciation_pls_path_for(lang_code),
              intro_path: intro_path,
              outro_path: outro_path,
              lang_code: lang_code
            )
            begin
              history.record_language!(
                basename: base_name,
                language_code: lang_code,
                duration: AudioAssembler.probe_duration(output_path),
                voiced_at: Time.now.iso8601,
                primary: lang_code == config.primary_language
              )
            rescue => e # skippable: the audio is voiced; the missing history entry is counted and fails the run (P34-10)
              logger.error("History not updated (#{base_name}/#{lang_code}): #{e.class}: #{e.message}")
              history_failed += 1
            end
            logger.log("✓ Voiced (#{base_name}/#{lang_code}): #{output_path}")
            puts "✓ Voiced (#{base_name}/#{lang_code}): #{output_path}" unless @options[:verbosity] == :quiet
            voiced += 1
          rescue => e # skippable per-item: remaining languages still voice; the failure is counted
            logger.error("Voicing failed (#{base_name}/#{lang_code}): #{e.class}: #{e.message}")
            $stderr.puts "✗ Voicing failed (#{base_name}/#{lang_code}): #{e.message}" unless @options[:verbosity] == :quiet
            failed += 1
          end
        end
      end

      logger.log("Voiced #{voiced}, skipped #{skipped}, failed #{failed}" \
        "#{", history not updated #{history_failed}" if history_failed > 0}")
      failed == 0 && history_failed == 0 && voiced > 0 ? 0 : (voiced > 0 ? 1 : 2)
    end

    private

    # P34-10: a strict read of history.yml before any paid TTS call; an
    # unreadable ledger would otherwise be found only after the voicing.
    def history_readable?(config, logger)
      YamlLoader.load(config.history_path, default: [], raise_on_error: true, empty: :raise)
      true
    rescue RuntimeError, SystemCallError => e
      logger.error("History unreadable, nothing voiced: #{e.message}")
      $stderr.puts "Error: history unreadable, nothing voiced: #{e.message}"
      false
    end

    # Resolves which episode basenames to operate on:
    # --date Y-M-D     → all basenames for that date (no suffix filter)
    # --date Y-M-D{x}  → that exact basename
    # --last N         → N most recent English script files in episodes_dir
    # neither          → today's basename
    def resolve_basenames(config)
      if last_n
        english_script_basenames(config).sort.last(last_n)
      elsif episode_date
        # Find existing English script basenames matching the date (and
        # suffix, if given). Don't use config.episode_basename — that
        # returns the NEXT-available suffix for creating new episodes,
        # not the existing ones we want to re-voice.
        date_str = episode_date.strftime("%Y-%m-%d")
        target = "#{config.name}-#{date_str}#{episode_suffix}"
        bases = english_script_basenames(config)
        episode_suffix ? bases.select { |b| b == target } : bases.select { |b| b.include?(date_str) }
      else
        # Default: today's basename if its script exists.
        base = config.episode_basename(Date.today)
        md_path = File.join(config.episodes_dir, "#{base}_script.md")
        File.exist?(md_path) || ScriptArtifact.exist?(ScriptArtifact.json_path_for(md_path)) ? [base] : []
      end
    end

  end
end
