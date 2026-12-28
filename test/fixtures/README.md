# Test fixtures

Recorded real responses, trimmed to the minimum. Recording is LOOP work
(network + keys): `bundle exec rake fixtures:record` (P1-10), run by the
agent when the containing packet is adopted, announced in the plan doc and
reviewed as a diff (CLAUDE.md rule 6). It rewrites the files below and fills
the recorded-at column. Nobody edits fixtures by hand or invents them. Review the diff after recording
(no secrets, no personal data beyond public post text).

Registry (the fixture-exists test reads the backticked paths in column 3):

| source | endpoint | fixture | recorded-at | trimmed | consumed by |
|---|---|---|---|---|---|
| hn | hn.algolia.com/api/v1/search_by_date (query Bitcoin) | `sources/hn/search_by_date.json` | 2026-10-11T11:05:05Z | first 3 hits; `_highlightResult` dropped | test/unit/test_source_fixtures.rb |
| bluesky | bsky.social /xrpc/app.bsky.feed.searchPosts (query Ruby programming) | `sources/bluesky/search_posts.json` | NOT RECORDED | first 3 posts; only uri, author handle/displayName, record text/createdAt, like/repost counts | test/unit/test_source_fixtures.rb |
| x | api.socialdata.tools/twitter/search (query Ruby programming) | `sources/x/search.json` | NOT RECORDED | first 3 tweets; only ids, text, counts, user screen_name/name | test/unit/test_source_fixtures.rb |
| claude_web | Anthropic Messages API, web_search tool (topic Bitcoin ETF latest news) | `sources/claude_web/message.json` | 2026-10-11T11:05:15Z | role, stop_reason; text blocks with first 3 citations; first 3 web_search results (encrypted fields, usage dropped) | test/unit/test_source_fixtures.rb |
| elevenlabs_scribe | api.elevenlabs.io/v1/speech-to-text (scribe_v3, word timestamps; macOS `say` clip; last word ends at 3.12 s; first recorded one-off at P5-2b, a recorder target since P18-6) | `transcription/elevenlabs_scribe_words.json` | 2026-12-26T22:15:48Z | transcription_id dropped; 11 words + 10 spacing tokens | test/unit/test_timestamp_persister.rb |
| openai_transcribe | api.openai.com/v1/audio/transcriptions (gpt-transcribe, `languages[]`, response_format json; the same macOS `say` clip; a recorder target since P34-2) | `transcription/openai_transcribe.json` | 2026-12-26T22:12:50Z | usage dropped; text + languages | test/unit/test_transcription_engines.rb |
| gemini_transcribe | generativelanguage.googleapis.com/v1beta/interactions (gemini-transcribe-1, inline base64 audio, no language code for English; the same macOS `say` clip; a recorder target since P35-1) | `transcription/gemini_transcribe.json` | 2026-12-28T00:14:33Z | id, timestamps and usage dropped; status, object, model, steps | test/unit/test_transcription_engines.rb |
