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
#   KEEP_BACKUP_PLATFORM  override platform detection (tests); affects
#                         suffix-tarball preference and the info line
# Notes:
#   A backup restores hooks/settings — treat its origin as trusted code.
#   If landing aborts midway, already-landed modules stay (old copies are
#   rotated away, never deleted) — rerun with --force to complete.
# Exit:
#   0 ok | 1 usage | 2 invalid backup | 3 target conflict | 4 failure
# ============================================================

set -euo pipefail

# Landed files include ~/.claude credentials — keep them private.
umask 077
[ "${BASH_VERSINFO[0]:-0}" -ge 4 ] || { echo "restore: requires bash >= 4" >&2; exit 1; }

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

# Platform is needed during src resolution (suffix-tarball preference).
PLATFORM_DST=$(detect_platform)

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
    # Platform-matching suffix first, then legacy plain name, then any
    # suffix — deterministic instead of glob-order luck.
    for f in "$dir/$m.$PLATFORM_DST.tar.gz" "$dir/$m.tar.gz" "$dir/$m".*.tar.gz "$dir/$m".*.tgz "$dir/$m.tgz"; do
      if [ -f "$f" ]; then
        TARBALLS[$m]="$f"
        break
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
# These values are interpolated into sed/grep/find patterns: normalize
# trailing slashes, then fail closed on metacharacters instead of letting
# them silently break conversion.
strip_trailing_slash() {
  local p="$1"
  while [ "$p" != "/" ] && [ "${p%/}" != "$p" ]; do
    p="${p%/}"
  done
  printf '%s' "$p"
}

valid_home() {
  printf '%s' "$1" | grep -qx '/[A-Za-z0-9._/-]*'
}

SRC_HOME="$FROM_HOME"
if [ -z "$SRC_HOME" ]; then
  SRC_HOME=$(manifest_key HOME_PATH || true)
fi
[ -n "$SRC_HOME" ] || die "no manifest home path (legacy backup?); pass --from-home /home/<user>" 2
DST_HOME="$TO_HOME"

SRC_HOME=$(strip_trailing_slash "$SRC_HOME")
DST_HOME=$(strip_trailing_slash "$DST_HOME")
valid_home "$SRC_HOME" || die "bad source home (charset [A-Za-z0-9._/-]): $SRC_HOME" 2
valid_home "$DST_HOME" || die "bad --to-home (charset [A-Za-z0-9._/-]): $DST_HOME" 1

PLATFORM_SRC=$(manifest_key PLATFORM || true)
[ -n "$PLATFORM_SRC" ] || PLATFORM_SRC="unknown"

# ── Staging ──
STAGE=$(mktemp -d) || die "cannot create staging dir" 4
trap 'rm -rf "$STAGE"' EXIT

TAR_ERR=$(mktemp)
for m in "${MODULES[@]}"; do
  if ! tar -xzf "${TARBALLS[$m]}" -C "$STAGE" 2>"$TAR_ERR"; then
    echo "restore: extraction failed (corrupt tarball?): ${TARBALLS[$m]}" >&2
    cat "$TAR_ERR" >&2
    rm -f "$TAR_ERR"
    exit 4
  fi
done
rm -f "$TAR_ERR"

# ── Conversion (gated on home difference, not platform) ──
CONVERTED=0
RENAMED=0

encode_home() {
  printf '%s' "$1" | tr '/' '-'
}

ENC_SRC=$(encode_home "$SRC_HOME")
ENC_DST=$(encode_home "$DST_HOME")

convert_tree() {
  local root="$1"
  local base d f newpath

  # 1. dash-encoded dir renames, deepest first. The dash boundary
  #    (-name X or -name X-*) stops -home-pan from matching -home-panorama.
  #    Inherent ambiguity: -home-pan-x is treated as /home/pan/x.
  while IFS= read -r -d '' d; do
    base=${d##*/}
    newpath="${d%/*}/$ENC_DST${base#"$ENC_SRC"}"
    if [ -e "$newpath" ]; then
      # plain mv would nest the source inside the existing dir
      echo "  Warn: rename target exists, skipped: $newpath" >&2
    elif mv "$d" "$newpath"; then
      RENAMED=$((RENAMED + 1))
    else
      echo "  Warn: rename failed: $d" >&2
    fi
  done < <(find "$root" -depth -type d \( -name "$ENC_SRC" -o -name "$ENC_SRC-*" \) -print0)

  # 2. text replacement. Selection is wide (grep -I skips binaries and
  #    sqlite); replacement is boundary-safe — the char after the home
  #    prefix must be non-name ([^a-zA-Z0-9_.-]) or end of line, so
  #    /home/fake-user never rewrites /home/fake-users/... occurrences.
  #    The enc_* expressions convert dash-encoded path strings inside
  #    file content (mirrors the dir-rename semantics above).
  while IFS= read -r -d '' f; do
    {
      sed -e "s|$SRC_HOME\([^a-zA-Z0-9_.-]\)|$DST_HOME\1|g" \
          -e "s|$SRC_HOME\$|$DST_HOME|" \
          -e "s|$ENC_SRC-|$ENC_DST-|g" \
          -e "s|$ENC_SRC\$|$ENC_DST|" "$f" > "$f.keep-conv" \
        && mv "$f.keep-conv" "$f" \
        && CONVERTED=$((CONVERTED + 1))
    } || rm -f "$f.keep-conv"
  done < <(grep -rIl --null -e "$SRC_HOME" -e "$ENC_SRC" "$root" 2>/dev/null || true)
}

if [ "$SRC_HOME" != "$DST_HOME" ]; then
  while IFS= read -r -d '' entrypath; do
    convert_tree "$entrypath"
  done < <(find "$STAGE" -mindepth 1 -maxdepth 1 -print0)
  # stale-ref check with the same boundaries — binaries/sqlite are expected
  # to still match; anything else means we missed a text form.
  # (grep itself guarded: zero matches must not trip pipefail.)
  STALE=$({ grep -rIlE -e "$SRC_HOME([^a-zA-Z0-9_.-]|$)" -e "$ENC_SRC(-|$)" "$STAGE" 2>/dev/null || true; } | wc -l | tr -d ' ')
  if [ "$STALE" != "0" ]; then
    echo "  note: $STALE file(s) still reference $SRC_HOME (binaries/sqlite are never rewritten)"
  fi
fi

# ── Conflict precheck (all modules checked before anything lands) ──
CONFLICTS=()
while IFS= read -r -d '' entrypath; do
  entry=${entrypath#"$STAGE/"}
  target="$DST_HOME/$entry"
  if [ -d "$target" ]; then
    if [ -n "$(ls -A "$target" 2>/dev/null)" ]; then
      CONFLICTS+=("$target")
    fi
  elif [ -f "$target" ] && [ -s "$target" ]; then
    CONFLICTS+=("$target")
  fi
done < <(find "$STAGE" -mindepth 1 -maxdepth 1 -print0)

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
while IFS= read -r -d '' entrypath; do
  entry=${entrypath#"$STAGE/"}
  target="$DST_HOME/$entry"
  if [ -d "$target" ]; then
    if [ -n "$(ls -A "$target" 2>/dev/null)" ]; then
      # non-empty: rotate (precheck already refused unless --force)
      rot="${target}.pre-restore-$TS"
      while [ -e "$rot" ]; do rot="${rot}x"; done
      mv "$target" "$rot" || die "rotation failed: $target" 4
      echo "  rotated: $rot"
    else
      # empty dir: mv would nest inside it — remove instead
      rmdir "$target" 2>/dev/null || die "cannot remove empty dir: $target" 4
    fi
  elif [ -f "$target" ] && [ -s "$target" ]; then
    rot="${target}.pre-restore-$TS"
    while [ -e "$rot" ]; do rot="${rot}x"; done
    mv "$target" "$rot" || die "rotation failed: $target" 4
    echo "  rotated: $rot"
  fi
  mv "$entrypath" "$target" || die "cannot land: $target" 4
  echo "  restored: $target"
done < <(find "$STAGE" -mindepth 1 -maxdepth 1 -print0)

# ── Hints ──
for m in "${MODULES[@]}"; do
  case "$m" in
    mind)   echo "  next: rebuild $DST_HOME/.mind/venv (python3 -m venv …)" ;;
    codedb) echo "  next: reindex codedb (hooks/codedb-reindex.sh or codedb_index)" ;;
  esac
done
echo "  Done"
