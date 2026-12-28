# frozen_string_literal: true

require "optparse"
require "did_you_mean"
require "fileutils"

root = File.expand_path("../..", __dir__)
require_relative File.join(root, "lib", "podcast_config")

module PodgenCLI
  # Shared helpers for CLI commands that operate on a single podcast.
  # Include in command classes that accept a podcast name argument.
  module PodcastCommand
    private

    # Validates that @podcast_name is set and exists. Prints usage and available
    # podcasts if missing or unknown. Returns exit code 2 on failure, nil on success.
    def require_podcast!(command_name)
      available = PodcastConfig.available

      unless @podcast_name
        $stderr.puts "Usage: podgen #{command_name} <podcast_name>"
        $stderr.puts
        if available.any?
          $stderr.puts "Available podcasts:"
          available.each { |name| $stderr.puts "  - #{name}" }
        end
        return 2
      end

      return nil if available.include?(@podcast_name)

      $stderr.puts "Unknown podcast: #{@podcast_name}"
      $stderr.puts
      suggest_similar(@podcast_name, available)
      $stderr.puts "Available podcasts:"
      available.each { |name| $stderr.puts "  - #{name}" }
      2
    end

    # Q-159 (11): DidYouMean's distance raises on invalid UTF-8 argv, so
    # the name is scrubbed first; the suggestion list still prints.
    def suggest_similar(name, available)
      clean = name.scrub
      close = available.select { |a| DidYouMean::Levenshtein.distance(clean, a) <= [clean.length / 3, 2].max }
      return if close.empty?

      $stderr.puts "Did you mean?"
      close.each { |c| $stderr.puts "  - #{c}" }
      $stderr.puts
    end

    # Creates and returns a PodcastConfig, calling load_env! automatically.
    def load_config!
      @config = PodcastConfig.new(@podcast_name)
      @config.load_env!
      @config
    end

    # The show's run lock (the one generate holds for its run), opened and
    # held exclusively; nil, after a message naming command_name, when a run
    # holds it. The caller closes the returned file to release it.
    def take_run_lock(command_name)
      lock_path = File.join(File.dirname(@config.episodes_dir), "run.lock")
      FileUtils.mkdir_p(File.dirname(lock_path))
      lock = File.open(lock_path, File::RDWR | File::CREAT, 0o644)
      return lock if lock.flock(File::LOCK_EX | File::LOCK_NB)

      lock.close
      $stderr.puts run_lock_refusal(command_name, lock_path)
      nil
    end

    # The one wording for a refusal on a held run lock (P37-9): generate,
    # revocab, vocab edit and vocab clear all take it, so it names each.
    def run_lock_refusal(command_name, lock_path)
      "#{command_name} refused: a generate run, or revocab / vocab edit / vocab clear, " \
        "is in progress on '#{@podcast_name}' (it holds #{lock_path})"
    end

    # Raises if any positional args remain after expected positionals were
    # extracted. Catches typos like `-rss URL` (parsed as `--rss=ss` plus a
    # leftover `URL`) and stray words like `generate <pod> extra_arg`.
    def reject_leftover_args!(args)
      return if args.empty?
      raise OptionParser::ParseError, "unexpected argument(s): #{args.join(' ')}"
    end
  end
end
