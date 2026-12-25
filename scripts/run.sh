#!/bin/bash
# Wrapper script for launchd — runs podgen generate, optionally publishes, optionally alerts.
# Usage: scripts/run.sh <podcast_name> [--publish] [--telegram]

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

cd "$PROJECT_DIR" || exit 1

# Load rbenv/asdf/chruby if available
if [ -f "$HOME/.bash_profile" ]; then
  source "$HOME/.bash_profile"
elif [ -f "$HOME/.zshrc" ]; then
  source "$HOME/.zshrc"
fi

# Parse arguments
PODCAST_NAME="$1"
shift
PUBLISH=false
TELEGRAM=false
for arg in "$@"; do
  case "$arg" in
    --publish)  PUBLISH=true ;;
    --telegram) TELEGRAM=true ;;
  esac
done

# Load .env files safely (handles unquoted values with spaces, unlike source)
load_env() {
  local file="$1"
  [ -f "$file" ] || return
  while IFS= read -r line || [ -n "$line" ]; do
    # Skip comments and blank lines
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    [[ -z "$line" ]] && continue
    # Only process KEY=VALUE lines
    [[ "$line" =~ ^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)=(.*) ]] || continue
    export "${BASH_REMATCH[1]}=${BASH_REMATCH[2]}"
  done < "$file"
}

# Load root .env, then per-podcast .env (overrides), matching Ruby load order
load_env "$PROJECT_DIR/.env"
load_env "$PROJECT_DIR/podcasts/$PODCAST_NAME/.env"

# ── Helper: send Telegram alert ──
send_telegram_alert() {
  local message="$1"
  if [ -z "$TELEGRAM_BOT_TOKEN" ] || [ -z "$TELEGRAM_CHAT_ID" ]; then
    echo "Warning: TELEGRAM_BOT_TOKEN or TELEGRAM_CHAT_ID not set, skipping alert" >&2
    return 1
  fi
  curl -sf -X POST \
    "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
    -d chat_id="$TELEGRAM_CHAT_ID" \
    -d text="$message" \
    -d parse_mode="Markdown" \
    > /dev/null 2>&1
}

# Hold system + idle sleep off for the job's lifetime: launchd can fire
# inside a seconds-long dark wake that sleeps again mid-run (I-10, P10-6).
KEEP_AWAKE=()
command -v caffeinate > /dev/null 2>&1 && KEEP_AWAKE=(caffeinate -is)

# ── Helper: send free text (a run's own words) as plain text, URL-encoded:
# Markdown parsing or an unencoded & in it would lose the alert. ──
send_telegram_text() {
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

# ── Run generate ──
"${KEEP_AWAKE[@]}" bundle exec ruby bin/podgen --quiet generate "$PODCAST_NAME"
GEN_EXIT=$?

if [ $GEN_EXIT -ne 0 ]; then
  echo "Generate failed with exit code $GEN_EXIT" >&2
  if [ "$TELEGRAM" = true ]; then
    send_telegram_alert "⚠️ *podgen generate* failed for \`$PODCAST_NAME\` (exit $GEN_EXIT)"
  fi
  exit $GEN_EXIT
fi

# ── A run that exits 0 can still have lost a configured language: the
# outcome line its log ends with says so. Alert, then publish what was built.
# Bash builtins only: the newest log of the show, its last outcome line. ──
if [ "$TELEGRAM" = true ]; then
  LAST_LOG=""
  for f in "logs/$PODCAST_NAME"/*.log; do
    [ -f "$f" ] || continue
    if [ -z "$LAST_LOG" ] || [ "$f" -nt "$LAST_LOG" ]; then LAST_LOG="$f"; fi
  done
  OUTCOME=""
  if [ -n "$LAST_LOG" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      [[ "$line" == *"RUN-OUTCOME "* ]] && OUTCOME="${line#*RUN-OUTCOME }"
    done < "$LAST_LOG"
  fi
  if [[ "$OUTCOME" == status=error* ]]; then
    send_telegram_text "⚠️ podgen generate for $PODCAST_NAME: ${OUTCOME#* first=}"
  fi
fi

# ── Run publish (only if generate succeeded) ──
if [ "$PUBLISH" = true ]; then
  echo "$(date '+%Y/%m/%d %H:%M:%S') podgen publish $PODCAST_NAME begin" >&2
  "${KEEP_AWAKE[@]}" bundle exec ruby bin/podgen publish "$PODCAST_NAME"
  PUB_EXIT=$?
  echo "$(date '+%Y/%m/%d %H:%M:%S') podgen publish $PODCAST_NAME end exit=$PUB_EXIT" >&2
  if [ $PUB_EXIT -ne 0 ]; then
    echo "Publish failed with exit code $PUB_EXIT" >&2
    if [ "$TELEGRAM" = true ]; then
      send_telegram_alert "⚠️ *podgen publish* failed for \`$PODCAST_NAME\` (exit $PUB_EXIT)"
    fi
    exit $PUB_EXIT
  fi
fi

exit 0
