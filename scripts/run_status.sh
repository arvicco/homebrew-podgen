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

# P34-9: podgen loads .env itself (dotenv), so nothing is exported here;
# only the Telegram keys, read the way dotenv reads them (same reader as
# run.sh: surrounding quotes dropped, an unquoted value cut at `#`).
TELEGRAM_KEY_RE='^[[:space:]]*(export[[:space:]]+)?(TELEGRAM_BOT_TOKEN|TELEGRAM_CHAT_ID)[[:space:]]*=[[:space:]]*(.*)$'
QUOTED_RE="^'([^']*)'|^\"([^\"]*)\""
read_telegram_env() {
  local file="$1" line key value
  [ -f "$file" ] || return
  while IFS= read -r line || [ -n "$line" ]; do
    [[ "$line" =~ $TELEGRAM_KEY_RE ]] || continue
    key="${BASH_REMATCH[2]}"
    value="${BASH_REMATCH[3]}"
    if [[ "$value" =~ $QUOTED_RE ]]; then
      value="${BASH_REMATCH[1]}${BASH_REMATCH[2]}"
    else
      value="${value%%#*}"
      value="${value%"${value##*[![:space:]]}"}"
    fi
    printf -v "$key" '%s' "$value"
  done < "$file"
}
read_telegram_env "$PROJECT_DIR/.env"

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
# One message holds 4096 characters: longer text goes out in parts, and all
# of them must arrive.
send_telegram_long() {
  local rest="$1"
  while [ -n "$rest" ]; do
    send_telegram_alert "${rest:0:3900}" || return 1
    rest="${rest:3900}"
  done
}

# The state as it was, to put back when the changes could not be sent: a
# finding nobody was told about must read as new again on the next run.
STATE_FILE="output/status_last.json"
HAD_STATE=false
PREVIOUS_STATE=""
if [ -f "$STATE_FILE" ]; then
  HAD_STATE=true
  PREVIOUS_STATE="$(< "$STATE_FILE")"
fi

CHANGES="$(bundle exec ruby bin/podgen --quiet status --changes-since "$STATE_FILE")"
STATUS_EXIT=$?

echo "$CHANGES"

if [ -n "$CHANGES" ]; then
  if ! send_telegram_long "podgen status changes (exit $STATUS_EXIT):
$CHANGES"; then
    echo "Warning: status changes not sent; the saved findings are put back" >&2
    if [ "$HAD_STATE" = true ]; then
      printf '%s\n' "$PREVIOUS_STATE" > "$STATE_FILE"
    else
      printf '{"findings":[]}\n' > "$STATE_FILE"
    fi
  fi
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
  send_telegram_long "podgen status weekly board (exit $BOARD_EXIT):
$BOARD" && echo "$NOW" > "$BOARD_STAMP"
fi

exit $STATUS_EXIT
