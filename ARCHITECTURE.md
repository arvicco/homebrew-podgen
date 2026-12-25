# Architecture & Design Rationale

This document captures **why** the codebase is shaped the way it is. It is not a module inventory — use code navigation for "what exists where." Record a decision here only if the rationale is non-obvious from reading the code and would plausibly get re-litigated without it.

When a decision recorded here is revisited or reversed, update or remove the entry in the same commit as the code change.

---

## Two pipelines, not one generic one

News (`type: news`) and Language (`type: language`) are intentionally separate entry points (`lib/cli/generate_command.rb`, `lib/cli/language_pipeline.rb`) rather than a single parameterised pipeline.

**Why.** The two have almost no overlap in control flow. News goes *outward*: research → script → TTS → MP3. Language goes *inward*: existing audio → STT → reconciliation → trim. Unifying them behind a common interface would mean a config object full of conditional fields and a pipeline full of `if type == :news` branches. The Tell tool (`lib/tell/`) is standalone for the same reason — it shares vocabulary rendering but nothing else.

**Implication.** When adding a feature, ask which pipeline it belongs to. If it's genuinely cross-cutting (e.g., transcript rendering, upload tracking), factor it as a shared module; do not reach for a common pipeline abstraction.

---

## Cognate filtering is code, not prompt

Vocabulary filtering for cognates (words similar enough to the target-language equivalent that a learner doesn't need them flagged) lives in `VocabularyAnnotator#filter_cognates` — deterministic code using ICU transliteration (`Cyrillic-Latin; Latin-ASCII`) + Levenshtein distance with length-adaptive thresholds.

**Why.** LLM prompts are unreliable for exclusion tasks. "Remove cognates" in a prompt produces inconsistent, language-dependent results and silently drops legitimate entries. The LLM still contributes `similar_translations` (cross-script comparison inputs the code can't derive), but the decision to exclude is deterministic.

**Implication.** When tempted to add "and don't include X" to a prompt, check whether the exclusion can be done post-hoc in code. It almost always can, and it will be more reliable.

---

## Vocabulary memory is derived; selection is by level band

`VocabLedger` (`lib/vocab_ledger.rb`) is rebuilt on every run from the show's `*_transcript.md` files in basename order, parsing the vocabulary sections with `TranscriptRenderer#parse_vocab_entries`; it answers how often and when a lemma was explained (spaced re-exposure gaps `[8, 20, 50]`, excluded after four; re-exposures capped at a quarter of the entries emitted, oldest first, freed slots refilled from new words or the section shrinks) and the show's document frequency per body token. `before:` cuts it at a basename so a re-annotation sees only the past. For Slovenian, Croatian and Polish the ledger key drops a trailing reflexive particle (`se`/`si`/`się`), so "bać się" and "bać" are one lemma; Spanish/Italian `-rse`/`-rsi` stay whole. `VocabCache` (`lib/vocab_cache.rb`, `output/<pod>/vocab_cache.yml`) holds enrichments per lemma and target language, written atomically once per annotate; an entry records the part of speech it was paid for (another part of speech is a miss and replaces it; entries without one match any), and a blank gloss is neither a hit nor stored. `KeyTerms` (`lib/key_terms.rb`) scores story-critical tokens by tf × idf against the ledger. When `max` binds, `VocabularyAnnotator#select_by_bands` fills per-band quotas (distance above the cutoff 0/1/2+, preset weights per `priority:`) by tf × idf, spilling unfilled quota down then up; key and `--include` entries are pinned outside the selection.

**Why.** The transcripts are already the record of what each episode explained; a stored ledger would be a second source of truth that goes stale when an episode is re-annotated or deleted, and 400 transcripts parse in well under a second. The cache is different: it saves paid calls and keeps one gloss per lemma, so it is stored — but as derived data, not a frozen schema. Selecting by level alone either pinned everything to the cutoff or filled B1 shows with C2 words; bands keep a deliberate spread and let frequency decide within it.

**Implication.** Anything that changes the vocabulary entry line format breaks the ledger (and WordStats, the renderer, the census) together — the line format is the contract; sub-headings (`### Key words` / `### Also new`) are additive and every parser ignores them. Multi-language gloss lines are positional (one per heading language, in heading order), so a language without a gloss is written as the placeholder line `  - —`, which the parser counts and drops; the IPA is always `/…/` and a single-language gloss always follows `—`, the two shapes the entry regex needs. Do not add a persisted ledger; deleting `vocab_cache.yml` must always be safe.

---

## Twitter publish is non-fatal by design

`R2Publisher#tweet_new_episodes` (`lib/r2_publisher.rb`) rescues all Twitter errors and logs `"non-fatal"` with the exception class. A failed tweet never aborts a publish. HTTP 402 (X pay-per-use credits at zero) raises `TwitterAgent::CreditsDepleted` after one call instead of being retried.

**Why.** Publish is the critical path — R2 upload, RSS regeneration, LingQ, YouTube. A social-media side effect should not block or roll back the primary artifact shipping. The `UploadTracker` only records the tweet after success, so a failed tweet is naturally retried on the next publish. Non-fatal is not invisible, though: the warning went unseen for 54 days once, because the status board read only the generate logs. `podgen status` now reads the scheduled publishes' stderr (bracketed by `scripts/run.sh` markers) and compares the newest episode with the newest tweeted one, so a silent side effect still trips a WARN.

**Implication.** When adding new side effects to publish, default to non-fatal with tracker-based retry, and give the status board a content-progress check for the side effect's own output (what the listener would see), not just the warning line.

---

## One transcript renderer, driven by a flag

`TranscriptRenderer` is shared by RSS (`RssGenerator`) and site (`SiteGenerator`). RSS passes `vocab: false` (strips vocab, removes bold markers); site uses the default `vocab: true` (linked words + rendered definitions). Source links (`- [title](url)`, written raw by `ScriptRenderer`) are read with one pattern, `TranscriptRenderer::MARKDOWN_LINK` — one level of `[..]` in a title and of `(..)` in a URL — by the feed HTML, the site and `LegacyScriptParser` alike (P17-3).

**Why.** There is exactly one source of truth for how a transcript turns into HTML. The two consumers differ only in whether vocabulary annotation is *rendered* — not in transcript structure, segmentation, or escaping. A second renderer would drift.

**Implication.** If a consumer needs a third variant, add a flag or a rendering option; do not fork the renderer.

---

## Retry mixins split: `Retryable` vs `HttpRetryable`

Two mixins exist (`lib/retryable.rb`, `lib/http_retryable.rb`) with overlapping-looking APIs (`with_retries`, `with_http_retries`).

**Why.** HTTP failures have their own vocabulary (status codes, `Retry-After`, transient vs permanent by class) that doesn't map cleanly onto a generic retry loop. Forcing one generic `Retryable` to understand HTTP leaks HTTP concerns into every caller; keeping them separate means generic retries stay simple and HTTP retries can be smart about `429`/`503`/network errors.

**Implication.** Use `HttpRetryable` for anything that hits an HTTP endpoint; `Retryable` for non-HTTP flakiness (filesystem, subprocesses, etc.). Don't merge them.

`RemoteImageCache` (`lib/remote_image_cache.rb`, a LingQ `image:` given as a URL) follows the seam pattern: an injected `fetcher` callable in tests, `with_http_retries` by default; it caches into `output/<podcast>/cache/` keyed by a URL digest.

---

## Atomic writes for history and cache

History (`episode_history.rb`), caches (`research_cache.rb`), and upload tracking (`upload_tracker.rb`) all write via temp file + rename; so do the published rewrites — `*_timestamps.json` (`TimestampPersister`), transcripts (`TranscriptParser.write`), the feed (`RssGenerator#generate`), the pronunciation-dictionary cache and a forked `uploads.yml` (P19-2).

**Why.** The canonical failure mode is a crash mid-write producing a half-written YAML that poisons all subsequent runs. `File.rename` is atomic on POSIX; temp + rename turns a partial-write failure into a no-op.

**Implication.** Any new persistent state file that the pipeline depends on for correctness should use the same pattern. Import `AtomicWriter` rather than rolling a new one.

**Lost files are not empty ones (P25-4).** A ledger read (`YamlLoader.load(..., raise_on_error: true, empty: :raise)`, used by the strict readers of `history.yml` and `uploads.yml`) raises on a file that exists but is empty or a bare `---`, as it does on a corrupt one, so a writer never rewrites a lost history or ledger as a fresh one; other strict reads (`excluded_urls.yml`, `queue.yml`, the known-vocabulary file, …) still read an empty file as the default. A missing file still reads as the default, so new shows start as before; the places where a missing file would do public damage check for it themselves: the unattended `uploads` batch, for a pod whose `uploads.yml` is absent while its episodes dir holds `.mp4`/`.srt` files (written by uploads, but also before a first upload and by regen), runs only the R2 file sync (no tweets) and skips the YouTube and LingQ uploads, failing the tick, and `R2Publisher` refuses the sync when the episodes dir holds mp3s for fewer dates than `history.yml` lists, and bounds every sync with `rclone --max-delete 25` (`publish --max-delete N` overrides it).

---

## Error severity: fatal / retryable / skippable

Every broad `rescue` in `lib/` (no class, `=> e`, `StandardError`, `Exception`, or a modifier `stmt rescue x`) belongs to one of three buckets, annotated at the rescue site:

- **fatal** — the canonical outputs (audio, transcript, feed, site) were not produced. The error escapes to the top-level handler, which logs the exception class and fails the run (a CLI command's handler that reports and exits 1 is fatal too). One stated exception: at publish, `PublishCommand` regenerates the feed first (fatal, unrescued) and the site second; a site-only failure is skippable — `Warning: site/feed regen failed: <Class>: <message>` at every verbosity, the line the status board's publish-warning streak reads — because the feed podcast apps parse is already fresh and the next publish rebuilds the site. `PublisherShared#regenerate!` (the publishers' own regen, reached only when `PublishCommand` did not already regen in-process) still treats feed and site together as skippable-with-warning.
- **retryable** — transient HTTP/API flakiness. Handled by `Retryable`/`HttpRetryable`; never hand-rolled.
- **skippable** — a side effect or enrichment (tweet, LingQ/YouTube upload, vocabulary, cover, subtitle reconciliation). The run continues; tracker-based retry picks it up on the next publish where applicable. A handler that logs names **the exception class** in its warning. Three quiet sub-cases log nothing: a **silent fallback** — a value-parsing guard that substitutes a default (`JSON.parse(body) rescue {}`, `Float(str) rescue nil`, `File.size(f) rescue 0`), annotated `# skippable: silent fallback — <value>`; a **transport guard** — a handler around a best-effort side channel (a client write, a discovery fetch) whose failure is itself the outcome, annotated `# skippable: transport guard — <channel>`; and a handler that hands the exception on instead of logging it (an error result or error callback).

**Why.** A broad `rescue => e` that prints only `e.message` makes a revoked API key (permanent) indistinguishable from a network blip (transient) — the operator sees the same "non-fatal" warning forever. Naming the class in the warning is the cheapest possible signal split. Even cache reads narrow their rescue to the expected classes (`word_stats.rb#load_cache` rescues `Psych::Exception`/`Errno::ENOENT` — corrupt or vanished means "cache miss"; anything else raises). Modifier rescues are limited to cosmetic guards like `logger.phase_end(...) rescue nil`, silent fallbacks and transport guards.

**Implication.** New broad rescue sites must carry a comment that starts with the bucket (`# skippable: …`, `# fatal: …`, `# retryable: …`) on the rescue line, in the comment block directly above it, or as the first comment of a rescue clause's body, and include `e.class` in any warning they log. A unit test parses `lib/` and fails on any broad rescue without one. If you can't say which bucket a rescue is in, it's probably fatal — let it raise.

## Model IDs live in one registry

`lib/claude_models.rb` holds `LINES` (the newest model in each line: opus, sonnet, haiku) and `ROLES` (each call site's role → line). Every Claude call resolves its model through `ClaudeModels.for(:role)`; nothing else in `lib/` may contain a model ID literal (a unit test greps for it).

**Why.** Before P1-0, IDs were hard-coded at eleven sites in eight files with ad-hoc ENV knobs, so a generation bump was a hunt and three sites had no override at all. A manual model switch in 2026-10 then exposed a second hazard: thinking-default models put a thinking block first, so `content.first.text` broke.

**Implication.** A generation bump is a three-line change to `LINES`. Overrides resolve per-role ENV (`CLAUDE_<ROLE>_MODEL`) → per-line ENV (`CLAUDE_OPUS_MODEL` etc.; `CLAUDE_MODEL` aliases the opus line) → default. Read response text through `AnthropicClient.text_of(message)`, never `content.first.text`. The keyed drift test under `test/api` tells you when a line has a newer ID. Effort is per role too: `ClaudeModels.effort(:role)` (nil = omit; `CLAUDE_EFFORT_<ROLE>` overrides) and every call site splats `AnthropicClient.effort_params(role)` (`output_config: {effort:}`; structured callers pass `format:` to merge beside it) — short-output roles run at low, measured by `test/api/test_effort_policy.rb`.

## The owner-action guard asks the real parser

`PodgenCLI.owner_action?` (`lib/cli.rb`) decides whether a `generate` invocation would upload (`--youtube`/`--lingq`) by dry-parsing the argv with generate's own option list (`GenerateOptions.dry_parse`); a token scan is only the fallback when that parse fails. The dry-run exemption for `publish`/`tweet` asks the same way (`PublishOptions.dry_parse`, `TweetOptions.dry_parse`, both over `OptionDryParse`), so `--newest --dry-run` and `--dry` count exactly as the command reads them.

**Why.** The first guard scanned tokens and missed what OptionParser accepts: unique prefixes (`--you`), single-dash completions (`-y`), and flags swallowed as a value-taking option's argument (`--title -- --you`). Four review rounds of patching the scan each found another hole. A guard over a parser's input is only as right as the parser, so it has to ask the parser.

**Implication.** A new generate option that uploads is added to `OWNER_FLAGS` and to the probe table in `test/unit/test_owner_guard.rb` in the same commit. The same rule applies to any future guard over argv or shell text: probe table first, then the real parser; token rules only as the fallback.

## The script reviewer reports; it does not rewrite content

`ScriptReviewer` (`lib/agents/script_reviewer.rb`) reports BLOCKERs, WARNINGs and NITs; an AI finding whose check names factual accuracy or invented content is a BLOCKER whatever severity the model gave it (`FACTUAL_CHECK`). Exactly three deterministic checks change the script, each a mechanical fix logged as auto-fixed: a weekday corrected to match its date (reported, not corrected, when the nearest matching date is more than 120 days from the run date — far-off dates are ambiguous), stage directions removed, Markdown stripped. Every other change to a script is a rewrite by `ScriptAgent` with the findings attached (at most two retries). Titles are never truncated: the prompt states the ~40-character target, and a longer title is a WARNING.

**Why.** The reviewer once auto-fixed titles over 40 characters by cutting them with an ellipsis. Thirteen episodes shipped with half titles in every feed, on the site and in the ID3 tags before anyone noticed, because the cut happened after the writer had done its job and nothing downstream could object. An editor that silently rewrites output is a second writer with no accountability.

**Implication.** Checks that find a problem send it back to the producer with the finding; they do not patch the artifact. The only exceptions are mechanical, deterministic fixes that cannot lose content (the three above), and each is logged as auto-fixed. A fix that would shorten, rephrase or drop content is never auto-applied.

## A fresh YouTube consent needs a terminal

`YouTubeUploader::LoopbackConsent` (`lib/youtube_uploader.rb`) opens the browser and listens for the OAuth redirect only when stdin and stderr are both terminals; otherwise it raises `YouTubeUploader::NotInteractive` before touching a port, and `authorize!` raises the same error with the token file's path, size and date. `YouTubePublisher` types that error (`:not_authorized`) and stops its loop; the batch upload command ends the YouTube phase after the first pod and exits non-zero.

**Why.** The consent collaborator used to default to "open a browser and wait five minutes" wherever an uploader was built, including the daily launchd batch. With an empty token file that meant four Google sign-in tabs on the owner's desktop every morning, one per podcast, each waiting for a click nobody could give; before that it meant a URL printed into a log nobody read. An authorization that cannot complete must fail once, fast and legibly, not per podcast and not interactively.

**Implication.** Any new scheduled caller of the uploader inherits the refusal for free. A new interactive entry point that should prompt passes `interactive: true` explicitly rather than widening the probe. The token refill itself stays an owner act from a terminal. A failed refresh clears the stored token only when Google rejected the grant; a transport error or 5xx (which googleauth re-raises as `AuthorizationError` with the transport error as its `cause`) propagates with the token intact, so the next run refreshes. The rejection is logged with its reason redacted (error class + 80 characters, tokens and query strings masked). The consent time lives in a sidecar (`YouTubeConsent`, `<token>.consent`), not in the token file's mtime: googleauth rewrites the token file at every refresh, so the mtime dates the last refresh, while a testing-status OAuth app's refresh token dies 7 days after the consent — `podgen status` warns from day 6.

## Episode naming lives in one module

`lib/episode_naming.rb` (`EpisodeNaming`) owns the frozen basename scheme `<podcast>-<YYYY-MM-DD><slot>[-<lang>]`: the day-slot table (`SUFFIXES`, numeric fallback past `z`), `parse`/`basename_for`, the `-<lang>` rule (only a configured code is a language tail; no config = any two-letter tail; the primary is `languages.first`; with `episodes_dir:`, which the render/translate/selector commands pass, an unconfigured tail whose stripped base has its own primary file on disk is still a variant, so a de-configured language is never re-voiced or re-translated as a primary episode), and the history mapping (explicit `basename` wins, else same-day position). The naming helpers (HistoryMaps, EpisodeHistory, EpisodeFiltering, SiteGenerator, StatsCommand) and the scrap/move/render/translate/selector/validator commands call it; a few producers still build `base-code` inline (generate, voice, translate), keyed on the configured primary rather than `"en"`. Feed files follow the same rule through one helper, `PodcastConfig#feed_file_name` (owner ruling): the primary language's feed is always `feed.xml` with the primary code in `<language>`, every other language `feed-<code>.xml`; `rss`, `translate`, the feed validator and the site's feed links all call it. Each feed item's `<guid isPermaLink="false">` carries the bare mp3 filename (the value is frozen; the attribute says it is not a URL, P17-1). `PodcastConfig#episode_basename` walks the day slots to the lowest one that has neither a primary mp3 on disk nor a guid (bare or `-<lang>`) in any feed file on disk (`served_feed_guids`, a text scan of `feed.xml` and the language feeds), nor a guid in `output/<pod>/feed_guids.yml` (`FeedGuidRecord`, P29-3), so a published-then-scrapped slot is never handed new audio under its old guid. The record is union-only: `RssGenerator#generate` adds the guids of the feed file it replaces and of the feed it writes, so the first regeneration seeds it from the feed on disk and a later regeneration that drops a scrapped or moved episode (`rss`, the sync, `move`) cannot free its slot; the record is written before the feed is replaced, and a record that cannot be read, or exists but is empty, raises instead of being read as empty. With no feed and no record on disk the mp3 walk alone decides.

**Why.** Until P4-9 the rule had eleven copies that disagreed at the edges (Q-44): stats ignored explicit basenames and language variants, `remove_by_date!` was positional only, `scrap`/`move` treated any `-xx` tail as a variant, and the site hard-coded `"en"` as the suffix-less language.

**Implication.** A naming change is a change to one module plus `test/unit/test_characterization_filename_scheme.rb` (the 8-row oracle). Callers that pass no `languages:` get the legacy any-tail rule; pass the configured codes for language attribution (feeds, site, filtering). Deleting and moving deliberately do not: `EpisodeArtifacts` takes every `<base>-*` file, so a language commented out of the config is never left behind by `scrap`/`move`. `scrap` (P28-8) also deletes the episode's outro tail, prints the uploaded copies `UploadTracker#uploads_of` knows before their ids leave uploads.yml, keeps the listening-archive pair, and regenerates the site (`SiteGenerator`, `clean: true`) when one exists; it never rewrites the feed on disk, whose `<guid>` keeps the day slot taken until the next sync serves a feed without it. Stats keys only primary files, so translated mp3s are measured with ffprobe.

## The listening archive is owner data, read back by --ask-trim, the automatic trim, stats --trim-replay and status

`lib/listening_archive.rb` (`ListeningArchive`) writes the owner's `--ask-trim` decisions (and, P26-2, every automatic `--ask-nothing` cut, `method: auto` with its plan and rating) into `output/<pod>/archive/`, next to `episodes/`: kept pairs `<basename>.source.<ext>` + `<basename>.trim.yml`, and rejected candidates under `rejected/` with one row each in `rejected.yml` (yml written atomically; audio copied, never moved). `LanguagePipeline` writes the pair before `apply_trim` (kept segments from `AudioTrimmer.keep_segments`, the same rule the trimmer cuts by) and the rejection rows at the `x`/`[a]bort` answers; for the interactive window only (download done → trim values entered) it installs its own INT handler that records `interrupted`, restores the previous handler and hands it the signal (bin/podgen's trap, exit 130). Archive write and read failures are skippable warnings (a sidecar that cannot be read, or holds a value that is no time, is offered as no record). The pipeline reads it twice: `ListeningArchive#recorded` before the first `--ask-trim` prompt, and `TrimFeedProfile` in the automatic trim (below). `ListeningArchive#recorded`: before the first trim prompt, a kept pair for the same basename and the same `audio_url` is offered (`r` at the skip prompt reuses its skip and cut, with `cut_absolute`, and asks nothing more). `stats <pod> --trim-replay` (`TrimReplay`, P26-1) reads the kept pairs too, never writing into the archive: it replays automatic story trimming (`ElevenlabsEngine#transcribe_lines` → `StoryBoundaryAgent#mark` → `TrimPlanner` → `TrimRating`) and compares the cut with `kept_segments`. `generate --ask-nothing` / `--ask-review N` run the same chain inside the pipeline before `apply_trim`, built in one private method (`LanguagePipeline#plan_story_trim`), which takes the feed's examples and kept-start/tail profile from the archive's human-checked records (`TrimFeedProfile#inputs`, records of the same `audio_url` left out; an unreadable archive is logged and planned without), the RSS entry's anchors (`TrimFeedProfile.anchors_for`, matched by the episode's `feed_url`) and the show's `min_pause`; a failure there falls back to the configured skip/cut (unattended) or to the manual prompts (`--ask-review`), and a review under N runs inside the same interactive window (prompt `review`). `lib/story_screen.rb` (`StoryScreen`, P28-1) screens the source before that plan is used: any marking with no tale or with the tale in another language, transcribed speech or a planned kept span under 30 % of the source, or a kept span under the show minimum raises `StoryScreen::Rejected` before anything is cut, prompted or archived. For an RSS pick (P28-5) `LanguagePipeline#acquire_transcribed_source` counts a warning naming the source and the reasons, writes the URL to the exclusion file (so it is never drawn again) and draws the next candidate, at most `MAX_GONE_PICKS` picks per run; a named file or URL, or the last allowed pick, ends the run with one error (exit 1). `lib/repost_check.rb` (`RepostCheck`, P28-7) detects a re-post by its text: the share of the shorter text's 5-word sequences (folded like titles) found in a published transcript body (`TranscriptParser`, vocabulary section left out) of `episodes/`, a repeat at `THRESHOLD` 0.5. `LanguagePipeline#reject_repost!` runs it on the plan's kept lines inside `plan_story_trim` and on the final transcript at the end of `acquire_transcribed_source` (every trim path), raising the same `StoryScreen::Rejected`, so a repeat is excluded and redrawn or, for a named source, ends the run; `--force` skips it and a failure of the check itself is a counted warning. The pre-pass also keeps the response's word tokens (P28-6): when the trim keeps one piece, `ElevenlabsEngine.result_from_words` builds the `elab` transcript of that piece from them (tokens inside the kept range, timed from its start) and `EngineManager` takes it as `precomputed:`, so the trimmed audio is not sent to Scribe a second time; the other engines transcribe the trimmed file as before, and a snip (several kept pieces) or a run without the pre-pass requests Scribe as usual.

**Why.** The owner's listening work — where each story really starts and ends, which candidates were not worth an episode — was deleted with the temp files at the end of every run; it is the training set for automatic cutting and selection.

**Implication.** The archive's unattended readers are `status` (P26-4), which only counts the `method` of automatic-trim records (`TrimFeedProfile#records`), and `generate --ask-nothing`, which reads the feed's human-checked records as marker examples and rating ranges, never a record with `method: auto`: history.yml, uploads.yml, excluded_urls.yml, episode naming and the feed are untouched, and no cleanup may ever touch `archive/`. Any further reader (e.g. an archive listing) is a separate item.

## A run says how it went in one line

Every generate (news and language) ends its run log with `RUN-OUTCOME status=ok|warn|error warnings=N errors=M[ rewrites=K][ first=<text>]` (`lib/run_outcome.rb`, written by `GenerateCommand#finish_run`). `status` is `error` on a non-zero exit or when a configured language got no episode (the exit code stays 0 then, so the episodes that were built still ship; `scripts/run.sh --telegram` alerts on that outcome line), `warn` when the run succeeded with warnings or logged ERROR entries, `ok` otherwise; `first` is the first error on an `error` run (what killed it, not an earlier degradation) and the first warning otherwise, falling back to the other, one line, clipped, always the last field. `podgen status` judges the newest generate log (one with the start line or an outcome line; render/voice/translate logs share the directory and are skipped) by that line first; an `ok` outcome or an older log without one falls back to the regex scan, and once the show's logs carry outcomes a started run without one reads "run did not finish". Setup refusals once the log is open and a run killed by INT/TERM write the line too.

**Why.** The status board guessed at degradation with `/Warning:|WARNING/` and an `ERROR` on the last line, but the pipelines report trouble in their own words (`⚠ N episode(s) produced (with warnings)`, `  - Language es failed: ...`, a mid-log `ERROR`). A daily translation failure ended its log cleanly and stayed green. The producer knows its outcome; the reader should not reverse-engineer it from prose.

**Implication.** A new degradation joins the run's warnings — the pipeline's `@warnings`, or `Loggable#log_warning` in a library class (a source down, a research or engine failure, a skipped AI review), which the logger counts — not just the log text. Keep the line additive: new fields go before `first=`, and the parser in `RunOutcome` changes in the same commit.

---

## Backup is one encrypted archive with a manifest; restore never trusts it blindly

`podgen backup` (`lib/backup_archive.rb`, `lib/cli/backup_command.rb`) streams Gem::Package::TarWriter → gzip → `openssl enc -aes-256-cbc -pbkdf2` in one pipe; `podgen restore` (`lib/cli/restore_command.rb`) reads it back the same way. Tar entry names are indexes (`f/000001`); the real relative path, base (project root or home), class, size, mode and SHA-256 of each file live in `manifest.json`, the first entry.

**Why.** The system binaries already on every Mac cover encryption, so no gem is added; the stdlib tar writer streams without staging a second copy of a large media set. Index names mean no tar file-name length limit and no tar name ever chooses a write location — every target is derived from the manifest and refused if it would leave its base. The passphrase is passed as `-pass env:PODGEN_BACKUP_PASSPHRASE` in openssl's child environment, so it never appears in argv or `ps`; openssl's stderr is discarded and every decrypt failure reads "wrong passphrase or damaged archive". Restore reads the archive twice — a full digest check, then the writes — because CBC decryption reports a bad passphrase only at the end of the stream, after bytes have already come out. The write pass digests each entry again against the manifest the check pass verified and renames it into place only on a match, so an archive replaced between the passes stops at its first differing entry; directories created for a secret class are `0700`.

**Implication.** A new gitignored file class an installation needs to run is added to `BackupArchive::CLASSES` (and to `SECRET_CLASSES` when it holds keys, which forces `0600` on restore), with the fixture tree in `test/unit/test_backup_command.rb` extended in the same commit. `restore --force` is the only overwriting path and is owner-only in the guard (`PodgenCLI.restore_force?`, probe rows in `test/unit/test_owner_guard.rb`).

---

## Schedules are UTC, read back from the installed plists

`podgen schedule --time HH:MM` takes the time as UTC. launchd's `StartCalendarInterval` has no zone field and reads Hour/Minute in the device's zone, so the command converts the UTC time to the device's Hour/Minute at install and records the UTC time and the zone offset it was written for in an XML comment in the plist (`<!-- podgen-schedule utc=HH:MM zone=+HH:MM -->`, `ProductionRun.schedule_note`). `ProductionRun.schedules` reads every installed `com.podcastagent.*.plist` back: the recorded UTC time and the UTC time its Hour/Minute fire at in the current zone. `schedule --status` and `podgen status` print the UTC time and WARN when the two differ (the device zone changed; re-install) or when a plist carries no note. The dev-loop's yield guard (`scripts/prod_guard.sh` → `ProductionRun.yield_reason`) holds a window of 5 minutes before to 40 after each job's times, both of them when they differ; the status check job, which writes only its own state files under `output/`, gets none.

**Why.** A schedule written as device-local wall-clock time moves in UTC whenever the device zone changes, while documents and a guard constant keep the old local time; the guard then protects a minute where nothing runs. The plists are the only record of what launchd will actually run, so they are the one source: no schedule time is kept in tracked files.

**Implication.** No plist installed means no time window; the run-lock and uploads-lock yields still apply. A plist written before the note gets a window at its Hour/Minute in the current zone and a WARN until it is re-installed. A new scheduled job written by the CLI must carry the note (both plist builders and `com.podcastagent.plist` do).
