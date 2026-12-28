# Podcast Agent (podgen)

Fully autonomous podcast generation pipeline with two modes, plus a standalone TTS pronunciation tool:

- **News pipeline**: Picks topics, researches them across configurable sources, writes and reviews a script, generates audio via TTS, assembles a final MP3, and translates and voices the episode in every configured language.
- **Language pipeline**: Downloads episodes from RSS feeds, local MP3 files (`--file`), or YouTube videos (`--url`), strips intro/outro music and unwanted segments, transcribes (OpenAI, ElevenLabs Scribe or Groq — several engines can be reconciled), annotates vocabulary, and produces a clean MP3 + transcript with timestamps, subtitles and a video for YouTube.
- **tell**: Interactive TTS pronunciation tool with auto-translation and grammatical glossing for language learning.

Runs on a daily schedule with zero human involvement: launchd jobs generate, publish (Cloudflare R2, LingQ, YouTube) and announce (X) episodes, and `podgen status` reports whether every scheduled show is still producing.

## Prerequisites

- **Ruby 3.4+** (tested with Ruby 4.0)
- **Homebrew** (macOS)
- **System tools** (macOS):
  - Required: `brew install ffmpeg yt-dlp imagemagick librsvg`
  - Optional: `brew install espeak-ng icu4c` (IPA pronunciation, cognate transliteration)
- **API accounts** (news pipeline):
  - [Anthropic](https://console.anthropic.com/) — Claude API for script generation (also powers Claude Web Search source)
  - [Exa.ai](https://exa.ai/) — research/news search (default source)
  - [ElevenLabs](https://elevenlabs.io/) — text-to-speech
- **API accounts** (language pipeline):
  - [OpenAI](https://platform.openai.com/) — Whisper transcription

## Installation

### Via Homebrew (macOS)

```bash
brew tap arvicco/podgen
brew install podgen
```

This installs the `podgen` command and creates a project skeleton at `~/.podgen`. Edit `~/.podgen/.env` to add your API keys.

### From source

```bash
git clone https://github.com/arvicco/homebrew-podgen.git podgen && cd podgen
bundle install
cp .env.example .env
```

Edit `.env` and fill in your API keys:

```
ANTHROPIC_API_KEY=sk-ant-...
ELEVENLABS_API_KEY=...
ELEVENLABS_VOICE_ID=...       # See: https://elevenlabs.io/app/voice-library
EXA_API_KEY=...
BLUESKY_HANDLE=...            # Optional: your-handle.bsky.social
BLUESKY_APP_PASSWORD=...      # Optional: https://bsky.app/settings/app-passwords
SOCIALDATA_API_KEY=...        # Optional: https://socialdata.tools
OPENAI_API_KEY=...            # Required for language pipeline (Whisper transcription) and `translator: openai` languages
OPENAI_TRANSLATION_MODEL=gpt-6.2-sol # Optional: OpenAI translation model for `translator: openai` languages (default: gpt-6.2-sol)
WHISPER_MODEL=gpt-transcribe          # Optional: OpenAI transcription model (default: gpt-transcribe; whisper-1 and the gpt-4o transcribe models are retired 2027-02-26)
GROQ_API_KEY=...              # Optional: Groq transcription engine (language pipeline)
GROQ_WHISPER_MODEL=whisper-large-v3   # Optional: Groq Whisper model (default: whisper-large-v3)
GEMINI_API_KEY=...            # Optional: Gemini transcription engine `gemi` (language pipeline)
GEMINI_TRANSCRIBE_MODEL=gemini-transcribe-1 # Optional: Gemini transcription model (default: gemini-transcribe-1)
LINGQ_API_KEY=...             # Optional: LingQ upload (language pipeline)
YOUTUBE_BROWSER=chrome        # Optional: browser for yt-dlp cookie auth (default: chrome)
CLAUDE_OPUS_MODEL=...         # Optional: override the opus line (script, topics, translation, review, transcript reconciliation, Tell gloss)
CLAUDE_SONNET_MODEL=...       # Optional: override the sonnet line (descriptions, vocabulary, subtitle reconciliation, cover ranking, Tell translation)
CLAUDE_HAIKU_MODEL=...        # Optional: override the haiku line (web search source, language detection)
CLAUDE_MODEL=...              # Optional: alias of CLAUDE_OPUS_MODEL (no longer steers Tell translation)
CLAUDE_<ROLE>_MODEL=...       # Optional: per-role override beats the line, e.g. CLAUDE_VOCAB_MODEL, CLAUDE_SCRIPT_MODEL,
                              #   CLAUDE_RECONCILER_MODEL (subtitles), CLAUDE_WEB_MODEL — roles in lib/claude_models.rb
CLAUDE_EFFORT_<ROLE>=low      # Optional: effort level (low|medium|high) for a role, resolved by ClaudeModels.effort(role).
                              #   Default policy: DESCRIPTION and LANGUAGE_DETECT (short outputs) at low; every other role
                              #   omits the parameter (API default). An invalid value warns and omits. Every Claude call site
                              #   passes it through (structured-output calls keep their format beside it).
                              #   Effort assumes the resolved model accepts output_config.effort; with a pinned model that
                              #   rejects it, DescriptionAgent falls back to the original text (or no generated title/description) and WordStats picks the first
                              #   candidate language, with only a non-fatal warning in the log. Set the override to
                              #   `default` (or `none`/`off`) to turn effort off for that role without a warning.
ELEVENLABS_MODEL_ID=eleven_multilingual_v2  # Optional: ElevenLabs TTS model
ELEVENLABS_OUTPUT_FORMAT=mp3_44100_128      # Optional: ElevenLabs output format
ELEVENLABS_SCRIBE_MODEL=scribe_v3           # Optional: ElevenLabs transcription model (default: scribe_v3)
```

### Project root resolution

podgen looks for its project directory (`podcasts/`, `.env`, `output/`) in this order:

1. **Current directory** — if CWD contains a `podcasts/` folder
2. **`$PODGEN_HOME`** — if the environment variable is set
3. **`~/.podgen`** — default for Homebrew installs
4. **Code location** — fallback for git clone usage

## Usage

```bash
podgen <command> [options]
```

Or run directly with Ruby:

```bash
ruby bin/podgen <command> [options]
```

### Commands

| Command                               | Description                                              |
| ------------------------------------- | -------------------------------------------------------- |
| `podgen generate <podcast>`           | Run the pipeline (news or language)                      |
| `podgen translate <podcast>`          | Translate existing episodes to new languages             |
| `podgen voice <podcast> [date]`       | Re-voice an episode from saved script JSON (recover from TTS failure) |
| `podgen render <podcast> [date]`      | Re-render script markdown from saved JSON (after `## Links` change) |
| `podgen scrap <podcast> [date]`       | Remove episode files, outro tail, history entry and site page (default: latest) |
| `podgen move <podcast> <from> <to>`   | Rename episode artifacts to a different date (`<from>+` = whole day) |
| `podgen exclude <podcast> <url>...`   | Skip URLs in future research and RSS episode collection  |
| `podgen rss <podcast>`                | Generate RSS feed from existing episodes                 |
| `podgen site <podcast>`               | Generate static HTML website                             |
| `podgen publish <podcast>`            | Publish to Cloudflare R2, LingQ, or YouTube              |
| `podgen unpublish <podcast>`          | Remove podcast from R2 or delete YouTube videos          |
| `podgen tweet <podcast> <episode>`    | Tweet about a specific episode                           |
| `podgen stats <podcast>`              | Show podcast statistics and download analytics           |
| `podgen analytics <sub>`              | Manage Cloudflare analytics Worker                       |
| `podgen validate <podcast>`           | Validate config and output                               |
| `podgen validate <podcast> --models`  | Also send one minimal request to each configured chat model |
| `podgen status [podcast]`             | One-line OK/OLD/WARN/DORMANT/UNPUBLISHED verdict per podcast (exit 1 if any OLD/WARN); `--changes-since FILE` prints only what changed |
| `podgen list`                         | List available podcasts                                  |
| `podgen add <podcast> <url>`          | Queue a priority link for the next episode               |
| `podgen links <podcast>`              | List or manage queued priority links                     |
| `podgen vocab <sub> <podcast>`        | Known vocabulary (`add`/`remove`/`list`/`review`) and cached glosses (`edit`) |
| `podgen revocab <podcast> [episode]`  | Re-annotate vocabulary on transcripts                    |
| `podgen reformat <podcast> [episode]` | Reformat transcripts (paragraph breaks, cleanup)         |
| `podgen cover <podcast> [date]`       | Generate episode cover images (use --title, --image flags) |
| `podgen regen <podcast> [date]`       | Regenerate .mp4 / .srt / reconciled timestamps for an existing episode |
| `podgen fork <old> <new>`             | Fork podcast into a new namespace                        |
| `podgen test <name>`                  | Run a component test (research, hn, rss, tts, etc.)      |
| `podgen schedule <podcast>`           | Install, remove, or inspect a daily launchd scheduler    |
| `podgen uploads <pods>`               | Per-pod regen + R2 + LingQ, then a YouTube batch across pods (`--mode`, `--max`) |
| `podgen youtube-auth`                 | Renew the YouTube consent from a terminal while the stored token is still valid |
| `podgen init <podcast>`               | Initialize a new podcast (skeleton or from existing) |
| `podgen backup`                       | Write one encrypted archive of this installation; `--verify <file>` proves one restorable ([Backup and restore](#backup-and-restore)) |
| `podgen restore <file>`               | Restore a backup archive into this or another machine (`--into`, `--dry-run`, `--force`) |

Per-command flags are documented in the dedicated sections below (e.g. [Generate command](#generate-command-options), [Publish command](#publishing-to-cloudflare-r2)).


### Selecting an episode

`voice`, `render`, `translate`, `scrap`, and `cover` accept an episode date either as `--date` or as a trailing positional argument — the two forms are interchangeable. Recognized date shapes (all with an optional lowercase suffix `[a-z]` for multi-episode days):

| Form         | Example       | Resolves to                          |
| ------------ | ------------- | ------------------------------------ |
| `YYYY-MM-DD` | `2026-03-31`  | as-is                                |
| `YYYYMMDD`   | `20260331`    | as-is                                |
| `MM-DD`      | `03-31`       | current year                         |
| `MMDD`       | `0331`        | current year                         |
| `DD` / `D`   | `31`, `5`     | current year + current month         |

```bash
podgen voice fulgur_news 2026-04-26          # positional, full ISO
podgen voice fulgur_news --date 2026-04-26   # equivalent
podgen render fulgur_news 0426               # short — current year
podgen scrap fulgur_news 26b                 # short — current year/month, suffix "b"
```

`voice`, `render`, `translate`, and `regen` also accept `--last N` (most recent N episodes), which is mutually exclusive with a date.


### Global flags

| Flag            | Description                                                              |
| --------------- | ------------------------------------------------------------------------ |
| `-v, --verbose` | Verbose output                                                           |
| `-q, --quiet`   | Suppress terminal output (errors still shown, full detail in log file)   |
| `--dry-run`     | Validate config and skip API calls + file output (a run log may still be written). Honoured by `generate`, `translate`, `scrap`, `publish` (still regenerates the local feed and site), `list`, `reformat`, `revocab`, `cover`, `unpublish`, `tweet`, `restore`; every other command refuses it with exit 2 and runs nothing |
| `--lingq`       | Enable LingQ upload (generate) or publish to LingQ (publish)             |
| `-V, --version` | Print version                                                            |
| `-h, --help`    | Show help                                                                |


### Examples

```bash
# Generate an episode
podgen generate ruby_world

# Dry run — validate config, no API calls
podgen --dry-run generate ruby_world

# Generate silently (for cron/launchd)
podgen --quiet generate ruby_world

# Move an episode to a different date — renames all artifacts (mp3, mp4,
# srt, scripts, transcripts, timestamps, covers, language variants) and
# updates history.yml + uploads.yml. RSS is regenerated; YouTube/LingQ
# remote URLs keep their original titles (re-publish if needed).
podgen move bajke 2026-05-16 2026-05-18                  # bare → bare (auto-suffix on collision)
podgen move bajke 2026-05-16d 2026-05-18                 # specific suffix → bare on 18th
podgen move bajke 2026-05-16d 2026-05-18c                # explicit target suffix (errors if taken)

# Whole-day form: '+' moves every episode on that day, suffixes preserved.
# Strict — any artifact at the target date is a conflict (no auto-shift).
podgen move bajke '2026-05-16+' 2026-05-18

# Scrap last episode (delete files + remove from history; its outro tail and engine record go too,
# the site is regenerated without its page, and the ids of its uploaded copies,
# which stay online, are printed before they leave uploads.yml; the listening-archive
# pair of a cut source is kept and named; the vocabulary cache keeps its glosses
# but no longer names the episode as their first)
# The feed on disk is not rewritten by scrap. A <guid> a feed has ever carried
# stays on record in output/<podcast>/feed_guids.yml, so a later episode for
# that day takes the next suffix (2026-03-15 -> 2026-03-15a), also after the
# feed was regenerated: podcast apps never see one guid with new audio.
# `move` protects the vacated day the same way.
podgen scrap ruby_world

# Scrap a specific episode by date (with optional suffix for multi-episode days)
podgen scrap ruby_world 2026-03-15b

# Scrap by file path — podcast and episode are detected automatically
podgen scrap output/lahko_noc/episodes/lahko_noc-2026-02-23_transcript.md

# Scrap and also add the source URL to the excluded list (language pipeline)
podgen scrap lahko_noc 2026-04-07 --exclude

# Preview what scrap would remove (no changes)
podgen --dry-run scrap ruby_world

# Exclude URLs from future episodes (news research + language RSS collection)
podgen exclude ruby_world https://example.com/already-covered
podgen exclude lahko_noc https://feed.example.com/ep1 https://feed.example.com/ep2

# Interactively pick RSS episodes to exclude (language pipeline)
podgen exclude lahko_noc --rss rtvslo --ask      # next 5 from feed matching "rtvslo"
podgen exclude lahko_noc --rss rtvslo --ask 10   # next 10 from that feed

# List all configured podcasts
podgen list

# Generate RSS feed
podgen rss ruby_world

# Generate static HTML website
podgen site ruby_world

# Regenerate site from scratch
podgen site ruby_world --clean

# Publish to Cloudflare R2 (auto-regenerates RSS + site)
podgen publish ruby_world

# Dry-run publish (see what would sync)
podgen --dry-run publish ruby_world

# Process a local MP3 through the language pipeline
podgen generate lahko_noc --file ~/Downloads/story.mp3

# Local MP3 with custom title and intro trimming (seconds or min:sec)
podgen generate lahko_noc --file story.mp3 --title "The Three Bears" --skip 1:20

# Local MP3 with custom cover image for LingQ (persisted with episode)
podgen generate lahko_noc --file story.mp3 --lingq --image cover.png

# Local MP3 with title-overlay cover generation
podgen generate lahko_noc --file story.mp3 --lingq --base-image cover.jpg

# Process a YouTube video through the language pipeline
podgen generate lahko_noc --url "https://youtube.com/watch?v=abc123"

# YouTube video with custom title and LingQ upload
podgen generate lahko_noc --url "https://youtube.com/watch?v=abc123" --title "The Fox" --lingq

# Publish episodes to LingQ (bulk upload with tracking)
podgen publish lahko_noc --lingq

# Preview what would be uploaded to LingQ
podgen publish lahko_noc --lingq --dry-run

# Publish to every configured target (R2 + LingQ + YouTube) in one shot.
# Unconfigured targets are skipped silently with a one-line note; failures
# in one target don't halt the others. Exit code is the worst per-target code;
# any failed episode upload makes a target's code 1.
podgen publish lahko_noc --all
podgen publish lahko_noc 2026-05-30 --all --force        # specific episode, force re-upload everywhere
# The episode accepts the same date forms as voice/translate (YYYY-MM-DD[a-z],
# YYYYMMDD, MM-DD, MMDD, DD = this month) or a full basename (lahko_noc-2026-05-30a);
# it names exactly one episode, and an id matching none fails the run (exit 1).

# Run a component test
podgen test hn
```

### Generate command options

`podgen generate <podcast>` accepts the following flags. Some apply to both pipelines, others are pipeline-specific.

| Flag                | Description                                                                  |
| ------------------- | ---------------------------------------------------------------------------- |
| `--date YYYY-MM-DD` | Episode date (default: today). Useful for backfilling missed days. Short forms as in the other commands: `YYYYMMDD`, `MM-DD`, `MMDD`, `DD` (current year/month); no slot letter |
| `--dry-run`         | Validate config and skip API calls + file output                             |
| `--lingq`           | Upload to LingQ after generation (language pipeline)                         |
| `--youtube`         | Upload to YouTube after generation (language pipeline)                       |
| `--force`           | Process even if the episode is already in history                            |

News pipeline only:

| Flag             | Description                                                                              |
| ---------------- | ---------------------------------------------------------------------------------------- |
| `--from-script`  | DEPRECATED: prefer `podgen voice <pod> [--lang LANG]`. Skip topics/research/script/review; re-voice from saved JSON. |

**Recovering from a partial pipeline failure** (e.g. TTS fails for one language after the script is already generated): prefer the per-stage commands. Each stage reads the previous stage's persisted artifact and is idempotent, so failures don't lose work or tokens. The canonical artifact is the JSON sibling of `<basename>[_<lang>]_script.md`; for older episodes that pre-date the JSON, the markdown is parsed back (inline source links recovered from bullet lists; bottom-mode "More info" sections recovered as script-level sources).

```bash
# Just retry the failed Japanese voicing — script + translation already on disk
# (no date: every episode of today that has a script)
podgen voice fulgur_news --lang jp

# Re-voice everything for a specific date (e.g. after switching voice_id)
podgen voice fulgur_news 2026-04-26 --force

# Re-render markdown views after changing ## Links config (free, no API calls)
podgen render fulgur_news 0426
```

`podgen voice` and `podgen translate` read `history.yml` strictly before any paid call: an empty or unreadable file stops them with exit 1 and nothing voiced. A voiced language whose history entry cannot be written (no entry for the episode, a write error) is logged as an `ERROR History not updated (...)` line and fails the run with exit 1, as a failed language does (`translate` now exits 1 when any language failed, like `voice`). `podgen reformat` ends with a tally, `reformatted N, skipped N, failed N (<episodes>)`, and exits 1 when any transcript failed. `voice`, `translate` and `render` log to `logs/<podcast>/<podcast>-<date>-<command>.log`, apart from the generate run logs.

`--from-script` still works for backwards compatibility (it now reads the canonical JSON when present), but emits a deprecation notice pointing at `podgen voice`. It belongs to the news pipeline: on a language podcast it is refused.

Language pipeline only:

| Flag                | Description                                                                  |
| ------------------- | ---------------------------------------------------------------------------- |
| `--file PATH`       | Local MP3 to process (skips RSS fetch)                                       |
| `--url URL`         | YouTube video URL (downloads via yt-dlp; mutually exclusive with `--file`)   |
| `--rss FILTER`      | Pick a specific RSS feed by URL substring (when multiple feeds configured)   |
| `--title TEXT`      | Override episode title (default: feed/file/YouTube title)                    |
| `--skip N`          | Seconds or `min:sec` to skip from start (`--skip-intro` is an alias)         |
| `--cut N`           | Seconds (relative) or `min:sec` (absolute) to cut from end                   |
| `--snip INTERVALS`  | Remove interior segments — see [Snip format](#snip-format)                   |
| `--ask-trim`        | Opens a QuickTime preview (frontmost, auto-playing — scrub to find boundaries) and prompts for skip/cut; `x` to exclude. Preview closes when the prompts finish |
| `--ask-nothing`     | Cut at the automatic story boundaries and never prompt (unattended) — see [Automatic story trimming](#automatic-story-trimming) |
| `--ask-review [N]`  | The same automatic cut; when it is rated under N (0-100; default: the show's `trim_review`, else 80), review it at one prompt with the preview open |
| `--autotrim`        | Enable outro auto-detection from word timestamps                             |
| `--no-skip`         | Disable skip even when configured                                            |
| `--no-cut`          | Disable cut even when configured                                             |
| `--no-autotrim`     | Disable autotrim even when configured                                        |
| `--image PATH`      | Cover: file path, `thumb` (YouTube), `last` (latest ~/Desktop screenshot), or `auto` (web search ranked by Claude vision) |
| `--base-image PATH` | Base image for title-overlay cover generation                                |
| `--include WORDS`   | Force-include these vocabulary lemmas (comma-separated) in the annotation   |

`--skip-intro`, `--cut-outro` and `--ask-skip` are aliases of `--skip`, `--cut` and `--ask-trim`. `--skip`/`--cut`/`--autotrim` override per-feed and `## Audio` config. The `--no-*` variants force-disable a setting that would otherwise apply. These options belong to the language pipeline: given to a news podcast, `generate` refuses the run with `--<option> is only supported for language pipeline podcasts` before any API call.

## First Run

```bash
podgen generate <podcast_name>
```

### News pipeline (default)

1. Topics — Claude turns the guidelines (and `queue.yml` fallbacks) into today's topics, each with a short keyword query for Hacker News
2. Research — every enabled source runs per topic (Exa, Hacker News, RSS, Claude web search, Bluesky, X); results are merged, deduplicated and cached for 24 h; a topic with no findings is dropped with a warning, and when no topic has any the run fails before a script is written; queued priority links are added
3. Script — Claude writes the episode from the research, following `## Format`, `## Tone` and `## Links`. A `Target length: N–M minutes` line in the guidelines becomes a spoken-character budget in the prompt (about 14.4 characters per second, less about 20 s of jingles and pauses: 11–13 minutes is about 9,200–10,900 characters), and a script outside it draws a review WARNING. The prompt also lists the last 5 episodes' titles, segment names and closing first sentences (from each `*_script.json`) so the closing varies and a continuing story leads with what is new
4. Review — deterministic checks plus an AI review against the research (see [Script review](#script-review)); blockers send the script back for a rewrite, warnings are logged and kept
5. Voice — ElevenLabs TTS per segment, with the pronunciation dictionary applied
6. Assemble — intro/outro jingles, loudness normalization, 128 kbps mono MP3 (the rate the TTS voices arrive at; the language pipeline writes 192 kbps) with ID3 title/artist
7. Per extra language: translate the reviewed script (Claude or OpenAI), then voice and assemble again with that language's voice

Measured on a four-language episode (2026-10-12): the English MP3 is ready about 8 minutes after the start (two review rounds), each additional language takes 5–6 minutes more.

Output: `output/<podcast>/episodes/<name>-YYYY-MM-DD.mp3` (10–15 min, ~10–14 MB at 128 kbps) plus `<name>-YYYY-MM-DD_script.json` / `.md`, and `-<lang>` siblings per language

### Language pipeline

1. Fetch the latest episode from configured RSS feeds, a local MP3 (`--file`), or a YouTube video (`--url`); episodes already in history, excluded URLs and episodes outside `min_length`/`max_length` are skipped
2. Download and strip intro/outro/interior segments via unified trimming (outro auto-detection requires `--autotrim`; `--ask-trim` previews the audio and prompts)
3. Transcribe with the configured engines (`open` = OpenAI, `elab` = ElevenLabs Scribe, `groq` = Groq Whisper, `gemi` = Gemini Transcribe); with several engines Claude reconciles them into one transcript, with YouTube captions as a tiebreaker when available. The proper names of the episode's title and description are sent to the engines as key terms (`keywords` for `gpt-transcribe`, `keyterms` for Scribe, which bills them as a 20% surcharge; nothing to Groq, to Gemini Transcribe or to older OpenAI models); the merge gets the title and description themselves. Names are capitalised words or word runs that do not open the title or a sentence (an opening run of two or more words counts), at most 30 terms of up to 5 words and 50 characters; an episode without such names sends exactly the request it sent before
4. Clean the episode title and description (or generate a description from the transcript for local files) via Claude (sonnet line)
5. Assemble with custom intro/outro jingles + loudness normalization
6. Annotate vocabulary (`## Vocabulary`), write word timestamps and `.srt` subtitles, render the `.mp4` for YouTube, and resolve the episode cover
7. Optionally upload to LingQ (`--lingq`) and YouTube (`--youtube`)

Output: `output/<podcast>/episodes/<name>-YYYY-MM-DD.mp3` + `<name>-YYYY-MM-DD_transcript.md`, `_timestamps.json`, `.srt`, `.mp4` and the cover. Each engine's raw text, its model id and any engine error are kept in `output/<podcast>/engine_transcripts/<name>-YYYY-MM-DD.json` (outside `episodes/`: never in the feed, the site or the R2 sync; included in `podgen backup`; removed by `scrap`, renamed by `move`); the YouTube step's re-transcription for subtitles adds its engine to the same file

## Creating a Podcast

1. Create a directory under `podcasts/`:

```bash
mkdir -p podcasts/my_podcast
```

2. Add `podcasts/my_podcast/guidelines.md` with your format, tone, and topic preferences (see `podcasts/ruby_world/guidelines.md` for an example).
3. Add `podcasts/my_podcast/queue.yml` with fallback topics:

```yaml
topics:
  - AI developer tools and agent frameworks
  - Ruby on Rails ecosystem updates
```

4. Optionally add per-podcast voice/model overrides in `podcasts/my_podcast/.env`.
5. A language show with a `## Vocabulary` section needs `brew install hunspell` and the hunspell dictionary for its `language` (`ruby scripts/install_hunspell_dicts.rb <lang>`; `--check` reports what is missing). Without it inflected forms are neither bolded nor counted: `podgen validate` fails (`--allow-missing-dictionary` makes it a warning; a language with no dictionary mapping at all only warns, as there is nothing to install), the run logs one counted warning and `podgen status` names the show until the files exist.

## Customizing

### Podcast Guidelines

Edit `podcasts/<name>/guidelines.md` to change format, tone, length, and content rules. The script agent follows these strictly. HTML comments (`<!-- ... -->`) are stripped before parsing, so you can use them to temporarily disable config entries (e.g. languages, sources).

All config sections follow the same list rules: items are `- key: value` lines (indentation and extra spaces after `-` are fine); a trailing ` # note` is stripped; a Markdown autolink `[url](url)` is unwrapped to the bare url; a repeated key keeps the last value (the `language` and engine lists keep every entry); a bare `- key` with no value, or a nested `  - item` under an entry that takes none, is ignored and reported by `podgen validate`. Typos are reported the same way (`validate` warnings, also printed by `generate`; the run is not stopped): an unknown key in a config section, an unknown inline option on a `language` entry or an `rss` feed line, a value outside a key's allowed set (e.g. `- privacy: Public`, `- level: B3`, `- show_transcript: no`), and a `## ` heading that is a near miss of one podgen reads (`## Vocabluary`, `## Youtube`, `## Sources:`). Headings must match exactly; a near-miss section is not read.

### Topics

Edit `podcasts/<name>/queue.yml`:

```yaml
topics:
  - AI developer tools and agent frameworks
  - Ruby on Rails ecosystem updates
  - Interesting open source releases this week
```

### Voice & Model

Configure in `.env`:

```
ELEVENLABS_MODEL_ID=eleven_multilingual_v2    # Default TTS model (long-form stable)
ELEVENLABS_VOICE_ID=cjVigY5qzO86Huf0OWal     # Eric - Smooth, Trustworthy
CLAUDE_OPUS_MODEL=                             # Opus-line override (script generation etc.); defaults in lib/claude_models.rb
```

Per-podcast override of the TTS model goes in `## Audio`:

```markdown
## Audio
- tts_model: eleven_v3        # opt in to ElevenLabs v3 for this podcast
```

Precedence: per-podcast `tts_model` → `ELEVENLABS_MODEL_ID` env → `eleven_multilingual_v2` default. Per-model character limits (used for chunking) are tracked in `TTSAgent::MODEL_MAX_CHARS` (`eleven_v3` → 4500, others → 9500).

### Intro/Outro Music

Drop MP3 files into each podcast's directory:

- `podcasts/<name>/intro.mp3` — played before the first segment (3s fade-out)
- `podcasts/<name>/outro.mp3` — played after the last segment (2s fade-in)

Both are optional per podcast. The pipeline skips them if the files don't exist.

### Pronunciation Dictionary

If ElevenLabs mispronounces certain terms (acronyms, proper nouns, technical jargon), you can add a pronunciation dictionary to correct them.

Create `podcasts/<name>/pronunciation.pls` with alias rules:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<lexicon version="1.0"
    xmlns="http://www.w3.org/2005/01/pronunciation-lexicon"
    alphabet="ipa" xml:lang="en-US">

  <lexeme>
    <grapheme>UTXO</grapheme>
    <alias>you tee ex oh</alias>
  </lexeme>

  <lexeme>
    <grapheme>sats</grapheme>
    <alias>sahts</alias>
  </lexeme>

</lexicon>
```

- The dictionary is automatically uploaded to ElevenLabs on the first TTS run
- Changes are detected via SHA256 and re-uploaded automatically
- **Alias rules** (recommended): replace the written word with a phonetic respelling — works with all ElevenLabs models
- **IPA phoneme rules**: specify exact pronunciation via IPA symbols — only works with `eleven_flash_v2`/`eleven_turbo_v2`/`eleven_monolingual_v1`
- Case-sensitive: `Bitcoin` and `bitcoin` are separate entries
- See `docs/pronunciation.md` for the full PLS format guide, IPA reference, and tips

### Research Sources

Research is modular — each podcast can enable different sources via a `## Sources` section in its `guidelines.md`. If the section is omitted, only Exa.ai is used (backward compatible).

Available sources:

| Source      | Key          | API needed                  | Cost/run     | Description                  |
| ----------- | ------------ | --------------------------- | ------------ | ---------------------------- |
| Exa.ai      | `exa`        | EXA_API_KEY                 | ~$0.03       | AI search (default category) |
| Hacker News | `hackernews` | None                        | $0           | HN Algolia by topic keywords |
| RSS feeds   | `rss`        | None                        | $0           | Any RSS/Atom feed            |
| Claude Web  | `claude_web` | ANTHROPIC_API_KEY           | ~$0.02/topic | Claude `web_search` (Haiku)  |
| Bluesky     | `bluesky`    | BLUESKY_HANDLE + APP_PASSWD | $0           | AT Protocol post search      |
| X (Twitter) | `x`          | SOCIALDATA_API_KEY          | ~$0.01       | Twitter via SocialData.tools |

The Exa default category is `news`; override with `- exa: research` in the `## Sources` section.

Hacker News is searched with a 2–4 word keyword query that the topic step emits for each topic (Algolia requires every term to match, so the full topic sentence never would); a topic without a keyword query is skipped rather than searched. The run log shows each query.


Add the section to `podcasts/<name>/guidelines.md`:

```markdown
## Sources
- exa
- hackernews
- bluesky
- x: @dhaboruby, @rails, @maboroshi_llm
- rss:
  - https://www.coindesk.com/arc/outboundfeeds/rss/
  - https://cointelegraph.com/rss
- claude_web
```

- Plain items (`- exa`) use defaults; items with values (`- exa: research`) pass configuration (e.g. Exa search category — default `news`)
- Items with sub-lists (`- rss:` with feed URLs) or inline values (`- x: @user1, @user2`) carry parameters
- `- x` (no handles) does general search only; `- x: @handle, ...` searches those accounts first, then fills with general results
- Sources not listed are disabled
- Results from all sources are merged and deduplicated before script generation

### Multi-Language Episodes

Podgen can produce the same episode in multiple languages. The English script is generated first, then translated via Claude and synthesized with a per-language ElevenLabs voice.

Add a `language` list to the `## Podcast` section in `podcasts/<name>/guidelines.md`:

```markdown
## Podcast
- name: Ruby World
- language:
  - en
  - it: CITWdMEsnRduEUkNWXQv
  - ja: rrBxvYLJSqEU0KHpFpRp translator: openai translation_model: gpt-6.2-sol
```

- Each sub-item is a 2-letter language code (ISO 639-1)
- Optionally append `: <voice_id>` to use a different ElevenLabs voice for that language
- After the voice_id, append space-separated inline options:
  - `translator: openai` — translate via the OpenAI API instead of Claude (recommended for Japanese; requires `OPENAI_API_KEY`). Default `claude`.
  - `translation_model: <model>` — override the translation model for that language (e.g. `gpt-6.2-sol`, `claude-haiku-4-5-20251001`). Default: `OPENAI_TRANSLATION_MODEL` env var (default `gpt-6.2-sol`) for `openai`; the translation role of the model registry for `claude` (`CLAUDE_TRANSLATION_MODEL`, else the opus line).
- If `language` is omitted, only English (`en`) is produced
- A language whose episode could not be built does not stop the others, and the run still exits 0 so they ship; its log ends with `RUN-OUTCOME status=error`, which `podgen status` shows as a failed run. When the cause is a model the vendor no longer serves (vendors retire models), the run says so once: `No episode for es, it: model <id> is not served by openai — change translation_model in guidelines.md`.
- `podgen validate <podcast> --models` checks this ahead of a run: it sends one minimal request (a few tokens) to each distinct chat model the show would use — the Claude model registry and every translation model — and reports each as served, not served (exit 2) or not askable (exit 1). A vendor's model list is not used: it can keep naming a model after requests to it have started to fail. Transcription, speech and image models are not asked.
- English is never re-translated — the original script is used directly
- Output files are suffixed by language: `ruby_world-2026-02-19.mp3` (English), `ruby_world-2026-02-19-it.mp3` (Italian), etc.
- A single-language podcast can write it inline: `- language: es` under `## Podcast` (the `language:` under `## Audio` is only the transcription language)
- The first `language` entry is the primary: its episodes carry no suffix and its feed is always `output/<podcast>/feed.xml`, with that code in the feed's `<language>`
- Each extra language gets its own feed and site: `output/<podcast>/feed-<code>.xml` and `output/<podcast>/site/<code>/`, published alongside the primary ones
- Translated episodes report their own duration in the language feeds and on the site (recorded in history.yml when voiced); the English duration is used only when none was recorded
- Removing a code from `language` does not remove its files: move or scrap the leftover `-<code>` episodes first (`translate`, `voice` and `render` still treat a leftover file as a variant while its English episode exists, but the feed and site would list it as an English episode)

Supported languages (matching ElevenLabs `eleven_multilingual_v2`): Arabic, Chinese, Czech, Danish, Dutch, Finnish, French, German, Greek, Hebrew, Hindi, Hungarian, Indonesian, Italian, Japanese, Korean, Malay, Norwegian, Polish, Portuguese, Romanian, Russian, Spanish, Swedish, Thai, Turkish, Ukrainian, Vietnamese.

#### Translation Glossary (per-language term overrides)

By default the translator follows natural conventions of the target language for brand names and loanwords (Latin-script languages keep most brand names verbatim; non-Latin scripts apply standard transliteration — e.g. ビットコイン in Japanese). Add a `## Translation Glossary` section to pin specific term translations per language:

```markdown
## Translation Glossary
- jp:
  - Bitcoin: ビットコイン
  - GitHub: GitHub
  - mining: マイニング
  - sovereign wealth fund: 政府系ファンド
- es:
  - mining: minería
  - covered call: covered call
```

Each top-level item is a 2-letter language code (matching `## Podcast → language:`). Nested items are `term: translation` pairs. Only the active target language's pairs are injected into the translation prompt. Terms not listed fall back to the natural-conventions rule.

### Language Learning Pipeline

For podcasts that repackage existing audio content (e.g. children's stories in a target language), use the language pipeline. It downloads episodes from RSS, strips music, transcribes, and produces a clean MP3 + transcript.

Set `type: language` in `## Podcast` and configure `## Audio` in `podcasts/<name>/guidelines.md`:

```markdown
## Podcast
- name: Lahko noč
- type: language

## Sources
- rss:
  - https://podcast.rtvslo.si/lahko_noc_otroci

## Audio
- engine:
  - open
- language: sl
- target_language: Slovenian
```

- `type: language` in `## Podcast` activates this pipeline (absent means `news`; any other value is a `podgen validate` error and generate refuses to run)
- `language` in `## Audio` is an ISO-639-1 code passed to the transcription engine
- `engine` in `## Audio` selects transcription engines (`open`, `elab`, `groq`, `gemi`); multiple = comparison mode
- RSS feeds support per-feed `skip:` and `cut:` options in seconds or min:sec format (see below)
- RSS sources must include feeds with audio enclosures

#### Per-feed audio trimming

RSS feeds can specify `skip:` and `cut:` inline, in seconds or min:sec format:

```markdown
## Sources
- rss:
  - https://podcast.example.com/feed skip: 38 cut: 10
  - https://other.example.com/feed skip: 1:20 cut: 11:20
```

Both `skip` and `cut` accept plain seconds (`38`) or min:sec (`1:20`). For `cut`, the format determines behavior:

- **Plain seconds** (e.g. `cut: 10`): removes that many seconds from the end (relative)
- **min:sec** (e.g. `cut: 11:20`): cuts at that timestamp, keeping audio up to 11m20s (absolute)

For `skip`, both formats mean "start playback from this point" — `skip: 80` and `skip: 1:20` are equivalent.

CLI flags `--skip N` / `--cut N` override per-feed values. `skip`/`cut` in `## Audio` is used as a fallback if neither CLI flag nor per-feed config is set.

#### Re-post guard

Episode selection skips candidates whose audio URL is already in history, and also candidates whose *title* matches an earlier episode — sources re-post a story under a new URL with an extended title. Titles are compared case-, accent- and punctuation-folded, with any subtitle after `. `, ` — `, ` – `, ` - `, `: ` or ` | ` dropped, and a bracketed note without a number closing the title (`Abuelita (Hans Christian Andersen)`) dropped too — two titles that both close with such a note match only when the notes match as well (`(prima parte)` and `(seconda parte)` are two parts, and so are notes whose Roman numerals differ, `(Part I)` and `(Part II)`); a match is an equal stem, one stem a prefix of the other (shorter ≥ 12 chars), or ≥ 80% overlap of words of 3+ letters — and never when the two titles carry different numbers (`Part 1` vs `Part 2`). A number on one side only is read as a re-post counter — and ignored — only when it is that title's last word (`Il lupo e il pastore 291` ↔ `Il lupo e il pastore`); anywhere else it keeps the titles apart (`Pinocchio. Capitolo 1` vs `Pinocchio. Introduzione`). A sequel without a number (`L'investigatore Poldo` → `… ha colpito ancora`) still matches; the `--ask-trim` prompt is the net for it. The check runs before the length filter and before any download. In unattended runs a match is skipped and the next candidate is tried. A re-post of the candidate's own feed — same feed key as the earlier episode, and that feed still lists the earlier episode — is written to `excluded_urls.yml`, so later runs neither match nor mention it; any other match (another feed, or a host whose shows share one feed key) is skipped for this run only, so a later `--ask-trim` run can still offer it. Each skipped title is one `Already processed as <basename> (<date>): title match "<old title>"` line in the log file; the terminal (stderr) gets one line per fetch (a run that redraws fetches again), `N candidates skipped as title matches of earlier episodes (M newly excluded); titles in the log`. A dry run writes nothing. With `--ask-trim` every match prompts instead, naming whether it comes from the same feed — the candidate's feed key (audio host plus first path segment, read through redirectors such as podtrac's `redirect.mp3/<host>` and anchor.fm's `s/<show>`) equals one recorded on the matching history entry: `[d]uplicate skip / [a]ll duplicates of this feed / [k]eep (same feed — likely a re-post; earlier: <basename> "<old title>")` or `… (other feed — possibly a different telling; earlier: …)`. `k` keeps the candidate. `d` (and blank, or any other answer) skips it and writes its audio URL to `excluded_urls.yml`, so it is not offered again in this or a later run. `a` does the same for the candidate asked about and skips every other title-matched candidate of that feed in this run without further prompts, writing those to `excluded_urls.yml` only when their match is same-feed (an other-feed match is skipped for this run only). EOF (Ctrl-D) skips it for this run only and writes nothing. Under `--dry-run` every title match is skipped for that run only and nothing is written to `excluded_urls.yml`. `--force` bypasses the guard.

A re-post under a new title is caught by its text. The narrated text is compared with the transcripts of the episodes already in `output/<podcast>/episodes/`: when at least half of the 5-word sequences of the shorter text are found in the other (case, accents and punctuation folded), the candidate repeats that episode. The comparison runs twice: on the tale's lines right after the story pre-pass of `--ask-nothing` / `--ask-review`, before any cut, and on the final transcript of every run, before the description, the audio or anything else is built. An episode picked from an RSS feed is then reported as a warning (`already published as <basename> (N % of the text is the same…)`), written to `excluded_urls.yml` and the next candidate is drawn, within the same limit of 3 picks per run as a source that fails the screening; a source named with `--file` or `--url` ends the run with that error. `--force` processes the source without the comparison.

#### Episode length filtering

Set `min_length` / `max_length` in `## Sources` to filter out episodes outside the desired duration range:

```markdown
## Sources
- min_length: 2:00
- max_length: 9:30
- rss:
  - https://podcast.example.com/feed
```

Accepts the same formats as RSS `itunes_duration`: plain seconds (`120`), `MM:SS`, or `HH:MM:SS`. Applied in two stages:

1. **Pre-download**: episodes whose `itunes_duration` falls outside `[min_length, max_length]` are dropped before download. A summary line logs how many were kept and why others were filtered (`Length filter [2:00–9:30]: 59/60 kept, 1 too long`).
2. **Post-download**: the actual audio duration is probed (covers feeds without reliable `itunes_duration`). If outside range:
   - With `--ask-trim`: prompt `[t]rim manually / e[x]clude / [a]bort?` — `x` writes the URL to `excluded_urls.yml` so future runs skip it, and the run offers the next candidate.
   - Without `--ask-trim`: log a warning, skip the episode for this run only (nothing is written to `excluded_urls.yml`) and pick the next candidate — at most three picks per run, counted together with gone (404/410) sources; exit 1 when no candidate in range remains.

Episodes with missing or unparseable `itunes_duration` pass the pre-download filter and are validated post-download.

#### Interactive trimming

`--ask-trim` downloads the audio, opens a QuickTime preview (frontmost, auto-playing — scrub to locate the boundaries, read the min:sec position), and prompts for skip and cut values while the preview plays. The preview closes automatically when the prompts finish. Mutually exclusive with `--skip`/`--no-skip`/`--cut`/`--no-cut`.

```bash
podgen generate lahko_noc --ask-trim
podgen generate lahko_noc --file story.mp3 --ask-trim
```

At either prompt, type `x` to exclude the episode — this adds its source URL to the excluded list (same as `podgen exclude`) and the run offers the next candidate from the feeds, at most three picks per run (a source named with `--file` or `--url` has no next candidate: the run ends, exit 0). Useful when you hear during preview that an episode isn't worth processing. A value that is not a time (a typo such as `e43`) is asked for again, three attempts in all; after the third the candidate is excluded as if you had typed `x`.

#### Automatic story trimming

`--ask-nothing` finds the tale inside the download instead of asking: after the download and the length check it transcribes the untrimmed source once with ElevenLabs Scribe (word timestamps), asks Claude twice for the tale's first and last line (every other line labelled soft — the piece's own framing — or hard — packaging), cuts by the pause rule (at a pause of `min_pause`, default 0.6 s, or more, moving outward only across soft lines; with no pause in reach, at the tale's edge with a 0.15 s fade) and rates the cut 0-100. The rating is the lower of the two edges and is calibrated on replays against hand-made cuts: an edge both markings agree on with high confidence rates 85, with medium confidence 65; the feed's history and anchors move it a few points either way. An edge that removes any audio never rates above 95 — only a file kept from its first to its last second can reach 100. The marker and the rating use the show's [story trim keys](#story-trim-keys) and the feed's own history in the listening archive: up to 3 examples from the newest human-checked records of the episode's feed that carry edge lines, and, with 5 or more human-checked records, the feed's range of kept starts and tails (a record of the same episode is left out; `method: auto` records never count). An archive that cannot be read is logged and the plan is made without that history. The cut is always made and the run never prompts, opens no preview and reads nothing from stdin, so it runs unattended; the duplicate-title and out-of-range-length prompts of `--ask-trim` do not appear (those cases behave as in a flag-less run). A rating under 60 is a counted run warning naming the rating and both edge notes. Before any cut the source is screened on three questions: is it a story (either marking saying there is no narrated tale fails it), is it in the show's language (either marking saying the tale's lines are in another language fails it), and does the extracted part hold the bulk of the audio (transcribed speech under 30 % of the source, a planned kept span under 30 % of it, or under the show's `min_length` when set, fails it). A source that fails any question is never cut and never falls back to the configured `skip`/`cut`. An episode picked from an RSS feed is reported as a warning naming it and every failed question, written to the excluded list so it is not drawn again, and the next candidate is drawn (at most 3 picks per run, then the run ends with an error, exit 1). A source named with `--file` or `--url` has no next candidate: the run ends with one error, exit 1, and nothing is written. When the pre-pass or the marking itself fails (transcription error, refusal, an answer malformed twice) nothing is guessed: the run uses the configured `skip`/`cut` of the feed or show, exactly as a flag-less run, with a counted warning naming the failure. The pre-pass is not paid for twice: when the cut keeps one piece, its words, shifted to the cut audio, serve as the ElevenLabs transcript of the episode (`using the transcript already held, no second request` in the log) and only the show's other engines transcribe the cut file; a cut that keeps more than one piece, and every run without the pre-pass (`--ask-trim` and flag-less runs), transcribe as before. Mutually exclusive with `--ask-trim`, `--ask-review`, `--skip`/`--no-skip`/`--cut`/`--no-cut` and `--snip`.

`--ask-review [N]` (N an integer 0-100; without N, the show's `trim_review`, else 80) makes the same plan. N follows the flag directly (`--ask-review 70`). Without N the flag may also stand before the show name (`generate --ask-review storyshow`): a word that is neither an option nor a number is not taken as N. Rated N or more, the run goes on exactly as `--ask-nothing`; `--ask-review 100` reviews every cut, one rated 100 included. A source that fails the screening is handled as under `--ask-nothing`, before any prompt or preview. Rated under N, it prints the rating with, per edge, the feed inputs it used (`in feed range` / `out of feed range`, `anchor ok` / `anchor missed`), both edges' confidence and note, and for each edge three transcript lines either side with their times, each marked `keep` or `drop` with its `soft`/`hard` label, and the planned cut times; it opens the QuickTime preview of the untrimmed source positioned 4 s before the start cut and asks once:

- Enter — accept the plan (`method: reviewed`)
- `s` / `e` — replay from 4 s before the start / end cut, then ask again
- `skip cut` — two values: the skip in seconds or `min:sec`, the cut as the absolute `min:sec` point the screen shows (`0` for none; a bare number of seconds for the cut is refused and asked again), e.g. `0:12 4:05` — cut there instead (`method: corrected`, the plan kept beside the values)
- `m` — the full `--ask-trim` skip/cut prompts (`method: manual`)
- `x` — exclude the candidate, as `x` at the `--ask-trim` prompts (archived as rejected with `prompt: review`)

Three unreadable answers exclude the candidate (`bad_input`), and Ctrl-C is archived as `interrupted`, as with `--ask-trim`. EOF (Ctrl-D, or no terminal on stdin) is no answer: the plan is cut as `--ask-nothing` would (`method: auto`, with the rating-under-60 warning). When the pre-pass or the marking fails, `--ask-review` says so in one line and asks the `--ask-trim` prompts. The duplicate-title and length prompts behave as in a flag-less run. Same exclusions as `--ask-nothing`.

```bash
podgen generate storyshow --ask-nothing
podgen generate storyshow --ask-review 80
podgen generate storyshow --ask-review     # the show's trim_review, else 80
```

Every automatic cut is archived like a manual one (below), with `method: auto`, `reviewed` or `corrected`.

#### Listening archive

Every `--ask-trim` run keeps what you decided while listening under `output/<podcast>/archive/` — owner data, never read by the feed or site, read (never written) by `stats --trim-replay` and by `status` (its count of corrected automatic trims), and never written or read by flag-less runs. A kept episode leaves a pair: `<basename>.source.<ext>` (the untrimmed download, byte for byte) and `<basename>.trim.yml` (`audio_url`, `title`, `feed_key`, `feed_url` — the configured RSS entry, for an RSS episode — `source_duration`, the `skip`/`cut`/`snip` you entered in seconds — blank is `nil`, and blank + blank still archives — `cut_absolute` (`true` for a `min:sec` point, `false` for seconds from the end), `cut_point` (where the cut starts, in seconds; `nil` when the cut was invalid and ignored), `kept_segments`, `final_duration`, `recorded_at`, and `method`: `manual` for `--ask-trim`), both written before the trimmer runs. An automatic cut (`--ask-nothing`, `--ask-review`) leaves the same pair with `method: auto`, `reviewed` or `corrected` (`manual` after `m`) and the plan beside it: `rating` (0-100), `plan` (the planned `skip` and `cut_point`), `edges` (per edge: `tale_line`, `confidence`, `note`, `rating`, `moved`, `fade`, `pause`) and `markings_agree` (per edge: whether the two markings named the same line). A `manual` record after `m` keeps only `plan` (what the model proposed): no `rating`, `edges` or `markings_agree`, which describe the model's cut, not yours. When the same episode (same basename and `audio_url`) is listened to again, its kept skip/cut is shown before the first prompt and `r` at the skip prompt reuses both. A `--snip` that by itself removes everything fails the run before the first prompt (nothing is excluded or archived — fix the `--snip` and run again). A pair a failed same-day run left for another candidate is moved aside to `<basename>.<n>.*`, never overwritten. A rejected candidate is copied to `rejected/<date>-<slug>.<ext>` with a row in `rejected.yml` (`audio_url`, `title`, `feed_key`, `duration`, `reason`, `prompt`, `file`, `recorded_at`); reasons are `listened` (`x` at skip/cut, or at the `--ask-review` prompt), `too_long`/`too_short` (`x` at the length prompt), `bad_input` (three unreadable values at one prompt, or three skip/cut pairs that leave nothing), `aborted` (`[a]bort`) and `interrupted` (Ctrl-C between the download and the entered values — the run still exits 130). `excluded_urls.yml` is unchanged: it stays the selection filter.

#### Snip format

The `--snip` flag removes arbitrary interior segments from the audio. All timestamps reference the original audio file (before skip/cut). Multiple intervals are comma-separated.


| Format          | Example                    | Meaning                      |
| --------------- | -------------------------- | ---------------------------- |
| Range (seconds) | `--snip 20-30`             | Remove seconds 20 through 30 |
| Range (min:sec) | `--snip 1:20-2:30`         | Remove from 1m20s to 2m30s   |
| Offset          | `--snip 1:20+30`           | Remove 30s starting at 1m20s |
| Open-ended      | `--snip 1:20-end`          | Remove from 1m20s to the end |
| Multiple        | `--snip 1:20-2:30,3:40+33` | Remove two segments          |


Skip, cut, and snip are unified into a single trimming pass: all removal intervals are merged and the audio is processed in one ffmpeg operation.

`--snip` is CLI-only (not available in per-feed config or `## Audio`) since interior snipping is a per-episode manual operation.

```bash
# Remove an ad break from 1:20 to 2:30
podgen generate lahko_noc --file story.mp3 --snip 1:20-2:30

# Remove two segments
podgen generate lahko_noc --file story.mp3 --snip 1:20-2:30,5:00+45

# Combine with skip and cut
podgen generate lahko_noc --file story.mp3 --skip 30 --cut 10 --snip 3:00-3:30
```

#### Outro auto-detection (autotrim)

Outro music auto-detection trims trailing music/silence by mapping reconciled transcript text back to word-level timestamps (Groq's when `groq` runs, else ElevenLabs Scribe's). This feature is opt-in — enable it in any of three ways (same priority chain as `skip`/`cut`):

1. **CLI flag**: `--autotrim`
2. **Per-feed config**: `autotrim: true` inline with the RSS URL
3. **`## Audio` section**: `- autotrim: true`

```markdown
## Sources
- rss:
  - https://podcast.example.com/feed skip: 38 autotrim: true

## Audio
- engine:
  - open
  - elab
  - gemi
- autotrim: true
```

Requires 2+ transcription engines with `groq` or `elab` included; groq's word timings are used when both ran, and the log names the engine whose timings the trim used. Without `autotrim`, no outro detection runs even when engines support it.

#### Story trim keys

Automatic story trimming (the story-boundary marker, the pause-rule cut plan and its 0–100 rating) reads these keys:

```markdown
## Sources
- rss:
  - https://podcast.example.com/feed starts_after: "here is your story" ends_with: "the end"

## Audio
- min_pause: 0.6
- trim_review: 80
```

- `starts_after: "<phrase>"` (per feed): the tale begins right after a line containing the phrase, or the phrase opens the tale's first kept line (a hand-over kept in the cut). `ends_with: "<phrase>"` (per feed): the tale's last line contains it. Phrases are compared case-, punctuation- and spacing-folded. Quote a phrase that holds a word followed by a colon (`"listen: here it is"`) or the word `autotrim`; an unquoted phrase runs to the next option. An empty phrase or an unbalanced quote is a `validate` warning and the option is ignored. A cut whose edge matches the configured phrase rates +10, one that does not −25.
- `min_pause` (`## Audio`, seconds, default 0.6): the shortest silence the cut planner cuts in.
- `trim_review` (`## Audio`, whole number 0–100): the threshold `--ask-review` uses when no N is given (80 when absent).
- With 5 or more archived human-checked trims of a feed (`method: auto` records do not count), a cut inside the feed's observed range of kept starts / kept tails (widened by 3 s) rates +5, outside −20.

Malformed `min_pause` / `trim_review` values are `validate` warnings; `min_pause` falls back to 0.6, `trim_review` is ignored.

#### Local file import

Instead of fetching from RSS, you can process any local MP3 file:

```bash
podgen generate lahko_noc --file path/to/episode.mp3
podgen generate lahko_noc --file episode.mp3 --title "Custom Title"
```


See [Generate command options](#generate-command-options) for the full flag reference. With `--file`, the default title is the titleized filename (e.g. `my_story.mp3` → "My Story").

The rest of the pipeline (transcription, outro trimming, assembly, LingQ upload) works identically. The file's name and size are recorded in history for dedup (survives file moves). Re-running the same `--file` command exits with a warning if already processed; use `--force` to re-process.

#### YouTube video import

Process any YouTube video through the language pipeline:

```bash
podgen generate lahko_noc --url "https://youtube.com/watch?v=abc123"
podgen generate lahko_noc --url "https://youtube.com/watch?v=abc123" --title "Custom Title" --lingq
```


See [Generate command options](#generate-command-options) for the full flag reference. With `--url`, `--image thumb` is the additional value that uses the YouTube auto-thumbnail.

The video thumbnail is always downloaded as a fallback. When `base_image` is configured (via `## Image` section, per-feed, or `--base-image`), title-overlay generation runs instead of using the raw thumbnail. Use `--image thumb` to explicitly prefer the YouTube thumbnail over generation, or `--image PATH` for a custom static image. YouTube auto-captions in the target language are automatically fetched (when available) and passed to the transcription reconciler as an additional reference source. The captions are treated as lower quality and used only as a tiebreaker when STT engines disagree. Requires `yt-dlp` on `$PATH` (`brew install yt-dlp`). Authentication uses browser cookies via `--cookies-from-browser` (default: Chrome, override with `YOUTUBE_BROWSER` env var). The canonical YouTube URL is recorded in history for dedup. Re-running the same `--url` command exits with a warning if already processed; use `--force` to re-process.

- Place `intro.mp3` and `outro.mp3` in the podcast directory for custom jingles
- Music detection uses bandpass filtering (300-3000 Hz) for intros and silence detection for outros
- Default transcription model is `gpt-transcribe` (sent the language as `languages[]`); `whisper-1` (the only model with timestamps/segments) and the gpt-4o transcribe models are retired by OpenAI on 2027-02-26

### LingQ Upload

Upload language pipeline episodes to [LingQ](https://www.lingq.com/) as lessons. Add a `## LingQ` section to your guidelines.md and set `LINGQ_API_KEY` in your `.env`.

Two ways to upload:

1. **During generation**: `podgen generate lahko_noc --lingq` — uploads the newly generated episode
2. **Bulk publish**: `podgen publish lahko_noc --lingq` — uploads all un-uploaded episodes from the episodes directory

Both modes track uploads in `output/<podcast>/uploads.yml` (keyed by platform and collection/playlist ID), so running publish after generate skips already-uploaded episodes. Switching `collection` in your config uploads to the new collection without losing previous tracking.

When LingQ answers that a lesson with the episode's URL already exists, the lesson is recorded as this episode's only if its title matches the episode's title (case and surrounding spaces aside). Otherwise the upload is a counted failure naming both titles and the lesson id, and it repeats on every run until the lesson on LingQ is retitled to match (the next run records it) or deleted (the next run uploads the episode).

Per-episode covers provided via `--image` are saved as `{base_name}_cover.{ext}` in the episodes directory. The publish command uses these per-episode covers when available, falling back to cover generation for episodes without one.

### YouTube Publishing

Publish episodes to YouTube as videos with synchronized subtitles.

**Setup:**
1. Create a Google Cloud project and enable the YouTube Data API v3
2. Create OAuth2 credentials (Desktop app type)
3. Set `YOUTUBE_CLIENT_ID` and `YOUTUBE_CLIENT_SECRET` in `.env`
4. Add a `## YouTube` section to `guidelines.md`:

```markdown
## YouTube
- playlist: PLxxxxxxxxx
- privacy: unlisted
- category: 27
- tags: podcast, slovenian, language learning
```

**Usage:**

```bash
# During generation — upload the newly generated episode
podgen generate lahko_noc --youtube

# Bulk publish — upload all un-uploaded episodes (oldest first)
podgen publish lahko_noc --youtube

# Newest first — prioritize recent episodes when quota is limited
podgen publish lahko_noc --youtube --newest

# Single episode
podgen publish lahko_noc 2026-03-28 --youtube

# Re-upload (bypass tracking)
podgen publish lahko_noc 2026-03-28 --youtube --force

# Combine with LingQ
podgen publish lahko_noc --youtube --lingq
```

Old episodes without timestamps are automatically retranscribed (single-engine, best available) to generate subtitles. The YouTube daily quota allows ~5 video uploads; the batch stops on quota exhaustion and resumes where it left off on the next run.

**Authorization.** The token lives in `~/.config/podgen/youtube_token.json` and is shared by every podcast. When it is missing or can no longer be refreshed, the next upload opens the Google consent page in your browser and listens on a local port for the redirect. That happens only from a terminal: a scheduled run (launchd, cron, a redirected log) has nobody to click, so it refuses with one log line naming the token file, its size and date, at the first API call. The batch upload command then ends its YouTube phase for the remaining podcasts and exits non-zero, `podgen publish --youtube` exits non-zero, and `generate --youtube` logs the refusal as a warning and finishes the episode without the upload. Authorize once with `podgen publish <podcast> --youtube` from a terminal; the scheduled runs pick the token up from there. `podgen youtube-auth` renews the consent from a terminal while the stored token still refreshes: it opens the consent page and, once the new grant is exchanged, replaces the stored one and records the consent time; a consent that is abandoned, interrupted or fails leaves the stored token and its consent time as they were, and off a terminal it refuses and keeps the token. Inside an agent session it is refused like the other upload commands.

Each episode produces:
- `{basename}_timestamps.json` — segment-level timestamps from transcription
- `{basename}.srt` — SRT subtitles synchronized with the audio
- `{basename}.mp4` — video (cover image + audio, 1920x1080)

Subtitles are uploaded as captions in the episode's language. Upload tracking is shared with LingQ in `uploads.yml`. If the captions or playlist step fails after the video is live, the video stays tracked and the owed steps are kept under `youtube_pending:`; the next YouTube upload run finishes them before uploading anything new (a step that can never succeed — the video removed from YouTube, the `.srt` deleted, captions already present — is logged once and dropped; a finished one is logged to stderr as `✓ <episode>: owed steps finished (captions, playlist)`, so the quiet batch log keeps it), and `podgen status` names "uploaded without captions" from the batch log. Removing videos untracks only those YouTube actually deleted (or already gone); a refused delete stays tracked.

To remove all tracked YouTube videos for a podcast:

```bash
podgen unpublish lahko_noc --youtube           # delete all tracked videos
podgen --dry-run unpublish lahko_noc --youtube # preview deletions
```

Without `--youtube`, `podgen unpublish` purges the podcast's R2 bucket prefix instead.

### Cover Image Configuration

Cover and title-overlay generation settings are configured in a dedicated `## Image` section in `guidelines.md`:

```markdown
## Image
- cover: cover.jpg
- base_image: base_cover.jpg
- font: Noto Sans
- font_color: white
- font_size: 72
- text_width: 900
- text_gravity: south
- text_x_offset: 0
- text_y_offset: 50
- auto_cover_min_bytes: 20000        # filter tiny placeholders
- auto_cover_min_score: 14           # 2-20, threshold for declaring a winner
- auto_cover_candidates: 5           # how many to fetch and rank per episode
- auto_cover_model: claude-sonnet-4-6
```


| Key                     | Description                                                              |
| ----------------------- | ------------------------------------------------------------------------ |
| `cover`                 | Podcast cover artwork filename in `podcasts/<name>/` (see note below)    |
| `base_image`            | Base image for per-episode title-overlay generation                      |
| `font`                  | Font family for title text                                               |
| `font_color`            | Font color                                                               |
| `font_size`             | Font size in points                                                      |
| `text_width`            | Max text width in pixels                                                 |
| `text_gravity`          | ImageMagick gravity (e.g. `south`, `center`)                             |
| `text_x_offset`         | Horizontal offset in pixels                                              |
| `text_y_offset`         | Vertical offset in pixels                                                |
| `auto_cover_min_bytes`  | `--image auto`: minimum download size to keep (filters placeholders)     |
| `auto_cover_min_score`  | `--image auto`: combined score threshold (2–20) to declare a winner      |
| `auto_cover_candidates` | `--image auto`: how many candidates to fetch from search                 |
| `auto_cover_model`      | `--image auto`: Claude vision model used for ranking                     |

`cover` is copied to output by `podgen rss` and replaces the legacy `image` key in `## Podcast`.


**Per-episode cover priority chain:**

1. `--image PATH` — explicit static file override (also `last` for latest ~/Desktop screenshot)
2. `--image thumb` — explicitly use YouTube auto-thumbnail (YouTube only; error for non-YouTube)
3. Per-feed `image: none` — disables cover generation for this feed
4. `--base-image PATH` — CLI override for title-overlay generation base
5. Per-feed `base_image: path` in `## Sources`
6. `## Image` section `base_image: path` → title-overlay generation
7. YouTube thumbnail (auto-downloaded fallback, only for YouTube sources)
8. `nil` — no cover

Per-feed image overrides go inline with RSS URLs:

```markdown
## Sources
- rss:
  - https://podcast.example.com/feed base_image: special_cover.jpg
  - https://other.example.com/feed image: none
  - https://classics.example.com/feed image: auto      # search the web, rank with Claude vision
```

`image: auto` triggers `AutoCoverResolver` for each *new* episode pulled from that feed (existing committed episodes are never re-covered). On a successful winner the search result becomes the cover; otherwise the priority chain falls through to `base_image` overlay / RSS-episode-image / YouTube thumbnail as if `image:` weren't set. Tunable per podcast via the `auto_cover_*` keys in `## Image`.

Cover generation requires `imagemagick` + `librsvg` (`brew install imagemagick librsvg`) and fonts via `fontconfig`. Falls back to static cover or YouTube thumbnail on failure. Non-fatal.

**Backward compatibility:** Image keys in `## LingQ` (`image`, `base_image`, `font`, `font_color`, `font_size`, `text_width`, `text_gravity`, `text_x_offset`, `text_y_offset`) continue to work as fallbacks. The `## Image` section takes priority when present. A `## LingQ` `image:` may be an `https://` URL: `podgen publish --lingq` (and the `uploads` batch) downloads it once into `output/<podcast>/cache/` before uploading (a failed download warns and the lesson uploads without an image); `generate --lingq` takes its image from the episode cover chain instead.

#### Cover command

`podgen cover` generates or regenerates per-episode covers without re-running the full pipeline.

```bash
podgen cover lahko_noc                                        # all episodes
podgen cover lahko_noc 2026-04-07                             # specific episode (also: --date)
podgen cover lahko_noc 2026-04-07 --title "New Title"         # override the rendered title
podgen cover lahko_noc --missing-only                         # only episodes without a cover
podgen --dry-run cover lahko_noc                              # preview without writing files (global flag, before the command)
podgen cover lahko_noc --title "Custom Title"                 # manual preview into <podcast_dir>/cover_preview.jpg
podgen cover lahko_noc 2026-04-07 --image auto                # search web, rank with Claude vision, fall back to overlay
podgen cover lahko_noc --image auto                           # batch — auto-search every episode (~$0.02 each)
podgen cover lahko_noc --clean                                # delete _cover1/2/3.* leftovers from --image auto
podgen cover --clean                                          # same, across all podcasts
```

| Flag                | Description                                          |
| ------------------- | ---------------------------------------------------- |
| `--missing-only`    | Skip episodes that already have a cover              |
| `--base-image PATH` | Override `base_image` from `## Image`                |
| `--output PATH`     | Output path (manual mode)                            |
| `--font NAME`       | Override font family                                 |
| `--font-color C`    | Override font color                                  |
| `--font-size N`     | Override font size                                   |
| `--gravity POS`     | Override ImageMagick gravity (`Center`, `South`, …)  |
| `--x-offset N`      | Override horizontal text offset                      |
| `--y-offset N`      | Override vertical text offset                        |

#### Regen command

`podgen regen` rebuilds the post-pipeline binary artifacts for an existing episode without re-running the full pipeline: the YouTube `.mp4` video, the `.srt` subtitle file, and the reconciled timestamps. Each artifact is normally produced once during `generate` (and skipped on subsequent invocations); `regen` is the explicit escape hatch when one of them needs to be redone — e.g. after a transient reconciliation failure or a cover swap that requires re-rendering the video.

```bash
podgen regen bajke 2026-05-16d --reconcile   # retry Claude reconciliation + regen .srt
podgen regen bajke 0516d --video             # rebuild .mp4 (uses current cover)
podgen regen bajke --subtitles               # latest episode — regen .srt from existing timestamps
podgen regen bajke 2026-05-16d --all         # reconcile + .srt + .mp4
podgen regen bajke --last 3 --subtitles      # batch
```

| Flag           | Description                                                                              |
| -------------- | ---------------------------------------------------------------------------------------- |
| `--reconcile`  | Re-run Claude reconciliation against `_timestamps.json` (ignores the `"reconciled": true` gate). Implies `--subtitles` since the old `.srt` is stale. |
| `--subtitles`  | Regenerate `.srt` from the existing `_timestamps.json` (free, deterministic). Only a reconciled timing file with text is used, as for the feed; otherwise the episode is reported and no `.srt` is written. |
| `--video`      | Delete `.mp4` and re-render from `.mp3` + current cover via `ffmpeg`.                    |
| `--all`        | Shorthand for all three, in order: reconcile → subtitles → video.                        |
| `--force`      | Currently a no-op (each step already forces regeneration); reserved for future use.      |

Episode selection follows the [shared rules](#selecting-an-episode): positional date, `--date`, short forms, and `--last N`. No date → latest episode.

### Site Customization

The static HTML site can be themed per-podcast via a `## Site` section in `guidelines.md`:

```markdown
## Site
- accent: #e11d48
- accent_dark: #fb7185
- bg: #fefce8
- bg_dark: #1c1917
- radius: 10px
- max_width: 800px
- footer: Built with love by Jane
- show_duration: false
- show_transcript: false
- index_episodes: 12
```


| Key               | Default               | Description                                    |
| ----------------- | --------------------- | ---------------------------------------------- |
| `accent`          | `#2563eb`             | Link/button color (maps to `--accent` CSS var) |
| `accent_dark`     | (from stylesheet)     | Accent color in dark mode                      |
| `bg`              | `#fff`                | Background color                               |
| `bg_dark`         | `#1a1a1a`             | Background color in dark mode                  |
| `radius`          | `6px`                 | Border radius                                  |
| `max_width`       | `720px`               | Container max width                            |
| `footer`          | `Generated by podgen` | Footer text                                    |
| `show_duration`   | `true`                | Show episode duration                          |
| `show_transcript` | `true`                | Show transcript on episode pages               |
| `index_episodes`  | `12`                  | Episodes the front page shows with a player    |


For full CSS control, drop a `site.css` file in your podcast directory (`podcasts/<name>/site.css`). It will be copied to `site/custom.css` and linked after the default stylesheet.

**Favicon:** Drop `favicon.ico`, `favicon.png`, or `favicon.svg` in `podcasts/<name>/` — auto-detected and linked (priority: ico > png > svg).

**Front page paging:** The index renders the newest `index_episodes` episodes with their player and cover; every older episode is listed in the same page (title, date, duration, link) but hidden, with no player or image until a **Show more episodes (N remaining)** button reveals the next batch. Revealed players use `preload="none"` and covers load lazily, so opening the front page fetches at most `index_episodes` audio headers however long the archive is. Without JavaScript the older episodes stay hidden and a note points to the RSS feed.

**Index thumbnails:** The front page shows each cover through a `<base>_thumb.jpg` next to it in `site/.../episodes/` (184 px on the short side, `magick -resize`), written only when missing or older than the cover; a `clean` regeneration copies the live site's thumbnail instead of re-making it. Episode pages keep the full cover. Without `magick` (or when it fails on a cover, or does not finish within 30 seconds and is killed) the front page shows the full cover, as it did before thumbnails.

**Follow-along transcript:** When an episode has a reconciled `<base>_timestamps.json`, each transcript sentence the timing matches is wrapped with its start time (`<span data-t="12.34">`); a click or tap on it plays the episode from there, and the sentence being spoken is highlighted while the audio plays (a small inline script, no library). A sentence the timing does not match, and every page without a reconciled timing file, renders exactly as before.

**RSS icon:** When `base_url` is configured, a small feed icon appears next to the podcast title linking to the RSS feed.

### Source Links

News pipeline episodes can include source links in the transcript. Add a `## Links` section to your `guidelines.md`:

```markdown
## Links
- show: true
- position: bottom
- title: More info
- max: 5
```


| Key        | Values            | Default     | Description                                          |
| ---------- | ----------------- | ----------- | ---------------------------------------------------- |
| `show`     | `true`/`false`    | —           | Enable source links in transcripts                   |
| `position` | `bottom`/`inline` | `bottom`    | One section at the end, or per-segment (see below)   |
| `title`    | any string        | `More info` | Heading for the bottom section (ignored when inline) |
| `max`      | integer           | unlimited   | Cap total links (bottom) or links per segment (inline) |

- `position: bottom` puts all links in one section at the end of the transcript.
- `position: inline` places links after each segment where they were referenced.
- `max` forces the script agent to pick the most relevant sources and drop near-duplicates.


When enabled, the script agent asks Claude to list every source it referenced while writing the episode. Tracking parameters are stripped from URLs. The links render as clickable items on the episode's site page. RSS transcript HTML includes the links but note that most podcast apps (Pocket Casts, Apple Podcasts) do not render HTML links in transcripts.

### Script review

Every news script is reviewed before it is voiced. Deterministic checks run first. Three of them apply a mechanical fix and log it as auto-fixed: a weekday that does not match its date is corrected (a date more than 120 days from the run date, which either year may mean, is only reported as a WARNING, and so is a wrong weekday in a date that states a year that far from the run date, e.g. `Thursday, November 5, 2024` read in 2026), stage directions (`[pause]`, `(laughs)`) are removed without touching the rest of the segment (paragraph breaks, `...`, `Node.js` stay), and leftover Markdown is stripped (spaced asterisks such as `5 * 3 * 2` are not italics). The others only report: forbidden filler phrases, spelled-out magnitudes ("two million"), a missing title, a title over the target length, and queued priority links that went unused. Then Claude reviews the script against the research under six headings — FACTUAL ACCURACY, HALLUCINATION DETECTION, COVERAGE, TONE, NUMBER FORMAT, NATURAL FLOW — and reports each finding as a BLOCKER, a WARNING or a NIT.

- Each other-language script gets the stage-direction and Markdown fixes before it is voiced, in a full run and in `podgen translate`; its findings are logged as `WARNING (<lang>): [...]` and never hold the language back. The translator re-asks (up to three retries) when a segment comes back empty or under 40 % of the source segment's characters (15 % for Japanese, Chinese and Korean; source segments under 100 characters are checked for emptiness only).
- An unfixed BLOCKER (the severity is read case-insensitively) sends the script back to the writer with the findings; up to two rewrites, after which the run continues with a warning in the log. The run's `RUN-OUTCOME` line carries `rewrites=N` when there were any.
- A WARNING or NIT is logged (the indented `WARNING: [...]` / `NIT: [...]` lines in the run log) and the script is kept as written.
- Beyond the three mechanical fixes above, the reviewer never rewrites content. Titles in particular are never truncated: the writer is asked for about 40 characters, and a longer title is warned about and kept whole.

When the first review finds an unfixed BLOCKER, its input is kept as `output/<podcast>/debug/<basename>_review_attempt1.json` (script, research, priority links and the review's findings) — the bundle `podgen test reviewer_recall` reads. A clean first review writes nothing. The raw script response (`<basename>_script_raw.json`) is written only when `PODGEN_DEBUG_RAW_SCRIPT` is set.

### Priority Links

Queue specific URLs for inclusion in the next episode's research. Priority links are fed to the script agent alongside regular source results and consumed once the episode is recorded. A link whose fetch fails transiently (timeout, DNS, 5xx, 429) logs a warning and stays queued for the next run; one that fails permanently (other 4xx, a malformed or non-HTTP URL, a redirect loop) logs one warning and is dropped from the queue once the episode is recorded, without ever reaching the script.

Priority links supplement the topic research; they do not replace it. If every topic comes back with no findings, the run fails before priority links are fetched, even when links are queued.

```bash
# Add a link (URL tracking params stripped automatically)
podgen add ruby_world https://example.com/important-article --note "Cover this"

# List queued links
podgen links ruby_world

# Remove a specific link
podgen links ruby_world --remove https://example.com/important-article

# Clear all queued links
podgen links ruby_world --clear
```

Links are stored in `output/<podcast>/priority_links.yml`. Each entry records the URL, timestamp, and optional note. Duplicates are rejected.

### Vocabulary Annotation

Language pipeline transcripts can be automatically annotated with vocabulary entries for words above a given CEFR level. Add a `## Vocabulary` section to your `guidelines.md`:

```markdown
## Vocabulary
- level: B1
- max: 30
- frequency: uncommon
- similar: Russian, English
- filter: Skip words related to food
```

- `level`: CEFR cutoff — words **at or above** this level are annotated. Valid values: A1, A2, B1, B2, C1, C2.
- `max`: Upper bound on vocabulary entries per episode — not a quota. Episodes with fewer eligible words (after the ledger drops recently explained lemmas) carry fewer entries. Which words fill the slots is decided by `priority` (see *Selection policy* below).
- `priority`: Selection preset — `balanced` (default), `hardest`, or `frequent`.
- `frequency`: Frequency preset — `common`, `uncommon`, `rare`, `literary`, or `archaic`. Controls whether everyday vs. rare words are included.
- `similar`: Comma-separated list of languages the learner already knows. Words that are cognates in any of these languages are **filtered out deterministically** using transliteration + Levenshtein distance (e.g. Slovenian "profesor" ≈ English "professor" ≈ Russian "профессор" → excluded). Works across writing systems (Latin/Cyrillic).
- `filter`: Free-form custom instruction passed to the LLM (e.g. "Skip words related to food").

When enabled, after the transcript is saved the pipeline sends the transcript text to Claude, which classifies words by CEFR level, identifies dictionary forms (lemmas), and generates translations and definitions. The result is:

1. **Marked words** in the transcript — all occurrences of each vocabulary word are wrapped in `**bold**`
2. **Vocabulary section** appended to the transcript file — entries with lemma, IPA pronunciation, CEFR level, part of speech, translation, and definition, **in the order the words first occur in the story**, so the list can be followed while listening. When the episode has key words (below), the section carries two sub-headings: `### Key words` first, then `### Also new`; without key words it is a single flat list. The entry line format is the same either way.

On the generated **site**, bold vocabulary words become hoverable links with tooltip bubbles showing the vocabulary entry (IPA, part of speech, definition). The vocabulary section renders as a definition list with anchored entries (one `<h3>` and list per group when the sub-headings are present). Episode pages show a 📖 Vocabulary link in the header when vocabulary is present. A word the show explained in an earlier episode (and this one does not) gets, at its first occurrence on the page, a lighter underline and a tooltip "explained in <episode title>" with that episode's gloss; this is read from the earlier transcripts' vocabulary sections and touches only the site page (not the transcript file, the list or the lesson text).

#### Key words

Before classification, the annotator picks up to 8 story-critical words: words of 4+ letters that occur at least 3 times in the episode, are not proper nouns (a word capitalised in more than half of its mid-sentence occurrences, or never seen mid-sentence at all, is treated as a name), and appear in at most 15% of the show's earlier episodes, ranked by in-episode frequency × inverse document frequency across the show. The classifier is asked to include them whatever their level; matching entries are kept regardless of the CEFR cutoff (except one classified two or more levels below it, e.g. A1 on a B1 show, which is not listed unless it is an `--include` word), the `frequency` preset, the ledger and the `max` cap, and are listed first under `### Key words`. Only known words (below) remove them. Key words need at least one earlier episode to compare against: a show's first episode and `revocab --no-ledger` skip them (logged as `Key terms skipped: no earlier episodes`).

#### Selection policy

When more words qualify than `max` allows, entries are chosen by level band — distance above the cutoff: at the cutoff, one level above, two or more above. Each band gets a share of `max`:

| `priority` | at cutoff | +1 | +2 and above | order within a band |
|---|---|---|---|---|
| `balanced` (default) | 50% | 35% | 15% | in-episode frequency × inverse show frequency |
| `hardest` | 25% | 40% | 35% | in-episode frequency × inverse show frequency |
| `frequent` | 50% | 35% | 15% | raw in-episode frequency |

A band that has fewer words than its share passes the unused slots to the next band down, then up. Key words and `--include` words are always kept and count toward `max`.

#### Cross-episode memory: ledger and cache

- **Ledger** — derived on every run from the show's own transcripts (nothing stored): a lemma already explained in an earlier episode is not explained again until enough episodes have passed — the 2nd explanation at least 8 episodes after the 1st, the 3rd at least 20 after the 2nd, the 4th at least 50 after the 3rd; after 4 explanations it is not explained again (a candidate for known vocabulary). Re-exposed lemmas may fill at most a quarter (rounded up) of the entries the section actually lists; when more qualify, the ones explained longest ago are kept and the freed places go to new words — with no new words left, the section is shorter. Re-exposed lemmas are named in the run log. `--include` words and key words bypass the ledger; known words always win. `revocab` sees only the episodes before the one it re-annotates.
- **Cache** — `output/<podcast>/vocab_cache.yml` stores each lemma's translations and definitions per target language (plus IPA and similar-language translations) after it is first enriched, so a repeated lemma costs no API call and keeps the same gloss in every episode. A lemma missing one target language is enriched for that language only. The file is derived and can be deleted to start fresh. Entries written by `podgen vocab edit` carry `source: owner`; `podgen vocab clear <podcast>` copies the file to `vocab_cache-<YYYY-MM-DD>.yml` (UTC date; an existing copy of that day is never overwritten), removes every unmarked entry, keeps the marked ones and prints the counts. It holds the show's `run.lock` while it works and refuses (exit 1) while a run holds it; so do `vocab edit` and `podgen revocab` (except with `--dry-run`). The lock is the one a generate holds, so the exclusion works both ways: a generate that starts while one of them works is refused (exit 1, the message names the possible holders), and `podgen status` reports the held lock as a run in progress. Run a long `revocab` outside the times the show's generates are scheduled.

In **RSS transcript HTML** (for podcast apps), the vocabulary section is stripped and bold markers are removed, producing clean readable text. This is because podcast apps (Pocket Casts, Apple Podcasts, etc.) do not render HTML formatting or links in transcripts.

If the section is absent or has no `level` key, the pipeline is unchanged.

#### Re-annotating Existing Episodes

To re-annotate vocabulary on previously published episodes:

```bash
podgen revocab <podcast> [episode-id]     # specific episode or all
podgen revocab <podcast> --missing-only   # only episodes without vocabulary
podgen --dry-run revocab <podcast>        # preview without changes (global flag, before the command)
podgen revocab <podcast> --from 2026-09-01 --to 2026-09-30 --limit 10  # date range (inclusive), earliest N
podgen revocab <podcast> --no-ledger      # ignore earlier episodes (no re-exposure rule, no key words)
podgen revocab <podcast> --no-cache       # enrich every lemma afresh; vocab_cache.yml neither read nor written
# ends with "re-annotated N, skipped N, failed N (<basenames>)"; exit 1 when any file failed
```

#### Known Vocabulary

Words you already know can be excluded from annotations. Manage the list via CLI:

```bash
podgen vocab add lahko_noc beseda          # add a word (language from config)
podgen vocab add lahko_noc sprechen --lang de  # explicit language
podgen vocab remove lahko_noc beseda       # remove a word
podgen vocab list lahko_noc                # show all known words
podgen vocab review fiabe [--min 3]        # lemmas explained 3+ times (count, last episode), known ones excluded; --min must be at least 1
podgen vocab review fiabe --promote        # add every listed lemma to known vocabulary
podgen vocab edit fiabe accorgersi --lang English --translation "to notice" [--definition "..."]  # fix a cached gloss for future episodes
podgen vocab clear fiabe                   # dated copy of the gloss cache, then drop machine-written entries (hand-edited kept)
```

Known words are stored as lemmas (dictionary forms) in `podcasts/<name>/known_vocabulary.yml`. All derivatives (conjugations, cases) of a known lemma are automatically excluded — matching is on the lemma returned by Claude, not the surface form in the text.

### LingQ Upload Configuration

```markdown
## LingQ
- collection: 1234567
- level: 3
- tags: otroci, pravljice
- status: private
```

- `collection` (required): LingQ collection/course ID
- `level` / `tags` / `status`: lesson metadata
- Upload is non-fatal — the pipeline continues if it fails

### Twitter/X Announcements

Automatically tweet about new episodes after publishing to R2. Add a `## Twitter` section to your guidelines.md and set OAuth 1.0a credentials in `.env`:

```
TWITTER_CONSUMER_KEY=...
TWITTER_CONSUMER_SECRET=...
TWITTER_ACCESS_TOKEN=...
TWITTER_ACCESS_SECRET=...
```

```markdown
## Twitter
- template: New episode: {title}\n{site_url}
- since: 7
- languages: en, it
```

- `template`: Tweet text with `{title}`, `{description}`, `{site_url}`, `{mp3_url}` variables (default: `🎙 {title}\n\n{site_url}`). Use `\n` for line breaks
- `since`: Only tweet episodes from the last N days (default: 7). Prevents tweeting the entire backlog when first enabling
- `languages`: Comma-separated list of language codes whose episodes get announced. Default when omitted: only the primary language. Use `languages: all` to announce every configured language. Older builds tweeted every language MP3 indiscriminately — set `languages: all` if you want that back.

Tweets fire automatically after a successful `podgen publish` to R2. Each episode is tweeted once — tracked in `uploads.yml` under the `twitter` platform. The site URL in the tweet correctly points at the language-specific page (e.g. `/site/it/episodes/...` for Italian). Tweeting is non-fatal: if it fails, publish still succeeds. A post that fails with a rate limit (429), a refused connection or a connect timeout is retried twice. A post X may have taken (an X server error (5xx), a read timeout, a dropped connection, an unreadable answer) is never repeated: it fails after one call as "Twitter post outcome unknown", so check the account before the next publish posts it again. Any other refusal fails after one call, HTTP 402 (X pay-per-use credits at zero) with "X API credits depleted — top up in the developer console"; `podgen status` flags repeated publish warnings and stalled announcements.

To manually tweet about a specific (e.g. older) episode:

```bash
podgen tweet fulgur_news 2026-03-15           # tweet a specific episode
podgen tweet fulgur_news 2026-03-15 --dry-run # preview without posting
podgen tweet fulgur_news 2026-03-15 --force   # re-tweet even if already posted
```

| Flag              | Description                                                              |
| ----------------- | ------------------------------------------------------------------------ |
| `--force`         | Tweet even if the episode is already tracked as tweeted                  |
| `--dry-run`       | Print the tweet without posting                                          |
| `--template TEXT` | Override the configured `template` from `## Twitter` for this run        |

## Scheduling (launchd)

Install a daily launchd scheduler:

```bash
# Default: generate at 06:00 UTC
podgen schedule ruby_world

# Custom time (24h format, UTC)
podgen schedule ruby_world --time 18:00

# Generate + publish, with Telegram alerts on failure
podgen schedule fulgur_news --time 18:00 --publish --telegram
```

| Flag           | Description                                            |
| -------------- | ------------------------------------------------------ |
| `--time HH:MM` | UTC time to run in 24h format (default: `06:00`)       |
| `--publish`    | Run `podgen publish` after a successful generate       |
| `--telegram`   | Send Telegram alert on generate or publish failure, and when a run lost a language |
| `--test`       | Send a test Telegram message and exit                  |
| `--remove`     | Unload and delete the scheduler for this podcast       |
| `--status`     | Report scheduled time, loaded/running state, last run  |
| `--status-check` | Schedule the daily `podgen status` check (no podcast arg) |

Times are UTC. launchd reads a plist's Hour/Minute in the device's zone, so the
install converts the UTC time for the current zone and records the UTC time and
zone in the plist (`<!-- podgen-schedule utc=HH:MM zone=+HH:MM -->`). If the
device zone changes, `--status` and `podgen status` WARN (`re-install: the device
zone changed`); re-run the same install command.

`--remove`, `--status`, and `--test` are mutually exclusive. `--telegram` requires `TELEGRAM_BOT_TOKEN` and `TELEGRAM_CHAT_ID` in `.env` (root or per-podcast). Use `--test` after setup to verify alerts are working.

Check status of an installed scheduler:

```bash
podgen schedule ruby_world --status
# ruby_world:
#   scheduled:       06:00 UTC daily
#   loaded:          yes
#   running:         yes (PID 12345)
#   last run:        2026-04-23 06:00:14 (1d 5h ago)
#   last exit code:  0
```

Remove a scheduler:

```bash
podgen schedule ruby_world --remove
```

`--remove` and `--status` do not require the podcast directory to still exist, so you can clean up schedulers for deleted podcasts.

**Note:** macOS must be awake at the scheduled time. Keep the machine plugged in and disable sleep, or use `caffeinate`.

Once started, the wrappers (`scripts/run.sh`, `scripts/run_uploads.sh`) hold the Mac awake for the job's lifetime: the podgen command runs under `caffeinate -is` when `caffeinate` is on the PATH (plain otherwise, exit codes unchanged). The generate preflight then waits up to 120 s for the network (one lookup every 10 s) and fails with `no network after 120 s (preflight; the Mac may have been asleep)`. A job that launchd fires inside a seconds-long dark wake can still be lost before the wrapper starts; preventing that needs a macOS energy setting (no automatic sleep at the scheduled time, or a `pmset repeat wake` shortly before it).

`scripts/run.sh` holds an exclusive lock on `output/<podcast>/job.lock` from before generate until after the publish, so the dev-loop's yield guard sees the whole job. The lock is tried without blocking, up to 5 times 0.2 s apart (the yield guard tests the lock by taking it for an instant, and a test landing on the first try must not cost the job its lock): one it still cannot take (held by another process) is a warning on stderr and the job runs, never a longer wait or a failed job. Only the wrapper shell holds it — generate and publish run without its descriptor — so it is released when the wrapper exits, whatever child processes remain. The wrappers export nothing from the `.env` files: podgen loads them itself with dotenv, so a scheduled run sees the same values as one started by hand. The shell reads only `TELEGRAM_BOT_TOKEN` and `TELEGRAM_CHAT_ID` for its alerts, the way dotenv does (surrounding quotes dropped, an unquoted value cut at `#`).

### podgen status (content-progress check)

`podgen status` prints one line per podcast (podcasts with an installed launchd
scheduler first). It is read-only (except `--changes-since`, below); its one network read fetches each
podcast's served `base_url/feed.xml` and translated `feed-<code>.xml` (skipped with `--offline` or without a
`base_url`).

```
ruby_world  OK    newest 2026-10-10 (1d old)
my_show     WARN  announcements stalled since 2026-08-19 (newest episode 2026-10-11)
old_show    OLD   newest episode 2026-09-04 is 37 days old (cadence ~1d, threshold 2d)
```

- **OLD** - newest episode older than the cadence threshold (same rule as the
  `podgen validate` freshness check; `- freshness: off` in `## Podcast` reports OK).
  The cadence is the median gap between recent episode dates, or
  `- cadence_days: N` in `## Podcast` when set (a positive integer; anything
  else is ignored with a guidelines warning); the threshold is twice the cadence, at least 2 days:
  `newest episode 2026-10-01 is 10 days old (cadence 2d configured, threshold 4d)`.
  With no cadence (episodes on a single date and no `cadence_days`) there is no
  threshold: the show stays OK, and once its newest episode is more than 30
  days old the line says so - `newest 2026-02-19 (235d old; dormant — no cadence)`.
- **DORMANT** - no `cadence_days` key and no episode for more than 60 days
  (inferred cadence or none): a resting show, not a failure -
  `resting_show DORMANT newest 2026-03-21 (204d old; dormant — no cadence)`.
  Set `cadence_days` to make such a show go OLD instead, or `freshness: off` if it has
  concluded. Its YouTube/LingQ upload findings (including the shared batch-log
  conditions), and its run-log findings while
  every generate run log in `logs/<podcast>/` is more than 60 days old, follow the newest line
  as notes instead of turning the row WARN - `...dormant — no cadence); lingq
  uploads never made (newest episode 2026-03-21)`. Any other WARN finding (a
  failed run in the last 60 days, a served feed that 404s after a publish) still
  shows as WARN.
- **UNPUBLISHED** - the served `base_url/feed.xml` answers HTTP 404 and the
  show has no publish record (no entry in `output/<podcast>/uploads.yml` and
  no scheduled publish of it in `logs/launchd_stderr.log`):
  `served feed HTTP 404 and no publish record (uploads.yml empty, no logged publish)`.
  With a publish record the 404 is a WARN (`served feed fetch failed: HTTP 404`).
  A publish run by hand from a terminal leaves no record the board can read.
- **WARN** - the latest generate run log in `logs/<podcast>/` ends with a
  `RUN-OUTCOME status=warn|error warnings=N errors=M first=…` line (every
  generate writes one, also when it refuses a bad option or a missing
  `guidelines.md`, or is stopped by Ctrl-C / `kill`; it counts the end-of-run warnings, library warnings
  such as a failed source or skipped AI review, and `ERROR` entries) - shown
  as `<log>: <first warning>` or `<log>: run failed: <first error>`; or
  (older logs, or an `ok` outcome) it ends with an `ERROR` line or
  contains a `Warning:` / `WARNING` line, or the same warning appears in each of
  the last 3 generate run logs (`--runs N` to change, N at least 1), or there is no history yet
  (`history.yml missing — N episodes on disk` when mp3s exist without it).
  Only generate runs count (a log with the `Podcast Agent started` line or a
  `RUN-OUTCOME` line): the `render`, `voice` and `translate` logs in the same
  directory are ignored. Once the podcast's logs carry `RUN-OUTCOME` lines, a
  started run without one reads `<log>: run did not finish (last line: …)`
  (killed past every handler). A run still going — its `output/<podcast>/run.lock` held (also held by `revocab`, `vocab edit` and `vocab clear`), or its log written in the last 10 minutes — is an OK note instead: `run in progress since 14:31 (started <log>)`.
  Indented reviewer findings (`  WARNING: [COVERAGE] …`, the script review's
  own output) are not pipeline warnings and are ignored. A newest episode
  dated up to `freshness_lead_days` ahead (`## Podcast` key, default 3) is OK
  and shown as `(scheduled +Nd)`; further ahead is WARN.
- **WARN (publish)** - the same `Warning:` line in each of the last 3 or more
  scheduled publishes, read from `logs/launchd_stderr.log` (the shared stderr
  of the per-podcast launchd jobs). `scripts/run.sh` brackets each publish
  with dated markers (`2026/10/12 16:52:00 podgen publish <pod> begin` …
  `podgen publish <pod> end exit=N`): every `Warning:` line between them
  belongs to that podcast's publish, and the streak counts only that
  podcast's publishes. Lines written before the markers existed are read by
  the legacy rule: a dated rclone line (`2026/09/20 16:52:04 NOTICE: ...`)
  starts a publish; undated `Warning:` lines after it belong to that publish;
  generate output (`[2026-10-08 19:19:21] ERROR ...`, `Generate failed ...`)
  is skipped since the run logs above already cover it. Legacy publishes name
  no podcast, so their Twitter warnings are attributed to every podcast with
  a `## Twitter` section and other warnings to every podcast with an
  installed launchd scheduler; the streak runs across legacy and marked
  publishes. Legacy limitation: an undated generate-time warning that follows
  a publish is counted with that publish, and when several podcasts publish
  only the last one's warnings are visible. A legacy publish counts as latest
  only while no marked publish follows it. A publish whose end marker never
  came closes at the next generate output or dated line of a later day.
  Marker limitation: overlapping launchd jobs (two publishes interleaved in
  the shared stderr) can misattribute warnings between begin/end markers. A marked publish that runs past midnight is split at the
  first next-day rclone line; the later warnings land in an unnamed entry.
  Shown as
  `publish warning in last 44 publishes (since 2026-08-20): Warning: Twitter posting failed: ...`.
  Without markers, if rclone ever stops printing a dated line, publishes can
  no longer be told apart and this check goes quiet - the announcement check
  below does not depend on the stderr.
- **WARN (announcements)** - for podcasts with a `## Twitter` section only:
  the newest episode (on disk, in the Twitter `languages`) is more than
  `since` days (default 7) newer than the newest tweeted episode in
  `output/<podcast>/uploads.yml` (`twitter: posts:`):
  `announcements stalled since 2026-08-19 (newest episode 2026-10-11)`.
  With no tweet recorded at all, it warns
  (`announcements never posted (...)`) only once some announced episode is
  older than `since` days, so a brand-new show is not flagged.
- **WARN (uploads)** - the same rule per upload platform the podcast
  configures (`## YouTube` → `youtube: <playlist or default>`, `## LingQ`
  with a `collection` → `lingq: <collection>` in `uploads.yml`), over every
  episode on disk, with a fixed 7-day window:
  `youtube uploads stalled since 2026-06-02 (newest episode 2026-10-11)` or
  `lingq uploads never made (...)`. For podcasts with `## YouTube`, the
  latest batch in `logs/uploads_stderr.log` (the scheduled upload batch's
  stderr; the lines after the last `… podgen uploads <pods> begin` marker
  that `scripts/run_uploads.sh` writes, only when the file was written in
  the last 7 days; a log with no marker yet reports nothing) adds one line
  per condition found, naming it only: `uploads_stderr.log: YouTube not authorized` /
  `uploads_stderr.log: YouTube upload quota exceeded`. For any podcast, the
  same latest batch names the show's failed site sync
  (`uploads_stderr.log: R2 sync failed (site not updated; LingQ/YouTube skipped)`)
  and its failed LingQ phase (`uploads_stderr.log: LingQ upload failed (N error(s))`),
  from the `uploads: <pod> R2 sync FAILED` / `uploads: <pod> LingQ upload FAILED`
  lines the batch prints. A batch that ended with a non-zero exit while no
  line of it names a cause (no show's sync or LingQ failure, missing ledger,
  or YouTube authorization) gives every show on its begin marker
  `uploads_stderr.log: uploads batch ended exit=N`.
- **WARN (story trims)** - for a show whose listening archive
  (`output/<podcast>/archive/`) holds 5 or more trim records of automatic
  cuts (`method` `auto`, `reviewed` or `corrected`), an OK-level note counts
  the last 20: `trims: 17/20 accepted unchanged, 3 corrected (anchor.fm/s/abc 9/10)`
  (accepted unchanged = `auto` + `reviewed`; per feed key for a feed with 5
  or more such records, over its last 20). A feed whose last 10 hold more
  than 30 % corrections is a WARN: `trims of anchor.fm/s/abc: 4 of the last 10 corrected`.
  Fewer than 5 such records (or only `manual` ones): no line at all.
- **OK (catching up)** - YouTube is behind by the rule above, but the
  batch uploaded videos for the podcast in the last 7 days (the sum of its
  `<pod>: yt-uploaded N` summary lines in `logs/uploads_stdout.log`, each
  batch dated by the begin marker `scripts/run_uploads.sh` writes before it;
  older batches without one pair with the markers in `uploads_stderr.log`): the backlog is
  draining oldest first, so the line is a note, not a WARN —
  `youtube catching up: 8 uploaded in the last 7 d, 40 behind` (behind =
  eligible episodes not yet tracked). A quota stop in the latest batch joins
  that line as `; batch stops at the daily quota` instead of its own WARN.
  When this show uploaded nothing but another show did in the window, the
  batch's priority order is the cause and the line is a note without the
  quota WARN: `youtube queued behind other_show (priority mode): 0 uploaded in the last 7 d, 50 behind`.
  The quota condition is a WARN only while no YouTube show uploaded anything
  in the window (the batch is stuck); once some show progressed it is the
  daily cap, so a current show gets no quota line at all (`not authorized`
  always warns). With no show uploading in the window the stalled WARN stands. LingQ has no batch
  count and keeps the plain rule.
- **WARN (upload holes)** - per upload platform, eligible episodes dated
  strictly between the oldest and the newest tracked upload, untracked and
  older than 7 days (a stuck episode while newer uploads keep landing):
  `youtube: 1 untracked episode(s) inside the uploaded range, oldest my_show-2026-05-14`
  (same for `lingq`). A backlog after the newest tracked upload is never a
  hole.
- **WARN (YouTube consent)** - for podcasts with a `## YouTube` section: the
  stored consent is 6 or more days old (`youtube consent N d old — the token
  expires on day 7 while the OAuth app is in testing; re-consent from a
  terminal: podgen youtube-auth`). While Google's OAuth consent screen is in "Testing", refresh
  tokens die 7 days after the consent. The consent time is kept beside the
  token (`youtube_token.json.consent`, written at each terminal consent; a
  token consented before it existed is dated by the token file's time at
  the next upload, and the log says so. That time is the last refresh, so
  it can only understate the consent's age: during that one transition a
  token may die on day 7 without the WARN). The WARN needs the token file
  itself; a leftover `.consent` beside a deleted token is ignored. Once the
  consent screen is published, add
  `- youtube_app_published: true` to `## Podcast` to silence it.
- **WARN (served feed)** - the newest `<item>` pubDate in the served
  `base_url/feed.xml` is more than 1 day older than the newest local
  primary-language episode dated today or earlier, for a podcast with an
  installed launchd scheduler:
  `served feed behind local by 5d (served 2026-10-05, local 2026-10-10)`. A
  podcast without one is published by hand, so its lag is an OK note:
  `local ahead of served by 3d (owner-paced)`. A
  failed fetch (5s connect / 10s read timeout, one retry) names only the
  error class or HTTP code: `served feed fetch failed: SocketError`. Each
  translated feed (`base_url/feed-<code>.xml`, one per non-primary
  `language`) is read back by the same rule against that language's newest
  episode, one line per lagging feed:
  `served feed-es.xml behind local by 5d (served 2026-10-05, local 2026-10-10)`,
  `served feed-es.xml fetch failed: HTTP 404`, or the note
  `feed-es.xml: local ahead of served by 3d (owner-paced)`.
- **OK** - otherwise.

After the rows, one line per installed launchd job gives its UTC time
(`schedule my_show: HH:MM UTC`), or `WARN schedule my_show: ...` when the plist
no longer fires at the UTC time it was written for (the device zone changed) or
was written without one; re-install it. These lines do not change the exit code.

Under each WARN/OLD/UNPUBLISHED row, one `→ next:` line per distinct hint names the
command or act that clears its findings (a fixed table, `NEXT_HINTS` in
`lib/cli/status_command.rb`): `podgen generate my_show` for OLD
(`--ask-trim` added for a language show), `podgen publish my_show --youtube`
for stalled YouTube uploads, `top up the X API credits, or remove ## Twitter
from guidelines.md` for a Twitter warning, `read the run log in logs/my_show/,
fix the cause, then podgen generate my_show` for a run-log finding, and so on;
a finding no rule names gets no line. Conditions shared by every show print
once after the rows instead of on each row: the YouTube consent sentence
(the rows read `youtube consent: see below`) with its hint, `from a terminal:
podgen youtube-auth` (it renews the consent whether or not the token still
refreshes; the next uploads batch uploads what is pending), and `Daily check
not scheduled`.

`--changes-since FILE` prints only what changed since the last run that
used the same FILE, one line per finding, and writes the current findings
to FILE (atomically; the daily check uses `output/status_last.json`):

```
NEW my_show: WARN a-2026-10-10.log: Warning: cover missing → next: read the run log in logs/my_show/, fix the cause, then podgen generate my_show
CHANGED old_show: (was WARN) OLD — newest episode 2026-09-04 is 37 days old (cadence ~1d, threshold 2d) → next: podgen generate old_show
CLEARED other_show: WARN served feed behind local by 5d (served 2026-10-05, local 2026-10-10)
```

Only WARN and OLD findings count. A finding's key is its show plus its text
with every run of digits read as one: a count that grows, an age that rises
or a later log date is the same finding, so the same board on the next day
prints nothing; a finding whose wording changes from run to run (a different
first warning in each day's log, another error class on a failed fetch) is new
each time. The wrapper puts the saved findings back when the message could not
be sent, so an undelivered change is reported again. CHANGED is the same key at another level; the shared consent
finding is one finding of `all shows`. A missing or unreadable FILE reads as
empty (every finding is NEW). Exit code in this mode: `1` when a finding is
NEW or CHANGED, `0` otherwise (only CLEARED lines, or nothing). It takes no
podcast argument and no `--json`. Without `--changes-since`, status reads only
and writes nothing.

Exit code is `0` when every podcast is OK, DORMANT or UNPUBLISHED, `1` otherwise (`2` for an unknown
podcast), so a scheduled run can alert on non-zero. `--json` prints a stable
array; keys are only ever added, never renamed or removed:

```json
[{"podcast": "ruby_world", "verdict": "OK", "newest": "2026-10-10", "age_days": 1, "reasons": ["newest 2026-10-10 (1d old)"],
  "announcements": {"last_tweeted": "2026-10-10", "newest_episode": "2026-10-10", "stalled": false},
  "uploads": {"youtube": {"last_uploaded": "2026-10-10", "newest_episode": "2026-10-10", "stalled": false}}}]
```

`verdict` is `OK`, `OLD`, `WARN`, `DORMANT` or `UNPUBLISHED`; `newest` (ISO date) and `age_days` are `null`
when unknown (`age_days` is negative for a scheduled, future-dated episode);
`reasons` is an array of short strings. `announcements` is `null` without a
`## Twitter` section; otherwise `last_tweeted` and `newest_episode` are ISO
dates (`null` when none) and `stalled` is the announcement check's verdict.
`uploads` is `null` when no upload platform is configured; otherwise one
entry per platform (`youtube`, `lingq`) of the same shape, with
`last_uploaded` and `holes` (the count of mid-gap untracked episodes); `youtube` adds `catching_up` (boolean; `stalled` is then
`false`), `recent_uploads` (the batch log's count over the last 7 days) and
`behind` (eligible episodes not yet tracked) and `queued_behind` (the show
it waits behind, or `null`). `next` is the row's array of distinct `→ next:`
hints (`[]` when none; the consent hint too, though the board prints it in
the footer).

The daily check is installed by the owner only (`podgen status --install-hint`
prints the command): `bin/podgen schedule --status-check --time HH:MM` (UTC) writes
and loads `com.podcastagent.status`, which runs `scripts/run_status.sh`. That
wrapper runs `podgen status --changes-since output/status_last.json` and sends
its lines to Telegram (`TELEGRAM_BOT_TOKEN` / `TELEGRAM_CHAT_ID` in `.env`)
when there are any — nothing when nothing changed; a run that fails with no
output is sent as its exit code (its stderr stays in the launchd log). Once a
week it also sends the full board, whatever its verdicts; the time of the
last one sent is kept in `output/status_board_sent`. The first run (no state
file yet) sends every current finding as NEW.

### Scheduled batch uploads across multiple pods

For households running several podcasts, install a single daily upload job that walks every pod through `regen → R2 → LingQ → YouTube` in one tick:

```bash
podgen schedule --uploads <pod1>,<pod2>,<pod3> --time HH:MM
```

Per pod, sequentially: regenerate RSS+site (memoized), sync to Cloudflare R2, upload pending LingQ episodes (if configured). YouTube uploads then run across all pods that survived the front-end phase, capped by `--max` if set.

| Flag                 | Description                                                                  |
| -------------------- | ---------------------------------------------------------------------------- |
| `--uploads <pods>`   | Comma-separated pod list                                                     |
| `--time HH:MM`       | UTC time to run daily (default `06:00`)                                       |
| `--mode priority`    | (default) Drain pods in list order; later pods only run when earlier are done |
| `--mode round-robin` | One YT episode per pod per round, looping until drained / `--max` / rate-limited |
| `--max N`            | Cap TOTAL YouTube uploads across the tick (LingQ always drains)              |
| `--remove`           | Remove the installed `uploads` schedule                                      |
| `--status`           | Show installed pods, mode, max, last run                                     |

Failure rules:

- **R2 sync fail** for a pod is fatal — that pod is skipped from LingQ + YouTube for the tick.
- **Missing `uploads.yml`** while the pod's `episodes/` holds `.mp4`/`.srt` files (written by past uploads, but also before a first upload and by regen): the pod's R2 files are still synced, its YouTube and LingQ uploads and tweets are skipped, and the batch exits non-zero — `uploads ledger missing for <pod> — YouTube, LingQ and tweets skipped (R2 file sync only); restore it or run the first upload interactively`. An `uploads.yml` that exists but is empty is read as corrupt.
- **LingQ fail** is logged but the pod still proceeds to YouTube; LingQ retries naturally next tick.
- **YouTube rate limit** halts the YT phase but is an expected daily occurrence and does NOT cause a non-zero exit.
- **Same YouTube error two rounds running** (round-robin; "same" means the same error class, or the same error type such as `upload`/`video` when no class is recorded) stops retrying that pod for the rest of the tick, logging one line: `uploads: <pod> permanently skipped — <error class or type>: <message> (same error 2 rounds running)`. Items stay pending for the next tick; the exit code is unaffected.
- **Another batch running** (it holds `output/uploads.lock`): the tick is skipped before any upload and exits `3`, printing `uploads: batch skipped: another batch was running` (stdout) and the lockfile path (stderr). `podgen status` reads it as a skipped tick, not a failure: `uploads batch skipped <begin stamp>: another batch was running` (OK level), and the running batch's counts still apply — for any number of skipped ticks inside one batch, and for older logs where a refused tick exited `1` with only the stderr line.

Run ad-hoc (no schedule) with the same semantics:

```bash
podgen uploads bajke,fiabe,basnie --mode round-robin --max 6
```

## RSS Feed

Generate a podcast RSS feed from your episodes:

```bash
podgen rss ruby_world
```

Every time in the feed is written with the UTC offset (`+0000`). An item's `pubDate` is the same instant as before for every episode with a recorded generation time: the episode date plus that time of day, re-expressed in UTC, so an evening episode can carry the next UTC date. Podcast apps still show the same local time. An episode without a recorded generation time is dated 06:00:00 UTC on its episode date. `lastBuildDate` is the UTC clock.

Serve locally:

```bash
cd output/ruby_world && ruby -run -e httpd . -p 8080
```

Then add `http://localhost:8080/feed.xml` to your podcast app. For remote access, host the `output/` directory on any static file server (nginx, S3, Cloudflare Pages, etc.) and update the enclosure URLs in the feed accordingly.

### Serving via Tailscale Funnel

For remote access without port forwarding or a public server:

```bash
ruby scripts/serve.rb 8080
tailscale funnel 8080
```

This exposes your feed at `https://<hostname>.ts.net/<podcast>/feed.xml`. Requires Tailscale HTTPS + Funnel enabled in the admin console. Set `base_url` in `guidelines.md` accordingly.

## Publishing to Cloudflare R2

Publish your podcast to [Cloudflare R2](https://developers.cloudflare.com/r2/) for always-available hosting at $0/month (free tier covers typical podcast usage). A Cloudflare Worker serves files and tracks per-episode download analytics.

See [docs/cloudflare.md](docs/cloudflare.md) for complete Cloudflare setup (R2 bucket, custom domain, analytics Worker).

### Quick setup

1. **Install rclone**: `brew install rclone`
2. Create R2 bucket + API token, add to `.env`:

```
R2_ACCESS_KEY_ID=...
R2_SECRET_ACCESS_KEY=...
R2_ENDPOINT=https://<account_id>.r2.cloudflarestorage.com
R2_BUCKET=podgen
```

3. Set `base_url` in `podcasts/<name>/guidelines.md`
4. Set up the analytics Worker: `podgen analytics setup`

### Publishing

```bash
# Publish (regenerates RSS + site, syncs to R2)
podgen publish ruby_world

# Preview what would be synced
podgen --dry-run publish ruby_world

# Single episode by date
podgen publish ruby_world 2026-03-28

# Publish to LingQ or YouTube instead of R2
podgen publish lahko_noc --lingq
podgen publish lahko_noc --youtube
```

| Flag        | Description                                                   |
| ----------- | ------------------------------------------------------------- |
| `--lingq`   | Publish to LingQ instead of R2 (language pipeline)            |
| `--youtube` | Publish to YouTube instead of R2 (language pipeline)          |
| `--newest`  | Process newest episodes first (useful with quota limits)      |
| `--force`   | Re-upload even if already tracked in `uploads.yml`            |
| `--dry-run` | Show what would be published without uploading                |
| `--max-delete N` | Let the R2 sync delete up to N files (default 25, `-1` = no bound), for a deliberate bulk removal |

Syncs only public-facing files: MP3 episodes, HTML transcripts, `.srt` captions, feed XML, site pages, and cover image. Internal files (history, research cache, markdown sources) are excluded. Files written while a run works on them are excluded too: an mp3 being assembled (`<base>_concat.mp3`) and the temp names written next to a target (`<name>.tmp`, `<name>.tmp.<pid>`, `<name>.tmp.<pid>.<8 hex digits>`). An excluded file is neither sent nor removed by the sync, so one already in the bucket stays there until removed by hand. Files are compared by size and checksum (`rclone --checksum`), so a rebuilt page whose bytes did not change is not re-sent or re-stamped. On a terminal the sync shows rclone's progress; otherwise it logs one stats line per interval.

Before the feed is rebuilt, an episode with a `_timestamps.json` but no `.srt` gets its `.srt` written from the timing file. A feed item carries a second `<podcast:transcript type="application/x-subrip">` (after the HTML one) when the episode's `.srt` exists, so podcast apps can show the text moving with the audio.

A sync deleting more than 25 files stops and fails ("rclone failed"). The R2 publish refuses before rebuilding the feed when `episodes/` holds mp3s for fewer dates than `history.yml` lists, or when `history.yml` exists but is empty: restore the files first.

### Download analytics

The analytics Worker logs every MP3 download to Cloudflare Analytics Engine. A download is one GET of an existing MP3, whole or from byte 0; HEAD requests, missing files, a player's two-byte probe (`bytes=0-1`) and later byte ranges are not counted. Query via:

```bash
# All podcasts — totals, avg/day, top countries, top apps
podgen stats --downloads

# Single podcast — per-episode counts, countries, apps, daily breakdown
podgen stats --downloads ruby_world

# Time shortcuts
podgen stats --today ruby_world     # last 24h
podgen stats --week ruby_world      # last 7 days
podgen stats --month ruby_world     # last 30 days

# Custom lookback period
podgen stats --downloads ruby_world --days 90
```

Requires `CLOUDFLARE_API_TOKEN` and `CLOUDFLARE_ACCOUNT_ID` in `.env`. See [docs/cloudflare.md](docs/cloudflare.md) for token setup.

### Spend per step

`--spend` sums the spend drivers the run logs (`logs/<podcast>/*.log`) already carry, read only:

```bash
podgen stats newsshow --spend                # every run in the logs
podgen stats newsshow --spend --last 5       # the latest 5 runs
```

One row per step (the agent that logged the call) and model: calls, input/output/cache-write/cache-read tokens, Claude dollars at the list prices in `lib/claude_models.rb` (`PRICES`, cache writes at the 5-minute rate), and TTS characters (from the per-segment `(N chars)` lines). A run starts at a generate's start line. The model is the one the step last named in the run (`... with <model>`); tokens of other vendors' models are listed without a price, and a call whose model the log does not name, or names without a price, shows `?` and is counted in `Usage lines without a priced Claude model`. A usage-shaped line that does not parse is counted in `Unparsed usage lines`, never estimated. When either count is above zero the total line reads `Total (priced only)`.

### Vocabulary frequency

For language podcasts, find which vocabulary words come up most often:

```bash
podgen stats fiabe --words                       # top 50 by body occurrences (default)
podgen stats fiabe --words --top 100             # top 100
podgen stats fiabe --words --top 0               # all
podgen stats fiabe --words --sort vocab          # sort by per-episode vocab frequency instead
podgen stats fiabe --vocab-health [--last 10]    # census: repeat share, levels vs cutoff, key-term misses, drift (--all: every show)
podgen stats bajke --vocab-health --split 2026-10-29 [--seed 1]  # same census side by side: before / from the date / the N episodes just before it; seeded 10-entry samples
```

### Story trim replay

`--trim-replay` measures automatic story trimming against the trims you made by ear with `--ask-trim` (the listening archive, read only):

```bash
podgen stats storyshow --trim-replay --dry-run                 # list the archived episodes and the paid calls a run would make
podgen stats storyshow --trim-replay --cache tmp/trim_cache --json tmp/trim.json
podgen stats storyshow --trim-replay --only <basename>,<basename> --markings 1
podgen stats storyshow --trim-replay --last 10
```

For each kept pair in `output/<podcast>/archive/` it transcribes the untrimmed source with ElevenLabs Scribe (word timestamps; `--cache DIR` keeps the lines so a re-run does not transcribe again), asks Claude `--markings N` times (default 2) for the tale's first and last line with every other line labelled soft (the piece's own framing: title, hand-over, a host's moral to the listeners, farewell) or hard (ads, idents, greetings, requests, credits, teasers, other voices), cuts by the pause rule (at a pause of 0.6 s or more, moving outward only across soft lines, otherwise at the tale's edge with a fade) and rates the cut 0-100. It prints the number of transcriptions and model calls first and asks nothing, so it runs unattended. One row per episode compares the plan with your recorded window (first kept second to last kept second; a line counts as kept when half of it lies inside): `same` per edge, or the differing lines tagged `soft`/`hard`/`tale` with who kept them, the time difference (plan − manual), the confidence, `moved N`, `fade`, `disagree`, and `PLAN DROPS TALE` / `MANUAL DROPS TALE` flags. Then a per-feed summary (by the record's full feed key; one over 40 characters is cut to host + two path segments), the totals, the differences by kind, the mean time difference where the lines agree, and a rating histogram against agreement. `--json FILE` writes the raw rows.

The replay uses the show's [story trim keys](#story-trim-keys) leave-one-out: each episode is marked and rated with its own feed's history minus its own record — up to 3 examples from the newest `reviewed`/`corrected`/`manual` records that carry edge lines, and, with 5 or more earlier records, the feed's range of kept starts and tails — and with the `starts_after`/`ends_with` anchors of the RSS entry its record matches (by feed URL when recorded, else by feed key, else the show's only feed; an unmatched feed is listed as `anchors: <feed>: no configured feed matched`). `min_pause` from `## Audio` sets the pause rule. Only cuts a human made or checked are references: a record with `method: auto` (cut by `--ask-nothing`, or by `--ask-review` at or over N) is not replayed and gives no example or range; the replay prints `N auto record(s) skipped`. Rows add `out of feed range`, `anchor ok` / `anchor missed` per edge. The histogram adds a `plan-drops-tale` column, and one line per review threshold N of 60, 70, 80 and 90: `threshold N → reviewed X of Y, unreviewed with a difference Z` (X cuts rated under N would be reviewed; Z cuts at or above N differ from your cut on an edge).

Two columns: `BODY` is the number of times the lemma (or any inflected form) appears across all transcript bodies; `VOCAB` is the number of episodes that listed the lemma in their `## Vocabulary` section.

Inflected forms come from three sources:
1. The lemma itself.
2. Historical `*original*` surface forms collected from past vocab entries.
3. `Tell::Hunspell.expand` — used automatically when a hunspell dictionary for the podcast's `transcription_language` is installed at `~/Library/Spelling/<LANG>.{dic,aff}` (or any of the system dirs `/Library/Spelling`, `/usr/share/hunspell`, `/usr/local/share/hunspell`). Hunspell expansion only runs for single-word lemmas — multi-word entries (e.g. `andare d'accordo`) skip it to avoid false matches from individual tokens.

To install hunspell dicts for the languages of all configured podcasts:

```bash
ruby scripts/install_hunspell_dicts.rb            # auto-detect from podcasts
ruby scripts/install_hunspell_dicts.rb it sl pl   # explicit list
ruby scripts/install_hunspell_dicts.rb --check    # report installed/missing, no network; exit 1 if any missing
```

Pulls `.dic`/`.aff` files from [github.com/wooorm/dictionaries](https://github.com/wooorm/dictionaries) and installs them into `~/Library/Spelling`. Idempotent.

When hunspell isn't available for a language, body counts use lemma + historical surface forms only (a warning prints to stderr). Generated forms are cached at `output/<podcast>/word_forms.yml` and regenerate only when the lemma set, hunspell-availability or the expansion rules change.

## Backup and restore

Everything this installation needs that git does not hold lives in
gitignored files: show configs, ledgers, output text, `.env`, the token
directory, the launchd plists and the dictionaries. `podgen backup` packs
them into one encrypted file; `podgen restore` unpacks it on another Mac.

```bash
export PODGEN_BACKUP_PASSPHRASE=...      # or leave unset to be prompted (twice for backup)
podgen backup --out /Volumes/External    # writes podgen-backup-<date>.tar.gz + .sha256
podgen backup --with-media --out DIR     # also mp3/mp4/images/source audio under output/
podgen backup --verify DIR/podgen-backup-<date>.tar.gz
podgen restore podgen-backup-<date>.tar.gz --dry-run   # list what would be written
podgen restore podgen-backup-<date>.tar.gz             # into the project root and ~
```

| Class | Files (relative to the project root, or `~` for the last three) |
| --- | --- |
| guidelines | `podcasts/**` |
| ledgers | `output/<show>/history.yml`, `output/<show>/uploads.yml` |
| output | every other non-media file under `output/` (transcripts, scripts, timestamps, caches, listening records) |
| media | mp3/mp4/m4a/wav/images under `output/` — only with `--with-media` |
| boards | `.docs/**` |
| env | `.env` |
| tokens | `~/.config/podgen/**` |
| schedule | `~/Library/LaunchAgents/com.podcastagent.*.plist` |
| dictionaries | `~/Library/Spelling/*.dic`, `*.aff` |

- **Encryption.** The archive is tar + gzip piped through `openssl enc -aes-256-cbc -pbkdf2`. The passphrase comes from `PODGEN_BACKUP_PASSPHRASE` or a no-echo prompt, never from the command line, and reaches openssl through its environment only. Keep the passphrase somewhere other than the backup.
- **Manifest.** The first entry records the podgen git sha, the Ruby and ffmpeg versions, the device zone and every file with its class, size, mode and SHA-256. Guidelines, ledgers and `.env` are required: without them the backup aborts and writes nothing.
- **Proven on the day.** `backup` round-trips the new archive into a temp dir and compares every file with the manifest before the archive gets its name; `--verify` repeats that later. A `.sha256` beside the archive catches a damaged or altered copy before decryption. An existing archive of the same date is never overwritten.
- **Restore** checks the `.sha256`, the passphrase and every entry before it writes anything; then writes each file to its relative path atomically with its recorded mode (`.env` and token files always `0600`), compares the result with the manifest, and runs `bundle install` when the target holds a Gemfile whose bundle is not satisfied. A file that already exists with the same contents is left as is (so a fresh git checkout is a valid target); one with other contents makes restore refuse unless `--force`. `--into ROOT` and `--home DIR` restore somewhere else, e.g. a temp dir to inspect a backup. `restore --force` is an owner action: inside an agent session it is refused like `publish`.
- **After a restore** three acts are left for the owner, and restore prints them: load the launchd agents with `podgen schedule`, re-consent YouTube from a terminal if the restored token has lapsed, and run `podgen status` as the proof.

Archives hold every key: keep them off public storage. `podgen-backup-*` is gitignored.

## Project Structure

```
podgen/
├── bin/
│   ├── podgen                # CLI executable (loads .env, dispatches commands)
│   └── tell                  # TTS pronunciation tool (standalone)
├── podcasts/<name>/
│   ├── guidelines.md         # Podcast format, style, sources, languages, publishing config
│   ├── queue.yml             # Fallback topic queue
│   ├── pronunciation.pls     # TTS pronunciation overrides (optional)
│   ├── known_vocabulary.yml  # Words excluded from vocabulary annotation (optional)
│   ├── intro.mp3 / outro.mp3 # Jingles (optional)
│   ├── site.css              # Custom CSS for the static site (optional)
│   ├── favicon.ico           # Site favicon (optional, auto-detected; .png/.svg also work)
│   └── .env                  # Per-podcast overrides (optional, gitignored)
├── lib/
│   ├── cli.rb                # CLI dispatcher: command registry, help, owner-action guard
│   ├── cli/
│   │   ├── generate_command.rb    # Pipeline dispatcher; the news pipeline
│   │   ├── generate_options.rb    # generate's option list (shared with the guard's dry parse)
│   │   ├── language_pipeline.rb   # Language pipeline (phased orchestrator)
│   │   ├── episode_selector.rb    # Shared episode selection (--date, positional, --last)
│   │   ├── podcast_command.rb     # Shared mixin: podcast name validation + config loading
│   │   ├── translate_command.rb   # Translate existing episodes to new languages
│   │   ├── voice_command.rb       # Voice or re-voice from script JSON
│   │   ├── render_command.rb      # Re-render script markdown from JSON
│   │   ├── scrap_command.rb       # Remove an episode + history entry
│   │   ├── move_command.rb        # Move episode artifacts to another date
│   │   ├── regen_command.rb       # Rebuild .mp4 / .srt / reconciled timestamps
│   │   ├── rss_command.rb         # RSS feed generation
│   │   ├── site_command.rb        # Static HTML website generation
│   │   ├── publish_command.rb     # Publish to Cloudflare R2, LingQ, YouTube
│   │   ├── unpublish_command.rb   # Remove from R2 or delete YouTube videos
│   │   ├── uploads_command.rb     # Multi-podcast regen + R2 + LingQ + YouTube batch
│   │   ├── tweet_command.rb       # Announce an episode on X
│   │   ├── schedule_command.rb    # Install launchd jobs (generate, uploads, status check)
│   │   ├── status_command.rb      # OK/OLD/WARN per podcast (content progress, warnings, announcements)
│   │   ├── stats_command.rb       # Podcast statistics, download analytics, vocabulary frequency
│   │   ├── analytics_command.rb   # Manage the Cloudflare analytics Worker
│   │   ├── validate_command.rb    # Validate config and output
│   │   ├── list_command.rb        # List available podcasts
│   │   ├── init_command.rb        # Create a podcast (skeleton or from an existing one)
│   │   ├── fork_command.rb        # Fork a podcast with all content into a new namespace
│   │   ├── add_command.rb         # Queue a priority link
│   │   ├── links_command.rb       # List/manage queued priority links
│   │   ├── exclude_command.rb     # Exclude URLs from future episodes
│   │   ├── vocab_command.rb       # Manage known vocabulary words
│   │   ├── revocab_command.rb     # Re-annotate vocabulary on transcripts
│   │   ├── reformat_command.rb    # Reformat transcripts
│   │   ├── cover_command.rb       # Generate episode cover images
│   │   ├── test_command.rb        # Run component test scripts
│   │   └── version.rb             # PodgenCLI::VERSION
│   ├── claude_models.rb      # Model registry: lines, roles, per-role effort, ENV overrides
│   ├── anthropic_client.rb   # Shared Anthropic client setup, text extraction, structured-output checks
│   ├── openai_client.rb      # Shared OpenAI client setup (transcription, translation)
│   ├── model_check.rb        # validate --models: one minimal request per configured chat model
│   ├── model_not_served_error.rb # A 404 naming the model: retired or mistyped, never retried
│   ├── usage_logger.rb       # Token/cache usage log lines for every Claude call
│   ├── agents/
│   │   ├── topic_agent.rb         # Claude topic generation (+ Hacker News keyword queries)
│   │   ├── research_agent.rb      # Exa.ai search
│   │   ├── script_agent.rb        # Claude script generation (structured output)
│   │   ├── script_reviewer.rb     # Deterministic checks (three mechanical auto-fixes) + AI review; never rewrites content
│   │   ├── translation_agent.rb   # Script translation (Claude or OpenAI backend, glossary)
│   │   ├── tts_agent.rb           # ElevenLabs TTS (pronunciation dictionaries, chunking)
│   │   ├── description_agent.rb   # Title/description cleanup and generation
│   │   ├── story_boundary_agent.rb # Marks a story's first/last transcript line, labels the rest soft/hard
│   │   ├── transcription_agent.rb # Backward-compat shim → OpenAI engine
│   │   ├── lingq_agent.rb         # LingQ lesson upload
│   │   ├── twitter_agent.rb       # X announcements (OAuth 1.0a; 402 = credits depleted)
│   │   └── cover_agent.rb         # ImageMagick cover image generation
│   ├── sources/
│   │   ├── base_source.rb         # Template base class for topic-based sources
│   │   ├── rss_source.rb          # RSS/Atom feed fetcher + episode fetcher
│   │   ├── hn_source.rb           # Hacker News Algolia API (keyword queries)
│   │   ├── claude_web_source.rb   # Claude + web_search tool
│   │   ├── bluesky_source.rb      # Bluesky AT Protocol post search
│   │   └── x_source.rb            # X (Twitter) via SocialData.tools API
│   ├── source_manager.rb     # Multi-source research coordinator
│   ├── source_registry.rb    # Registry of every external endpoint (rake health; gate scan)
│   ├── research_cache.rb     # File-based research cache (24h TTL)
│   ├── priority_links.rb     # YAML-backed priority link queue
│   ├── url_cleaner.rb        # Strip tracking params (utm_*, fbclid, etc.)
│   ├── transcription/
│   │   ├── base_engine.rb         # Shared base class (retries, logging)
│   │   ├── openai_engine.rb       # OpenAI gpt-transcribe (engine: "open")
│   │   ├── elevenlabs_engine.rb   # ElevenLabs Scribe (engine: "elab"); transcribe_lines for boundary marking
│   │   ├── spoken_lines.rb        # Word timestamps → sentence lines timed by spoken words + audio-event spans
│   │   ├── groq_engine.rb         # Groq hosted Whisper + word timestamps (engine: "groq")
│   │   ├── gemini_engine.rb       # Gemini Transcribe, Files API upload above 14 MB (engine: "gemi")
│   │   ├── engine_manager.rb      # Single or parallel comparison mode
│   │   ├── key_terms.rb           # Proper names of title + description → engine key terms
│   │   └── transcript_merger.rb   # Claude merge of multi-engine transcripts
│   ├── episode_source.rb     # Episode acquisition: local/YouTube/RSS, dedup, length filter
│   ├── title_match.rb        # Normalized-title match for the re-post guard
│   ├── feed_guid_record.rb   # Union-only record of every guid written to a feed
│   ├── repost_check.rb       # Re-post detection by text against published transcripts
│   ├── story_screen.rb       # Screens a story source before any cut: a tale, the show's language, the bulk of the audio
│   ├── youtube_downloader.rb # yt-dlp wrapper (metadata, audio download, captions)
│   ├── audio_trimmer.rb      # Trimming: skip/cut/snip, autotrim outro
│   ├── trim_planner.rb       # Story-boundary marking → skip/cut by the pause rule (pure)
│   ├── trim_rating.rb        # 0-100 trust rating for an automatic cut (pure)
│   ├── trim_replay.rb        # stats --trim-replay: automatic vs archived manual trims
│   ├── trim_feed_profile.rb  # A feed's archived trims: kept ranges, examples, anchors (read only)
│   ├── trim_examples.rb      # Marker examples from checked archived trims (pure)
│   ├── audio_assembler.rb    # ffmpeg wrapper (assembly, loudnorm, ID3)
│   ├── voicer.rb             # Voice a script: TTS per segment + assembly
│   ├── text_splitter.rb      # TTS chunking at natural boundaries
│   ├── episode_naming.rb     # The episode basename scheme (date, day slot, language tail)
│   ├── episode_history.rb    # Episode history (atomic YAML writes)
│   ├── history_maps.rb       # History lookups for feeds/site (per-language durations)
│   ├── episode_artifacts.rb  # Every on-disk file of one episode (scrap, move)
│   ├── episode_filtering.rb  # Shared MP3 glob/filter helpers
│   ├── episode_scanner.rb    # Publishable episodes (mp3 + transcript) for the publishers
│   ├── script_artifact.rb    # Canonical script JSON read/write
│   ├── script_renderer.rb    # Script JSON → markdown view (## Links)
│   ├── spoken_budget.rb      # Target length → spoken-character budget (script prompt + review)
│   ├── legacy_script_parser.rb # Markdown script → JSON for pre-JSON episodes
│   ├── timestamp_persister.rb # Word/segment timestamps → _timestamps.json
│   ├── subtitle_generator.rb # _timestamps.json → .srt
│   ├── subtitle_parser.rb    # SRT/VTT/JSON → plain text
│   ├── subtitle_reconciler.rb # Claude reconciliation of timestamps against the transcript
│   ├── subtitle_reconciliation_runner.rb # Runs reconciliation once per episode (regen --reconcile)
│   ├── video_builder.rb      # Cover + audio → .mp4 (reused while newer than the mp3)
│   ├── video_generator.rb    # ffmpeg video rendering
│   ├── deadline_command.rb   # External command with a deadline (its process group killed on expiry: video render, thumbnails, yt-dlp)
│   ├── rss_generator.rb      # RSS 2.0 + iTunes + Podcasting 2.0 feed, per language
│   ├── site_generator.rb     # Static HTML website (ERB templates), per language
│   ├── segment_timing.rb     # Sentence start times for the site's follow-along transcript
│   ├── transcript_renderer.rb # Shared transcript HTML rendering (RSS + site)
│   ├── transcript_parser.rb  # Transcript markdown structure (segments, vocabulary)
│   ├── transcript_discovery.rb # Existing transcripts (feed tags, episode pages, YouTube captions) before STT
│   ├── vocabulary_annotator.rb # CEFR vocabulary annotation (Claude + cognate filtering)
│   ├── vocab_ledger.rb       # Explained-lemma ledger + show token df (derived from transcripts)
│   ├── vocab_cache.rb        # Enrichment cache (output/<pod>/vocab_cache.yml)
│   ├── key_terms.rb          # Story-critical key-word candidates (tf × idf)
│   ├── known_vocabulary.rb   # Per-language known word lists
│   ├── word_stats.rb         # Vocabulary frequency (hunspell forms, language detection)
│   ├── vocab_health.rb       # Vocabulary census for stats --vocab-health
│   ├── spend_report.rb       # Per-step tokens, Claude dollars, TTS chars for stats --spend
│   ├── language_names.rb     # ISO 639-1 → language name
│   ├── cover_resolver.rb     # Shared cover lookup/generation (publish, pipeline, site, cover command)
│   ├── episode_cover_resolver.rb # Cover priority chain for a language-pipeline episode
│   ├── auto_cover_resolver.rb # image: auto — web search + Claude vision ranking
│   ├── image_searcher.rb     # DuckDuckGo image search for auto covers
│   ├── image_ranker.rb       # Claude vision ranking of cover candidates
│   ├── r2_publisher.rb       # rclone sync to Cloudflare R2 + announcements
│   ├── lingq_publisher.rb    # LingQ bulk publish with tracking
│   ├── youtube_publisher.rb  # YouTube publish: video, captions, playlist, tracking
│   ├── youtube_uploader.rb   # YouTube Data API client (OAuth)
│   ├── post_pipeline_uploads.rb # LingQ/YouTube uploads after generate
│   ├── publisher_shared.rb   # Shared publish helpers
│   ├── upload_tracker.rb     # uploads.yml (LingQ, YouTube, X), atomic
│   ├── regen_cache.rb        # In-process memoization of RSS + site regeneration
│   ├── analytics_client.rb   # Cloudflare Analytics Engine GraphQL client
│   ├── validators/           # podgen validate: guidelines, feed, episodes, history, freshness, covers, orphans …
│   ├── podcast_config.rb     # Config resolver (delegates parsing to GuidelinesParser)
│   ├── guidelines_parser.rb  # Parses guidelines.md sections into structured config
│   ├── podcast_validator.rb  # Runs the validators
│   ├── production_run.rb     # Detects a running production generate (dev-loop yield)
│   ├── connectivity.rb       # Network preflight before a scheduled run
│   ├── fixture_recorder.rb   # Records real API responses as test fixtures (rake fixtures:record)
│   ├── http_downloader.rb    # HTTP file download with retries
│   ├── remote_image_cache.rb # Caches a remote image URL under output/<podcast>/cache/ (LingQ image: URL)
│   ├── http_retryable.rb     # Mixin: HTTP-specific retries (includes Retryable)
│   ├── retryable.rb          # Mixin: exponential backoff retries
│   ├── atomic_writer.rb      # Temp file + rename writes
│   ├── yaml_loader.rb        # Safe YAML loading
│   ├── time_value.rb         # Seconds or min:sec with absolute? flag
│   ├── snip_interval.rb      # Unified skip/cut/snip interval math
│   ├── format_helper.rb      # Human-readable sizes and durations
│   ├── loggable.rb           # Mixin: logger accessor with $stderr fallback
│   ├── logger.rb             # Structured logging with phase timings
│   ├── templates/            # ERB templates + CSS for the site generator
│   └── tell/                 # TTS pronunciation tool modules
│       ├── config.rb         # Config loader (~/.tell.yml)
│       ├── detector.rb       # Language detection (Unicode + stop words)
│       ├── translator.rb     # Translation engines (DeepL, Claude, OpenAI)
│       ├── translation_service.rb # Failover chain across translation engines
│       ├── tts.rb            # TTS engines (ElevenLabs, Google)
│       ├── engine.rb / engine_pool.rb # Tell processing engine; thread-safe glosser/translator cache for the web UI
│       ├── glosser.rb        # Grammatical glossing via Claude
│       ├── espeak.rb         # eSpeak-ng wrapper: IPA phonetic transcription
│       ├── icu_phonetic.rb   # ICU transliteration: Cyrillic/Greek/Korean romanization
│       ├── kana.rb           # Japanese kana conversion utilities
│       ├── japanese_brackets.rb # Japanese reading brackets
│       ├── phonetic_systems.rb # Phonetic system definitions per language
│       ├── hunspell.rb       # Hunspell dictionary expansion
│       ├── hints.rb          # Style hint parser (/p, /c, /m, /f suffixes)
│       ├── history.rb        # REPL history
│       ├── colors.rb         # ANSI colorization for gloss/phonetic output
│       ├── error_formatter.rb # Friendly error messages for API errors
│       ├── processor.rb      # Main processing pipeline
│       ├── web.rb            # Sinatra web UI: SSE streaming, /speak, /systems
│       └── web/views/index.erb # Single-page web UI (HTML + CSS + JS)
├── docs/
│   ├── quickstart.md         # Your first news podcast in five steps
│   ├── cloudflare.md         # Cloudflare R2 + Worker + analytics + Tell Web setup
│   ├── pronunciation.md      # PLS format guide & IPA reference
│   └── DEV-LOOP.md           # How the project is developed (phases, gates, tiers)
├── scripts/
│   ├── run.sh                # launchd wrapper: generate, optional publish + Telegram alert
│   ├── run_uploads.sh        # launchd wrapper: podgen uploads
│   ├── run_status.sh         # launchd wrapper: status changes (+ weekly board) → Telegram
│   ├── prod_guard.sh         # Dev-loop hook: yield while a production generate, a scheduled run.sh job or the uploads batch runs, or near an installed job's UTC time
│   ├── serve.rb              # WEBrick static file server
│   ├── tell_web.rb           # Tell Web UI launcher
│   ├── install_hunspell_dicts.rb # Hunspell dictionaries for vocabulary frequency
│   ├── install_hooks.sh      # Installs the commit-msg guard hook
│   ├── commit_msg_guard.rb   # commit-msg hook: refuses private ids, clock times, listed terms
│   └── test_*.rb             # Manual component tests (most dispatched by `podgen test`)
├── test/
│   ├── unit/                 # Fast tier, no I/O (in the gate)
│   ├── integration/          # Offline subset in the gate
│   ├── api/                  # Keyed live checks (skip without keys; never in the gate)
│   ├── browser/              # Tell Web browser checks
│   └── fixtures/             # Recorded real responses, trimmed
├── output/<name>/
│   ├── episodes/             # MP3s, scripts/transcripts, timestamps, subtitles, videos, covers
│   ├── site/                 # Static HTML website (index + episode pages; <lang>/ per extra language)
│   ├── feed.xml              # RSS feed (feed-<lang>.xml per extra language)
│   ├── history.yml           # Episode history (dedup, per-language durations)
│   ├── uploads.yml           # Upload tracking (LingQ, YouTube, X)
│   ├── priority_links.yml    # Queued priority links
│   ├── excluded_urls.yml     # URLs excluded from future episodes
│   ├── feed_guids.yml        # Every <guid> the feeds have carried (a scrapped or moved slot is not reused)
│   ├── research_cache/       # Cached source results (24h)
│   ├── debug/                # First-attempt review bundles (BLOCKER runs); raw script responses (opt-in)
│   ├── run.lock              # Held while a generate, revocab, vocab edit or vocab clear runs
│   ├── job.lock              # Held by scripts/run.sh over generate + publish
│   └── uploads.lock          # Held while the uploads batch runs (output/ level, one per install)
└── logs/
    ├── <name>/               # Run logs per podcast (token usage, warnings, phase timings)
    └── launchd_stderr.log    # Shared stderr of the scheduled jobs (publish markers, warnings); the wrappers roll a log past 5 MB to <log>.1
```

## Development

```bash
bundle exec rake gate      # pre-commit gate: syntax + lint (standardrb; new files only — see .standard_todo.yml) + unit + offline integration + browser (headless Chrome; skipped with a warning when no Chrome is found, required in CI)
bundle exec rake test:browser  # site page behaviour (vocabulary tooltips) in headless Chrome
bundle exec rake test      # full suite (API-keyed tiers run only with keys present)
bundle exec rake test:unit # fast tier only
bundle exec rake health    # probe every registered external endpoint (network; see lib/source_registry.rb)
bundle exec rake fixtures:record  # re-record the network sources' test fixtures (network + keys; owner-run, never in the gate)
bundle exec ruby bin/podgen status  # OK/OLD/WARN per podcast; the daily check sends this output to Telegram, so log lines must stay secret-free
```

The gate tiers (unit, offline integration) never load `.env` and refuse a
TCP connection the test process itself opens through `TCPSocket` or
`Socket.tcp` (what `Net::HTTP` and the API clients use) to a host other than
loopback (`test/support/network_tripwire.rb`): a test that loses its stub
fails with `NetworkTripwire::Refused` instead of sending a request. Child
processes a test starts and raw `Socket#connect` calls are not covered. Only
a run that includes `test/api/` (`rake test`,
`rake test:api`, or a single file from that directory) loads `.env` and
runs without the tripwire.

The repository is public, so the gate also scans every tracked file
(`test/unit/test_tracked_tree_hygiene.rb`): no home directory path, no 7–8 digit
id outside its placeholder allow-list (recorded fixtures exempt), and no clock
time written as a schedule in `lib/`, `scripts/`, `bin/` or the README's batch
lines. Use `HH:MM`, `<pod>` and placeholder ids in examples; schedule times
live only in the installed plists.

Owner-only commands (`publish`, `unpublish`, `uploads`, `tweet`, `schedule`,
`analytics`, `generate --youtube/--lingq`, and `test lingq_upload`, whose
script creates a real LingQ lesson) refuse to run inside a Claude
Code session (`CLAUDECODE=1`) with exit 2. Of these only `generate`, `publish`,
`unpublish` and `tweet` honour dry-run, so only their dry runs pass: the
global `podgen --dry-run <command>`, or `--dry-run` right after the podcast
name (`unpublish` takes the global flag only). `uploads`, `schedule` and
`analytics` ignore dry-run and are refused even with it. With `POSIXLY_CORRECT`
set the option parser stops at the first positional, so only the global flag
counts for `publish`/`tweet` under that variable. A `--dry-run` that
follows a bare option (`publish <pod> --date --dry-run`) may be swallowed as
that option's value, so it is refused. For `generate` the guard parses the
arguments with generate's own option list, so it refuses exactly what would
enable an upload: `--youtube`/`--lingq`, any prefix OptionParser expands
(`--you`, `--lin`), the single-dash completions `-y`/`-l`, and flags behind a
`--` that a value-taking option swallowed (`--title -- --you`). Arguments
generate's parser would reject are refused if any token looks like an upload
flag. To run
one deliberately from the Claude Code prompt: `! PODGEN_OWNER=1 bin/podgen publish <pod>`.

The gate is also what CI runs. Adding a hard-coded URL to a new
external host fails the gate until the host is registered in
`lib/source_registry.rb` (constant-built or interpolated URLs escape
the scanner — register those hosts manually). `podgen validate` includes a freshness
check: a podcast whose newest episode is older than ~2× its usual
cadence is flagged OLD (a stalled scheduled pipeline shows up here
rather than silently).

### Public-surface guards

The repository is public. `scripts/install_hooks.sh` installs
`scripts/commit_msg_guard.rb` as the `commit-msg` hook (once per clone; a
worktree shares it; it refuses to replace a hook it did not write unless
`--force`). The hook refuses a commit message whose subject or body carries an
id of a private register (`Q-<n>`, `I-<n>`, `R<n>-<n>`; packet ids
`P<n>-<m>` are fine), a clock time (`H:MM`/`HH:MM` outside backticks — put a
duration in a code example in backticks; a time with a zone word is refused
everywhere), a day-part ("overnight", "this morning", "tonight", …), an
assistant attribution line, or a term from an optional local list (one term
per line, case-insensitive; `$PODGEN_PUBLIC_TERMS` or the gitignored
`.docs/public-terms.txt`). Pull request bodies start from
`.github/pull_request_template.md`.

## Testing Individual Components

```bash
podgen test research       # Exa.ai search
podgen test rss            # RSS feed fetching
podgen test hn             # Hacker News search
podgen test claude_web     # Claude web search
podgen test bluesky        # Bluesky post search
podgen test x              # X (Twitter) search via SocialData
podgen test script         # Claude script generation
podgen test tts            # ElevenLabs TTS
podgen test assembly       # ffmpeg assembly
podgen test translation    # Claude script translation
podgen test transcription  # Transcription engines (podgen test transcription <podcast|file> [open|elab|groq|gemi|all])
podgen test sources        # Every configured source for a podcast
podgen test reviewer_recall BUNDLE.json...  # Script reviewer at low effort vs the saved default review (BLOCKER recall)
```

## Cost Estimate

Claude usage per news episode, as measured in the run log of a four-language episode on 2026-10-12 (all roles on the opus line unless noted; see `lib/claude_models.rb`):

| Stage | Calls | Input tokens | Output tokens |
| --- | --- | --- | --- |
| Topics | 1 | 0.7k | 0.3k |
| Script | 2 (one rewrite after a blocker) | 18k each | 8–9k each |
| Review | 2 | 23k each | 3–4k each |
| Translation | 1 per language | 2.9k | 9–14k |

The two short-output roles (description, language detection) run at low effort. The heavier roles were measured at low on real inputs (2026-10-12, one sample each) and stay at the API default: the reviewer returned a different set of findings, the Spanish translation read less fluently, and the script came out about 40% shorter than the configured length. `CLAUDE_EFFORT_<ROLE>=low` still lets you take that trade per role.

Multiply by the current price list of the resolved models. Other costs per episode:

- Exa.ai: ~$0.03 (4 searches + summaries)
- Claude web search source (haiku line): ~4 `web_search` calls per episode when enabled
- Hacker News: free (Algolia API)
- Bluesky: free (AT Protocol, requires account)
- X (Twitter) source: ~$0.01 (SocialData.tools, $0.0002/tweet); X announcements use the X API's pay-per-use credits
- RSS feeds: free
- ElevenLabs: varies by plan; each language is voiced separately

Every Claude call logs its token counts (`Input: … | Output: …`) in `logs/<podcast>/`, so the real numbers for your show are one grep away.

**Language pipeline** per episode:

- OpenAI transcription (gpt-transcribe): billed per audio minute (see OpenAI pricing)
- Claude (sonnet line, description cleanup/generation at low effort): a few thousand tokens per episode
- No TTS or research costs

## Tell — TTS Pronunciation Tool

`tell` is a standalone command-line tool for pronouncing text via TTS with automatic translation. Designed for language learning: type a word or phrase in your native language and hear it spoken in the target language.

### Prerequisites

- **Ruby 3.4+**
- At least one TTS API: [ElevenLabs](https://elevenlabs.io/) or [Google Cloud TTS](https://cloud.google.com/text-to-speech)
- At least one translation API: [DeepL](https://www.deepl.com/pro-api), [Anthropic](https://console.anthropic.com/) (Claude), or [OpenAI](https://platform.openai.com/)
- **Optional phonetic engines** (fall back to Claude AI if not installed):
  - **espeak-ng**: `brew install espeak-ng` — accurate IPA transcription for 36+ languages
  - **libicu**: ships with macOS (also `brew install icu4c`) — Cyrillic/Greek/Korean romanization via `ffi-icu` gem

### Setup

Create `~/.tell.yml`:

```yaml
original_language: en
target_language: sl
voice_id: "your_elevenlabs_voice_id"
tts_engine: elevenlabs              # elevenlabs | google
translation_engine: deepl           # deepl | claude | openai
```

Set API keys in your environment (or `.env` / `~/.env`):

```
ELEVENLABS_API_KEY=...    # Required for ElevenLabs TTS
DEEPL_AUTH_KEY=...        # Required for DeepL translation
```

Or use alternative engines:

```yaml
# Google TTS
tts_engine: google
voice_id: "sl-SI-Wavenet-A"
# Requires GOOGLE_API_KEY

# Claude translation
translation_engine: claude
# Requires ANTHROPIC_API_KEY

# OpenAI translation
translation_engine: openai
# Requires OPENAI_API_KEY
```

#### Per-language overrides

Use the `languages:` block to override settings for specific target languages (e.g. use ElevenLabs for Japanese where Google TTS struggles with kanji):

```yaml
tts_engine: google                  # Default: Google TTS
voice_id: "sl-SI-Chirp3-HD-Kore"

languages:
  ja:
    tts_engine: elevenlabs          # Japanese: use ElevenLabs instead
    voice_id: "japanese_voice_id"
  ko:
    voice_id: "korean_voice_id"     # Korean: different voice, same engine
```

Overrides are merged when the target language matches (via `-t` or `target_language`). CLI flags (`-e`, `-v`) take highest priority. When `-e` overrides the TTS engine to a different engine than the language block configures, voice settings from the language block are skipped (they'd be for the wrong engine).

#### Translation failover

Configure multiple engines as a failover chain — if the primary times out or fails, the next engine is tried automatically:

```yaml
translation_engine:
  - deepl
  - claude
```

The per-engine timeout defaults to 8 seconds (override with `TELL_TRANSLATE_TIMEOUT` env var or `translation_timeout` in config).

### Usage

Three input modes:

```bash
# Argument mode — translate and speak
tell "good morning"

# Pipe mode — read from stdin
echo "good morning" | tell

# Interactive mode — REPL with history (up/down arrows)
tell
```

In interactive mode, just start typing. History is saved to `~/.tell_history` (1000 entries) and supports up/down arrow navigation. New input interrupts any currently playing audio.

### How it works

1. **Auto-detects** the language of your input (Unicode script analysis + stop words)
2. If input is in your **native language** → translates to target language, prints translation, speaks it
3. If input is already in the **target language** → speaks it directly

```
$ tell "good morning"
SL: dobro jutro
[audio plays]

$ tell "dobro jutro"
[audio plays directly — already in target language]
```

**Explanation detection:** If a translation engine returns text much longer than the input (e.g. an LLM explanation instead of a translation), it's detected and shown with an error prefix — no speech, no add-ons. Thresholds are script-aware: 3x for Latin scripts, 8x for dense scripts (CJK, Hangul, Thai, Arabic, Hebrew, Devanagari) since they naturally expand 4-6x into European languages.

### Flags


| Flag                  | Description                                                 |
| --------------------- | ----------------------------------------------------------- |
| `-f, --from LANG`     | Override origin language (e.g. `en`)                        |
| `-t, --to LANG`       | Override target language (e.g. `ja`)                        |
| `-e, --engine NAME`   | Override TTS engine (`elevenlabs` or `google`)              |
| `-v, --voice ID`      | Override voice ID                                           |
| `-o, --output FILE`   | Save audio to file instead of playing                       |
| `-r, --reverse`       | Show reverse translation for target-language input          |
| `-g, --gloss [OPTS]`  | Grammatical gloss (`p`=phonetic, `r`=reverse, e.g. `-g pr`) |
| `-p, --phonetic`      | Show phonetic reading (kana/pinyin/romanization)            |
| `-s, --system SYSTEM` | Set phonetic system (e.g. `hepburn`, `pinyin`, `ipa`)       |
| `-n, --no-translate`  | Speak text as-is without translation                        |
| `-h, --help`          | Show help                                                   |


### Reverse translation

When you type text in the target language, use `-r` (or set `reverse_translate: true` in config) to see a translation back to your native language:

```
$ tell -r "dobro jutro"
EN: good morning
[audio plays]
```

### Grammatical glossing

Use `-g` to see word-by-word grammatical analysis (powered by Claude):

```
$ tell -g "dobro jutro"
GL: dobro(adj.n.sg.A) jutro(n.n.sg.A)
[audio plays]
```

Use `-g r` for glossing with translations:

```
$ tell -g r "dobro jutro"
GR: dobro(adj.n.sg.A)good jutro(n.n.sg.A)morning
[audio plays]
```

Glossing requires `ANTHROPIC_API_KEY`. The model defaults to the opus line of the model registry (`lib/claude_models.rb`; configure with `gloss_model` in `~/.tell.yml` or `TELL_GLOSS_MODEL` env).

Agrammatical forms are detected and marked: `*restavraciju*restavracijo(n.f.A.sg)restaurant` — the asterisks show the error and correction.

For more reliable error detection, use **multi-model consensus** — multiple models gloss in parallel, and a reconciler only keeps error markings where models agree:

```yaml
gloss_model:
  - opus
  - sonnet
```

This prevents over-correction (Opus) and missed errors (Sonnet) by requiring agreement from both models.

### Phonetic reading

Use `-p` to show phonetic readings alongside TTS playback:

```
$ tell -p "今日はいい天気です"
PH: きょう・わ・いい・てんき・です
[audio plays]

$ tell -p "dober dan"
PH: /ˈdɔːbəɾ ˈdaːn/
[audio plays]
```

Combine with gloss (`-g p`) for inline phonetic in grammatical analysis:

```
$ tell -g p "dober dan"
GL: dober[ˈdɔːbəɾ](adj.m.N.sg) dan[ˈdaːn](n.m.N.sg)
[audio plays]
```

Like `gloss_model`, `phonetic_model` accepts an array for multi-model consensus. Defaults to the first `gloss_model` (override with `phonetic_model` in config or `TELL_PHONETIC_MODEL` env).

#### Phonetic systems

Each language has multiple phonetic systems available. Use `--ps` to select one:

```
$ tell --ps hepburn -p "今日はいい天気です"
PH: kyō wa ii tenki desu
[audio plays]

$ tell --ps ipa -p "今日はいい天気です"
PH: /kjoɯ wa ii teɴki desɯ/
[audio plays]
```

Available systems per language (first is the default):


| Language                          | Systems                                | Engine               |
| --------------------------------- | -------------------------------------- | -------------------- |
| Japanese                          | `hiragana`, `hepburn`, `kunrei`, `ipa` | AI, Kana, Kana, Kana |
| Chinese                           | `pinyin`, `zhuyin`, `ipa`              | AI, AI, AI           |
| Korean                            | `rr`, `mr`, `ipa`                      | ICU, AI, eSpeak      |
| Arabic                            | `romanization`, `ipa`                  | AI, AI               |
| Thai                              | `rtgs`, `ipa`                          | AI, AI               |
| Georgian                          | `national`, `ipa`                      | AI, eSpeak           |
| Greek                             | `elot`, `ipa`                          | ICU, eSpeak          |
| Cyrillic (ru, uk, bg, sr, mk, be) | `scholarly`, `simple`, `ipa`           | ICU, ICU, eSpeak     |
| Indic (hi, sa, ne, mr)            | `iast`, `ipa`                          | AI, AI               |
| Hebrew (he, yi)                   | `standard`, `ipa`                      | AI, AI               |
| Other languages                   | `ipa`                                  | eSpeak or AI         |

Korean: `rr` = Revised Romanization, `mr` = McCune-Reischauer. "Other languages" covers eSpeak's 36 languages (falls back to AI when eSpeak isn't installed).


**Phonetic engine cascade:** Kana (Japanese hepburn/kunrei/IPA from AI hiragana) → eSpeak-ng (IPA, 36 langs) → ICU transliteration (Cyrillic/Greek/Korean) → Claude AI (everything else). Rule-based engines are faster, free, and more accurate than AI. eSpeak-ng and libicu are optional — if not installed, Claude handles everything.

Set a default in `~/.tell.yml`:

```yaml
phonetic_system: ipa          # global default
# or per-language:
phonetic_system:
  ja: hepburn
  zh: pinyin
```

Override via environment: `TELL_PHONETIC_SYSTEM=ipa`.

### Style hints

Append style suffixes to input text for formality and voice control:


| Suffix | Effect                                      |
| ------ | ------------------------------------------- |
| `/p`   | Polite/formal register                      |
| `/c`   | Casual/informal register                    |
| `/m`   | Use male voice (`voice_male` in config)     |
| `/f`   | Use female voice (`voice_female` in config) |


Combine freely: `/pm` = polite + male, `/cf` = casual + female.

```
$ tell "good morning /pm"
SL: dobro jutro
[audio plays with male voice, polite translation]
```

Voice switching requires `voice_male` and/or `voice_female` in `~/.tell.yml`.

### Advanced configuration

Full `~/.tell.yml` options:

```yaml
original_language: en               # Your native language (ISO 639-1)
target_language: sl                  # Language you're learning
voice_id: "elevenlabs_voice_id"     # TTS voice
voice_male: "elevenlabs_male_id"    # Optional: voice for /m hint
voice_female: "elevenlabs_female_id" # Optional: voice for /f hint
tts_engine: elevenlabs              # elevenlabs | google
translation_engine: deepl           # deepl | claude | openai (or array)
tts_model_id: eleven_multilingual_v2    # ElevenLabs model
output_format: mp3_44100_128        # ElevenLabs output format
reverse_translate: false            # Always show reverse translation
gloss: false                        # Always show grammatical gloss
phonetic: false                     # Always show phonetic reading
gloss_model: opus                    # opus | sonnet | haiku (or array for multi-model consensus)
# gloss_model:                      # multi-model consensus example
#   - opus
#   - sonnet
phonetic_model: opus                 # opus | sonnet | haiku (or array for multi-model consensus; default: first gloss_model)
phonetic_system: ipa                 # Default phonetic system (or hash of lang→system)
translation_timeout: 8.0            # Per-engine timeout (seconds)

# Per-language overrides (merged when target language matches):
# languages:
#   ja:
#     tts_engine: elevenlabs        # Use ElevenLabs for Japanese
#     voice_id: "japanese_voice_id"
#   ko:
#     voice_id: "korean_voice_id"

# API keys (can also be set via environment variables)
# deepl_auth_key: "..."            # or DEEPL_AUTH_KEY env
# anthropic_api_key: "..."         # or ANTHROPIC_API_KEY env
# openai_api_key: "..."            # or OPENAI_API_KEY env
# elevenlabs_api_key: "..."        # or ELEVENLABS_API_KEY env
# google_api_key: "..."            # or GOOGLE_API_KEY env
```

The `languages:` block lets you override any top-level setting per target language. When you use `-t ja`, settings from `languages.ja` are merged on top of the defaults. CLI flags (`-e`, `-v`) still take highest priority. When `-e` selects a different TTS engine than the language block specifies, voice settings (`voice_id`, `voice_male`, `voice_female`) from the language block are skipped — they'd be for the wrong engine.

Overridable keys per language: `tts_engine`, `voice_id`, `voice_male`, `voice_female`, `tts_model_id`, `output_format`, `translation_engine`, `phonetic_system`.

### Environment variables

Tell loads `.env` from the code root and `~/.env`. Available variables:


| Variable                 | Description                                             |
| ------------------------ | ------------------------------------------------------- |
| `ELEVENLABS_API_KEY`     | ElevenLabs TTS                                          |
| `GOOGLE_API_KEY`         | Google Cloud TTS                                        |
| `DEEPL_AUTH_KEY`         | DeepL translation                                       |
| `ANTHROPIC_API_KEY`      | Claude translation + glossing                           |
| `OPENAI_API_KEY`         | OpenAI translation                                      |
| `CLAUDE_TELL_TRANSLATE_MODEL` | Claude model for translation (default: the sonnet line in lib/claude_models.rb; `CLAUDE_SONNET_MODEL` overrides the line) |
| `OPENAI_TRANSLATE_MODEL` | OpenAI model for translation (default: gpt-4o-mini)     |
| `TELL_TRANSLATE_TIMEOUT` | Per-engine timeout in seconds (default: 8)              |
| `TELL_GLOSS_MODEL`       | Override gloss_model config                             |
| `TELL_PHONETIC_MODEL`    | Override phonetic_model config                          |
| `TELL_PHONETIC_SYSTEM`   | Override phonetic_system config                         |


### Supported languages

`tell` auto-detects 30+ languages including: Arabic, Chinese, Croatian, Czech, Danish, Dutch, English, Estonian, Finnish, French, German, Hebrew, Hindi, Hungarian, Indonesian, Italian, Japanese, Korean, Latvian, Lithuanian, Norwegian, Polish, Portuguese, Romanian, Russian, Serbian, Slovak, Slovenian, Spanish, Swedish, Thai, Turkish, Ukrainian, Vietnamese.

### Examples

```bash
# Quick translation + pronunciation
tell "How are you?"

# Override target language on the fly
tell -t ja "good morning"

# Save pronunciation to file
tell -o morning.mp3 "good morning"

# Pipe text through tell
echo "I love programming" | tell

# Speak without translating (already in target language)
tell -n "dobro jutro"

# Interactive mode with reverse translation and glossing
tell -r -g r
```

### Web UI

Tell also ships a browser-based interface with the same features as the CLI:

```bash
ruby scripts/tell_web.rb        # http://localhost:9090
ruby scripts/tell_web.rb 8080   # custom port
```

Features:

- **Real-time streaming** — translation, audio, reverse, phonetic, and gloss results stream in via SSE as they become available
- **Addon pills** — toggle reverse, phonetic, gloss, +words (inline phonetic), +trans independently. State persists across page reloads
- **Phonetic system selector** — dropdown per target language (e.g. Hiragana/Hepburn/IPA for Japanese). Results cached per system to avoid re-calling AI on switch
- **Style hint pills** — polite/casual, male/female voice
- **Language selector** — swap languages, auto-detect source language
- **History** — last 50 phrases, click to replay

**Endpoints:**

- `GET /` — HTML page with textarea, addon/style pills, language selectors, audio playback
- `GET /speak?text=...` — SSE stream with events: `translation`, `audio` (base64), `speak_text`, `reverse`, `phonetic`, `gloss`/`gloss_translate`, `error`, `done`
- `GET /systems?lang=xx` — JSON array of `{key, label, separator}` for phonetic system dropdown

**SSE params:** `text`, `from`, `to`, `hint`, `reverse`, `phonetic`, `gloss`, `gloss_phonetic`, `gloss_translate`, `phonetic_system`, `no_tts`, `no_translate`, `token`

Optional security: set `TELL_WEB_TOKEN` to require authentication (pass as `?token=...` URL param or `Authorization: Bearer ...` header). Rate limited to 30 requests/minute per IP by default (`TELL_WEB_RATE_LIMIT`).

Environment variables: `TELL_WEB_PORT` (default 9090), `TELL_WEB_BIND` (default localhost), `TELL_WEB_TOKEN`, `TELL_WEB_RATE_LIMIT`.

### Cost

- **DeepL translation**: Free tier available (500k chars/month)
- **Claude translation**: ~$0.001 per phrase (Sonnet)
- **OpenAI translation**: ~$0.0001 per phrase (gpt-4o-mini)
- **ElevenLabs TTS**: varies by plan
- **Google TTS**: $4 per 1M characters (Standard), $16 per 1M characters (WaveNet)
- **Glossing**: ~$0.01 per phrase (Claude Opus, default; ~$0.001 with Sonnet, ~$0.0005 with Haiku)

