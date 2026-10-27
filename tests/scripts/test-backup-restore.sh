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

# Fixture: fake source HOME whose file CONTENT matches that HOME (manifest
# records HOME_PATH=$src, so conversion targets whatever $src is).
# Renaming sentinels: $enc-sibling (= $src/sibling, SHOULD rename) and
# -home-fake-users-x (different user, should NOT rename).
make_fixture_src() {
  local src="$1"
  local enc
  enc=$(printf '%s' "$src" | tr '/' '-')
  mkdir -p "$src/.claude/projects/$enc-workspace-keep" \
           "$src/.claude/projects/$enc-sibling" \
           "$src/.claude/projects/-home-fake-users-x"
  echo "{\"cwd\":\"$src/workspace/keep\"}" > "$src/.claude/projects/$enc-workspace-keep/s.jsonl"
  echo "{\"hooks\":\"$src/hook.sh\"}" > "$src/.claude/settings.json"
  echo "{\"projects\":{\"$src/workspace/keep\":{}}}" > "$src/.claude.json"
  mkdir -p "$src/.mind"
  echo "$src obs" > "$src/.mind/observations.jsonl"
  echo "encoded $enc-keep ref" >> "$src/.mind/observations.jsonl"
  printf 'bin\x00%s' "$src" > "$src/.mind/memory.db"
  mkdir -p "$src/.codedb"
  echo "registry $src/x" > "$src/.codedb/registry.txt"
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
  local leftovers; leftovers=$(ls -A "$dst")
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

# --- T2: cross-home conversion (text rewritten, binary untouched, dirs renamed) ---
t2_cross_home_conversion() {
  local tmp; tmp=$(mktemp -d) || return 1
  local run_dir; run_dir=$(make_backup "$tmp") || { rm -rf "$tmp"; return 1; }
  local dst; dst=$(mktemp -d) || { rm -rf "$tmp"; return 1; }
  local enc_dst enc_src
  enc_dst=$(printf '%s' "$dst" | tr '/' '-')
  enc_src=$(printf '%s' "$tmp/src" | tr '/' '-')
  bash "$RESTORE" "$run_dir" --to-home "$dst" >/dev/null 2>&1 \
    || { echo "  restore failed"; rm -rf "$tmp"; return 1; }
  # text converted: project keys, session cwd, settings
  grep -q "\"$dst/workspace/keep\"" "$dst/.claude.json" || { echo "  .claude.json key not converted"; rm -rf "$tmp"; return 1; }
  grep -q "\"cwd\":\"$dst/workspace/keep\"" "$dst/.claude/projects/$enc_dst-workspace-keep/s.jsonl" || { echo "  session cwd not converted"; rm -rf "$tmp"; return 1; }
  grep -q "\"$dst/hook.sh\"" "$dst/.claude/settings.json" || { echo "  settings.json not converted"; rm -rf "$tmp"; return 1; }
  grep -q "$dst obs" "$dst/.mind/observations.jsonl" || { echo "  observations not converted"; rm -rf "$tmp"; return 1; }
  grep -q "encoded $enc_dst-keep ref" "$dst/.mind/observations.jsonl" || { echo "  encoded-in-content form not converted"; rm -rf "$tmp"; return 1; }
  # binary untouched: byte-identical to fixture
  cmp -s "$tmp/src/.mind/memory.db" "$dst/.mind/memory.db" || { echo "  memory.db was modified"; rm -rf "$tmp"; return 1; }
  # dash-encoded dir renames
  [ -d "$dst/.claude/projects/$enc_dst-workspace-keep" ] || { echo "  project dir not renamed"; rm -rf "$tmp"; return 1; }
  [ -d "$dst/.claude/projects/$enc_dst-sibling" ] || { echo "  child-path dir not renamed"; rm -rf "$tmp"; return 1; }
  [ ! -d "$dst/.claude/projects/$enc_src-workspace-keep" ] || { echo "  old dir name remains"; rm -rf "$tmp"; return 1; }
  # over-match sentinel: different user prefix stays untouched
  [ -d "$dst/.claude/projects/-home-fake-users-x" ] || { echo "  sentinel dir lost"; rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"
}

run "T2 cross-home conversion (text/binary/dirs)" t2_cross_home_conversion
run "T3 conflict refusal + --force rotation" t3_conflict_and_force
run "T4 dry-run writes nothing" t4_dry_run_zero_write
run "T6 usage errors exit 1" t6_usage_errors

# --- T5: legacy backup (no manifest, no platform suffix) ---
t5_legacy_requires_from_home() {
  local tmp; tmp=$(mktemp -d) || return 1
  local src="$tmp/src"
  make_fixture_src "$src"
  mkdir -p "$tmp/legacy"
  tar -czf "$tmp/legacy/claude.tar.gz" -C "$src" .claude .claude.json
  local dst="$tmp/dst"
  mkdir -p "$dst"
  bash "$RESTORE" "$tmp/legacy" --to-home "$dst" >/dev/null 2>&1
  [ $? -eq 2 ] || { echo "  legacy without --from-home exit != 2"; rm -rf "$tmp"; return 1; }
  bash "$RESTORE" "$tmp/legacy" --to-home "$dst" --from-home "$src" >/dev/null 2>&1
  [ $? -eq 0 ] || { echo "  legacy with --from-home failed"; rm -rf "$tmp"; return 1; }
  [ -f "$dst/.claude/settings.json" ] || { echo "  legacy restore incomplete"; rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"
}

# --- T7: corrupt tarball exits 4, target stays untouched ---
t7_corrupt_tarball() {
  local tmp; tmp=$(mktemp -d) || return 1
  echo "not a tarball" > "$tmp/claude.linux.tar.gz"
  local dst="$tmp/dst"
  mkdir -p "$dst"
  bash "$RESTORE" "$tmp/claude.linux.tar.gz" --to-home "$dst" --from-home "$tmp/nonexistent-home" >/dev/null 2>&1
  [ $? -eq 4 ] || { echo "  corrupt tarball exit != 4"; rm -rf "$tmp"; return 1; }
  [ -z "$(ls -A "$dst")" ] || { echo "  corrupt restore wrote to target"; rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"
}

run "T5 legacy backup needs --from-home" t5_legacy_requires_from_home
run "T7 corrupt tarball exits 4" t7_corrupt_tarball

# --- T8: --from-home overrides manifest HOME_PATH ---
t8_from_home_precedence() {
  local tmp; tmp=$(mktemp -d) || return 1
  local run_dir; run_dir=$(make_backup "$tmp") || { rm -rf "$tmp"; return 1; }
  local dst; dst=$(mktemp -d) || { rm -rf "$tmp"; return 1; }
  bash "$RESTORE" "$run_dir" --to-home "$dst" --from-home /home/fake-alt >/dev/null 2>&1 \
    || { echo "  restore failed"; rm -rf "$tmp"; return 1; }
  # override won: content keys keep the fixture's real home (unconverted)
  grep -q "\"$tmp/src/workspace/keep\"" "$dst/.claude.json" \
    || { echo "  override did not win over manifest"; rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"
}

# --- T9: single-tarball src infers module and restores ---
t9_single_tarball() {
  local tmp; tmp=$(mktemp -d) || return 1
  local run_dir; run_dir=$(make_backup "$tmp") || { rm -rf "$tmp"; return 1; }
  local dst; dst=$(mktemp -d) || { rm -rf "$tmp"; return 1; }
  cp "$run_dir/claude.linux.tar.gz" "$tmp/"
  bash "$RESTORE" "$tmp/claude.linux.tar.gz" --to-home "$dst" --from-home "$tmp/src" >/dev/null 2>&1 \
    || { echo "  single-tarball restore failed"; rm -rf "$tmp"; return 1; }
  [ -f "$dst/.claude/settings.json" ] || { echo "  claude module not restored"; rm -rf "$tmp"; return 1; }
  grep -q "\"$dst/hook.sh\"" "$dst/.claude/settings.json" \
    || { echo "  conversion skipped in single-tarball mode"; rm -rf "$tmp"; return 1; }
  [ ! -e "$dst/.mind" ] || { echo "  other modules leaked in"; rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"
}

# --- T10: base-dir src picks the newest keep-* run-dir ---
t10_base_dir_newest() {
  local tmp; tmp=$(mktemp -d) || return 1
  local src="$tmp/src"
  make_fixture_src "$src"
  HOME="$src" KEEP_BACKUP_PLATFORM=linux bash "$BACKUP" -d "$tmp/base" all >/dev/null 2>&1
  sleep 1
  echo "newest-marker" > "$src/.claude/marker.txt"
  HOME="$src" KEEP_BACKUP_PLATFORM=linux bash "$BACKUP" -d "$tmp/base" all >/dev/null 2>&1
  local dst; dst=$(mktemp -d) || { rm -rf "$tmp"; return 1; }
  bash "$RESTORE" "$tmp/base" --to-home "$dst" >/dev/null 2>&1 \
    || { echo "  base-dir restore failed"; rm -rf "$tmp"; return 1; }
  [ "$(cat "$dst/.claude/marker.txt" 2>/dev/null)" = "newest-marker" ] \
    || { echo "  newest run-dir not picked"; rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"
}

# --- T12: pre-existing EMPTY target dir does not nest ---
t12_empty_dir_no_nesting() {
  local tmp; tmp=$(mktemp -d) || return 1
  local run_dir; run_dir=$(make_backup "$tmp") || { rm -rf "$tmp"; return 1; }
  local dst="$tmp/dst"
  mkdir -p "$dst/.claude"
  bash "$RESTORE" "$run_dir" --to-home "$dst" >/dev/null 2>&1
  [ $? -eq 0 ] || { echo "  exit != 0 with empty target dir"; rm -rf "$tmp"; return 1; }
  [ -f "$dst/.claude/settings.json" ] || { echo "  settings.json not at expected depth"; rm -rf "$tmp"; return 1; }
  [ ! -d "$dst/.claude/.claude" ] || { echo "  nested landing: .claude/.claude"; rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"
}

run "T8 --from-home precedence" t8_from_home_precedence
run "T9 single-tarball src" t9_single_tarball
run "T10 base-dir picks newest run-dir" t10_base_dir_newest
run "T12 empty target dir no nesting" t12_empty_dir_no_nesting

# --- T13: retention keeps only the newest same-platform run-dir ---
t13_retention_keeps_newest() {
  local tmp; tmp=$(mktemp -d) || return 1
  local src="$tmp/src"
  make_fixture_src "$src"
  # simulated interrupted run (tarball, no manifest) — must be pruned too
  mkdir -p "$tmp/base/keep-19990101-000000"
  echo stale > "$tmp/base/keep-19990101-000000/mind.linux.tar.gz"
  HOME="$src" KEEP_BACKUP_PLATFORM=linux bash "$BACKUP" -d "$tmp/base" all >/dev/null 2>&1
  sleep 1
  echo "newest-marker" > "$src/.claude/marker.txt"
  HOME="$src" KEEP_BACKUP_PLATFORM=linux bash "$BACKUP" -d "$tmp/base" all >/dev/null 2>&1 \
    || { echo "  second backup failed"; rm -rf "$tmp"; return 1; }
  local n; n=$(ls -d "$tmp"/base/keep-* 2>/dev/null | wc -l | tr -d ' ')
  [ "$n" -eq 1 ] || { echo "  expected 1 run-dir, found $n"; rm -rf "$tmp"; return 1; }
  [ "$(tar -xzOf "$tmp"/base/keep-*/claude.linux.tar.gz .claude/marker.txt 2>/dev/null)" = "newest-marker" ] \
    || { echo "  surviving run-dir is not the newest"; rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"
}

# --- T14: retention never prunes other-platform run-dirs (shared base) ---
t14_retention_spares_other_platform() {
  local tmp; tmp=$(mktemp -d) || return 1
  local src="$tmp/src"
  make_fixture_src "$src"
  mkdir -p "$tmp/base/keep-20260101-000000"
  { echo "VERSION=2"; echo "PLATFORM=macos"; echo "HOME_PATH=/Users/someone"; } \
    > "$tmp/base/keep-20260101-000000/manifest.env"
  echo macdata > "$tmp/base/keep-20260101-000000/claude.macos.tar.gz"
  HOME="$src" KEEP_BACKUP_PLATFORM=linux bash "$BACKUP" -d "$tmp/base" all >/dev/null 2>&1 \
    || { echo "  backup failed"; rm -rf "$tmp"; return 1; }
  [ -f "$tmp/base/keep-20260101-000000/claude.macos.tar.gz" ] \
    || { echo "  macos run-dir was pruned"; rm -rf "$tmp"; return 1; }
  local n; n=$(ls -d "$tmp"/base/keep-* 2>/dev/null | wc -l | tr -d ' ')
  [ "$n" -eq 2 ] || { echo "  expected linux+macos run-dirs, found $n"; rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"
}

# --- T15: KEEP_BACKUP_RETAIN overrides the default of 1 ---
t15_retain_env_override() {
  local tmp; tmp=$(mktemp -d) || return 1
  local src="$tmp/src"
  make_fixture_src "$src"
  HOME="$src" KEEP_BACKUP_PLATFORM=linux KEEP_BACKUP_RETAIN=2 \
    bash "$BACKUP" -d "$tmp/base" all >/dev/null 2>&1
  sleep 1
  HOME="$src" KEEP_BACKUP_PLATFORM=linux KEEP_BACKUP_RETAIN=2 \
    bash "$BACKUP" -d "$tmp/base" all >/dev/null 2>&1 \
    || { echo "  second backup failed"; rm -rf "$tmp"; return 1; }
  local n; n=$(ls -d "$tmp"/base/keep-* 2>/dev/null | wc -l | tr -d ' ')
  [ "$n" -eq 2 ] || { echo "  RETAIN=2 should keep 2, found $n"; rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"
}

run "T13 retention keeps only newest same-platform" t13_retention_keeps_newest
run "T14 retention spares other platforms" t14_retention_spares_other_platform
run "T15 KEEP_BACKUP_RETAIN override" t15_retain_env_override

# Seed a run-dir owned by THIS machine (linux + current hostname).
seed_own_dir() {
  local dir="$1"
  mkdir -p "$dir"
  { echo "VERSION=2"; echo "PLATFORM=linux"; echo "HOSTNAME=$(hostname)"; } > "$dir/manifest.env"
  echo old > "$dir/mind.linux.tar.gz"
}

# --- T16: current run survives against newer-named dirs; foreign spared ---
t16_anchor_and_foreign() {
  local tmp; tmp=$(mktemp -d) || return 1
  local src="$tmp/src"
  make_fixture_src "$src"
  # clock-skewed other machine, other platform — must be spared
  mkdir -p "$tmp/base/keep-20990101-000000"
  { echo "VERSION=2"; echo "PLATFORM=macos"; echo "HOSTNAME=otherbox"; } > "$tmp/base/keep-20990101-000000/manifest.env"
  # clock-skewed dir claiming THIS machine — ours, prunable
  seed_own_dir "$tmp/base/keep-20990102-000000"
  HOME="$src" KEEP_BACKUP_PLATFORM=linux bash "$BACKUP" -d "$tmp/base" all >/dev/null 2>&1 \
    || { echo "  backup failed"; rm -rf "$tmp"; return 1; }
  # {current, macos} ⟺ count=2 AND skewed gone AND macos present
  local n
  n=$(ls -d "$tmp"/base/keep-*/ 2>/dev/null | wc -l | tr -d ' ')
  [ "$n" -eq 2 ] || { echo "  expected current + macos dirs, found $n"; rm -rf "$tmp"; return 1; }
  [ ! -e "$tmp/base/keep-20990102-000000" ] || { echo "  skewed own dir not pruned"; rm -rf "$tmp"; return 1; }
  [ -f "$tmp/base/keep-20990101-000000/manifest.env" ] || { echo "  foreign macos dir pruned"; rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"
}

# --- T17: KEEP_BACKUP_RETAIN=0 disables pruning entirely ---
t17_retain_zero_disables() {
  local tmp; tmp=$(mktemp -d) || return 1
  local src="$tmp/src"
  make_fixture_src "$src"
  seed_own_dir "$tmp/base/keep-20200101-000000"
  HOME="$src" KEEP_BACKUP_PLATFORM=linux KEEP_BACKUP_RETAIN=0 \
    bash "$BACKUP" -d "$tmp/base" all >/dev/null 2>&1 \
    || { echo "  backup failed"; rm -rf "$tmp"; return 1; }
  [ -f "$tmp/base/keep-20200101-000000/manifest.env" ] \
    || { echo "  RETAIN=0 still pruned"; rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"
}

# --- T18: zero successful modules must NOT prune the previous good backup ---
t18_empty_run_prunes_nothing() {
  local tmp; tmp=$(mktemp -d) || return 1
  local empty_home="$tmp/empty-home"
  mkdir -p "$empty_home"
  seed_own_dir "$tmp/base/keep-20200101-000000"
  HOME="$empty_home" KEEP_BACKUP_PLATFORM=linux bash "$BACKUP" -d "$tmp/base" all >/dev/null 2>&1 \
    || { echo "  empty run failed"; rm -rf "$tmp"; return 1; }
  [ -f "$tmp/base/keep-20200101-000000/manifest.env" ] \
    || { echo "  empty run pruned the good backup"; rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"
}

# --- T19: non-timestamp keep-* names are outside the prune set ---
t19_non_timestamp_names_spared() {
  local tmp; tmp=$(mktemp -d) || return 1
  local src="$tmp/src"
  make_fixture_src "$src"
  mkdir -p "$tmp/base/keep-manual-notes"
  echo "do not delete" > "$tmp/base/keep-manual-notes/notes.txt"
  HOME="$src" KEEP_BACKUP_PLATFORM=linux bash "$BACKUP" -d "$tmp/base" all >/dev/null 2>&1 \
    || { echo "  backup failed"; rm -rf "$tmp"; return 1; }
  [ -f "$tmp/base/keep-manual-notes/notes.txt" ] \
    || { echo "  hand-placed keep-* dir was pruned"; rm -rf "$tmp"; return 1; }
  rm -rf "$tmp"
}

run "T16 current run anchored; foreign dirs spared" t16_anchor_and_foreign
run "T17 RETAIN=0 disables pruning" t17_retain_zero_disables
run "T18 empty run prunes nothing" t18_empty_run_prunes_nothing
run "T19 non-timestamp keep-* spared" t19_non_timestamp_names_spared

echo
echo "passed=$PASS_COUNT failed=$FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
