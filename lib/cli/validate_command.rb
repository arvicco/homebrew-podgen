# frozen_string_literal: true

require "optparse"

root = File.expand_path("../..", __dir__)

require_relative File.join(root, "lib", "podcast_config")
require_relative File.join(root, "lib", "podcast_validator")
require_relative File.join(root, "lib", "model_check")
require_relative File.join(root, "lib", "cli", "podcast_command")

module PodgenCLI
  class ValidateCommand
    include PodcastCommand

    def initialize(args, options)
      @options = options
      @all = false
      @allow_missing_dictionary = false
      @models = false
      OptionParser.new do |opts|
        opts.on("--models", "Also ask the vendors whether the configured chat models are served (network, a few tokens)") { @models = true }
        opts.on("--all", "Validate all podcasts") { @all = true }
        opts.on("--allow-missing-dictionary", "A missing hunspell dictionary is a warning, not an error") do
          @allow_missing_dictionary = true
        end
      end.parse!(args)
      @podcast_name = args.shift
      unless args.empty?
        raise OptionParser::ParseError, "unexpected argument(s): #{args.join(' ')}"
      end
    end

    def run
      if @all
        run_all
      elsif @podcast_name
        require_podcast!("validate") || run_single(@podcast_name) # P34-10: an unknown name exits 2, no backtrace
      else
        available = PodcastConfig.available
        $stderr.puts "Usage: podgen validate <podcast_name>"
        $stderr.puts "       podgen validate --all"
        $stderr.puts
        if available.any?
          $stderr.puts "Available podcasts:"
          available.each { |name| $stderr.puts "  - #{name}" }
        end
        return 2
      end
    end

    private

    def run_all
      podcasts = PodcastConfig.available
      if podcasts.empty?
        puts "No podcasts found."
        return 0
      end

      worst = 0
      podcasts.each_with_index do |name, idx|
        puts if idx > 0
        # --models reads the model ids from ENV, and a show's own .env is
        # loaded over it: restored, so it does not answer for the next show.
        env = ENV.to_h if @models
        code = run_single(name)
        ENV.replace(env) if env
        worst = code if code > worst
      end
      worst
    end

    def run_single(name)
      config = PodcastConfig.new(name)
      config.load_env!

      verbose = @options[:verbosity] == :verbose
      quiet = @options[:verbosity] == :quiet

      puts "Validating #{name}..." unless quiet

      result = PodcastValidator.validate(config, allow_missing_dictionary: @allow_missing_dictionary)

      unless quiet
        result.passes.each { |msg| puts "  \u2713 #{msg}" } if verbose
        result.warnings.each { |msg| puts "  \u26a0 #{msg}" }
        result.errors.each { |msg| puts "  \u2717 #{msg}" }
        puts
        puts "#{result.passes.length} passed, #{result.warnings.length} warning#{'s' unless result.warnings.length == 1}, #{result.errors.length} error#{'s' unless result.errors.length == 1}"
      end
      result.errors.each { |msg| $stderr.puts "#{name}: \u2717 #{msg}" } if quiet # -q: errors still shown (P34-10)

      model_code = @models ? report_models(config, quiet) : 0
      config_code = if !result.errors.empty?
        2
      elsif !result.warnings.empty?
        1
      else
        0
      end
      [config_code, model_code].max
    end

    # --models: one line per distinct model. A model the vendor does not
    # serve is an error (2); a vendor that could not be asked a warning (1).
    def report_models(config, quiet)
      results = ModelCheck.new(config).run
      results.each do |r|
        name = "#{r.entry.vendor} #{r.entry.model}"
        used = r.entry.used_by.join(", ")
        if quiet # -q: errors still shown (P34-10)
          $stderr.puts "#{config.name}: ✗ #{name} is not served — #{used}" if r.state == :not_served
          next
        end

        case r.state
        when :served then puts "  ✓ #{name} is served — #{used}"
        when :not_served then puts "  ✗ #{name} is not served — #{used}"
        else puts "  ⚠ #{name} could not be asked (#{r.detail}) — #{used}"
        end
      end
      return 2 if results.any? { it.state == :not_served }

      (results.any? { it.state == :unknown }) ? 1 : 0
    end
  end
end
