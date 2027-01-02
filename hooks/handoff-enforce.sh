#!/usr/bin/env bash
# handoff-enforce.sh — PreToolUse(Bash): the teeth behind the early warning.
# When context usage is >= WARN_PCT of the compact window and no fresh
# keep-handoff-*.md exists, deny non-essential Bash calls (exit 2) with a
# directive to run keep:handoff NOW.
#
# Why: the early warning (UserPromptSubmit, handoff-early-warning.sh) is
# advisory and only fires at prompt boundaries — long agentic turns blew
# straight past it to the hard context limit ("context limit reached
# /compact or /clear"). This gate makes "handoff at 80%" actually happen:
# the very next non-essential tool call past the threshold is refused until
# the handoff doc is written.
#
# Anti-deadlock by construction:
#   - read-only gathering (git status/log/diff/show, ls, pwd) always passes
#   - any command mentioning keep-handoff passes (the doc write itself and
#     handoff-gate.sh's documented emergency-touch escape)
#   - Write/Edit tools are not matched — the doc can always be written
#   - user escapes need no Bash: /compact, /clear, /keep:handoff
#   - fail-open on any scan error — a gate must never paralyze the session
#
# Usage estimate + freshness check mirror handoff-early-warning.sh.

set -euo pipefail

WARN_PCT=80        # % of compact window where enforcement starts
DOC_FRESH_MIN=60   # handoff doc younger than this counts as "done" (==
                   # GATE_FRESH_MIN — long mid-band dwells must not re-block
                   # a session that already handed off; the doc still
                   # describes the task until auto-compact resets usage)

command -v jq >/dev/null 2>&1 || exit 0

INPUT=$(cat)
TP=$(printf '%s' "$INPUT" | jq -r '.transcript_path // empty' || exit 0)
CMD=$(printf '%s' "$INPUT" | jq -r '.tool_input.command // empty' || exit 0)
[ -n "$TP" ] && [ -f "$TP" ] || exit 0

# Handoff dir — same pinned resolution as handoff-gate.sh / SKILL.md writer.
TMP="${KEEP_HANDOFF_DIR:-${HOME:-/tmp}/.claude/handoffs}"

# Cheap allowlist BEFORE the (pricier) transcript scan. Best-effort, not a
# security boundary — safety-guard.sh owns that role.
if printf '%s' "$CMD" | grep -qiE 'handoff|\bgit (status|log|diff|show)\b|^ls( |$)|^pwd$'; then
    exit 0
fi

PRICING_JSON="${KEEP_PRICING_JSON:-$HOME/.local/share/keep/scripts/pricing.json}"
[ -f "$PRICING_JSON" ] || PRICING_JSON="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../scripts/pricing.json"
python3 - "$TP" "$TMP" "$WARN_PCT" "$DOC_FRESH_MIN" "$PRICING_JSON" << 'PYEOF'
import sys, os, json, time, pathlib

tp, tmp, warn_pct, doc_fresh_min, pricing_json = (
    sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4]), sys.argv[5]
)

# Real model window — CC publishes it only to the statusline (stdin
# context_window.context_window_size), never to hooks, so the statusline
# caches it to ~/.claude/.cc-window and we read it back: the trigger
# stays a true 80% of the REAL window on every machine. Data points:
# glm-5.3 = 300k (CC 2.1.293, --debug-to-stderr); glm-5.4[1m] = 1M
# (CC 2.1.317, .cc-window cache, 2026-11-23). Chain:
# KEEP_MODEL_WINDOW env (explicit per-machine override) > cache >
# measured fallback. CLAUDE_CODE_AUTO_COMPACT_WINDOW stays a
# shrink-only knob below whatever the real window is. No fixed early cap:
# trigger = WARN_PCT of the model-native (or shrunk) window.
MEASURED_WINDOW = 300_000  # conservative fallback; cache carries the live value

def context_for_model(model_id):
    """Model-family prefix match against pricing.json context sizes.
    Provider prefix stripped; longest prefix key wins (fallback substring)."""
    if not model_id or not os.path.isfile(pricing_json):
        return None
    try:
        with open(pricing_json) as f:
            models = json.load(f).get("models") or {}
    except (OSError, json.JSONDecodeError):
        return None
    contexts = {
        k.lower(): v.get("context")
        for k, v in models.items()
        if isinstance(v, dict) and isinstance(v.get("context"), int)
    }
    name = str(model_id).lower().strip().rsplit("/", 1)[-1]
    for prefix in (True, False):
        best = None
        for k in contexts:
            hit = name.startswith(k) if prefix else k in name
            if hit and (best is None or len(k) > len(best)):
                best = k
        if best:
            return contexts[best]
    return None


def real_window(model_id=None):
    s = os.environ.get("KEEP_MODEL_WINDOW")
    if s and s.isdigit():
        return int(s)
    try:
        cache = pathlib.Path.home() / ".claude" / ".cc-window"
        if time.time() - cache.stat().st_mtime < 30 * 86400:  # stale > 30d
            v = int(cache.read_text().strip())
            if v > 0:
                return v
    except (OSError, ValueError):
        pass
    mw = context_for_model(model_id)
    if mw:
        return mw
    return MEASURED_WINDOW

def compact_limit(model_id=None):
    if os.environ.get("DISABLE_AUTO_COMPACT"):
        return None               # auto-compact off -> nothing to enforce
    limit = real_window(model_id)
    window_s = os.environ.get("CLAUDE_CODE_AUTO_COMPACT_WINDOW")
    window = int(window_s) if window_s and window_s.isdigit() else None
    if window and window < limit:
        limit = window            # shrink-only knob, as ever
    return limit

# Context estimate: last REAL assistant usage in the transcript tail
def context_tokens():
    """Return (last assistant context tokens, last seen model id)."""
    try:
        with open(tp, "rb") as f:
            try:                  # seek ~2MB back, not 200*400B: post-compact
                                  # continuation lines embed the whole summary
                                  # and push the last usage line 100KB+ past
                                  # EOF (measured 114,383B on a 266k tail —
                                  # the 80KB window went blind after compacts)
                f.seek(0, 2)
                size = f.tell()
                f.seek(max(0, size - 2_000_000))
                lines = f.read().decode("utf-8", "replace").splitlines()
            except OSError:
                return None, None
    except OSError:
        return None, None
    last_model = None
    for line in reversed(lines):
        if '"usage"' not in line:
            continue
        try:
            obj = json.loads(line)
        except json.JSONDecodeError:
            continue
        if obj.get("isApiErrorMessage"):
            continue              # synthetic error rows carry usage (all-zero)
        msg = obj.get("message") or {}
        if last_model is None and msg.get("model"):
            last_model = msg.get("model")
        u = msg.get("usage") or {}
        if not u:
            continue
        total = (u.get("input_tokens", 0)
                 + u.get("cache_read_input_tokens", 0)
                 + u.get("cache_creation_input_tokens", 0)
                 + u.get("output_tokens", 0))
        if total <= 0:
            continue              # zero-usage synthetic ("No response requested.")
        return total, last_model
    return None, last_model

if os.environ.get("DISABLE_AUTO_COMPACT"):
    sys.exit(0)
used, model_id = context_tokens()
if not model_id:
    try:
        with open(pathlib.Path.home() / ".claude" / "settings.json") as f:
            model_id = (json.load(f).get("env") or {}).get("ANTHROPIC_MODEL")
    except (OSError, json.JSONDecodeError):
        model_id = None
limit = compact_limit(model_id)
if limit is None:
    sys.exit(0)
threshold = limit * warn_pct // 100
if used is None or used < threshold:
    sys.exit(0)

# Fresh handoff doc? (symlinks / foreign-uid files ignored — pre-create attack)
now = time.time()
for p in pathlib.Path(tmp).glob("keep-handoff-*.md"):
    if p.is_symlink():
        continue
    try:
        st = p.stat()
    except OSError:
        continue
    if st.st_uid != os.getuid():
        continue
    if now - st.st_mtime <= doc_fresh_min * 60:
        sys.exit(0)               # fresh doc — gate open

print(
    f"context at ~{used // 1000}k/{limit // 1000}k tokens "
    f"({used * 100 // limit}% of window, trigger ≥{threshold // 1000}k) "
    "with no fresh handoff doc. "
    "Non-essential Bash is denied until the handoff is written. Invoke the "
    "keep:handoff skill NOW via the Skill tool, then resume the interrupted "
    "task — native auto-compact fires on its own; no user action needed.",
    file=sys.stderr,
)
sys.exit(2)
PYEOF

exit $?
