#!/usr/bin/env bash
# Pure-bash test runner for scripts/backup.sh + scripts/restore.sh.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
BACKUP="$REPO_ROOT/scripts/backup.sh"
RESTORE="$REPO_ROOT/scripts/restore.sh"

PASS_COUNT=0
FAIL_COUNT=0

run() {
  local name="$1" fn="$2"
  if "$fn"; then
    echo "PASS: $name"
    PASS_COUNT=$((PASS_COUNT + 1))
  else
    echo "FAIL: $name"
    FAIL_COUNT=$((FAIL_COUNT + 1))
  fi
}

# Fixture: fake source HOME with home-path-bearing content (all modules).
# Renaming sentinels: -home-fake-user-sibling (= /home/fake-user/sibling, SHOULD
# rename) and -home-fake-users-x (= /home/fake-users/x, should NOT rename).
make_fixture_src() {
  local src="$1"
  mkdir -p "$src/.claude/projects/-home-fake-user-workspace-keep" \
           "$src/.claude/projects/-home-fake-user-sibling" \
           "$src/.claude/projects/-home-fake-users-x"
  echo '{"cwd":"/home/fake-user/workspace/keep"}' > "$src/.claude/projects/-home-fake-user-workspace-keep/s.jsonl"
  echo '{"hooks":"/home/fake-user/hook.sh"}' > "$src/.claude/settings.json"
  echo '{"projects":{"/home/fake-user/workspace/keep":{}}}' > "$src/.claude.json"
  mkdir -p "$src/.mind"
  echo '/home/fake-user obs' > "$src/.mind/observations.jsonl"
  printf 'bin\x00/home/fake-user' > "$src/.mind/memory.db"
  mkdir -p "$src/.codedb"
  echo 'registry /home/fake-user/x' > "$src/.codedb/registry.txt"
}

# --- T1: backup layout — run-dir, manifest keys, platform suffix, .claude.json ---
t1_backup_layout() {
  local tmp; tmp=$(mktemp -d) || return 1
  local src="$tmp/src"
  make_fixture_src "$src"
  HOME="$src" KEEP_BACKUP_PLATFORM=linux bash "$BACKUP" -d "$tmp/base" all >/dev/null 2>&1 || { rm -rf "$tmp"; return 1; }
  local run_dir
  run_dir=$(ls -d "$tmp"/base/keep-* 2>/dev/null | head -1)
  [ -n "$run_dir" ] || { echo "  no run-dir under base"; rm -rf "$tmp"; return 1; }
  grep -q '^PLATFORM=linux$' "$run_dir/manifest.env" || { echo "  manifest PLATFORM missing"; rm -rf "$tmp"; return 1; }
  grep -qx "HOME_PATH=$src" "$run_dir/manifest.env" || { echo "  manifest HOME_PATH missing"; rm -rf "$tmp"; return 1; }
  local m
  for m in mind claude codedb; do
    [ -f "$run_dir/$m.linux.tar.gz" ] || { echo "  missing $m.linux.tar.gz"; rm -rf "$tmp"; return 1; }
  done
  tar -tzf "$run_dir/claude.linux.tar.gz" | grep -qx '.claude.json' || { echo "  claude tarball lacks .claude.json"; rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"
}

run "T1 backup layout (run-dir + manifest + platform suffix)" t1_backup_layout

# Shared helper: fixture + backup, echoes the run-dir path.
make_backup() {
  local tmp="$1"
  local src="$tmp/src"
  make_fixture_src "$src"
  HOME="$src" KEEP_BACKUP_PLATFORM=linux bash "$BACKUP" -d "$tmp/base" all >/dev/null 2>&1 || return 1
  ls -d "$tmp"/base/keep-* 2>/dev/null | head -1
}

# --- T3: target conflict refused (exit 3); --force rotates, never deletes ---
t3_conflict_and_force() {
  local tmp; tmp=$(mktemp -d) || return 1
  local run_dir; run_dir=$(make_backup "$tmp") || { rm -rf "$tmp"; return 1; }
  local dst="$tmp/dst"
  mkdir -p "$dst/.claude/projects"
  echo existing > "$dst/.claude/projects/existing.txt"
  bash "$RESTORE" "$run_dir" --to-home "$dst" >/dev/null 2>&1
  [ $? -eq 3 ] || { echo "  expected exit 3 on conflict"; rm -rf "$tmp"; return 1; }
  [ -f "$dst/.claude/projects/existing.txt" ] || { echo "  conflict clobbered target"; rm -rf "$tmp"; return 1; }
  bash "$RESTORE" "$run_dir" --to-home "$dst" --force >/dev/null 2>&1
  [ $? -eq 0 ] || { echo "  --force restore failed"; rm -rf "$tmp"; return 1; }
  local rot; rot=$(ls -d "$dst/.claude".pre-restore-* 2>/dev/null | head -1)
  [ -n "$rot" ] || { echo "  no rotation dir"; rm -rf "$tmp"; return 1; }
  [ -f "$rot/projects/existing.txt" ] || { echo "  rotation lost data"; rm -rf "$tmp"; return 1; }
  [ -f "$dst/.claude/settings.json" ] || { echo "  restored settings.json missing"; rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"
}

# --- T4: dry-run exits 0 and writes nothing under target home ---
t4_dry_run_zero_write() {
  local tmp; tmp=$(mktemp -d) || return 1
  local run_dir; run_dir=$(make_backup "$tmp") || { rm -rf "$tmp"; return 1; }
  local dst="$tmp/dst"
  mkdir -p "$dst"
  bash "$RESTORE" "$run_dir" --to-home "$dst" --dry-run >/dev/null 2>&1
  [ $? -eq 0 ] || { echo "  dry-run exit != 0"; rm -rf "$tmp"; return 1; }
  local leftovers; leftovers=$(ls -A "$dst" | grep -v '^$' || true)
  [ -z "$leftovers" ] || { echo "  dry-run wrote: $leftovers"; rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"
}

# --- T6: usage errors exit 1 (unknown flag / unknown module) ---
t6_usage_errors() {
  local tmp; tmp=$(mktemp -d) || return 1
  local run_dir; run_dir=$(make_backup "$tmp") || { rm -rf "$tmp"; return 1; }
  bash "$RESTORE" --bogus >/dev/null 2>&1
  [ $? -eq 1 ] || { echo "  unknown flag exit != 1"; rm -rf "$tmp"; return 1; }
  bash "$RESTORE" "$run_dir" nosuchmodule >/dev/null 2>&1
  [ $? -eq 1 ] || { echo "  unknown module exit != 1"; rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"
}

run "T3 conflict refusal + --force rotation" t3_conflict_and_force
run "T4 dry-run writes nothing" t4_dry_run_zero_write
run "T6 usage errors exit 1" t6_usage_errors

echo
echo "passed=$PASS_COUNT failed=$FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
