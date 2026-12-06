#!/bin/bash
############################################################
# claude-auto — headless Claude Code launcher that waits out
# provider usage limits (HTTP 429) and resumes the same session.
# License: MIT
############################################################

CLAUDE_BIN="${CLAUDE_BIN:-claude}"
POLL="${CLAUDE_AUTO_POLL:-300}"           # seconds between retries
MAX_WAIT="${CLAUDE_AUTO_MAX_WAIT:-21600}" # give up after this (6h)
SAY="${CLAUDE_AUTO_SAY:-继续}"             # continue prompt on resume
case "$POLL" in ''|*[!0-9]*) POLL=300 ;; esac
case "$MAX_WAIT" in ''|*[!0-9]*) MAX_WAIT=21600 ;; esac

usage() {
  cat <<'EOF'
claude-auto — run `claude -p`, wait out provider usage limits (429), resume the same session

Usage:
  claude-auto [claude-args...] "<prompt>"     headless run, auto-resume on throttle
  claude-auto -c "<prompt>"                   continue latest session in this dir
  claude-auto -r <session-id> "<prompt>"      resume a specific session

A TUI session that hit the limit: /exit, then from the same directory
  claude-auto --dangerously-skip-permissions -c "继续"
  (prompt must be the LAST argument; headless cannot answer permission
   prompts; return to interactive with `claude --resume <id>`)

How it resumes: with no -c/-r of your own, the first call gets a fresh
`--session-id <uuid>` and the retry is exactly `--resume <that uuid> "继续"`.
With your own -c/-r, that selector is re-sent with "继续" on retry. Output
defaults to --output-format json (structured error detection); override freely.

Env: CLAUDE_AUTO_POLL=300  CLAUDE_AUTO_MAX_WAIT=21600  CLAUDE_AUTO_SAY=继续
EOF
}

# Throttle signature in Claude Code's error output (stdout JSON or stderr):
# usage limit (429) and provider overload (529, e.g. GLM [1305] 访问量过大).
# Deliberately tight: a bare \b429\b matches duration_api_ms:429 on unrelated
# errors; loose words like quota/频率 match hard failures (disk quota…). A
# false negative just exits visibly; a false positive masks a hard error for
# up to CLAUDE_AUTO_MAX_WAIT — bias tight.
is_rate_limited() {
    printf '%s\n%s' "$1" "$2" | grep -qiE '"api_error_status":[[:space:]]*(429|529)|API Error: (429|529)|\((429|529)\)|rate_?limit|too many requests|usage limit|overloaded|访问量过大|速率限制|稍后再试|并发|用量上限|使用上限|额度不足|配额不足'
}

# Fresh UUID for --session-id: /proc (Linux) → uuidgen → python3
new_session_id() {
    if [ -r /proc/sys/kernel/random/uuid ]; then
        printf '%s\n' "$(< /proc/sys/kernel/random/uuid)"
    elif command -v uuidgen >/dev/null 2>&1; then
        uuidgen
    elif command -v python3 >/dev/null 2>&1; then
        python3 -c 'import uuid; print(uuid.uuid4())'
    fi
}

# Wait hints, priority order:
#   1. "限额将在 2026-11-23 17:26:50 重置" (GLM 1308 5h cap) → sleep until then
#   2. `retry-after: 120` / `"retry_after":120` → seconds
retry_after() {
    local ts target now
    ts=$(printf '%s\n%s' "$1" "$2" | grep -oE '[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}' | sed -n 1p)
    if [ -n "$ts" ]; then
        target=$(date -d "$ts" +%s 2>/dev/null || date -j -f "%Y-%m-%d %H:%M:%S" "$ts" +%s 2>/dev/null)
        if [ -n "$target" ]; then
            now=$(date +%s)
            [ "$target" -gt "$now" ] && echo $((target - now))
            return
        fi
    fi
    local re="retry[-_]?after[\"' :=]+[0-9]+"
    printf '%s\n%s' "$1" "$2" | grep -oiE "$re" | grep -oE '[0-9]+' | tail -1
}

# Does the caller name their own session selector (-c/--continue/-r/--resume)?
has_selector() {
    local a; for a in "$@"; do case "$a" in -c|--continue|-r|--resume|--resume=*) return 0 ;; esac; done
    return 1
}

has_output_format() {
    local a; for a in "$@"; do case "$a" in --output-format|--output-format=*) return 0 ;; esac; done
    return 1
}

until_hm() {  # epoch → HH:MM (macOS: date -r, Linux: date -d @)
    if date -r "$1" "+%H:%M" &>/dev/null; then date -r "$1" "+%H:%M"; else date -d "@$1" "+%H:%M" 2>/dev/null; fi
}

# Run claude -p; sets OUT (stdout), ERR (stderr), RC. Both streams echoed through.
# Uses the global $TF (created once; trap removes it — survives Ctrl-C mid-call).
run_claude() {
    : > "$TF"
    OUT=$("$CLAUDE_BIN" -p "$@" 2>"$TF"); RC=$?
    ERR=$(<"$TF")
    [ -n "$ERR" ] && printf '%s\n' "$ERR" >&2
    [ -n "$OUT" ] && printf '%s\n' "$OUT"
    return 0
}

case "${1:-}" in -h|--help) usage; exit 0 ;; esac
[ $# -eq 0 ] && { usage >&2; exit 1; }

ARGS=("$@")
LAST=$(( ${#ARGS[@]} - 1 ))
PROMPT="${ARGS[$LAST]}"
unset "ARGS[$LAST]"

TF=$(mktemp) || { echo "[claude-auto] mktemp failed" >&2; exit 1; }
trap 'rm -f "$TF"' EXIT

UUID=$(new_session_id)
[ -n "$UUID" ] || { echo "[claude-auto] cannot generate a session UUID (need /proc, uuidgen, or python3)" >&2; exit 1; }
has_output_format "${ARGS[@]}" || ARGS+=(--output-format json)
SELECTOR=0
has_selector "${ARGS[@]}" && SELECTOR=1

OUT=""; ERR=""; RC=0
START=$(date +%s); ATTEMPT=0; MSG="$PROMPT"
while :; do
    ATTEMPT=$((ATTEMPT+1))
    if [ "$SELECTOR" -eq 1 ]; then
        run_claude "${ARGS[@]}" "$MSG"
    elif [ "$ATTEMPT" -eq 1 ]; then
        run_claude "${ARGS[@]}" --session-id "$UUID" "$MSG"
    else
        run_claude "${ARGS[@]}" --resume "$UUID" "$MSG"
    fi
    [ "$RC" -eq 0 ] && exit 0
    is_rate_limited "$OUT" "$ERR" || {
        [ "$ATTEMPT" -gt 1 ] && echo "[claude-auto] resume attempt hit a non-throttle error; session recoverable via: claude --resume $UUID" >&2
        exit "$RC"
    }

    NOW=$(date +%s); ELAPSED=$((NOW - START))
    if [ "$ELAPSED" -ge "$MAX_WAIT" ]; then
        echo "[claude-auto] still rate-limited after ${ELAPSED}s (CLAUDE_AUTO_MAX_WAIT=$MAX_WAIT); giving up (rc=$RC)" >&2
        exit "$RC"
    fi
    WAIT=$(retry_after "$OUT" "$ERR"); [ -z "$WAIT" ] && WAIT=$POLL
    [ "$WAIT" -lt 1 ] && WAIT=1
    [ $((ELAPSED + WAIT)) -gt "$MAX_WAIT" ] && WAIT=$((MAX_WAIT - ELAPSED))
    echo "[claude-auto] rate-limited (attempt $ATTEMPT); sleeping ${WAIT}s until $(until_hm $((NOW + WAIT)))" >&2
    sleep "$WAIT"
    MSG="$SAY"
done
