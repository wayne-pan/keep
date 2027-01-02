#!/bin/bash
# ============================================================
# install.sh — keep Deployer
# Deploys complete Claude Code stack on a fresh machine.
# Supports Arch, Debian/Ubuntu, Fedora/RHEL, openSUSE, Alpine, Void, macOS (including WSL2)
#
# Usage:
#   ./scripts/install.sh              # Full stack install
#   ./scripts/install.sh --mx         # mx only (model switcher)
#   ./scripts/install.sh --codex      # Codex CLI + harness only (no Claude Code)
#   ./scripts/install.sh --opencode   # OpenCode CLI + harness only (no Claude Code)
#   ./scripts/install.sh --help       # Show help
#
# Optional env vars:
#   CLAUDE_VERSION    — Claude Code version (default: latest; set to pin a version)
#   NODE_VERSION      — Node.js version (default: 22.22.1, must be v22.x)
#   SKIP_SMOKE_TEST   — Set to "1" to skip smoke tests
#
# Post-install: configure model and API key
#   mx set <model> <api-key>    (e.g. mx set glm-5 xxx)
#   Anthropic:  export ANTHROPIC_API_KEY=xxx && claude
# ============================================================

set -euo pipefail

# ── Config ──
CLAUDE_VERSION="${CLAUDE_VERSION:-}"
NODE_VERSION="${NODE_VERSION:-22.22.1}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
LOCAL_BIN="$HOME/.local/bin"
CLAUDE_DIR="$HOME/.claude"

# ── Mode ──
MX_ONLY=false
AGENT_ONLY=""           # "codex" or "opencode": install that agent only (no Claude Code)
ADAPTER=""
DEPLOY_MODE="symlink"   # "symlink" (default) or "copy" (with --copy)

# ── Colors ──
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
info()  { printf "${CYAN}[INFO]${NC}  %s\n" "$1"; }
ok()    { printf "${GREEN}[OK]${NC}    %s\n" "$1"; }
warn()  { printf "${YELLOW}[WARN]${NC}  %s\n" "$1"; }
die()   { printf "${RED}[FATAL]${NC} %s\n" "$1" >&2; exit 1; }
phase() { printf "\n${CYAN}━━━ %s ━━━${NC}\n" "$1"; }

# ── Deploy helpers ──
# deploy_file <src> <dest> [--chmod <mode>]
#   symlink mode: ln -sf src dest
#   copy mode: cp src dest [+ chmod]
deploy_file() {
  local src="${1%/}" dest="$2" chmod_mode=""
  if [ "${3:-}" = "--chmod" ]; then chmod_mode="${4:-}"; fi
  if [ "$DEPLOY_MODE" = "symlink" ]; then
    ln -sf "$src" "$dest"
  else
    cp "$src" "$dest"
    [ -n "$chmod_mode" ] && chmod "$chmod_mode" "$dest"
  fi
}

# deploy_dir <src_dir> <dest_dir>
#   symlink mode: rm -rf dest_dir, ln -sf src_dir dest_dir (as child of dest_dir's parent)
#   copy mode: cp -r src_dir/* dest_dir/
#   Use ONLY when dest is 100% project-owned (no generated files)
deploy_dir() {
  local src_dir="${1%/}" dest_dir="$2"
  [ -z "$dest_dir" ] && return 1
  if [ "$DEPLOY_MODE" = "symlink" ]; then
    rm -rf "$dest_dir"
    ln -sf "$src_dir" "$dest_dir"
  else
    mkdir -p "$dest_dir"
    cp -r "$src_dir"/* "$dest_dir/"
  fi
}

# deploy_mixed_dir <src_dir> <dest_dir>
#   symlink mode: symlink individual files from src into dest (keeps generated files intact)
#   copy mode: cp src/* dest/
#   Use for directories with both project + generated files (e.g. rules/)
deploy_mixed_dir() {
  local src_dir="${1%/}" dest_dir="$2"
  mkdir -p "$dest_dir"
  if [ "$DEPLOY_MODE" = "symlink" ]; then
    for f in "$src_dir"/*; do
      [ -f "$f" ] || continue
      ln -sf "$f" "$dest_dir/$(basename "$f")"
    done
  else
    cp "$src_dir"/* "$dest_dir/"
  fi
}

# ── Platform detection ──
detect_platform() {
  case "$(uname -s)" in
    Darwin) echo "macos"; return ;;
    Linux) ;;
    *) die "Unsupported OS: $(uname -s)" ;;
  esac
  local id="" id_like="" ids=""
  if [ -r /etc/os-release ]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    id="${ID:-}"
    id_like="${ID_LIKE:-}"
  fi
  if [ -z "$id" ] && [ -r /etc/arch-release ]; then id="arch"; fi
  if [ -z "$id" ] && [ -r /etc/debian_version ]; then id="debian"; fi
  ids=" $(printf '%s %s' "$id" "$id_like" | tr '[:upper:]' '[:lower:]') "
  case "$ids" in
    *" arch "*|*" omarchy "*|*" manjaro "*|*" endeavouros "*|*" garuda "*|*" artix "*|*" cachyos "*)
      echo "arch" ;;
    *" ubuntu "*|*" debian "*|*" linuxmint "*|*" pop "*|*" kali "*|*" raspbian "*|*" zorin "*|*" neon "*)
      echo "ubuntu" ;;
    *" fedora "*|*" rhel "*|*" centos "*|*" rocky "*|*" almalinux "*|*" nobara "*|*" bazzite "*|*" ol "*)
      echo "fedora" ;;
    *" opensuse "*|*" opensuse-tumbleweed "*|*" opensuse-leap "*|*" suse "*|*" sles "*|*" sled "*)
      echo "suse" ;;
    *" alpine "*) echo "alpine" ;;
    *" void "*)   echo "void" ;;
    *" gentoo "*) echo "gentoo" ;;
    *" nixos "*)  echo "nixos" ;;
    *)
      if [ -f /etc/arch-release ]; then echo "arch"
      elif [ -f /etc/debian_version ] || command -v apt-get &>/dev/null; then echo "ubuntu"
      elif [ -f /etc/fedora-release ]; then echo "fedora"
      elif command -v zypper &>/dev/null; then echo "suse"
      elif command -v apk &>/dev/null; then echo "alpine"
      elif command -v xbps-install &>/dev/null; then echo "void"
      else echo "linux-generic"
      fi ;;
  esac
}
PLATFORM="$(detect_platform)"

# ── Package helpers ──
APT_REFRESHED=false

run_root() {
  if [ "$(id -u)" -eq 0 ]; then "$@"; else sudo "$@"; fi
}

# pkg_manager — detect the system package manager
pkg_manager() {
  if command -v pacman &>/dev/null; then echo pacman
  elif command -v apt-get &>/dev/null; then echo apt
  elif command -v dnf &>/dev/null; then echo dnf
  elif command -v yum &>/dev/null; then echo yum
  elif command -v zypper &>/dev/null; then echo zypper
  elif command -v apk &>/dev/null; then echo apk
  elif command -v xbps-install &>/dev/null; then echo xbps
  elif [ "$(uname -s)" = "Darwin" ] && command -v brew &>/dev/null; then echo brew
  fi
}

# pkg_available <pkg> — check whether a package exists in configured repos
pkg_available() {
  local pkg="$1" mgr
  mgr="$(pkg_manager)"
  case "$mgr" in
    pacman)  pacman -Si "$pkg" &>/dev/null ;;
    apt)     apt-cache show "$pkg" &>/dev/null ;;
    dnf|yum) "$mgr" list --available "$pkg" 2>/dev/null | grep -qE "^${pkg}([.-]|$)" ;;
    zypper)  zypper --non-interactive info "$pkg" &>/dev/null ;;
    apk)     apk search -x "$pkg" 2>/dev/null | grep -q . ;;
    xbps)    xbps-query -Rs "$pkg" 2>/dev/null | grep -q . ;;
    brew)    brew info "$pkg" &>/dev/null || brew info --cask "$pkg" &>/dev/null ;;
    *)       return 1 ;;
  esac
}

# pkg_install <pkg...> — install packages via the system package manager
pkg_install() {
  local mgr
  mgr="$(pkg_manager)"
  [ -n "$mgr" ] || return 1
  case "$mgr" in
    pacman)
      run_root pacman -Sy --noconfirm --needed "$@" >/dev/null 2>&1
      ;;
    apt)
      if [ "$APT_REFRESHED" = false ]; then
        run_root apt-get update -qq >/dev/null 2>&1 || true
        APT_REFRESHED=true
      fi
      run_root env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@" >/dev/null
      ;;
    dnf)
      run_root dnf install -y -q "$@" >/dev/null
      ;;
    yum)
      run_root yum install -y -q "$@" >/dev/null
      ;;
    zypper)
      run_root zypper --non-interactive --quiet install "$@" >/dev/null
      ;;
    apk)
      run_root apk add --no-cache "$@" >/dev/null
      ;;
    xbps)
      run_root xbps-install -Sy "$@" >/dev/null
      ;;
    brew)
      local p
      for p in "$@"; do
        if brew info --cask "$p" &>/dev/null; then
          brew install --cask "$p" >/dev/null || return 1
        else
          brew install "$p" >/dev/null || return 1
        fi
      done
      ;;
    *) return 1 ;;
  esac
}

# system_pkg_install <candidate...> — install the first candidate available in system repos
system_pkg_install() {
  local pkg
  for pkg in "$@"; do
    if pkg_available "$pkg"; then
      if pkg_install "$pkg"; then return 0; fi
      return 1
    fi
  done
  return 1
}

# npm_install_global <pkg> — install globally, escalating to sudo when npm's global root is not writable
npm_install_global() {
  local pkg="$1" npm_root
  npm_root="$(npm root -g 2>/dev/null || true)"
  if [ "$(id -u)" -eq 0 ] || { [ -n "$npm_root" ] && [ -w "$npm_root" ]; }; then
    npm install -g "$pkg"
  else
    sudo npm install -g "$pkg"
  fi
}

# ── Args ──
ADAPTERS_DIR="$SCRIPT_DIR/adapters"
list_adapters() {
  echo "Available adapters:"
  for f in "$ADAPTERS_DIR"/*.json; do
    [ -f "$f" ] || continue
    echo "  $(basename "$f" .json)"
  done
  exit 0
}
usage() {
  cat << 'USAGE_EOF'
Usage: install.sh [OPTIONS]

Options:
  --mx             Install mx only (model switcher)
  --codex          Install Codex CLI + harness only (no Claude Code)
  --opencode       Install OpenCode CLI + harness only (no Claude Code)
  --copy           Copy files instead of symlinks (default: symlink to project source)
  --adapter NAME   Configure mind+codedb MCP for a specific AI tool
  --list-adapters  List available adapters
  --help           Show this help message

Without options, installs the complete keep stack:
  Claude Code, mx, mind, rules, skills, hooks, plugins, settings

Adapters:
  Configure mind+codedb MCP for other AI tools:
  claude-code, cursor, windsurf, opencode, codex, openclaw
  (codex and opencode install their CLI + full harness standalone,
   without requiring Claude Code)
USAGE_EOF
  exit 0
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --mx)             MX_ONLY=true; shift ;;
    --codex)          AGENT_ONLY="codex"; shift ;;
    --opencode)       AGENT_ONLY="opencode"; shift ;;
    --copy)           DEPLOY_MODE="copy"; shift ;;
    --adapter)        shift; ADAPTER="${1:-}"; shift ;;
    --list-adapters)  list_adapters ;;
    --help)           usage ;;
    *)                die "Unknown option: $1. Use --help for usage." ;;
  esac
done

if [ "$MX_ONLY" = true ] && [ -n "$AGENT_ONLY" ]; then
  die "Choose one of --mx, --codex, or --opencode."
fi

# ── Early LOCAL_BIN/PATH setup (needed for --adapter mode, which exits before Phase 1) ──
mkdir -p "$LOCAL_BIN"
export PATH="$LOCAL_BIN:$PATH"

# ── Adapter mode: configure mind+codedb MCP for a specific AI tool ──

if [ -n "$ADAPTER" ]; then
  ADAPTER_FILE="$ADAPTERS_DIR/$ADAPTER.json"
  if [ ! -f "$ADAPTER_FILE" ]; then
    die "Adapter not found: $ADAPTER. Run with --list-adapters to see available adapters."
  fi
  # Codex/OpenCode install their CLI + harness standalone — no Claude Code needed
  if [ "$ADAPTER" = "codex" ]; then
    AGENT_ONLY="codex"
  elif [ "$ADAPTER" = "opencode" ]; then
    AGENT_ONLY="opencode"
  fi
  if [ -z "$AGENT_ONLY" ]; then
    MIND_SERVER="$HOME/.mind/mem/server.py"
    MIND_VENV="$HOME/.mind/venv"
    if [ ! -f "$MIND_SERVER" ]; then
      die "Mind server not found at $MIND_SERVER. Run install.sh first."
    fi

  DETECT=$(python3 -c "import json; print(json.load(open('$ADAPTER_FILE')).get('detect',''))")
  CONFIG_PATH=$(python3 -c "import json, os; print(os.path.expandvars(json.load(open('$ADAPTER_FILE')).get('config_path','')))")
  MCP_KEY=$(python3 -c "import json; print(json.load(open('$ADAPTER_FILE')).get('mcp_key','mcpServers'))")
  CONFIG_FORMAT=$(python3 -c "import json; print(json.load(open('$ADAPTER_FILE')).get('config_format','json'))")

  MEM_PYTHON="$MIND_VENV/bin/python3"
  [ ! -x "$MEM_PYTHON" ] && MEM_PYTHON="python3"

  info "Configuring adapter: $ADAPTER"
  mkdir -p "$(dirname "$CONFIG_PATH")"
  CODEDB_BIN="$LOCAL_BIN/codedb"
  python3 - "$CONFIG_PATH" "$MCP_KEY" "$MEM_PYTHON" "$MIND_SERVER" "$CODEDB_BIN" "$ADAPTER" "$CONFIG_FORMAT" << 'PYEOF'
import json, sys, os
config_path, mcp_key, python_bin, server_path, codedb_bin, adapter_name, config_format = sys.argv[1:8]

def write_toml_mcp(config_path, mcp_key, python_bin, server_path, codedb_bin):
    """Append/merge MCP server sections into a TOML config."""
    # Read existing TOML as text, find and update [mcp_servers.*] sections
    existing = ""
    if os.path.isfile(config_path):
        with open(config_path) as f:
            existing = f.read()

    lines = []
    # Keep non-mcp_servers lines
    in_mcp = False
    for line in existing.splitlines():
        if line.strip().startswith("[mcp_servers."):
            in_mcp = True
            continue
        if line.strip().startswith("[") and in_mcp:
            in_mcp = False
        if not in_mcp:
            lines.append(line)

    content = "\n".join(lines).rstrip()

    # Append MCP server sections
    if os.path.isfile(server_path):
        content += f"\n\n[mcp_servers.mind]\n"
        content += f'type = "stdio"\n'
        content += f'command = "{python_bin}"\n'
        content += f'args = ["{server_path}"]\n'
    if os.path.isfile(codedb_bin):
        content += f"\n[mcp_servers.codedb]\n"
        content += f'command = "{codedb_bin}"\n'
        content += f'args = ["mcp"]\n'

    os.makedirs(os.path.dirname(config_path), exist_ok=True)
    with open(config_path, "w") as f:
        f.write(content + "\n")

    registered = []
    if os.path.isfile(server_path): registered.append("mind")
    if os.path.isfile(codedb_bin): registered.append("codedb")
    print(f"  Config written to {config_path} (MCP: {', '.join(registered)}) [TOML]")

def write_json_mcp(config_path, mcp_key, python_bin, server_path, codedb_bin):
    """Merge MCP servers into a JSON config."""
    try:
        with open(config_path) as f:
            data = json.load(f)
    except (FileNotFoundError, json.JSONDecodeError):
        data = {}
    servers = data.setdefault(mcp_key, {})
    if os.path.isfile(server_path):
        servers["mind"] = {
            "type": "stdio",
            "command": python_bin,
            "args": [server_path],
            "env": {}
        }
    if os.path.isfile(codedb_bin):
        servers["codedb"] = {"command": codedb_bin, "args": ["mcp"]}
    os.makedirs(os.path.dirname(config_path), exist_ok=True)
    with open(config_path, "w") as f:
        json.dump(data, f, indent=2)
        f.write("\n")
    registered = [k for k in ("mind", "codedb") if k in servers]
    print(f"  Config written to {config_path} (MCP: {', '.join(registered)}) [JSON]")

if config_format == "toml":
    write_toml_mcp(config_path, mcp_key, python_bin, server_path, codedb_bin)
else:
    write_json_mcp(config_path, mcp_key, python_bin, server_path, codedb_bin)
PYEOF
  ok "$ADAPTER adapter configured"
  info "Restart $ADAPTER to use mind+codedb."
  exit 0
  fi  # end generic adapter block
fi

echo ""
if [ "$MX_ONLY" = true ]; then
  printf "${CYAN}  mx — Standalone Installer${NC}\n"
elif [ -n "$AGENT_ONLY" ]; then
  printf "${CYAN}  keep — %s-only Installer (no Claude Code)${NC}\n" "$AGENT_ONLY"
else
  printf "${CYAN}  keep — Installer${NC}\n"
fi
printf "${CYAN}  Source: %s${NC}\n" "$PROJECT_DIR"
echo ""

# ================================================================
# mx Installation (shared by both modes)
# ================================================================
install_mx() {
  phase "Installing mx"

  MX_PATH="$LOCAL_BIN/mx.sh"
  info "Copying mx.sh..."
  cp "$PROJECT_DIR/scripts/mx.sh" "$MX_PATH"
  chmod a+x "$MX_PATH"

  # claude-auto: headless launcher that waits out 429 usage limits (same bin dir)
  CA_PATH="$LOCAL_BIN/claude-auto"
  if [ -f "$PROJECT_DIR/scripts/claude-auto.sh" ]; then
    info "Copying claude-auto.sh..."
    cp "$PROJECT_DIR/scripts/claude-auto.sh" "$CA_PATH"
    chmod a+x "$CA_PATH"
  else
    warn "claude-auto.sh missing — skipped (mx core unaffected)"
  fi

  # Initialize ~/.mx_config (mx.sh auto-creates on first run)
  if [ ! -f "$HOME/.mx_config" ]; then
    bash "$MX_PATH" status &>/dev/null || true
  fi
  ok "mx + config + claude-auto"
}

# ── Write ~/.mx_env (shared by Claude Code, Codex, etc.) ──
configure_mx_env() {
  ENV_FILE="$HOME/.mx_env"
  info "Writing env..."

  cat > "$ENV_FILE" << 'ENVEOF'
#!/bin/bash
# Source this file: . "$HOME/.mx_env"

export PATH="$HOME/.local/bin:$PATH"
ENVEOF

  [ "$MX_ONLY" = false ] && echo '' >> "$ENV_FILE"

  cat >> "$ENV_FILE" << 'ENVEOF'

[[ -f "$HOME/.mx_config" ]] && { . "$HOME/.mx_config" >/dev/null 2>&1; while IFS='=' read -r _var _rest; do export "$_var"; done < <(grep -E '^[A-Za-z_][A-Za-z0-9_]*(_API_KEY|_MODEL)=' "$HOME/.mx_config"); }

mx() {
  "$HOME/.local/bin/mx.sh" "$@"
  local _mx_rc=$?
  if [ "${1:-}" = "set" ] && [ -f "$HOME/.mx_env" ]; then
    . "$HOME/.mx_env" >/dev/null 2>&1
  fi
  return $_mx_rc
}
ENVEOF

  if [ "$MX_ONLY" = false ] && [ -z "$AGENT_ONLY" ]; then
    echo "alias xx='claude --dangerously-skip-permissions'" >> "$ENV_FILE"
  fi

  ok "$ENV_FILE"

  # Source env from profile
  # Add to .bashrc (interactive shells), .profile (login shells), .zshrc (macOS default)
  # All needed: different shells/OSes source different files on startup
  for RCFILE in "$HOME/.bashrc" "$HOME/.profile" "$HOME/.zshrc"; do
    [ -f "$RCFILE" ] || continue
    if ! grep -qF '.mx_env' "$RCFILE" 2>/dev/null; then
      # Remove stale .claude/env source line if present
      sed -i '/\.claude\/env/d' "$RCFILE" 2>/dev/null || true
      echo '' >> "$RCFILE"
      echo '# mx environment (shared by Claude Code, Codex, etc.)' >> "$RCFILE"
      echo '. "$HOME/.mx_env"' >> "$RCFILE"
    fi
  done
  source "$ENV_FILE" 2>/dev/null || true
  ok "env sourced in shell profiles"
}

# ================================================================
# mx-only mode: install and exit
# ================================================================
if [ "$MX_ONLY" = true ]; then
  install_mx
  configure_mx_env

  # Smoke test
  if [ "${SKIP_SMOKE_TEST:-}" != "1" ]; then
    echo ""
    info "=== Smoke Test ==="
    [ -f "$LOCAL_BIN/mx.sh" ] && ok "mx available" || warn "mx not found"
    [ -f "$HOME/.mx_config" ] && ok "mx config" || warn "mx config missing"
  fi

  echo ""
  printf "${GREEN}╔══════════════════════════════════════════════════════════╗${NC}\n"
  printf "${GREEN}║              mx — Ready!                                ║${NC}\n"
  printf "${GREEN}╠══════════════════════════════════════════════════════════╣${NC}\n"
  printf "${GREEN}║${NC}                                                          ${GREEN}║${NC}\n"
  printf "${GREEN}║${NC}  ${CYAN}mx status${NC}            Show current configuration         ${GREEN}║${NC}\n"
  printf "${GREEN}║${NC}  ${CYAN}mx set <m> <key>${NC}      Configure model + API key        ${GREEN}║${NC}\n"
  printf "${GREEN}║${NC}  ${CYAN}mx help${NC}              Show all commands                 ${GREEN}║${NC}\n"
  printf "${GREEN}║${NC}                                                          ${GREEN}║${NC}\n"
  printf "${GREEN}╚══════════════════════════════════════════════════════════╝${NC}\n"
  echo ""
  info "Run 'source ~/.bashrc' (or ~/.zshrc) or open a new terminal."
  exit 0
fi

# ================================================================
# Full stack install below
# ================================================================

# ================================================================
# Phase 1: System Dependencies
# ================================================================
phase "Phase 1/4: System Dependencies"
info "Platform: $PLATFORM"

install_system_deps() {
  local missing=()
  for cmd in git curl jq; do
    command -v "$cmd" &>/dev/null || missing+=("$cmd")
  done
  # node/npm installed in Phase 2 (version-pinned), not from distro repos
  if [ ${#missing[@]} -eq 0 ]; then
    return
  fi
  info "Installing system deps: ${missing[*]}"
  if [ -z "$(pkg_manager)" ]; then
    warn "No supported package manager detected; install ${missing[*]} manually."
    return
  fi
  pkg_install "${missing[@]}" || {
    local p
    for p in "${missing[@]}"; do
      pkg_install "$p" 2>/dev/null || warn "$p: install failed via $(pkg_manager), skipping"
    done
  }
}
install_system_deps
ok "System dependencies"
ok "$LOCAL_BIN created"

# ── ugrep — required by ~/.bashrc grep/fgrep/egrep aliases (system dependency) ──
install_ugrep() {
  if command -v ugrep &>/dev/null; then
    ok "ugrep (already installed)"
    return
  fi
  info "Installing ugrep..."
  if pkg_install ugrep; then
    ok "ugrep"
  else
    warn "ugrep: install failed via $(pkg_manager), skipping"
  fi
  command -v ugrep &>/dev/null || warn "ugrep not available"
}
install_ugrep

# ================================================================
# Phase 2: Claude Code + mx + NTO
# ================================================================
phase "Phase 2/4: Claude Code + mx + NTO"

# ── Node.js v22 (NodeSource on Ubuntu/Debian; official binary elsewhere, with fallback) ──
install_node22() {
  if command -v node &>/dev/null; then
    if [[ "$(node -v)" == v22.* ]]; then
      ok "Node.js $(node -v) (already installed)"
    else
      warn "Existing Node.js $(node -v) is not v22; keeping it"
    fi
    return 0
  fi
  local os arch
  os="$(uname -s | tr '[:upper:]' '[:lower:]')"   # linux | darwin
  case "$(uname -m)" in
    x86_64)       arch=x64 ;;
    aarch64|arm64) arch=arm64 ;;
    *) die "Unsupported CPU arch for Node binary: $(uname -m)" ;;
  esac
  if [ "$PLATFORM" = "ubuntu" ]; then
    info "Installing Node.js v22 via NodeSource..."
    if curl -fsSL https://deb.nodesource.com/setup_22.x | sudo -E bash -; then
      sudo apt-get install -y -qq nodejs && return 0
    fi
    warn "NodeSource failed; falling back to official binary"
  fi
  info "Installing Node.js v${NODE_VERSION} from official binary..."
  curl -fsSL "https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-${os}-${arch}.tar.gz" \
    | sudo tar -xz -C /usr/local --strip-components=1
}
install_node22
command -v node &>/dev/null || die "Node.js installation failed"
ok "Node.js $(node -v)"

# ── Claude Code ──
install_claude_code_cli() {
  if command -v claude &>/dev/null; then
    ok "Claude Code CLI (already installed)"
    return
  fi
  local claude_pkg="@anthropic-ai/claude-code"
  if [ -z "$CLAUDE_VERSION" ] && system_pkg_install claude-code && command -v claude &>/dev/null; then
    ok "Claude Code CLI (system package)"
    return
  fi
  if [ -z "$CLAUDE_VERSION" ] && command -v curl &>/dev/null \
     && curl -fsSL https://claude.ai/install.sh | bash 2>/dev/null \
     && command -v claude &>/dev/null; then
    ok "Claude Code CLI (official installer)"
    return
  fi
  if [ -n "$CLAUDE_VERSION" ]; then
    claude_pkg="@anthropic-ai/claude-code@${CLAUDE_VERSION}"
    info "Installing Claude Code v${CLAUDE_VERSION}..."
  else
    info "Installing Claude Code (latest)..."
  fi
  npm_install_global "$claude_pkg"
  ok "Claude Code CLI"
}
if [ -z "$AGENT_ONLY" ]; then
  install_claude_code_cli
fi

# ── mx (Model Switch) ──
install_mx
configure_mx_env

# ── NTO (Native Token Optimizer) ──
info "NTO: built-in command rewriter (no external binary)"
ok "NTO"

# ── codedb (Code Intelligence Server) ──
install_codedb() {
  if command -v codedb &>/dev/null; then
    ok "codedb (already installed)"
    return
  fi
  info "Installing codedb..."
  local platform version codedb_bin
  case "$(uname -s)-$(uname -m)" in
    Darwin-arm64|Darwin-aarch64) platform="darwin-arm64" ;;
    Darwin-x86_64|Darwin-amd64)  platform="darwin-x86_64" ;;
    Linux-arm64|Linux-aarch64)   platform="linux-arm64" ;;
    Linux-x86_64|Linux-amd64)    platform="linux-x86_64" ;;
    *) warn "codedb: unsupported platform"; return ;;
  esac

  # Fetch latest version
  version="$(curl -fsSL -A 'keep-installer' \
    "https://api.github.com/repos/justrach/codedb/releases/latest" 2>/dev/null \
    | grep -oE '"tag_name"\s*:\s*"v[^"]*"' \
    | cut -d'"' -f4 | sed 's/^v//')" || true

  if [ -z "$version" ]; then
    warn "codedb: could not fetch version, skipping"
    return
  fi

  codedb_bin="$LOCAL_BIN/codedb"
  local url="https://github.com/justrach/codedb/releases/download/v${version}/codedb-${platform}"
  local tmp="/tmp/codedb.tmp.$$"

  if curl -fsSL -A 'keep-installer' "$url" -o "$tmp" 2>/dev/null; then
    chmod +x "$tmp"
    mv -f "$tmp" "$codedb_bin"
    ok "codedb v${version}"
  else
    warn "codedb: download failed, skipping"
    rm -f "$tmp"
  fi
}
install_codedb

# ── Codex CLI (OpenAI) — only install if explicitly requested --adapter codex ──
install_codex_cli() {
  if command -v codex &>/dev/null; then
    ok "codex CLI (already installed)"
    return
  fi
  if system_pkg_install openai-codex codex && command -v codex &>/dev/null; then
    ok "codex CLI (system package)"
    return
  fi
  info "Installing Codex CLI..."
  if npm_install_global "@openai/codex" 2>/dev/null; then
    ok "codex CLI"
  else
    warn "codex CLI: install failed, skipping"
  fi
}

# ── OpenCode CLI — only install if explicitly requested --adapter opencode ──
install_opencode_cli() {
  export PATH="$HOME/.opencode/bin:$HOME/.local/bin:$PATH"
  if command -v opencode &>/dev/null; then
    ok "opencode CLI (already installed)"
    return
  fi
  if system_pkg_install opencode && command -v opencode &>/dev/null; then
    ok "opencode CLI (system package)"
    return
  fi
  info "Installing OpenCode CLI..."
  # Try curl installer first (official), fallback to npm
  if curl -fsSL https://opencode.ai/install | bash 2>/dev/null; then
    ok "opencode CLI"
  elif npm_install_global opencode-ai 2>/dev/null; then
    ok "opencode CLI"
  else
    warn "opencode CLI: install failed, skipping"
  fi
}

# ── uv (Python tool runner, needed for browser-use) ──
if ! command -v uv &>/dev/null; then
  info "Installing uv..."
  curl -fsSL https://astral.sh/uv/install.sh | sh 2>/dev/null && ok "uv" || warn "uv: install failed"
  export PATH="$HOME/.local/bin:$HOME/.cargo/bin:$PATH"
else
  ok "uv (already installed)"
fi

# ── browser-use (headless browser automation) ──
if command -v browser-use &>/dev/null; then
  ok "browser-use (already installed)"
elif command -v uv &>/dev/null; then
  info "Installing browser-use via uv..."
  uv tool install browser-use 2>/dev/null && ok "browser-use" || warn "browser-use: install failed"
else
  warn "browser-use: uv not available, skipping"
fi

# ================================================================
# Phase 3: Harness Configuration
# ================================================================
phase "Phase 3/4: Stack Configuration"

if [ -z "$AGENT_ONLY" ]; then
mkdir -p "$CLAUDE_DIR"/{rules,skills/sprint,skills/review,hooks}

# ── CLAUDE.md ──
deploy_file "$PROJECT_DIR/CLAUDE.md" "$CLAUDE_DIR/CLAUDE.md"
ok "CLAUDE.md"

# ── Rules ──
deploy_mixed_dir "$PROJECT_DIR/rules" "$CLAUDE_DIR/rules"
ok "Rules ($(ls "$PROJECT_DIR"/rules/*.md 2>/dev/null | wc -l) files)"

# Remove stale rules + broken symlinks from previous versions
for stale in context-compaction.md safety-tiers.md session-resume.md; do
  [ -L "$CLAUDE_DIR/rules/$stale" ] && rm "$CLAUDE_DIR/rules/$stale"
  [ -f "$CLAUDE_DIR/rules/$stale" ] && rm "$CLAUDE_DIR/rules/$stale"
done

# ── Skills — symlink entire skill directories ──
for skill_dir in "$PROJECT_DIR"/skills/*/; do
  skill_dir="${skill_dir%/}"
  skill_name="$(basename "$skill_dir")"
  if [ -f "$skill_dir/SKILL.md" ]; then
    deploy_dir "$skill_dir" "$CLAUDE_DIR/skills/$skill_name"
    ok "Skill: $skill_name"
  fi
done

# ── Hooks ──
# Wildcard deploy — mirrors deploy_codex_harness() pattern.
# Keeps this list in sync with hooks/ automatically; never drifts when a
# new hook is added. Settings.json references are the source of truth for
# which hooks actually fire.
deployed_hooks=0
for hook in "$PROJECT_DIR"/hooks/*.sh; do
  [ -f "$hook" ] || continue
  deploy_file "$hook" "$CLAUDE_DIR/hooks/$(basename "$hook")" --chmod +x
  ok "Hook: $(basename "$hook")"
  deployed_hooks=$((deployed_hooks + 1))
done
ok "Hooks deployed: $deployed_hooks scripts"
fi

# ── Codex CLI Harness ──
deploy_codex_harness() {
  if ! command -v codex &>/dev/null && [ ! -d "$HOME/.codex" ]; then
    info "Codex not detected, skipping harness"
    return
  fi
  info "Deploying Codex harness..."

  local CODEX_DIR="$HOME/.codex"
  mkdir -p "$CODEX_DIR/hooks"

  # 1. Deploy rules to ~/.codex/rules/ (same pattern as OpenCode)
  mkdir -p "$CODEX_DIR/rules"
  if [ -f "$PROJECT_DIR/CLAUDE.md" ]; then
    deploy_file "$PROJECT_DIR/CLAUDE.md" "$CODEX_DIR/CLAUDE.md"
  fi
  for f in "$PROJECT_DIR"/rules/*.md; do
    [ -f "$f" ] && deploy_file "$f" "$CODEX_DIR/rules/$(basename "$f")"
  done

  # Deploy skills to ~/.codex/skills/
  mkdir -p "$CODEX_DIR/skills"
  for skill_dir in "$PROJECT_DIR"/skills/*/; do
    skill_dir="${skill_dir%/}"
    skill_name="$(basename "$skill_dir")"
    if [ -f "$skill_dir/SKILL.md" ]; then
      deploy_dir "$skill_dir" "$CODEX_DIR/skills/$skill_name"
    fi
  done
  ok "Codex rules + skills deployed"

  # 2. AGENTS.md — concatenate from Codex's own deployed files
  cat "$CODEX_DIR/CLAUDE.md" > "$CODEX_DIR/AGENTS.md"
  echo -e "\n---\n" >> "$CODEX_DIR/AGENTS.md"
  for f in "$CODEX_DIR"/rules/*.md; do
    [ -f "$f" ] || continue
    cat "$f" >> "$CODEX_DIR/AGENTS.md"
    echo -e "\n---\n" >> "$CODEX_DIR/AGENTS.md"
  done
  # Append skills (Codex reads only AGENTS.md, so embed skill content)
  for skill_dir in "$CODEX_DIR"/skills/*/; do
    skill_file="$skill_dir/SKILL.md"
    [ -f "$skill_file" ] || continue
    echo -e "\n## Skill: $(basename "${skill_dir%/}")\n" >> "$CODEX_DIR/AGENTS.md"
    cat "$skill_file" >> "$CODEX_DIR/AGENTS.md"
    echo -e "\n---\n" >> "$CODEX_DIR/AGENTS.md"
  done
  ok "AGENTS.md (rules + skills)"

  # 2. hooks/ — deploy keep hook scripts
  for hook in "$PROJECT_DIR"/hooks/*.sh; do
    [ -f "$hook" ] || continue
    deploy_file "$hook" "$CODEX_DIR/hooks/$(basename "$hook")" --chmod +x
  done
  ok "Codex hooks ($(ls "$CODEX_DIR/hooks/"*.sh 2>/dev/null | wc -l) scripts)"

  # 3. config.toml — generate with MCP servers + model
  local MIND="$HOME/.mind"
  local MEM_PYTHON="$MIND/venv/bin/python3"
  [ ! -x "$MEM_PYTHON" ] && MEM_PYTHON="python3"
  cat > "$CODEX_DIR/config.toml" << TOMLEOF
# Generated by keep — $(date +%Y-%m-%d)
model = "gpt-4.1"
model_instructions_file = "$CODEX_DIR/AGENTS.md"
TOMLEOF

  # Append MCP server sections
  if [ -f "$MIND/mem/server.py" ]; then
    cat >> "$CODEX_DIR/config.toml" << TOMLEOF

[mcp_servers.mind]
type = "stdio"
command = "$MEM_PYTHON"
args = ["$MIND/mem/server.py"]
TOMLEOF
  fi
  if [ -f "$LOCAL_BIN/codedb" ]; then
    cat >> "$CODEX_DIR/config.toml" << TOMLEOF

[mcp_servers.codedb]
command = "$LOCAL_BIN/codedb"
args = ["mcp"]
TOMLEOF
  fi
  ok "config.toml (MCP: mind$( [ -f "$LOCAL_BIN/codedb" ] && echo ', codedb'))"

  # 4. hooks.json — generate hook config for Codex
  local CODEX_HOOKS_DIR="$CODEX_DIR/hooks"
  python3 - "$CODEX_DIR/hooks.json" "$CODEX_HOOKS_DIR" << 'PYEOF'
import json, sys
hooks_path, hooks_dir = sys.argv[1], sys.argv[2]
H = hooks_dir
hooks_config = {
    "PreToolUse": [
        {"matcher": "Bash", "hooks": [
            {"type": "command", "command": f"{H}/safety-guard.sh"},
            {"type": "command", "command": f"{H}/nto-rewrite.sh"},
            {"type": "command", "command": f"{H}/audit-log.sh"},
            {"type": "command", "command": f"{H}/todo-check.sh"},
            {"type": "command", "command": f"{H}/no-todo-commit.sh"},
            {"type": "command", "command": f"{H}/pr-gate.sh"},
            {"type": "command", "command": f"{H}/codedb-block-legacy.sh"},
        ]},
        {"matcher": "Edit|Write", "hooks": [
            {"type": "command", "command": f"{H}/protect-files.sh"},
        ]},
        {"matcher": "mcp__mind__smart_outline|mcp__mind__smart_search|mcp__codedb__codedb_outline", "hooks": [
            {"type": "command", "command": f"{H}/tool-cache.sh pre"},
        ]},
    ],
    "PostToolUse": [
        {"matcher": "Bash", "hooks": [
            {"type": "command", "command": f"{H}/post-bash-scan-secrets.sh"},
        ]},
        {"matcher": "Write|Edit", "hooks": [
            {"type": "command", "command": f"{H}/auto-format.sh"},
            {"type": "command", "command": f"{H}/validate-edit.sh"},
        ]},
        {"matcher": "Read", "hooks": [
            {"type": "command", "command": f"{H}/constitutional-check.sh"},
        ]},
        {"matcher": "Bash|Read|Edit|Write|Glob|Grep", "hooks": [
            {"type": "command", "command": f"{H}/mem-record.sh"},
        ]},
        {"matcher": "mcp__mind__smart_outline|mcp__mind__smart_search|mcp__codedb__codedb_outline", "hooks": [
            {"type": "command", "command": f"{H}/tool-cache.sh post"},
        ]},
    ],
    "PreCompact": [
        {"hooks": [
            {"type": "command", "command": f"{H}/pre-compact-instructions.sh"},
            {"type": "command", "command": f"{H}/review-queue-inject.sh"},
        ]},
    ],
    "Stop": [
        {"hooks": [
            {"type": "command", "command": f"{H}/session-checkpoint.sh"},
            {"type": "command", "command": f"{H}/session-stop-guard.sh"},
            {"type": "command", "command": f"{H}/sync-memory-rules.sh"},
            {"type": "command", "command": f"{H}/env-bootstrap.sh"},
            {"type": "command", "command": f"{H}/mem-session.sh"},
        ]},
    ],
}
with open(hooks_path, "w") as f:
    json.dump(hooks_config, f, indent=2)
    f.write("\n")
print(f"  hooks.json generated ({sum(len(g.get('hooks',[])) for ev in hooks_config.values() for g in ev)} hooks)")
PYEOF
  ok "hooks.json"

  ok "Codex harness deployed to $CODEX_DIR"
}

# ── OpenCode CLI Harness ──
deploy_opencode_harness() {
  # opencode installs to ~/.opencode/bin — ensure it's in PATH
  export PATH="$HOME/.opencode/bin:$HOME/.local/bin:$PATH"
  if ! command -v opencode &>/dev/null; then
    info "OpenCode not detected, skipping harness"
    return
  fi
  info "Deploying OpenCode harness..."

  local CODEX_DIR="$HOME/.codex"
  local OPENCODE_DIR="$HOME/.config/opencode"
  mkdir -p "$OPENCODE_DIR"

  # 1. Deploy skills to ~/.config/opencode/skills/
  mkdir -p "$OPENCODE_DIR/skills"
  for skill_dir in "$PROJECT_DIR"/skills/*/; do
    skill_dir="${skill_dir%/}"
    skill_name="$(basename "$skill_dir")"
    if [ -f "$skill_dir/SKILL.md" ]; then
      deploy_dir "$skill_dir" "$OPENCODE_DIR/skills/$skill_name"
      ok "OpenCode skill: $skill_name"
    fi
  done

  # 2. Deploy rules to ~/.config/opencode/rules/ (same pattern as skills)
  mkdir -p "$OPENCODE_DIR/rules"
  if [ -f "$PROJECT_DIR/CLAUDE.md" ]; then
    deploy_file "$PROJECT_DIR/CLAUDE.md" "$OPENCODE_DIR/CLAUDE.md"
  fi
  for f in "$PROJECT_DIR"/rules/*.md; do
    [ -f "$f" ] && deploy_file "$f" "$OPENCODE_DIR/rules/$(basename "$f")"
  done
  ok "OpenCode rules deployed"

  # 3. opencode.json — generate with MCP servers (no model provider selected yet)
  local MIND="$HOME/.mind"
  local MEM_PYTHON="$MIND/venv/bin/python3"
  [ ! -x "$MEM_PYTHON" ] && MEM_PYTHON="python3"

  # Build instruction paths from OpenCode's own config dir (no coupling to other agents)
  local INSTRUCTIONS=""
  if [ -f "$OPENCODE_DIR/CLAUDE.md" ]; then
    INSTRUCTIONS="\"$OPENCODE_DIR/CLAUDE.md\""
  fi
  for f in "$OPENCODE_DIR"/rules/*.md; do
    [ -f "$f" ] && INSTRUCTIONS="${INSTRUCTIONS:+$INSTRUCTIONS, }\"$f\""
  done
  for s in "$OPENCODE_DIR"/skills/*/SKILL.md; do
    [ -f "$s" ] && INSTRUCTIONS="${INSTRUCTIONS:+$INSTRUCTIONS, }\"$s\""
  done

  python3 - "$OPENCODE_DIR/opencode.json" "$MEM_PYTHON" "$MIND/mem/server.py" "$LOCAL_BIN/codedb" "$INSTRUCTIONS" << 'PYEOF'
import json, sys, os

config_path = sys.argv[1]
mind_python = sys.argv[2]
mind_server = sys.argv[3]
codedb_bin = sys.argv[4]
instructions_json = "[" + sys.argv[5] + "]"

# Read existing config to preserve model/provider
try:
    with open(config_path) as f:
        data = json.load(f)
except (FileNotFoundError, json.JSONDecodeError):
    data = {}

data.setdefault("$schema", "https://opencode.ai/config.json")

# MCP servers — OpenCode format: type="local", command=[array], enabled=true
mcp = data.setdefault("mcp", {})
if os.path.isfile(mind_server):
    mcp["mind"] = {
        "type": "local",
        "command": [mind_python, mind_server],
        "enabled": True
    }
if os.path.isfile(codedb_bin):
    mcp["codedb"] = {
        "type": "local",
        "command": [codedb_bin, "mcp"],
        "enabled": True
    }

# Global instructions — explicit file paths (expanded from globs in bash)
data["instructions"] = json.loads(instructions_json)

with open(config_path, "w") as f:
    json.dump(data, f, indent=2)
    f.write("\n")

registered = [k for k in ("mind", "codedb") if k in mcp]
print(f"  Config written to {config_path} (MCP: {', '.join(registered)})")
PYEOF
  ok "opencode.json (MCP servers)"

  # 2. No hooks — OpenCode doesn't have a hooks system
  # 3. No instructions file — OpenCode reads from instructions array in config

  ok "OpenCode harness deployed to $OPENCODE_DIR"
}

# ── Mind MCP server (self-contained at ~/.mind) ──
MIND_DIR="$HOME/.mind"
info "Deploying mind MCP server..."
mkdir -p "$MIND_DIR"/mem/{storage,search,tools,codeparse,dream}
cp "$PROJECT_DIR/mem/server.py" "$PROJECT_DIR/mem/__init__.py" "$MIND_DIR/mem/"
for subdir in storage search tools codeparse dream; do
  for f in "$PROJECT_DIR/mem/$subdir/"*.py; do
    [ -f "$f" ] && cp "$f" "$MIND_DIR/mem/$subdir/"
  done
done

# Python venv for mind — mcp requires Python >=3.10; macOS default python3 is often 3.9
if ! [ -d "$MIND_DIR/venv" ] || ! "$MIND_DIR/venv/bin/python3" -c "from mcp.server.fastmcp import FastMCP" 2>/dev/null; then
  info "Setting up mind venv..."
  rm -rf "$MIND_DIR/venv"
  MIND_PY=""
  for cand in python3.14 python3.13 python3.12 python3.11 python3.10 python3; do
    if command -v "$cand" &>/dev/null && "$cand" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 10) else 1)' 2>/dev/null; then
      MIND_PY="$cand"
      break
    fi
  done
  if [ -n "$MIND_PY" ]; then
    "$MIND_PY" -m venv "$MIND_DIR/venv" 2>/dev/null || true
  elif command -v uv &>/dev/null; then
    info "No system Python >=3.10, using uv-managed Python..."
    uv venv --python 3.12 --seed "$MIND_DIR/venv" 2>/dev/null || true
  else
    warn "mind venv: no Python >=3.10 found (mcp requires it); install one or rerun after uv is on PATH"
  fi
  if [ -x "$MIND_DIR/venv/bin/pip" ]; then
    "$MIND_DIR/venv/bin/pip" install --quiet "mcp>=1.0.0,<2" \
      || warn "mind venv: pip install mcp failed — rerun with visible output: $MIND_DIR/venv/bin/pip install 'mcp>=1.0.0,<2'"
  fi
  "$MIND_DIR/venv/bin/python3" -c "from mcp.server.fastmcp import FastMCP" 2>/dev/null \
    && ok "mind MCP server ($MIND_DIR)" \
    || warn "mind MCP server: venv unusable (mcp not importable)"
else
  ok "mind MCP server ($MIND_DIR)"
fi

# ── Agent-only modes (--codex / --opencode): selected agent only, no Claude Code ──
if [ -n "$AGENT_ONLY" ]; then
  phase "Installing $AGENT_ONLY harness"
  case "$AGENT_ONLY" in
    codex)
      install_codex_cli
      deploy_codex_harness
      ;;
    opencode)
      install_opencode_cli
      deploy_opencode_harness
      ;;
  esac

  # Utility scripts on PATH — skills call them bare (e.g. `sprint-plan init`)
  for script in kv-store.sh recursion-guard.sh token-chunk.sh hash-snapshot.sh nonce-wrap.sh sprint-checkpoint.sh sprint-plan.sh classify-observation.sh; do
    if [ -f "$PROJECT_DIR/scripts/$script" ]; then
      deploy_file "$PROJECT_DIR/scripts/$script" "$LOCAL_BIN/${script%.sh}" --chmod +x
      ok "script: $script (→ $LOCAL_BIN/${script%.sh})"
    fi
  done

  if [ "${SKIP_SMOKE_TEST:-}" != "1" ]; then
    echo ""
    info "=== Smoke Test ==="
    [ -f "$LOCAL_BIN/mx.sh" ] && ok "mx available" || warn "mx not found"
    [ -f "$LOCAL_BIN/codedb" ] && ok "codedb available" || warn "codedb not found"
    if [ "$AGENT_ONLY" = "codex" ]; then
      command -v codex &>/dev/null && ok "codex CLI" || warn "codex CLI not found"
      [ -f "$HOME/.codex/config.toml" ] && ok "codex config.toml" || warn "codex config.toml not found"
      [ -f "$HOME/.codex/AGENTS.md" ] && ok "codex AGENTS.md" || warn "codex AGENTS.md not found"
      [ -f "$HOME/.codex/hooks.json" ] && ok "codex hooks.json" || warn "codex hooks.json not found"
    else
      command -v opencode &>/dev/null && ok "opencode CLI" || warn "opencode CLI not found"
      [ -f "$HOME/.config/opencode/opencode.json" ] && ok "opencode config" || warn "opencode config not found"
    fi
  fi

  echo ""
  printf "${GREEN}  keep — %s ready!${NC}\n" "$AGENT_ONLY"
  info "Run 'source ~/.bashrc' or open a new terminal."
  info "Configure API provider before first use:"
  info "  mx set <provider> <api-key>"
  info "  mx $AGENT_ONLY <model>    # e.g. mx $AGENT_ONLY glm"
  exit 0
fi

# ================================================================
# Phase 4: Settings + Smoke Test
# ================================================================
phase "Phase 4/4: Settings + Smoke Test"

# ── Statusline (deploy to shared canonical location) ──
SHARED_SCRIPTS="$HOME/.local/share/keep/scripts"
if [ -f "$PROJECT_DIR/scripts/statusline.py" ] && [ -f "$PROJECT_DIR/scripts/pricing.json" ]; then
  mkdir -p "$SHARED_SCRIPTS"
  deploy_file "$PROJECT_DIR/scripts/statusline.py" "$SHARED_SCRIPTS/statusline.py" --chmod +x
  deploy_file "$PROJECT_DIR/scripts/pricing.json" "$SHARED_SCRIPTS/pricing.json"
  ok "statusline (shared at $SHARED_SCRIPTS)"
  # Claude Code: symlink from ~/.claude/scripts/ to shared canonical location
  mkdir -p "$CLAUDE_DIR/scripts"
  ln -sf "$SHARED_SCRIPTS/statusline.py" "$CLAUDE_DIR/scripts/statusline.py"
  ln -sf "$SHARED_SCRIPTS/pricing.json" "$CLAUDE_DIR/scripts/pricing.json"
  ok "statusline symlinks (~/.claude/scripts/ → shared)"
else
  warn "statusline: source files not found in $PROJECT_DIR/scripts/"
fi

# ── Dashboard (show.py) ──
if [ -f "$PROJECT_DIR/scripts/show.py" ]; then
  deploy_file "$PROJECT_DIR/scripts/show.py" "$CLAUDE_DIR/scripts/show.py" --chmod +x
  ok "dashboard (show.py)"
fi

# ── Code Intelligence Scripts ──
for script in callgraph.py artifacts.py; do
  if [ -f "$PROJECT_DIR/scripts/$script" ]; then
    deploy_file "$PROJECT_DIR/scripts/$script" "$CLAUDE_DIR/scripts/$script" --chmod +x
    ok "script: $script"
  fi
done

# ── Utility Scripts (KV store, recursion guard, token chunker, etc.) ──
mkdir -p "$CLAUDE_DIR/scripts"
for script in kv-store.sh recursion-guard.sh token-chunk.sh hash-snapshot.sh nonce-wrap.sh sprint-checkpoint.sh sprint-plan.sh classify-observation.sh; do
  if [ -f "$PROJECT_DIR/scripts/$script" ]; then
    deploy_file "$PROJECT_DIR/scripts/$script" "$CLAUDE_DIR/scripts/$script" --chmod +x
    # Expose on $PATH without .sh suffix so skills can call bare (e.g. `sprint-plan init`)
    ln -sfn "$CLAUDE_DIR/scripts/$script" "$LOCAL_BIN/${script%.sh}"
    ok "script: $script (→ $LOCAL_BIN/${script%.sh})"
  fi
done

# ── settings.json (merge, never overwrite) ──
SETTINGS="$CLAUDE_DIR/settings.json"
info "Configuring settings.json..."
python3 - "$SETTINGS" << 'PYEOF'
import json, re, sys

settings_path = sys.argv[1]
# Literal $HOME (expanded by the shell at hook-execution time), NOT the
# absolute path of the installing machine — settings.json syncs across
# machines and an absolute path breaks everywhere except where it was
# generated.
H = "$HOME/.claude/hooks"

def get_defaults():
    return {
        "env": {
            # No CLAUDE_CODE_AUTO_COMPACT_WINDOW: CC uses the model-native
            # window (1M for deepseek-v4.1-flash). Pinning it to 320k capped
            # 1M-window models at 320k and made the statusline show /320k.
            "DISABLE_TELEMETRY": "1",
            "DISABLE_INSTALLATION_CHECKS": "1"
        },
        "permissions": {
            "deny": [
                "Read(.env)", "Read(.env.*)", "Read(.ssh/id_rsa)",
                "Read(.ssh/id_ed25519)", "Read(.ssh/*.pem)", "Read(.gnupg/*)",
                "Read(*/auth.json)", "Read(*/credentials.json)", "Read(*/secrets/*)",
                "Read(*/.pem)", "Read(*/.key)", "Edit(.env)", "Edit(.env.*)",
                "Edit(.ssh/*)", "Edit(.gnupg/*)", "Edit(*/credentials.json)",
                "Edit(*/secrets/*)"
            ]
        },
        "hooks": {
            "PreToolUse": [
                {"matcher": "Bash", "hooks": [
                    {"type": "command", "command": f"{H}/safety-guard.sh"},
                    {"type": "command", "command": f"{H}/nto-rewrite.sh"},
                    {"type": "command", "command": f"{H}/audit-log.sh"},
                    {"type": "command", "command": f"{H}/todo-check.sh"},
                    {"type": "command", "command": f"{H}/no-todo-commit.sh"},
                    {"type": "command", "command": f"{H}/pr-gate.sh"},
                    {"type": "command", "command": f"{H}/codedb-block-legacy.sh"},
                    {"type": "command", "command": f"{H}/handoff-enforce.sh"},
                ]},
                {"matcher": "Edit|Write", "hooks": [
                    {"type": "command", "command": f"{H}/protect-files.sh"},
                ]},
                {"matcher": "mcp__mind__smart_outline|mcp__mind__smart_search|mcp__codedb__codedb_outline", "hooks": [
                    {"type": "command", "command": f"{H}/tool-cache.sh pre"},
                ]},
                {"matcher": "EnterPlanMode", "hooks": [
                    {"type": "command", "command": f"{H}/plan-mode-guard.sh"},
                ]},
            ],
            "PostToolUse": [
                {"matcher": "Bash", "hooks": [
                    {"type": "command", "command": f"{H}/post-bash-scan-secrets.sh"},
                ]},
                {"matcher": "Write|Edit", "hooks": [
                    {"type": "command", "command": f"{H}/auto-format.sh"},
                    {"type": "command", "command": f"{H}/validate-edit.sh"},
                ]},
                {"matcher": "Read", "hooks": [
                    {"type": "command", "command": f"{H}/constitutional-check.sh"},
                ]},
                {"matcher": "Bash|Read|Edit|Write|Glob|Grep", "hooks": [
                    {"type": "command", "command": f"{H}/mem-record.sh"},
                ]},
                {"matcher": "mcp__mind__smart_outline|mcp__mind__smart_search|mcp__codedb__codedb_outline", "hooks": [
                    {"type": "command", "command": f"{H}/tool-cache.sh post"},
                ]},
                {"hooks": [
                    {"type": "command", "command": f"{H}/scope-guard.sh"},
                ]},
            ],
            "PreCompact": [
                {"hooks": [
                    {"type": "command", "command": f"{H}/pre-compact-instructions.sh"},
                    {"type": "command", "command": f"{H}/review-queue-inject.sh"},
                    {"type": "command", "command": f"{H}/handoff-gate.sh"},
                ]},
            ],
            "UserPromptSubmit": [
                {"hooks": [
                    {"type": "command", "command": f"{H}/handoff-early-warning.sh"},
                ]},
            ],
            "PostCompact": [
                {"hooks": [
                    {"type": "command", "command": f"{H}/post-compact-bridge.sh"},
                ]},
            ],
            "Stop": [
                {"hooks": [
                    {"type": "command", "command": f"{H}/session-checkpoint.sh"},
                    {"type": "command", "command": f"{H}/session-stop-guard.sh"},
                    {"type": "command", "command": f"{H}/sync-memory-rules.sh"},
                    {"type": "command", "command": f"{H}/env-bootstrap.sh"},
                    {"type": "command", "command": f"{H}/mem-session.sh"},
                    {"type": "command", "command": f"{H}/metrics-log.sh"},
                ]},
            ],
            "SessionStart": [
                {"hooks": [
                    {"type": "command", "command": f"{H}/codedb-warmup.sh"},
                ]},
            ],
        },
        "skipWebFetchPreflight": True,
        "autoMemoryEnabled": False,
        "autoUpdaterStatus": "disabled",
        "showClearContextOnPlanAccept": True,
        "effortLevel": "high",
        "enabledPlugins": {},
        "extraKnownMarketplaces": {},
    }

def merge_hooks(existing, defaults):
    """Merge hook events by event name + matcher, dedup by command."""
    result = dict(existing) if existing else {}
    for event, new_groups in defaults.items():
        if event not in result:
            result[event] = new_groups
            continue
        groups = list(result[event])
        for ng in new_groups:
            matcher = ng.get("matcher")
            merged = False
            for i, eg in enumerate(groups):
                if eg.get("matcher") == matcher:
                    cmds = {h.get("command") for h in eg.get("hooks", [])}
                    new_hooks = list(eg.get("hooks", []))
                    for hook in ng.get("hooks", []):
                        if hook.get("command") not in cmds:
                            new_hooks.append(hook)
                            cmds.add(hook.get("command"))
                    # collapse within-group duplicates — normalization can
                    # turn previously-distinct absolute paths into
                    # identical commands
                    seen = set()
                    new_hooks = [h for h in new_hooks
                                 if h.get("command") not in seen
                                 and not seen.add(h.get("command"))]
                    # assign unconditionally: dedup removals can cancel
                    # default-hook appends, making lengths equal while the
                    # content still changed
                    groups[i] = dict(eg)
                    groups[i]["hooks"] = new_hooks
                    merged = True
                    break
            if not merged:
                groups.append(ng)
        result[event] = groups
    return result

# Keys that are always overwritten with defaults (not merged)
FORCE_OVERWRITE = set()

def deep_merge(existing, defaults):
    """Add defaults into existing. Never overwrites except FORCE_OVERWRITE
    keys — with one carve-out: env keys present in defaults are MANAGED by
    the installer (defaults win), so a value change like DISABLE_TELEMETRY
    0 -> 1 actually reaches machines that already carry the older value.
    Machine-local env keys (API tokens, model config) are untouched."""
    result = dict(existing) if existing else {}
    for key, dval in defaults.items():
        if key in FORCE_OVERWRITE:
            result[key] = dval
        elif key not in result:
            result[key] = dval
        elif isinstance(result[key], dict) and isinstance(dval, dict):
            if key == "hooks":
                result[key] = merge_hooks(result[key], dval)
            elif key == "env":
                merged_env = dict(result[key])
                merged_env.update(dval)   # managed keys: defaults win
                result[key] = merged_env
            else:
                result[key] = deep_merge(result[key], dval)
        elif isinstance(result[key], list) and isinstance(dval, list):
            for item in dval:
                if item not in result[key]:
                    result[key].append(item)
        # scalars: keep existing
    return result

# Load existing or start fresh
try:
    with open(settings_path) as f:
        existing = json.load(f)
except (FileNotFoundError, json.JSONDecodeError):
    existing = {}

# Normalize any absolute */.claude/hooks/ path (written by an older install
# on this or another machine, or by manual repair) to the portable $HOME
# form BEFORE merging — merge_hooks dedups by command string, and
# "/home/x/...", "/Users/x/...", "$HOME/..." of the same script are three
# distinct strings that would otherwise all be kept.
def normalize_hooks(s):
    hooks = s.get("hooks")
    if not isinstance(hooks, dict):
        return
    for groups in hooks.values():
        if not isinstance(groups, list):
            continue
        for g in groups:
            if not isinstance(g, dict):
                continue
            for h in g.get("hooks", []):
                if not isinstance(h, dict):
                    continue
                cmd = h.get("command")
                # guard: a null command (hand-edited file) must not crash
                # the installer; a missing one must not gain an empty key
                if isinstance(cmd, str):
                    h["command"] = re.sub(
                        r"[\"']?[^\s'\"]*/\.claude/hooks/([^\s'\"]*)[\"']?",
                        r"$HOME/.claude/hooks/\1",
                        cmd,
                    )

normalize_hooks(existing)

merged = deep_merge(existing, get_defaults())

# Managed env keys from older installs. deep_merge never deletes, so without
# this a stale 320k auto-compact cap would keep shrinking 1M-window models.
for _retired in ("CLAUDE_CODE_AUTO_COMPACT_WINDOW",):
    if isinstance(merged.get("env"), dict):
        merged["env"].pop(_retired, None)

with open(settings_path, "w") as f:
    json.dump(merged, f, indent=2)
    f.write("\n")

action = "merged" if existing else "created"
print(f"  settings.json {action} ({len(merged)} top-level keys)")
PYEOF
ok "settings.json"

# ── Register MCP servers ──
CLAUDE_JSON="$HOME/.claude.json"
if command -v python3 &>/dev/null; then
  MEM_PYTHON="$MIND_DIR/venv/bin/python3"
  [ ! -x "$MEM_PYTHON" ] && MEM_PYTHON="python3"
  python3 - "$CLAUDE_JSON" "$LOCAL_BIN/codedb" "$MIND_DIR/mem/server.py" "$MEM_PYTHON" << 'PYEOF'
import json, sys, os
config_path, codedb_bin, mem_server, mem_python = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
try:
    with open(config_path) as f:
        data = json.load(f)
except (FileNotFoundError, json.JSONDecodeError):
    data = {}
servers = data.setdefault("mcpServers", {})
if os.path.isfile(codedb_bin):
    servers["codedb"] = {"command": codedb_bin, "args": ["mcp"]}
if os.path.isfile(mem_server):
    servers["mind"] = {
        "type": "stdio",
        "command": mem_python,
        "args": [mem_server],
        "env": {}
    }
data.setdefault("installMethod", "native")
with open(config_path, "w") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
PYEOF
  ok "codedb MCP registered"
fi

# ── Smoke test ──
if [ "${SKIP_SMOKE_TEST:-}" != "1" ]; then
  echo ""
  info "=== Smoke Test ==="
  command -v claude &>/dev/null && ok "claude available" || warn "claude not found"
  [ -e "$CLAUDE_DIR/hooks/nto-rewrite.sh" ] && ok "nto hook" || warn "nto hook not found"
  [ -f "$LOCAL_BIN/mx.sh" ] && ok "mx available" || warn "mx not found"
  [ -f "$LOCAL_BIN/codedb" ] && ok "codedb available" || warn "codedb not found"
  command -v browser-use &>/dev/null && ok "browser-use available" || warn "browser-use not found"
  [ -f "$HOME/.local/share/keep/scripts/statusline.py" ] && ok "statusline (shared)" || warn "statusline shared not found"
  [ -L "$CLAUDE_DIR/scripts/statusline.py" ] && ok "statusline symlink" || warn "statusline symlink not found"
  python3 -c "import json; d=json.load(open('$HOME/.claude.json')); assert 'mind' in d.get('mcpServers',{})" 2>/dev/null && ok "mind MCP" || warn "mind MCP not registered"
  python3 -c "import json; d=json.load(open('$HOME/.claude.json')); assert 'codedb' in d.get('mcpServers',{})" 2>/dev/null && ok "codedb MCP" || warn "codedb MCP not registered"
  [ -f "$CLAUDE_DIR/scripts/show.py" ] && ok "dashboard (show.py)" || warn "dashboard not found"
  command -v codex &>/dev/null && ok "codex CLI" || warn "codex CLI not found"
  [ -f "$HOME/.codex/config.toml" ] && ok "codex config.toml" || warn "codex config.toml not found"
  [ -f "$HOME/.codex/AGENTS.md" ] && ok "codex AGENTS.md" || warn "codex AGENTS.md not found"
  [ -f "$HOME/.codex/hooks.json" ] && ok "codex hooks.json" || warn "codex hooks.json not found"
  command -v opencode &>/dev/null && ok "opencode CLI" || warn "opencode CLI not found"
  [ -f "$HOME/.config/opencode/opencode.json" ] && ok "opencode config" || warn "opencode config not found"

  # Symlink verification
  if [ "$DEPLOY_MODE" = "symlink" ]; then
    echo ""
    info "=== Symlink Verification ==="
    [ -L "$CLAUDE_DIR/CLAUDE.md" ] && ok "CLAUDE.md → symlink" || warn "CLAUDE.md not symlink"
    [ -L "$CLAUDE_DIR/rules/core.md" ] && ok "rules → symlinks" || warn "rules not symlinks"
    [ -L "$CLAUDE_DIR/hooks/safety-guard.sh" ] && ok "hooks → symlinks" || warn "hooks not symlinks"
    [ ! -L "$CLAUDE_DIR/settings.json" ] && ok "settings.json is real file" || warn "settings.json is symlink!"
  fi

  # Hook deploy drift check — every settings.json hook reference must
  # resolve to a deployed file. Source→deploy direction is guaranteed by
  # the wildcard deploy loop above under set -e, so we only check the
  # reverse. Uses argv-passing (not bash interpolation into Python string
  # literals) so paths with quotes/backslashes don't break parsing.
  echo ""
  info "=== Hook Drift Check ==="
  if [ ! -f "$SETTINGS" ]; then
    warn "settings.json missing — skipping hook ref check"
  elif dangling_refs=$(python3 - "$SETTINGS" "$CLAUDE_DIR/hooks" 2>&1 << 'PYEOF'
import json, os, sys
settings_path, H = sys.argv[1], sys.argv[2]
settings = json.load(open(settings_path))
dangling = []
for event, groups in settings.get('hooks', {}).items():
    for group in groups:
        for h in group.get('hooks', []):
            cmd = h.get('command', '')
            # first token is the script path (strip args like "tool-cache.sh pre")
            script = cmd.split()[0] if cmd else ''
            # expand $HOME-form refs so they're checked like absolute ones
            script = os.path.expandvars(script)
            if script.startswith(H + '/') and not os.path.exists(script):
                dangling.append(os.path.basename(script))
print('\n'.join(dangling))
PYEOF
); then
    if [ -z "$dangling_refs" ]; then
      ok "All settings.json hook references resolve"
    else
      warn "Dangling hook refs in settings.json:"
      echo "$dangling_refs" | sed 's/^/    /'
    fi
  else
    warn "Could not verify hook refs (python3 failed):"
    echo "$dangling_refs" | sed 's/^/    /'
  fi

  echo ""
  info "Deployed configuration:"
  for f in CLAUDE.md NTO.md rules/*.md skills/*/SKILL.md hooks/*.sh; do
    [ -f "$CLAUDE_DIR/$f" ] && echo "  ✓ $f"
  done
fi

# ── Bootstrap environment snapshot ──
bash "$CLAUDE_DIR/hooks/env-bootstrap.sh" 2>/dev/null || true
ok "Environment snapshot"

# ── Adapter auto-detection (deploy harness only if CLI already installed) ──
phase "Phase 5: Adapter Auto-Detection"
# Ensure opencode binary is findable (installs to ~/.opencode/bin)
export PATH="$HOME/.opencode/bin:$PATH"

# Always deploy Claude Code harness (core install)
# Codex/OpenCode: only deploy if their CLI is already present on this machine
if command -v codex &>/dev/null || [ -d "$HOME/.codex" ]; then
  info "Detected: codex — deploying full harness..."
  deploy_codex_harness && ok "codex adapter" || warn "codex adapter failed"
fi
if command -v opencode &>/dev/null; then
  info "Detected: opencode — deploying harness..."
  deploy_opencode_harness && ok "opencode adapter" || warn "opencode adapter failed"
fi

if [ -d "$ADAPTERS_DIR" ]; then
  MIND_SERVER="$HOME/.mind/mem/server.py"
  MEM_PYTHON="$HOME/.mind/venv/bin/python3"
  [ ! -x "$MEM_PYTHON" ] && MEM_PYTHON="python3"
  for adapter_file in "$ADAPTERS_DIR"/*.json; do
    [ -f "$adapter_file" ] || continue
    adapter_name="$(basename "$adapter_file" .json)"
    [ "$adapter_name" = "claude-code" ] && continue  # Already configured
    [ "$adapter_name" = "codex" ] && continue        # Handled above
    [ "$adapter_name" = "opencode" ] && continue      # Handled above
    # detect_cmd is trusted: adapter JSON files ship with the repo
    detect_cmd=$(python3 -c "import json; print(json.load(open('$adapter_file')).get('detect','false'))" 2>/dev/null || echo "false")
    if sh -c "$detect_cmd" &>/dev/null; then
      info "Detected: $adapter_name — configuring..."
      "$0" --adapter "$adapter_name" && ok "$adapter_name adapter" || warn "$adapter_name adapter failed"
    fi
  done
fi

# ── First-run hint ──
if [ ! -f "$HOME/.mind/onboarded" ]; then
  echo ""
  info "First time? Run /onboard to set up personal preferences."
fi

# ── Done ──
echo ""
printf "${GREEN}╔══════════════════════════════════════════════════════════╗${NC}\n"
printf "${GREEN}║              keep — Ready!                          ║${NC}\n"
printf "${GREEN}╠══════════════════════════════════════════════════════════╣${NC}\n"
printf "${GREEN}║${NC}                                                          ${GREEN}║${NC}\n"
printf "${GREEN}║${NC}  ${CYAN}claude${NC}             Main orchestrator                 ${GREEN}║${NC}\n"
printf "${GREEN}║${NC}  ${CYAN}mx${NC}                 Model switcher (mx set)           ${GREEN}║${NC}\n"
printf "${GREEN}║${NC}  ${CYAN}codex${NC}              Codex CLI (OpenAI)                ${GREEN}║${NC}\n"
printf "${GREEN}║${NC}  ${CYAN}opencode${NC}           OpenCode CLI                      ${GREEN}║${NC}\n"
printf "${GREEN}║${NC}  ${CYAN}codedb${NC}             Code intelligence (MCP)           ${GREEN}║${NC}\n"
printf "${GREEN}║${NC}  ${CYAN}browser-use${NC}        Headless browser automation       ${GREEN}║${NC}\n"
printf "${GREEN}║${NC}  ${CYAN}nto${NC}                Native token optimizer             ${GREEN}║${NC}\n"
printf "${GREEN}║${NC}  ${CYAN}statusline${NC}         Token/cost/context status bar     ${GREEN}║${NC}\n"
printf "${GREEN}║${NC}                                                          ${GREEN}║${NC}\n"
printf "${GREEN}║${NC}  ${YELLOW}Skills:${NC}                                                ${GREEN}║${NC}\n"
printf "${GREEN}║${NC}    /sprint       Think→Plan→Build→Review→Test→Ship       ${GREEN}║${NC}\n"
printf "${GREEN}║${NC}    /review       Cross-validated code review             ${GREEN}║${NC}\n"
printf "${GREEN}║${NC}    /statusline   Token/cost/context status bar           ${GREEN}║${NC}\n"
printf "${GREEN}║${NC}    /browser-use  Headless browser automation             ${GREEN}║${NC}\n"
printf "${GREEN}║${NC}                                                          ${GREEN}║${NC}\n"
printf "${GREEN}║${NC}  ${YELLOW}Safety:${NC}                                                ${GREEN}║${NC}\n"
printf "${GREEN}║${NC}    safety-guard.sh  Blocks destructive commands           ${GREEN}║${NC}\n"
printf "${GREEN}║${NC}    nto-rewrite.sh   Token-optimized command rewriter      ${GREEN}║${NC}\n"
printf "${GREEN}║${NC}                                                          ${GREEN}║${NC}\n"
printf "${GREEN}╚══════════════════════════════════════════════════════════╝${NC}\n"
echo ""
info "Run 'source ~/.bashrc' or open a new terminal."
info "Configure API provider before first use:"
info "  mx set <model> <api-key>    # e.g. mx set glm-5 xxx"
info "  Anthropic:  export ANTHROPIC_API_KEY=xxx && claude"
