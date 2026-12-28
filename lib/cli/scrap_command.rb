# frozen_string_literal: true

root = File.expand_path("../..", __dir__)

require "optparse"
require_relative File.join(root, "lib", "cli", "podcast_command")
require_relative File.join(root, "lib", "cli", "episode_selector")
require_relative File.join(root, "lib", "episode_artifacts")
require_relative File.join(root, "lib", "episode_history")
require_relative File.join(root, "lib", "yaml_loader")
require_relative File.join(root, "lib", "episode_filtering")
require_relative File.join(root, "lib", "episode_naming")
require_relative File.join(root, "lib", "upload_tracker")
require_relative File.join(root, "lib", "vocab_cache")
require_relative File.join(root, "lib", "atomic_writer")
require_relative File.join(root, "lib", "transcription", "engine_transcripts")

module PodgenCLI
  class ScrapCommand
    include PodcastCommand
    include EpisodeSelector

    def initialize(args, options)
      @exclude = false
      OptionParser.new do |opts|
        opts.banner = "Usage: podgen scrap <podcast> [<date>] [--date DATE] [--exclude]"
        opts.on("--exclude", "Also exclude episode URL from future processing") { @exclude = true }
        add_date_option!(opts)
      end.parse!(args)

      first_arg = args.first
      if first_arg && (first_arg.include?("/") || File.exist?(first_arg))
        resolved = resolve_from_path(args.shift)
        if resolved
          @podcast_name = resolved[0]
          @date_arg ||= resolved[1]
        else
          $stderr.puts "Could not determine podcast/episode from path: #{first_arg}"
          @podcast_name = nil
        end
      else
        @podcast_name = args.shift
        extract_positional_date!(args)
      end
      reject_leftover_args!(args)
      validate_episode_selection!
      @episode_id = normalized_episode_id
      @options = options
      @dry_run = options[:dry_run] || false
    end

    def run
      code = require_podcast!("scrap")
      return code if code

      config = PodcastConfig.new(@podcast_name)
      episodes_dir = config.episodes_dir

      # Resolve which episode to scrap
      target_base, date, suffix_index = resolve_target(config, episodes_dir)
      return 1 unless target_base

      # Find all files related to this episode (mp3 + scripts, all languages).
      related_files = EpisodeArtifacts.for_basename(episodes_dir, target_base)

      if related_files.empty?
        $stderr.puts "No files found for '#{target_base}'"
        return 1
      end

      # Load history and find matching entry
      history = EpisodeHistory.new(config.history_path)
      entries = YamlLoader.load(config.history_path, default: [], raise_on_error: true, empty: :raise) # fail before any file is deleted
      matching_entry = find_history_entry(entries, target_base) || find_history_entry_by_date(entries, date, suffix_index)

      # Display what will be removed
      label = @episode_id ? "Episode '#{target_base}'" : "Last episode"
      puts "#{label} for '#{@podcast_name}':"
      if matching_entry
        puts "  Title:  #{matching_entry['title']}"
        puts "  Date:   #{matching_entry['date']}"
        topics = matching_entry['topics'] || []
        topics.each { |t| puts "  Topic:  #{t}" }
        source_count = matching_entry['urls']&.length || 0
        puts "  Sources: #{source_count} (will be freed for reuse)"
        puts
      end

      # Derived files outside episodes/ (P28-8): the outro tail and the engine
      # record (P34-1; P35-4: a later episode on the freed base name must not
      # inherit it) go with the episode; the listening archive pair is the cut
      # record of the source and stays; uploaded copies cannot be removed from
      # here and are named.
      output_root = File.dirname(episodes_dir)
      tail_files = Dir.glob(File.join(output_root, "tails", "#{target_base}_tail.*"))
      archive_pair = Dir.glob(File.join(output_root, "archive", "#{target_base}.{source.*,trim.yml}")).sort
      engine_record = [Transcription::EngineTranscripts.path(episodes_dir, target_base)].select { File.exist?(it) }
      uploads = UploadTracker.for_config(config).uploads_of(target_base)
      regenerate = Dir.exist?(File.join(output_root, "site"))

      puts "Files to remove:"
      related_files.each { |f| puts "  #{File.basename(f)}" }
      tail_files.each { |f| puts "  tails/#{File.basename(f)}" }
      engine_record.each { |f| puts "  #{Transcription::EngineTranscripts::DIR}/#{File.basename(f)}" }
      puts
      puts "Kept (the cut record of this source): #{archive_pair.map { "archive/#{File.basename(it)}" }.join(", ")}" if archive_pair.any?
      if uploads.any?
        puts "Uploaded copies stay online (delete them there; their ids leave uploads.yml):"
        uploads.each { puts "  #{it[:platform]} (#{it[:group]}): #{it[:id]}" }
      end
      puts if archive_pair.any? || uploads.any?

      # Check if exclusion is available (language pipeline only)
      is_language = config.type == "language"
      episode_urls = matching_entry&.[]("urls") || []
      can_exclude = is_language && episode_urls.any?
      puts "--exclude: nothing excluded (only a language pipeline episode with a recorded source URL can be)" if @exclude && !can_exclude

      # Fail before any file is deleted: the writers below load these strictly.
      # Ahead of the dry-run return, so a dry run reports what the real run
      # stops on; verify! reads without the legacy migration, which writes (Q-140).
      UploadTracker.for_config(config).verify!
      YamlLoader.load(config.excluded_urls_path, default: [], raise_on_error: true) if can_exclude

      if @dry_run
        puts "[dry-run] Would remove #{related_files.length + tail_files.length + engine_record.length} file(s) and history entry."
        puts "[dry-run] Would also exclude #{episode_urls.length} URL(s)." if @exclude && can_exclude
        puts "[dry-run] Would regenerate the site." if regenerate
        labels = VocabCache.for_config(config).first_seen_by(target_base).size
        puts "[dry-run] Would clear #{labels} first_seen label(s) in vocab_cache.yml." if labels.positive?
        return 0
      end

      # Confirm — offer exclude option for language episodes
      if can_exclude
        $stdout.write "Proceed (x also excludes episode URL from future processing)? [y/N/x] "
      else
        $stdout.write "Proceed? [y/N] "
      end
      $stdout.flush
      answer = $stdin.gets&.strip&.downcase
      unless %w[y x].include?(answer)
        puts "Aborted."
        return 0
      end

      do_exclude = @exclude || answer == "x"

      # Delete files
      (related_files + tail_files + engine_record).each do |f|
        File.delete(f)
      end

      # Remove history entry (atomic write) — prefer basename match, fall back to positional
      removed = history.remove_by_basename!(target_base) || history.remove_by_date!(date, suffix_index)

      # Remove LingQ tracking entry for this episode
      remove_upload_tracking(config, target_base)

      # Exclude episode URLs from future processing
      if do_exclude && can_exclude
        exclude_episode_urls(config, episode_urls)
      end

      title = removed ? "\"#{removed['title']}\"" : target_base
      suffix = do_exclude && can_exclude ? " (excluded)" : ""
      puts "\u2713 Scrapped #{related_files.length + tail_files.length + engine_record.length} file(s): #{title}#{suffix}"
      if regenerate
        puts "Site regenerated without it (local; the next sync removes the served copies)." if regenerate_site(config)
      end
      forget_in_vocab_cache(config, target_base)
      0
    end

    private

    # Returns [base_name, date_string, suffix_index] or nil on error.
    def resolve_target(config, episodes_dir)
      if @episode_id
        resolve_by_id(episodes_dir)
      else
        resolve_latest(episodes_dir)
      end
    end

    def resolve_by_id(episodes_dir)
      # Parse episode_id: "2026-03-31" or "2026-03-31b"
      date, suffix = EpisodeNaming.parse_episode_id(@episode_id)
      unless date
        $stderr.puts "Invalid episode identifier '#{@episode_id}' — expected YYYY-MM-DD or YYYY-MM-DD[a-z]"
        return nil
      end

      suffix_index = EpisodeNaming.index_for(suffix) || 0
      base = EpisodeNaming.basename_for(@podcast_name, date, suffix)

      # Verify the episode exists.
      if EpisodeArtifacts.for_basename(episodes_dir, base).empty?
        $stderr.puts "No files found matching '#{base}' in #{episodes_dir}"
        return nil
      end

      [base, date, suffix_index]
    end

    def resolve_latest(episodes_dir)
      all_mp3s = EpisodeFiltering.all_episodes(episodes_dir)
        .select { |f| File.basename(f).start_with?("#{@podcast_name}-") }
        .sort

      if all_mp3s.empty?
        $stderr.puts "No episodes found for '#{@podcast_name}'"
        return nil
      end

      english_pattern = EpisodeNaming.primary_basename_re(@podcast_name)
      english_mp3s = all_mp3s.select { |f| File.basename(f, ".mp3").match?(english_pattern) }

      if english_mp3s.empty?
        $stderr.puts "No base episodes found for '#{@podcast_name}'"
        return nil
      end

      latest = File.basename(english_mp3s.last, ".mp3")
      match = latest.match(english_pattern)
      date = match[1]
      suffix = match[2] || ""
      suffix_index = EpisodeNaming.index_for(suffix) || 0

      [latest, date, suffix_index]
    end

    # Find history entry by basename (preferred — survives scrapping).
    def find_history_entry(entries, basename)
      entries.find { |e| e["basename"] == basename }
    end

    # Fall back to the slot for old entries without basename, resolved
    # through the HistoryMaps mapping (P4-9, Q-44).
    def find_history_entry_by_date(entries, date, suffix_index)
      idx = EpisodeNaming.history_entry_index(entries, date, EpisodeNaming.suffix_for(suffix_index))
      idx && entries[idx]
    end

    # Extract podcast name and episode ID from a file path.
    # Recognizes: podcast-YYYY-MM-DD[a-z][_script|_transcript][.ext]
    #             podcast-YYYY-MM-DD[a-z][-lang][.ext]
    # Returns [podcast_name, episode_id] or nil.
    def resolve_from_path(path)
      parsed = EpisodeNaming.parse(File.basename(path))
      return nil unless parsed

      [parsed[:podcast], "#{parsed[:date]}#{parsed[:letter]}"]
    end

    # The site pages are built from episodes/: rebuilt, the site no longer
    # holds the episode's page and cover. The feed on disk is NOT rebuilt:
    # while it lists the scrapped guid, PodcastConfig#episode_basename keeps
    # that slot taken (P17-1), until the next sync regenerates and serves it.
    def regenerate_site(config)
      require_relative File.join(File.expand_path("../..", __dir__), "lib", "site_generator")
      SiteGenerator.new(config: config, clean: true).generate
      true
    rescue => e # skippable: the episode is gone; the next sync regenerates the site
      $stderr.puts "Warning: site regeneration failed: #{e.class}: #{e.message}"
      false
    end

    # The vocabulary cache keeps the glosses the episode paid for, without
    # naming a scrapped episode as their first (P29-7).
    def forget_in_vocab_cache(config, base_name)
      cache = VocabCache.for_config(config)
      cleared = cache.forget_episode(base_name)
      cache.save
      puts "Vocabulary cache: #{cleared} first_seen label(s) cleared." if cleared.positive?
    rescue => e # skippable: the episode is gone; a stale label is cosmetic
      $stderr.puts "Warning: vocabulary cache not updated: #{e.class}: #{e.message}"
    end

    def remove_upload_tracking(config, base_name)
      UploadTracker.for_config(config).remove(base_name)
    end

    def exclude_episode_urls(config, urls)
      path = config.excluded_urls_path
      current = YamlLoader.load(path, default: [], raise_on_error: true)
      added = urls.reject { |u| current.include?(u) }
      return if added.empty?

      current.concat(added)
      AtomicWriter.write_yaml(path, current)
      added.each { |u| puts "  Excluded: #{u}" }
    end
  end
end
