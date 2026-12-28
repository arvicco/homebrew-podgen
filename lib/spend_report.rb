# frozen_string_literal: true

require_relative "claude_models"

# P37-4: sums the spend drivers a show's run logs already carry, per step
# (the log tag of the agent that made the call): API tokens with the model the
# step last named in the run ("... with <model>"), Claude dollars at
# ClaudeModels::PRICES, and TTS characters. Read only. A usage-shaped line
# that does not parse is counted, never guessed; tokens whose model the log
# does not name, or names without a price, are summed but not priced.
class SpendReport
  Row = Struct.new(:step, :model, :calls, :input, :output, :cache_write, :cache_read, :chars, :dollars) do
    def tts? = !chars.nil?
  end

  NO_MODEL = "(not logged)"
  RUN_START_RE = /\APodcast Agent started for '/
  LINE_RE = /\A\[[^\]]*\] (?:\[([^\]]+)\] )?(.*)\z/
  MODEL_RE = /\bwith ([a-z][a-z0-9.]*(?:-[a-z0-9.]+)+)(?: \([a-z]+\))?\z/
  USAGE_RE = /\A\s*Input: (\d+) tokens \| Output: (\d+) tokens\z/
  CACHE_RE = /\A\s*Cache create: (\d+) \| Cache read: (\d+)\z/
  TTS_RE = /\ASynthesizing segment \d+\/\d+: .* \((\d+) chars\)\z/
  CANDIDATE_RE = /\A\s*(?:Input:|Cache create:)/

  attr_reader :rows, :runs, :total_runs, :files, :unparsed, :unpriced

  def initialize(log_dir:, last: nil)
    @files = Dir.glob(File.join(log_dir, "*.log")).sort
    all = @files.flat_map { |f| split_runs(File.readlines(f, chomp: true)) }
    @total_runs = all.length
    @runs = last ? all.last(last) : all
    @rows = {}
    @unparsed = 0
    @unpriced = 0
    @runs.each { |lines| read_run(lines) }
  end

  def total_dollars = @rows.each_value.sum { |r| r.dollars || 0 }

  def total_chars = @rows.each_value.sum { |r| r.chars || 0 }

  private

  # A run starts at the generate start line; lines before the first one in a
  # file belong to that file's first run.
  def split_runs(lines)
    runs = [[]]
    started = false
    lines.each do |line|
      if line[LINE_RE, 2]&.match?(RUN_START_RE)
        runs << [] if started
        started = true
      end
      runs.last << line
    end
    runs.reject(&:empty?)
  end

  def read_run(lines)
    models = {}
    last_usage = {}
    lines.each do |line|
      m = LINE_RE.match(line) or next
      tag, msg = m[1], m[2]
      next unless tag

      if (model = msg[MODEL_RE, 1])
        models[tag] = model
      elsif (u = USAGE_RE.match(msg))
        last_usage[tag] = add_usage(tag, models[tag], u[1].to_i, u[2].to_i)
      elsif (c = CACHE_RE.match(msg))
        row = last_usage.delete(tag)
        row ? add_cache(row, models[tag], c[1].to_i, c[2].to_i) : @unparsed += 1
      elsif tag == "TTSAgent" && msg.start_with?("Synthesizing segment")
        chars = msg[TTS_RE, 1]
        chars ? add_chars(tag, chars.to_i) : @unparsed += 1
      elsif msg.match?(CANDIDATE_RE)
        @unparsed += 1
      end
    end
  end

  def row(step, model)
    @rows[[step, model]] ||= Row.new(step, model, 0, 0, 0, 0, 0, nil, nil)
  end

  def add_usage(tag, model, input, output)
    r = row(tag, model || NO_MODEL)
    r.calls += 1
    r.input += input
    r.output += output
    price(r, model, input: input, output: output)
    r
  end

  def add_cache(r, model, write, read)
    r.cache_write += write
    r.cache_read += read
    dollars = model && ClaudeModels.cost(model, input: 0, output: 0, cache_write: write, cache_read: read)
    r.dollars = (r.dollars || 0) + dollars if dollars
  end

  # Claude models are priced; a Claude call with no logged or unpriced model
  # is counted as unpriced. Other vendors' tokens are listed only.
  def price(r, model, input:, output:)
    return if model && !model.start_with?("claude")

    dollars = model && ClaudeModels.cost(model, input: input, output: output)
    if dollars
      r.dollars = (r.dollars || 0) + dollars
    else
      @unpriced += 1
    end
  end

  def add_chars(tag, chars)
    r = @rows[[tag, nil]] ||= Row.new(tag, nil, 0, 0, 0, 0, 0, 0, nil)
    r.calls += 1
    r.chars += chars
  end
end
