#!/usr/bin/env bash
# Regression test for statusline context math: CC's context_window_size is the
# model's full window (1M for unrecognized models), while used_percentage is
# relative to the auto-compact window (CLAUDE_CODE_AUTO_COMPACT_WINDOW). The
# statusline must show absolute usage against the auto-compact window, not
# multiply used_percentage by the model max (which rendered 1.0M/1.0M at compact).

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SL="$REPO_ROOT/scripts/statusline.py"

PASS=0; FAIL=0
run() { if "$2"; then echo "PASS: $1"; PASS=$((PASS+1)); else echo "FAIL: $1"; FAIL=$((FAIL+1)); fi; }

render() { # payload_json
  local h; h=$(mktemp -d); mkdir -p "$h/.claude"
  env -u KEEP_MODEL_WINDOW -u DISABLE_AUTO_COMPACT \
    HOME="$h" CLAUDE_CODE_AUTO_COMPACT_WINDOW=320000 \
    python3 "$SL" <<< "$1" 2>/dev/null \
    | sed $'s/\033\\[[0-9;]*m//g'
  rm -rf "$h"
}

payload() { # used_percentage input_tokens cache_read [current_usage]
  local pct="$1" inp="$2" cr="$3" cu="${4:-yes}"
  if [ "$cu" = yes ]; then
    printf '{"cwd":"/tmp","transcript_path":"","model":{"display_name":"deepseek/deepseek-v4.1-flash-1214-free"},"context_window":{"context_window_size":1000000,"used_percentage":%s,"current_usage":{"input_tokens":%s,"output_tokens":0,"cache_creation_input_tokens":0,"cache_read_input_tokens":%s}}}' "$pct" "$inp" "$cr"
  else
    printf '{"cwd":"/tmp","transcript_path":"","model":{"display_name":"deepseek/deepseek-v4.1-flash-1214-free"},"context_window":{"context_window_size":1000000,"used_percentage":%s,"current_usage":null}}' "$pct"
  fi
}

test_uses_autocompact_window_and_absolute_usage() {
  local out; out=$(render "$(payload 65 103918 103808)")
  printf '%s' "$out" | grep -q '207.7k/320.0k cap:256.0k (65%)' \
    && ! printf '%s' "$out" | grep -q '1\.0M'
}

test_not_1m_at_compaction() {
  # Old math: used_abs = 1M * 100% = 1.0M → "1.0M/1.0M".
  local out; out=$(render "$(payload 100 142000 142000)")
  printf '%s' "$out" | grep -q '284.0k/320.0k cap:256.0k (89%)' \
    && ! printf '%s' "$out" | grep -q '1\.0M/1\.0M'
}

test_fallback_without_current_usage() {
  local out; out=$(render "$(payload 65 0 0 no)")
  printf '%s' "$out" | grep -q '208.0k/320.0k cap:256.0k (65%)'
}

test_caches_model_window_for_hooks() {
  local h; h=$(mktemp -d); mkdir -p "$h/.claude"
  env -u KEEP_MODEL_WINDOW -u DISABLE_AUTO_COMPACT \
    HOME="$h" CLAUDE_CODE_AUTO_COMPACT_WINDOW=320000 \
    python3 "$SL" <<< "$(payload 65 103918 103808)" >/dev/null 2>&1
  local v; v=$(cat "$h/.claude/.cc-window" 2>/dev/null)
  rm -rf "$h"
  [ "$v" = "1000000" ]
}

run "absolute usage over auto-compact window (no 1M)" test_uses_autocompact_window_and_absolute_usage
run "not 1.0M/1.0M at compaction"                      test_not_1m_at_compaction
run "fallback without current_usage"                   test_fallback_without_current_usage
run "still caches model window for hooks"              test_caches_model_window_for_hooks

echo
echo "passed=$PASS failed=$FAIL"
[ "$FAIL" -eq 0 ]
