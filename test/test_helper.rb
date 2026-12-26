# frozen_string_literal: true

require "bundler/setup"

# Coverage is opt-in (COVERAGE=1) so everyday test runs stay fast.
# Must start before any lib/ file is required or its lines won't count.
if ENV["COVERAGE"] && !ENV["COVERAGE"].empty?
  require "simplecov"
  SimpleCov.start do
    add_filter %r{\A/(test|scripts|vendor)/}
    enable_coverage :branch
  end
end

# Real credentials belong to the keyed tier only. A run that includes
# test/api loads .env; every other run (the gate tiers) keeps its
# placeholders and refuses outbound connections.
KEYED_TEST_RUN = ([$PROGRAM_NAME] + ARGV).any? { |arg| arg.include?("test/api/") }
if KEYED_TEST_RUN
  require "dotenv/load"
else
  require_relative "support/network_tripwire"
end
# The owner-action guard (lib/cli.rb) keys on CLAUDECODE; tests set it explicitly.
ENV.delete("CLAUDECODE")
ENV.delete("PODGEN_OWNER")
require "minitest/autorun"
require "tmpdir"
require "fileutils"

ROOT = File.expand_path("..", __dir__)
$LOAD_PATH.unshift(File.join(ROOT, "lib"))

# Unit files set placeholder keys process-wide; a full `rake test` loads
# them beside test/api, so a placeholder value counts as absent (Q-86).
PLACEHOLDER_ENV_VALUE = /\A(test|fake|dummy|placeholder)[-_]?/i

def skip_unless_env(*keys)
  missing = keys.reject { |k| ENV[k] && !ENV[k].empty? && !ENV[k].match?(PLACEHOLDER_ENV_VALUE) }
  skip "Missing env: #{missing.join(', ')}" unless missing.empty?
end

def skip_unless_command(cmd)
  skip "#{cmd} not found" unless system("which #{cmd} > /dev/null 2>&1")
end

# Reset the ambient logger between tests so a logger that points at a
# tmpdir-backed log path can't leak into the next test (which may have
# already torn down the tmpdir).
require_relative "../lib/logger"
module ResetAmbientLogger
  def before_setup
    super
    PodcastAgent.logger = nil
  end
end
Minitest::Test.include(ResetAmbientLogger)
