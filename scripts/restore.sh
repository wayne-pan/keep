#!/usr/bin/env bash
# ============================================================
# restore.sh — restore a keep backup onto this machine.
# Converts home-dir prefixes when migrating (Linux <-> macOS,
# or any home-path change). Companion to scripts/backup.sh.
#
# Usage:
#   ./scripts/restore.sh <src> [module ...] [options]
#     src   backup run-dir, its parent base dir (newest keep-*
#           wins), or a single <module>.<platform>.tar.gz
# Options:
#   --dry-run        print plan, write nothing
#   --force          rotate existing non-empty target to
#                    <dir>.pre-restore-<ts> (never deleted)
#   --from-home PATH source home prefix (default: manifest.env;
#                    required for legacy backups without one)
#   --to-home PATH   target home prefix (default: $HOME)
# Env:
#   KEEP_BACKUP_PLATFORM  override platform detection (tests)
# Exit:
#   0 ok | 1 usage | 2 invalid backup | 3 target conflict | 4 failure
# ============================================================

set -euo pipefail

usage() {
  cat <<'EOF'
Usage: restore.sh <src> [module ...] [--dry-run] [--force]
                  [--from-home PATH] [--to-home PATH]
  src: backup run-dir | base dir (newest keep-*) | single tarball
  modules: mind claude codedb (default: all present in backup)
EOF
}

die() {
  echo "restore: $*" >&2
  exit "${2:-1}"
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

# ── Parse args ──
DRY_RUN=0
FORCE=0
FROM_HOME=""
TO_HOME="${HOME:-}"
SRC=""
MODULES=()
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run)   DRY_RUN=1; shift ;;
    --force)     FORCE=1; shift ;;
    --from-home) [ $# -ge 2 ] || die "missing value for --from-home" 1; FROM_HOME="$2"; shift 2 ;;
    --to-home)   [ $# -ge 2 ] || die "missing value for --to-home" 1; TO_HOME="$2"; shift 2 ;;
    -h|--help)   usage; exit 0 ;;
    --*)         usage >&2; die "unknown option: $1" 1 ;;
    *)
      if [ -z "$SRC" ]; then
        SRC="$1"
      else
        MODULES+=("$1")
      fi
      shift
      ;;
  esac
done
[ -n "$SRC" ] || { usage >&2; die "missing <src>" 1; }
[ -n "$TO_HOME" ] || die "--to-home is empty" 1

valid_module() {
  case "$1" in mind|claude|codedb) return 0 ;; *) return 1 ;; esac
}

# ── Resolve src → MANIFEST + TARBALLS[module]=path ──
MANIFEST=""
declare -A TARBALLS

manifest_key() {
  [ -n "$MANIFEST" ] || return 1
  sed -n "s/^$1=//p" "$MANIFEST" 2>/dev/null | head -1
}

collect_tarballs_from_dir() {
  local dir="$1" m f
  for m in mind claude codedb; do
    for f in "$dir/$m".*.tar.gz "$dir/$m.tar.gz"; do
      if [ -f "$f" ]; then
        TARBALLS[$m]="$f"
      fi
    done
  done
}

if [ -f "$SRC" ]; then
  # Single tarball: <module>.<platform>.tar.gz or legacy <module>.tar.gz
  base=$(basename "$SRC")
  case "$base" in
    *.tar.gz|*.tgz) ;;
    *) die "not a tarball: $SRC" 2 ;;
  esac
  stem=${base%.tar.gz}; stem=${stem%.tgz}
  m=${stem%%.*}
  valid_module "$m" || die "cannot infer module from filename: $base" 2
  TARBALLS[$m]="$SRC"
elif [ -d "$SRC" ]; then
  if [ -f "$SRC/manifest.env" ]; then
    MANIFEST="$SRC/manifest.env"
    collect_tarballs_from_dir "$SRC"
  elif compgen -G "$SRC/keep-*/manifest.env" >/dev/null; then
    # Base dir given: newest run-dir wins (keep-YYYYMMDD-HHMMSS sorts)
    local_run=""
    for d in "$SRC"/keep-*/; do
      [ -f "${d}manifest.env" ] && local_run="${d%/}"
    done
    MANIFEST="$local_run/manifest.env"
    collect_tarballs_from_dir "$local_run"
  elif compgen -G "$SRC/*.tar.gz" >/dev/null; then
    # Legacy layout: loose tarballs, no manifest
    collect_tarballs_from_dir "$SRC"
  else
    die "no manifest.env, keep-* run-dir, or *.tar.gz under: $SRC" 2
  fi
else
  die "no such file or directory: $SRC" 2
fi
[ ${#TARBALLS[@]} -gt 0 ] || die "no module tarballs found in: $SRC" 2

# ── Module selection ──
if [ ${#MODULES[@]} -eq 0 ]; then
  MODULES=("${!TARBALLS[@]}")
else
  for m in "${MODULES[@]}"; do
    valid_module "$m" || { usage >&2; die "unknown module: $m (available: mind, claude, codedb)" 1; }
    [ -n "${TARBALLS[$m]:-}" ] || die "module $m not present in backup: $SRC" 2
  done
fi

# ── Home prefixes ──
SRC_HOME="$FROM_HOME"
[ -n "$SRC_HOME" ] || SRC_HOME=$(manifest_key HOME_PATH)
[ -n "$SRC_HOME" ] || die "no manifest home path (legacy backup?); pass --from-home /home/<user>" 2
DST_HOME="$TO_HOME"

PLATFORM_DST=$(detect_platform)
PLATFORM_SRC=$(manifest_key PLATFORM)
[ -n "$PLATFORM_SRC" ] || PLATFORM_SRC="unknown"

# ── Staging ──
STAGE=$(mktemp -d) || die "cannot create staging dir" 4
trap 'rm -rf "$STAGE"' EXIT

for m in "${MODULES[@]}"; do
  if ! tar -xzf "${TARBALLS[$m]}" -C "$STAGE" 2>/dev/null; then
    die "extraction failed (corrupt tarball?): ${TARBALLS[$m]}" 4
  fi
done

# ── Conversion (Task 3 fills in; gate on home difference, not platform) ──
CONVERTED=0
RENAMED=0
convert_tree() {
  :
}

if [ "$SRC_HOME" != "$DST_HOME" ]; then
  for entry in $(ls -A "$STAGE"); do
    convert_tree "$STAGE/$entry"
  done
fi

# ── Conflict precheck (all modules checked before anything lands) ──
CONFLICTS=()
for entry in $(ls -A "$STAGE"); do
  target="$DST_HOME/$entry"
  if [ -d "$target" ]; then
    [ -n "$(ls -A "$target" 2>/dev/null)" ] && CONFLICTS+=("$target")
  elif [ -f "$target" ] && [ -s "$target" ]; then
    CONFLICTS+=("$target")
  fi
done

if [ ${#CONFLICTS[@]} -gt 0 ] && [ "$FORCE" -eq 0 ]; then
  echo "restore: target exists and is not empty (use --force to rotate):" >&2
  printf '  %s\n' "${CONFLICTS[@]}" >&2
  exit 3
fi

# ── Plan output / dry-run gate ──
echo "keep Restore"
echo "  src:  $PLATFORM_SRC $SRC_HOME -> dst: $PLATFORM_DST $DST_HOME"
echo "  modules: ${MODULES[*]}"
if [ "$SRC_HOME" != "$DST_HOME" ]; then
  echo "  convert: on ($CONVERTED files rewritten, $RENAMED dirs renamed)"
else
  echo "  convert: off (same home prefix)"
fi
if [ ${#CONFLICTS[@]} -gt 0 ]; then
  echo "  rotate:  ${CONFLICTS[*]} -> *.pre-restore-<ts>"
fi

if [ "$DRY_RUN" -eq 1 ]; then
  echo "  dry-run: nothing written"
  exit 0
fi

# ── Land ──
TS=$(date +%Y%m%d-%H%M%S)
mkdir -p "$DST_HOME"
for entry in $(ls -A "$STAGE"); do
  target="$DST_HOME/$entry"
  if [ -e "$target" ]; then
    # only reachable in FORCE mode (or empty targets, which we overwrite)
    if [ -d "$target" ] && [ -n "$(ls -A "$target" 2>/dev/null)" ]; then
      mv "$target" "${target}.pre-restore-$TS"
    elif [ -f "$target" ] && [ -s "$target" ]; then
      mv "$target" "${target}.pre-restore-$TS"
    fi
  fi
  mv "$STAGE/$entry" "$target"
  echo "  restored: $target"
done

# ── Hints ──
for m in "${MODULES[@]}"; do
  case "$m" in
    mind)   echo "  next: rebuild $DST_HOME/.mind/venv (python3 -m venv …)" ;;
    codedb) echo "  next: reindex codedb (hooks/codedb-reindex.sh or codedb_index)" ;;
  esac
done
echo "  Done"
