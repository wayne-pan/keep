#!/usr/bin/env bash
# ============================================================
# backup.sh — keep Backup (cross-platform)
# Backs up keep modules independently or all at once.
# Tarballs carry a platform suffix (linux/macos) so restore.sh
# can convert home-dir prefixes when migrating between machines.
#
# Usage:
#   ./scripts/backup.sh                          # all modules
#   ./scripts/backup.sh claude                   # one module
#   ./scripts/backup.sh -d /data/backup/workspace claude
# Env:
#   BACKUP_DIR             backup base (same as -d)
#   KEEP_BACKUP_PLATFORM   override platform detection (tests)
#   KEEP_BACKUP_RETAIN     same-platform run-dirs to keep (default 1;
#                          0 disables pruning)
#
# Layout: <base>/keep-YYYYMMDD-HHMMSS/<module>.<platform>.tar.gz
#         + manifest.env (platform, home, hostname, date, modules)
# Retention: after a successful run, older run-dirs from THIS machine
#          (manifest HOSTNAME+PLATFORM match) are pruned so only the
#          newest KEEP_BACKUP_RETAIN remain. Foreign machines' backups
#          in a shared base are never touched. keep-<YYYYMMDD>-* is a
#          reserved namespace — anything else in the base is safe.
# Fallback: base unwritable (e.g. macOS without /data) →
#           ~/.claude/backups/keep-<ts>/ with a warning.
# ============================================================

set -euo pipefail

# Tarballs carry ~/.claude credentials in plaintext — keep them private.
umask 077
[ "${BASH_VERSINFO[0]:-0}" -ge 4 ] || { echo "backup: requires bash >= 4" >&2; exit 1; }

VERSION=2

usage() {
  cat <<'EOF'
Usage: backup.sh [-d <backup-base>] [module ...]
  module: mind | claude | codedb | all (default)
  -d: backup base dir (env BACKUP_DIR; default /data/backup/workspace)
EOF
}

detect_platform() {
  if [ -n "${KEEP_BACKUP_PLATFORM:-}" ]; then
    echo "$KEEP_BACKUP_PLATFORM"
    return
  fi
  case "$(uname -s)" in
    Linux*)  echo linux ;;
    Darwin*) echo macos ;;
    *)       uname -s | tr '[:upper:]' '[:lower:]' ;;
  esac
}

# ── Module definitions ──
# Each module: name | home-relative dir | tar excludes
declare -A MOD_DIR MOD_EXCLUDES
MOD_DIR[mind]="$HOME/.mind"
MOD_DIR[claude]="$HOME/.claude"
MOD_DIR[codedb]="$HOME/.codedb"
MOD_EXCLUDES[mind]="--exclude=.git --exclude=venv --exclude=venv.* --exclude=__pycache__ --exclude=*.db-shm --exclude=*.db-wal --exclude=backups"
MOD_EXCLUDES[claude]="--exclude=.git --exclude=worktrees --exclude=__pycache__ --exclude=logs --exclude=backups"
MOD_EXCLUDES[codedb]="--exclude=.git --exclude=__pycache__"

# ── Parse args ──
BACKUP_BASE="${BACKUP_DIR:-/data/backup/workspace}"
MODULES=()
while [ $# -gt 0 ]; do
  case "$1" in
    -d)  [ $# -ge 2 ] || { usage >&2; exit 1; }; BACKUP_BASE="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    -*)  usage >&2; echo "Unknown option: $1" >&2; exit 1 ;;
    *)   MODULES+=("$1"); shift ;;
  esac
done
if [ ${#MODULES[@]} -eq 0 ] || [ "${MODULES[0]}" = "all" ]; then
  MODULES=(mind claude codedb)
fi
for m in "${MODULES[@]}"; do
  [ -n "${MOD_DIR[$m]:-}" ] || { usage >&2; echo "Unknown module: $m (available: mind, claude, codedb, all)" >&2; exit 1; }
done

# ── Run dir ──
TS=$(date +%Y%m%d-%H%M%S)
PLATFORM=$(detect_platform)
HOST=$(hostname)

make_run_dir() {
  local base="$1" d
  mkdir -p "$base" 2>/dev/null || return 1
  d="$base/keep-$TS"
  mkdir "$d" 2>/dev/null && { echo "$d"; return 0; }
  d="$base/keep-$TS-$$"
  mkdir "$d" 2>/dev/null && { echo "$d"; return 0; }
  return 1
}

# mkdir -p alone cannot detect an existing-but-unwritable base; actually
# creating the run-dir can. Fall back (macOS without /data) or fail loudly.
if ! RUN_DIR=$(make_run_dir "$BACKUP_BASE"); then
  BACKUP_BASE="$HOME/.claude/backups"
  echo "  Warn: cannot create run-dir, falling back to $BACKUP_BASE" >&2
  RUN_DIR=$(make_run_dir "$BACKUP_BASE") || { echo "backup: no writable destination" >&2; exit 1; }
fi

backup_module() {
  local name="$1"
  local dir="${MOD_DIR[$name]}"
  local excludes="${MOD_EXCLUDES[$name]}"

  if [ ! -d "$dir" ]; then
    echo "  Skip: $name ($dir not found)"
    return 1
  fi

  local outfile="$RUN_DIR/${name}.${PLATFORM}.tar.gz"
  # All module dirs are direct children of $HOME; claude also carries .claude.json
  local -a srcs=("${dir##*/}")
  if [ "$name" = claude ] && [ -f "$HOME/.claude.json" ]; then
    srcs+=(".claude.json")
  fi

  local tar_err
  tar_err=$(mktemp)
  if tar -czf "$outfile" $excludes -C "$HOME" "${srcs[@]}" 2>"$tar_err"; then
    local size
    size=$(du -h "$outfile" | cut -f1)
    echo "  $name: $outfile ($size)"
  elif [ -f "$outfile" ] && [ -s "$outfile" ]; then
    # Partial backup (e.g. file changed during read) — still usable, but
    # surface what tar complained about instead of swallowing it.
    local size
    size=$(du -h "$outfile" | cut -f1)
    echo "  $name: $outfile ($size, warnings)"
    cat "$tar_err" >&2
  else
    echo "  $name: backup failed" >&2
    cat "$tar_err" >&2
    rm -f "$outfile" 2>/dev/null || true
    rm -f "$tar_err"
    return 1
  fi
  rm -f "$tar_err"
}

# ── Run ──
echo "keep Backup"
echo "  Platform: $PLATFORM  Run: $RUN_DIR"

DONE_MODULES=()
for m in "${MODULES[@]}"; do
  if backup_module "$m"; then
    DONE_MODULES+=("$m")
  fi
done

# ── Manifest (what restore.sh reads; written last to reflect reality) ──
{
  echo "VERSION=$VERSION"
  echo "PLATFORM=$PLATFORM"
  echo "HOME_PATH=$HOME"
  echo "HOSTNAME=$HOST"
  echo "USER=$(id -un)"
  echo "DATE=$TS"
  echo "MODULES=${DONE_MODULES[*]:-}"
} > "$RUN_DIR/manifest.env"

# ── Retention: keep only the newest $RETAIN of OUR run-dirs ──
# "Ours" = manifest HOSTNAME+PLATFORM match this machine, or no manifest
# at all (interrupted run — an incomplete run is never the machine's
# authoritative copy: its last completed run-dir survives its own crash,
# because retention only runs after a manifest lands).
RETAIN="${KEEP_BACKUP_RETAIN:-1}"
case "$RETAIN" in '' | *[!0-9]*) RETAIN=1 ;; esac
[ "$RETAIN" -le 9999 ] 2>/dev/null || RETAIN=1

if [ "$RETAIN" -gt 0 ] && [ "${#DONE_MODULES[@]}" -gt 0 ]; then
  # make the new backup durable before deleting the previous one
  # (BSD sync takes no operands — fall back to a full sync there)
  sync "$RUN_DIR"/* "$RUN_DIR" 2>/dev/null || sync
  i=0
  pruned=0
  spared=0
  while IFS= read -r d; do
    case "$d" in "$BACKUP_BASE"/*) ;; *) continue ;; esac
    if [ "$d" = "$RUN_DIR" ]; then
      continue # never prune the run we just wrote (anchor, not sort order)
    fi
    if [ "$d" -nt "$RUN_DIR" ]; then
      continue # mtime newer than ours = another run in flight
    fi
    if [ -f "$d/manifest.env" ]; then
      m_plat=$(sed -n 's/^PLATFORM=//p' "$d/manifest.env" 2>/dev/null | head -1 | tr -d '\r' || true)
      m_host=$(sed -n 's/^HOSTNAME=//p' "$d/manifest.env" 2>/dev/null | head -1 | tr -d '\r' || true)
      case "$m_plat" in
        linux | macos) ;;
        *)
          spared=$((spared + 1))
          continue # unknown/garbled manifest = not ours to judge
          ;;
      esac
      if [ "$m_plat" != "$PLATFORM" ]; then
        spared=$((spared + 1))
        continue # another platform's backup in a shared base
      fi
      if [ -n "$m_host" ] && [ "$m_host" != "$HOST" ]; then
        spared=$((spared + 1))
        continue # another machine's backup, same platform
      fi
    fi
    i=$((i + 1))
    if [ "$i" -lt "$RETAIN" ]; then
      continue
    fi
    rm -rf "$d"
    pruned=$((pruned + 1))
  done < <(ls -d "$BACKUP_BASE"/keep-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-* 2>/dev/null | LC_ALL=C sort -r)
  if [ "$pruned" -gt 0 ] || [ "$spared" -gt 0 ]; then
    echo "  pruned $pruned old backup run-dir(s), spared $spared foreign"
  fi
fi

echo "  Done (${DONE_MODULES[*]:-none})"
