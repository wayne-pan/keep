#!/usr/bin/env bash
# Regression test for statusline context math: CC's context_window_size is the
# model's full window (1M for deepseek-v4.1-flash) and current_usage carries the
# absolute token counts. Multiplying used_percentage by the model max rendered
# 1.0M/1.0M at compact; the statusline must show absolute usage over the model
# window (or the explicit shrink window if CLAUDE_CODE_AUTO_COMPACT_WINDOW is
# set).

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
SL="$REPO_ROOT/scripts/statusline.py"

PASS=0; FAIL=0
run() { if "$2"; then echo "PASS: $1"; PASS=$((PASS+1)); else echo "FAIL: $1"; FAIL=$((FAIL+1)); fi; }

render() { # payload_json
  local h; h=$(mktemp -d); mkdir -p "$h/.claude"
  env -u KEEP_MODEL_WINDOW -u DISABLE_AUTO_COMPACT \
    -u CLAUDE_CODE_AUTO_COMPACT_WINDOW \
    HOME="$h" \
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

test_uses_model_window_and_absolute_usage() {
  local out; out=$(render "$(payload 21 103918 103808)")
  printf '%s' "$out" | grep -q '207.7k/1.0M cap:256.0k (21%)' \
    && ! printf '%s' "$out" | grep -q '320\.0k'
}

test_not_1m_at_compaction() {
  # Synthetic used_percentage=100 with absolute usage 900k: display must follow
  # current_usage, not 1M * 100% = "1.0M/1.0M".
  local out; out=$(render "$(payload 100 450000 450000)")
  printf '%s' "$out" | grep -q '900.0k/1.0M cap:256.0k (90%)' \
    && ! printf '%s' "$out" | grep -q '1\.0M/1\.0M'
}

test_fallback_without_current_usage() {
  local out; out=$(render "$(payload 21 0 0 no)")
  printf '%s' "$out" | grep -q '210.0k/1.0M cap:256.0k (21%)'
}

test_caches_model_window_for_hooks() {
  local h; h=$(mktemp -d); mkdir -p "$h/.claude"
  env -u KEEP_MODEL_WINDOW -u DISABLE_AUTO_COMPACT \
    -u CLAUDE_CODE_AUTO_COMPACT_WINDOW \
    HOME="$h" \
    python3 "$SL" <<< "$(payload 21 103918 103808)" >/dev/null 2>&1
  local v; v=$(cat "$h/.claude/.cc-window" 2>/dev/null)
  rm -rf "$h"
  [ "$v" = "1000000" ]
}

run "absolute usage over 1M model window"            test_uses_model_window_and_absolute_usage
run "not 1.0M/1.0M at compaction"                    test_not_1m_at_compaction
run "fallback without current_usage"                 test_fallback_without_current_usage
run "still caches model window for hooks"            test_caches_model_window_for_hooks

echo
echo "passed=$PASS failed=$FAIL"
[ "$FAIL" -eq 0 ]
