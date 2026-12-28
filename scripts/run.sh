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

# P37-3: roll a log past 5 MB to <log>.1 before the job appends to it, and
# reopen the job's stream on the fresh file. Only when that stream IS the
# log (launchd's StandardOutPath/StandardErrorPath, compared by inode): a
# run on a terminal or a pipe rolls nothing. No ruby: nothing is rolled.
LOG_ROLL_BYTES=$((5 * 1024 * 1024))
log_past_limit() {
  ruby -e 's = File.for_fd(8, autoclose: false).stat; l = File.stat(ARGV[0])
    exit(s.dev == l.dev && s.ino == l.ino && l.size > Integer(ARGV[1]) ? 0 : 1)' "$2" "$LOG_ROLL_BYTES" 8>&"$1" 2> /dev/null
}
if log_past_limit 1 logs/launchd_stdout.log && mv -f logs/launchd_stdout.log logs/launchd_stdout.log.1; then
  exec >> logs/launchd_stdout.log
fi
if log_past_limit 2 logs/launchd_stderr.log && mv -f logs/launchd_stderr.log logs/launchd_stderr.log.1; then
  exec 2>> logs/launchd_stderr.log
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

# P34-9: podgen loads its .env files itself (dotenv in bin/podgen and
# PodcastConfig), so nothing is exported here: dotenv never overrides a set
# variable, and an exported raw line kept its quotes and comment. Only the
# Telegram keys the alerts below use are read, into shell variables, the way
# dotenv reads them: surrounding quotes dropped, an unquoted value cut at `#`.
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

# Root .env, then the podcast's .env (overrides), matching Ruby load order
read_telegram_env "$PROJECT_DIR/.env"
read_telegram_env "$PROJECT_DIR/podcasts/$PODCAST_NAME/.env"

# P34-9: hold output/<podcast>/job.lock (ProductionRun::JOB_LOCK) for the
# job's lifetime — generate AND the publish after it — so the dev-loop's
# yield probe (scripts/prod_guard.sh) sees the job at any clock time. The
# file stays open on this shell's fd 9; ruby only takes the flock on it
# (non-blocking), which lasts until this shell exits: the job's commands
# run with fd 9 closed (9>&-), so a child left behind never keeps it.
# The take is up to 5 non-blocking tries 0.2 s apart: the yield probe tests
# the lock by taking it for an instant, and a probe landing on the first try
# must not cost the job its lock. A lock still not taken (held elsewhere, or
# no ruby) is a warning on stderr and the job runs — never a longer wait,
# never a failed job.
mkdir -p "output/$PODCAST_NAME" 2> /dev/null
if ! { exec 9>> "output/$PODCAST_NAME/job.lock"; } 2> /dev/null \
  || ! ruby -e 'f = File.for_fd(9, autoclose: false)
    exit(5.times.any? { |i| sleep(0.2) if i > 0; f.flock(File::LOCK_EX | File::LOCK_NB) } ? 0 : 1)' 2> /dev/null; then
  echo "Warning: job lock output/$PODCAST_NAME/job.lock not taken; running unguarded" >&2
fi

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
"${KEEP_AWAKE[@]}" bundle exec ruby bin/podgen --quiet generate "$PODCAST_NAME" 9>&-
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
  "${KEEP_AWAKE[@]}" bundle exec ruby bin/podgen publish "$PODCAST_NAME" 9>&-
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
