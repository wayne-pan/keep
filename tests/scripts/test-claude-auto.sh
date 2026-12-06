#!/usr/bin/env bash
# Pure-bash test for scripts/claude-auto.sh — a fake `claude` on PATH emits
# synthetic 429/529 errors; asserts deterministic session handling, caller
# selector honoring, passthrough, retry-after/reset-time parsing, give-up,
# and false-positive resistance. CLAUDE_AUTO_POLL=1 → near-zero sleeping.

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
TARGET="$REPO_ROOT/scripts/claude-auto.sh"

PASS=0; FAIL=0
run() { if "$2"; then echo "PASS: $1"; PASS=$((PASS+1)); else echo "FAIL: $1"; FAIL=$((FAIL+1)); fi; }

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"
cat > "$TMP/bin/claude" <<'EOF'
#!/usr/bin/env bash
# fake claude: first $FAIL_TIMES calls fail with api_error_status=$FAKE_STATUS
# and text "API Error: $FAKE_STATUS $FAKE_EXTRA", then succeed. argv → $FAKE_LOG.
echo "$*" >> "$FAKE_LOG"
n=$(cat "$FAKE_COUNT" 2>/dev/null || echo 0); echo $((n+1)) > "$FAKE_COUNT"
if [ "$n" -lt "${FAIL_TIMES:-0}" ]; then
  sid=',"session_id":"sess-123"'; [ -n "${FAKE_NO_SID:-}" ] && sid=''
  echo "{\"type\":\"result\",\"is_error\":true,\"api_error_status\":${FAKE_STATUS:-429},\"result\":\"API Error: ${FAKE_STATUS:-429} ${FAKE_EXTRA:-}\"$sid}"
  exit 1
fi
echo '{"type":"result","is_error":false,"result":"done","session_id":"sess-123"}'
EOF
chmod +x "$TMP/bin/claude"
export PATH="$TMP/bin:$PATH" FAKE_LOG="$TMP/log" FAKE_COUNT="$TMP/count" CLAUDE_AUTO_POLL=1

reset() { rm -f "$FAKE_LOG" "$FAKE_COUNT"; export FAIL_TIMES=0 FAKE_STATUS=429 FAKE_EXTRA="" FAKE_NO_SID=""; }
line() { sed -n "${1}p" "$FAKE_LOG"; }
uuid_of() { printf '%s' "$1" | grep -oE '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' | sed -n 1p; }

t_passthrough() {
  reset; FAIL_TIMES=0
  "$TARGET" "hello" >"$TMP/out" 2>"$TMP/err"; local rc=$?
  local u; u=$(uuid_of "$(line 1)")
  [ $rc -eq 0 ] && [ "$(line 1)" = "-p --output-format json --session-id $u hello" ] && [ "$(wc -l < "$FAKE_LOG")" -eq 1 ]
}

t_resumes_own_uuid() {
  reset; FAIL_TIMES=2
  "$TARGET" --dangerously-skip-permissions "do it" >"$TMP/out" 2>"$TMP/err"; local rc=$?
  local u; u=$(uuid_of "$(line 1)")
  [ $rc -eq 0 ] \
    && [ "$(line 1)" = "-p --dangerously-skip-permissions --output-format json --session-id $u do it" ] \
    && [ "$(line 2)" = "-p --dangerously-skip-permissions --output-format json --resume $u 继续" ] \
    && [ "$(wc -l < "$FAKE_LOG")" -eq 3 ] \
    && grep -q "rate-limited (attempt 1)" "$TMP/err" && grep -q "rate-limited (attempt 2)" "$TMP/err"
}

t_overload_529_retried() {   # real GLM shape observed 2026-11-23 (CC 2.1.317)
  reset; FAIL_TIMES=1; FAKE_STATUS=529; FAKE_EXTRA='[1305][该模型当前访问量过大，请您稍后再试]'
  "$TARGET" "go" >"$TMP/out" 2>"$TMP/err"; local rc=$?
  local u; u=$(uuid_of "$(line 1)")
  [ $rc -eq 0 ] && [ "$(line 2)" = "-p --output-format json --resume $u 继续" ] && grep -q "rate-limited (attempt 1)" "$TMP/err"
}

t_non_throttle_not_retried() {
  reset; FAIL_TIMES=5; FAKE_STATUS=400; FAKE_EXTRA='duration_api_ms:429'
  "$TARGET" "go" >"$TMP/out" 2>"$TMP/err"; local rc=$?
  [ $rc -eq 1 ] && [ "$(wc -l < "$FAKE_LOG")" -eq 1 ] && ! grep -q "rate-limited" "$TMP/err"
}

t_textual_fp_not_retried() {
  reset; FAIL_TIMES=5; FAKE_STATUS=500; FAKE_EXTRA='disk quota exceeded'
  "$TARGET" "go" >"$TMP/out" 2>"$TMP/err"; local rc=$?
  [ $rc -eq 1 ] && [ "$(wc -l < "$FAKE_LOG")" -eq 1 ]
}

t_no_scrape_still_own_uuid() {
  reset; FAIL_TIMES=1; FAKE_NO_SID=1
  "$TARGET" "go" >"$TMP/out" 2>"$TMP/err"; local rc=$?
  local u; u=$(uuid_of "$(line 1)")
  [ $rc -eq 0 ] && [ "$(line 2)" = "-p --output-format json --resume $u 继续" ]
}

t_retry_after_honored() {
  reset; FAIL_TIMES=1; FAKE_EXTRA='retry-after: 7'
  "$TARGET" "go" >"$TMP/out" 2>"$TMP/err"; local rc=$?
  [ $rc -eq 0 ] && grep -q "sleeping 7s" "$TMP/err"
}

t_reset_time_parsed_and_clamped() {   # GLM 1308: 限额将在 <ts> 重置
  reset; FAIL_TIMES=1; FAKE_EXTRA='[1308][已达到 5 小时的使用上限。您的限额将在 2033-01-01 00:00:00 重置。]'
  CLAUDE_AUTO_MAX_WAIT=3 "$TARGET" "go" >"$TMP/out" 2>"$TMP/err"; local rc=$?
  [ $rc -eq 0 ] && grep -q "sleeping 3s" "$TMP/err"
}

t_caller_dash_c_honored() {
  reset; FAIL_TIMES=1
  "$TARGET" -c "go" >"$TMP/out" 2>"$TMP/err"; local rc=$?
  [ $rc -eq 0 ] && [ "$(line 1)" = "-p -c --output-format json go" ] \
    && [ "$(line 2)" = "-p -c --output-format json 继续" ]
}

t_caller_dash_r_honored() {
  reset; FAIL_TIMES=1
  "$TARGET" -r old-sess "go" >"$TMP/out" 2>"$TMP/err"; local rc=$?
  [ $rc -eq 0 ] && [ "$(line 1)" = "-p -r old-sess --output-format json go" ] \
    && [ "$(line 2)" = "-p -r old-sess --output-format json 继续" ]
}

t_output_format_kept() {
  reset; FAIL_TIMES=1
  "$TARGET" --output-format text "go" >"$TMP/out" 2>"$TMP/err"; local rc=$?
  local u; u=$(uuid_of "$(line 1)")
  [ $rc -eq 0 ] && [ "$(line 1)" = "-p --output-format text --session-id $u go" ] \
    && [ "$(line 2)" = "-p --output-format text --resume $u 继续" ]
}

t_max_wait_giveup() {
  reset; FAIL_TIMES=3
  CLAUDE_AUTO_MAX_WAIT=0 "$TARGET" "go" >"$TMP/out" 2>"$TMP/err"; local rc=$?
  [ $rc -eq 1 ] && [ "$(wc -l < "$FAKE_LOG")" -eq 1 ] && grep -q "giving up" "$TMP/err"
}

run "passthrough when no throttle (pure proxy, exit 0)"       t_passthrough
run "N×429 then success → --resume own uuid + 继续"           t_resumes_own_uuid
run "529 overload (GLM 1305) → retried like 429"              t_overload_529_retried
run "400 with bare 429 in payload → no retry, rc passthrough" t_non_throttle_not_retried
run "500 with disk-quota text → no retry (FP resistance)"     t_textual_fp_not_retried
run "no session_id in output → still resumes own uuid"        t_no_scrape_still_own_uuid
run "retry-after in error → sleep uses it"                    t_retry_after_honored
run "1308 reset time parsed → clamped to MAX_WAIT"            t_reset_time_parsed_and_clamped
run "caller -c honored on every attempt (no injection)"       t_caller_dash_c_honored
run "caller -r <id> honored (never another session)"          t_caller_dash_r_honored
run "caller --output-format kept (own uuid resume)"           t_output_format_kept
run "MAX_WAIT=0 → give up rc=1 after 1 call"                  t_max_wait_giveup

echo; echo "PASS=$PASS FAIL=$FAIL"
[ $FAIL -eq 0 ]
