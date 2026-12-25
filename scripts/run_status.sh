#!/bin/bash
# Wrapper script for launchd — runs `podgen status --changes-since` (the
# content-progress check) and sends Telegram only the findings new, changed
# or cleared since the last run, plus the full board once a week.
# Usage: scripts/run_status.sh

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

cd "$PROJECT_DIR" || exit 1

# Load shell init (rbenv/asdf/chruby/etc.) so bundle resolves correctly.
if [ -f "$HOME/.bash_profile" ]; then
  source "$HOME/.bash_profile"
elif [ -f "$HOME/.zshrc" ]; then
  source "$HOME/.zshrc"
fi

# Load .env safely (same loader as run.sh; values with spaces are fine)
load_env() {
  local file="$1"
  [ -f "$file" ] || return
  while IFS= read -r line || [ -n "$line" ]; do
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    [[ -z "$line" ]] && continue
    [[ "$line" =~ ^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)=(.*) ]] || continue
    export "${BASH_REMATCH[1]}=${BASH_REMATCH[2]}"
  done < "$file"
}
load_env "$PROJECT_DIR/.env"

# ── Helper: send Telegram alert (plain text; podcast names contain underscores) ──
send_telegram_alert() {
  local message="$1"
  if [ -z "$TELEGRAM_BOT_TOKEN" ] || [ -z "$TELEGRAM_CHAT_ID" ]; then
    echo "Warning: TELEGRAM_BOT_TOKEN or TELEGRAM_CHAT_ID not set, skipping alert" >&2
    return 1
  fi
  curl -sf -X POST \
    "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
    --data-urlencode chat_id="$TELEGRAM_CHAT_ID" \
    --data-urlencode text="$message" \
    > /dev/null 2>&1
}

# Only the findings new, changed or cleared since the last run (the state
# lives in output/status_last.json); stderr stays in the launchd log, so a
# failed check with no output is named by its exit code.
CHANGES="$(bundle exec ruby bin/podgen --quiet status --changes-since output/status_last.json)"
STATUS_EXIT=$?

echo "$CHANGES"

if [ -n "$CHANGES" ]; then
  send_telegram_alert "podgen status changes (exit $STATUS_EXIT):
$CHANGES"
elif [ $STATUS_EXIT -ne 0 ]; then
  send_telegram_alert "podgen status --changes-since failed (exit $STATUS_EXIT); see the launchd stderr log"
fi

# The full board once a week (also when nothing changed): the epoch of the
# last one sent is kept in output/status_board_sent.
BOARD_STAMP="output/status_board_sent"
NOW="$(date +%s)"
LAST_BOARD=0
[ -f "$BOARD_STAMP" ] && LAST_BOARD="$(< "$BOARD_STAMP")"
[[ "$LAST_BOARD" =~ ^[0-9]+$ ]] || LAST_BOARD=0
if [ $((NOW - LAST_BOARD)) -ge $((7 * 86400)) ]; then
  BOARD="$(bundle exec ruby bin/podgen --quiet status 2>&1)"
  BOARD_EXIT=$?
  send_telegram_alert "podgen status weekly board (exit $BOARD_EXIT):
$BOARD" && echo "$NOW" > "$BOARD_STAMP"
fi

exit $STATUS_EXIT
