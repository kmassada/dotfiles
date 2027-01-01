#!/usr/bin/env bash

# ==============================================================================
# setup-gws.sh - Google Workspace CLI (gws), Remote MCP & Zero-Disk Vault Engine
# ==============================================================================
# Bootstraps, audits, and manages Google Workspace credentials & MCP servers:
#   1. Resolves credentials via cred CLI (or pass fallback) with zero-disk files
#   2. Audits gws CLI, gcloud CLI, GCP project, vault state, and all 9 MCP servers
#   3. Inspects/creates dedicated GCP project ($USER-gws by default)
#   4. Enables Google Workspace REST & Remote MCP APIs
#   5. Syncs Desktop OAuth client for gws CLI (ai-agents/gws/client_*)
#   6. Syncs Web OAuth client for Workspace MCP (ai-agents/gws/mcp_client_*)
#      and atomically hydrates all 9 remote MCP servers into
#      ~/.gemini/config/mcp_config.json (mode 0600)
#
# Usage:
#   ./setup-gws.sh                                # Audit gws & Workspace MCP
#   ./setup-gws.sh --apply                        # Full setup (gws + 9 MCP servers)
#   ./setup-gws.sh --mcp                          # Configure/hydrate 9 MCP servers only
#   ./setup-gws.sh --mcp-client-json <file.json>  # Ingest Web OAuth JSON & hydrate MCP
#   ./setup-gws.sh --project <id>                 # Use a specific GCP project ID
# ==============================================================================

set -eo pipefail

BOLD=$'\033[1m'
GREEN=$'\033[32m'
YELLOW=$'\033[33m'
BLUE=$'\033[34m'
CYAN=$'\033[36m'
RED=$'\033[31m'
RESET=$'\033[0m'

log_info()    { echo -e "${BLUE}ℹ️  ${BOLD}$*${RESET}"; }
log_success() { echo -e "${GREEN}✅ ${BOLD}$*${RESET}"; }
log_warn()    { echo -e "${YELLOW}⚠️  ${BOLD}$*${RESET}"; }
log_error()   { echo -e "${RED}❌ ${BOLD}$*${RESET}" >&2; }

DEFAULT_PROJECT="${USER:-kmassada}-gws"
PROJECT_ID="$DEFAULT_PROJECT"
MCP_CONFIG="$HOME/.gemini/config/mcp_config.json"
AGY_MCP_LINK="$HOME/.gemini/antigravity-cli/mcp_config.json"
ANTIGRAVITY_CALLBACK_URI="https://antigravity.google/oauth-callback"
QUICK_SETUP_URL="https://console.cloud.google.com/auth/overview/personal?apis=ws,wsmcp,tasksmcp&clientType=web&isAgent=true"

APPLY=false
MCP_ONLY=false
CLI_CLIENT_ID=""
CLI_CLIENT_SECRET=""
MCP_CLIENT_JSON=""
KEEP_CLIENT_JSON=false

REQUIRED_APIS=(
    "drive.googleapis.com"
    "sheets.googleapis.com"
    "docs.googleapis.com"
    "slides.googleapis.com"
    "gmail.googleapis.com"
    "calendar-json.googleapis.com"
    "tasks.googleapis.com"
    "keep.googleapis.com"
    "people.googleapis.com"
    "forms.googleapis.com"
    "script.googleapis.com"
)

REQUIRED_MCP_APIS=(
    "gmailmcp.googleapis.com"
    "drivemcp.googleapis.com"
    "docsmcp.googleapis.com"
    "sheetsmcp.googleapis.com"
    "slidesmcp.googleapis.com"
    "calendarmcp.googleapis.com"
    "chatmcp.googleapis.com"
    "tasksmcp.googleapis.com"
    "people.googleapis.com"
)

WORKSPACE_MCP_NAMES=(
    "gmail"
    "drive"
    "docs"
    "sheets"
    "slides"
    "calendar"
    "chat"
    "tasks"
    "people"
)

usage() {
    cat << USAGE
${BOLD}Usage:${RESET} $0 [OPTIONS]

${BOLD}Options:${RESET}
  --apply                     Provision GCP project, APIs, gws CLI, and all 9 MCP servers
  --mcp                       Configure/hydrate all 9 Google Workspace MCP servers only
  --mcp-client-json <path>    Ingest downloaded Web OAuth client_secret*.json into vault & MCP
  --keep-json                 Do not delete the source JSON after --mcp-client-json ingestion
  --project <id>              Specify GCP project ID (default: ${DEFAULT_PROJECT})
  --client-id <id>            Provide gws CLI Desktop OAuth Client ID directly
  --client-secret <secret>    Provide gws CLI Desktop OAuth Client Secret directly
  -h, --help                  Show this help message

${BOLD}Examples:${RESET}
  $0                                                   # Audit gws CLI, vault, and MCP status
  $0 --apply                                           # Full interactive setup / refresh
  $0 --mcp                                             # Hydrate all 9 MCP servers from vault
  $0 --mcp-client-json ~/Downloads/client_secret.json  # Import Web OAuth JSON & configure MCP
USAGE
    exit 0
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --apply)           APPLY=true; shift ;;
        --mcp)             MCP_ONLY=true; APPLY=true; shift ;;
        --mcp-client-json) MCP_CLIENT_JSON="$2"; MCP_ONLY=true; APPLY=true; shift 2 ;;
        --keep-json)       KEEP_CLIENT_JSON=true; shift ;;
        --project)         PROJECT_ID="$2"; shift 2 ;;
        --client-id)       CLI_CLIENT_ID="$2"; APPLY=true; shift 2 ;;
        --client-secret)   CLI_CLIENT_SECRET="$2"; APPLY=true; shift 2 ;;
        -h|--help)         usage ;;
        *)                 log_error "Unknown option: $1"; usage ;;
    esac
done

# ------------------------------------------------------------------------------
# Vault Helpers (cred CLI primary, passage and pass fallbacks)
# ------------------------------------------------------------------------------
get_secret() {
    local key="$1" # e.g. gws/client_id
    if command -v cred &>/dev/null; then
        local val
        val="$(cred get "$key" 2>/dev/null || true)"
        if [[ -n "$val" ]]; then
            printf '%s' "$val"
            return 0
        fi
    fi
    if command -v passage &>/dev/null; then
        local val
        val="$(passage show "ai-agents/$key" 2>/dev/null | head -n 1 || true)"
        if [[ -n "$val" ]]; then
            printf '%s' "$val"
            return 0
        fi
    fi
    if command -v pass &>/dev/null; then
        pass show "ai-agents/$key" 2>/dev/null | head -n 1 || true
    fi
}

has_secret() {
    local key="$1"
    if [[ -f "${PASSWORD_STORE_DIR:-$HOME/.password-store}/ai-agents/${key}.gpg" ]] || \
       [[ -f "${PASSAGE_DIR:-$HOME/.passage/store}/ai-agents/${key}.age" ]]; then
        return 0
    fi
    if command -v cred &>/dev/null; then
        local listing
        listing="$(cred list 2>/dev/null || true)"
        if grep -qw "${key#*/}" <<< "$listing"; then
            return 0
        fi
    fi
    return 1
}

store_secret() {
    local key="$1"
    local val="$2"
    [[ -z "$val" ]] && return 0
    if command -v cred &>/dev/null; then
        printf '%s' "$val" | cred set "$key" &>/dev/null || true
    elif command -v passage &>/dev/null; then
        printf '%s\n' "$val" | passage insert -f -m "ai-agents/$key" &>/dev/null || true
    elif command -v pass &>/dev/null; then
        printf '%s\n' "$val" | pass insert -f -m "ai-agents/$key" &>/dev/null || true
    fi
}

get_active_project_id() {
    if [[ "$PROJECT_ID" != "$DEFAULT_PROJECT" && -n "$PROJECT_ID" ]]; then
        echo "$PROJECT_ID"
        return 0
    fi
    if [[ -n "${GOOGLE_WORKSPACE_PROJECT_ID:-}" ]]; then
        echo "$GOOGLE_WORKSPACE_PROJECT_ID"
        return 0
    fi
    local stored
    stored="$(get_secret "gws/project_id")"
    if [[ -n "$stored" ]]; then
        echo "$stored"
        return 0
    fi
    echo "$DEFAULT_PROJECT"
}

get_active_client_id() {
    if [[ -n "$CLI_CLIENT_ID" ]]; then
        echo "$CLI_CLIENT_ID"
        return 0
    fi
    if [[ -n "${GOOGLE_WORKSPACE_CLI_CLIENT_ID:-}" ]]; then
        echo "$GOOGLE_WORKSPACE_CLI_CLIENT_ID"
        return 0
    fi
    get_secret "gws/client_id"
}

get_active_client_secret() {
    if [[ -n "$CLI_CLIENT_SECRET" ]]; then
        echo "$CLI_CLIENT_SECRET"
        return 0
    fi
    if [[ -n "${GOOGLE_WORKSPACE_CLI_CLIENT_SECRET:-}" ]]; then
        echo "$GOOGLE_WORKSPACE_CLI_CLIENT_SECRET"
        return 0
    fi
    get_secret "gws/client_secret"
}

PROJECT_ID="$(get_active_project_id)"

open_url() {
    local url="$1"
    if command -v open &>/dev/null; then
        open "$url"
    elif command -v xdg-open &>/dev/null; then
        xdg-open "$url"
    fi
}

# ------------------------------------------------------------------------------
# Workspace MCP Hydration (Zero-Context-Leak Python Helper)
# ------------------------------------------------------------------------------
hydrate_mcp_from_json_or_vault() {
    local json_path="${1:-}"

    if [[ -n "$json_path" ]]; then
        if [[ ! -f "$json_path" || -L "$json_path" ]]; then
            log_error "Invalid OAuth client JSON path: $json_path"
            return 1
        fi
    fi

    MCP_CONFIG_PATH="$MCP_CONFIG" \
    CLIENT_SECRET_PATH="$json_path" \
    python3 - <<'PY' || return 1
import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

WORKSPACE_SERVERS = {
    "gmail": "https://gmailmcp.googleapis.com/mcp/v1",
    "drive": "https://drivemcp.googleapis.com/mcp/v1",
    "docs": "https://docsmcp.googleapis.com/mcp/v1",
    "sheets": "https://sheetsmcp.googleapis.com/mcp/v1",
    "slides": "https://slidesmcp.googleapis.com/mcp/v1",
    "calendar": "https://calendarmcp.googleapis.com/mcp/v1",
    "chat": "https://chatmcp.googleapis.com/mcp/v1",
    "tasks": "https://tasksmcp.googleapis.com/mcp/v1",
    "people": "https://people.googleapis.com/mcp/v1",
}

def store_in_vault(key: str, value: str) -> bool:
    if shutil.which("cred"):
        res = subprocess.run(
            ["cred", "set", key],
            input=value,
            text=True,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
        )
        if res.returncode == 0:
            return True
    for binary in ("passage", "pass"):
        if shutil.which(binary):
            res = subprocess.run(
                [binary, "insert", "-f", "-m", f"ai-agents/{key}"],
                input=f"{value}\n",
                text=True,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                check=False,
            )
            if res.returncode == 0:
                return True
    return False

def get_from_vault(key: str) -> str:
    if shutil.which("cred"):
        res = subprocess.run(
            ["cred", "get", key],
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            check=False,
        )
        if res.returncode == 0 and res.stdout.strip():
            return res.stdout.strip()
    for binary in ("passage", "pass"):
        if shutil.which(binary):
            res = subprocess.run(
                [binary, "show", f"ai-agents/{key}"],
                text=True,
                stdout=subprocess.PIPE,
                check=False,
            )
            if res.returncode == 0 and res.stdout.strip():
                return res.stdout.splitlines()[0].strip()
    return ""

cid = ""
secret = ""
src_path = os.environ.get("CLIENT_SECRET_PATH", "")

if src_path:
    src = Path(src_path)
    raw_obj = json.loads(src.read_text(encoding="utf-8"))
    web = raw_obj.get("web")
    if not isinstance(web, dict):
        sys.exit("Expected a 'Web application' OAuth client JSON file (missing 'web' key).")
    cid = (web.get("client_id") or "").strip()
    secret = (web.get("client_secret") or "").strip()
    if not cid or not secret:
        sys.exit("Missing client_id or client_secret in OAuth client JSON.")
    stored_id = store_in_vault("gws/mcp_client_id", cid)
    stored_sec = store_in_vault("gws/mcp_client_secret", secret)
    if stored_id and stored_sec:
        print("VAULT_STORED")
else:
    cid = get_from_vault("gws/mcp_client_id")
    secret = get_from_vault("gws/mcp_client_secret")
    if not cid or not secret:
        sys.exit("MISSING_VAULT_MCP_CREDENTIALS")

cfg = Path(os.environ["MCP_CONFIG_PATH"])
if cfg.parent.is_symlink() or cfg.is_symlink():
    sys.exit("Refusing to write to a symlinked mcp_config.json.")
cfg.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
os.chmod(cfg.parent, 0o700)

data = {}
if cfg.exists():
    raw = cfg.read_text(encoding="utf-8").strip()
    if raw:
        data = json.loads(raw)

servers = data.setdefault("mcpServers", {})
if not isinstance(servers, dict):
    sys.exit("Expected mcpServers to be a JSON object.")

for name, url in WORKSPACE_SERVERS.items():
    servers[name] = {
        "serverUrl": url,
        "oauth": {"clientId": cid, "clientSecret": secret},
    }

fd, tmp = tempfile.mkstemp(dir=cfg.parent, prefix=".mcp_config.")
try:
    os.chmod(tmp, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as out:
        json.dump(data, out, indent=2)
        out.write("\n")
    os.replace(tmp, cfg)
except BaseException:
    os.unlink(tmp)
    raise

print(f"HYDRATED:{len(WORKSPACE_SERVERS)}")
PY

    # Ensure Antigravity CLI symlink points to ~/.gemini/config/mcp_config.json
    mkdir -p "$(dirname "$AGY_MCP_LINK")"
    ln -sfn "$MCP_CONFIG" "$AGY_MCP_LINK"
}

count_configured_mcp_servers() {
    MCP_CONFIG_PATH="$MCP_CONFIG" python3 - <<'PY'
import json
import os
from pathlib import Path

EXPECTED = {
    "gmail": "https://gmailmcp.googleapis.com/mcp/v1",
    "drive": "https://drivemcp.googleapis.com/mcp/v1",
    "docs": "https://docsmcp.googleapis.com/mcp/v1",
    "sheets": "https://sheetsmcp.googleapis.com/mcp/v1",
    "slides": "https://slidesmcp.googleapis.com/mcp/v1",
    "calendar": "https://calendarmcp.googleapis.com/mcp/v1",
    "chat": "https://chatmcp.googleapis.com/mcp/v1",
    "tasks": "https://tasksmcp.googleapis.com/mcp/v1",
    "people": "https://people.googleapis.com/mcp/v1",
}

cfg = Path(os.environ["MCP_CONFIG_PATH"])
if not cfg.is_file():
    print("0")
    raise SystemExit(0)

try:
    data = json.loads(cfg.read_text(encoding="utf-8"))
except (json.JSONDecodeError, OSError):
    print("0")
    raise SystemExit(0)

servers = data.get("mcpServers", {})
if not isinstance(servers, dict):
    print("0")
    raise SystemExit(0)

count = 0
for name, url in EXPECTED.items():
    entry = servers.get(name)
    if (
        isinstance(entry, dict)
        and entry.get("serverUrl") == url
        and isinstance(entry.get("oauth"), dict)
        and entry["oauth"].get("clientId")
        and entry["oauth"].get("clientSecret")
    ):
        count += 1
print(count)
PY
}

# ------------------------------------------------------------------------------
# Audit Mode
# ------------------------------------------------------------------------------
audit_gws() {
    echo ""
    echo "${BOLD}${CYAN}🔍 Multi-Vault Google Workspace (gws + Remote MCP) Audit${RESET}"
    echo "----------------------------------------------------------------------"

    # 1. Check gws CLI
    local gws_status="${RED}Not Installed (brew install googleworkspace-cli)${RESET}"
    if command -v gws &>/dev/null; then
        local gws_ver
        gws_ver="$(gws --version 2>/dev/null | head -n 1 || echo "installed")"
        gws_status="${GREEN}Installed ($gws_ver)${RESET}"
    fi
    printf "%-26s: %b\n" "gws CLI" "$gws_status"

    # 2. Check gcloud CLI & Auth
    local gcloud_status="${RED}Not Installed${RESET}"
    local gcloud_account="None"
    if command -v gcloud &>/dev/null; then
        gcloud_account="$(gcloud auth list --filter=status:ACTIVE --format="value(account)" 2>/dev/null || echo "")"
        if [[ -n "$gcloud_account" ]]; then
            gcloud_status="${GREEN}Authenticated ($gcloud_account)${RESET}"
        else
            gcloud_status="${YELLOW}Installed (Not Authenticated)${RESET}"
        fi
    fi
    printf "%-26s: %b\n" "gcloud CLI" "$gcloud_status"

    # 3. Check GCP Project
    local gcp_status="${YELLOW}Not Verified${RESET}"
    if command -v gcloud &>/dev/null && [[ -n "$gcloud_account" ]]; then
        if gcloud projects describe "$PROJECT_ID" --quiet &>/dev/null; then
            gcp_status="${GREEN}Active ($PROJECT_ID)${RESET}"
        else
            gcp_status="${YELLOW}Not Found ($PROJECT_ID)${RESET}"
        fi
    fi
    printf "%-26s: %b\n" "GCP Project" "$gcp_status"

    # 4. Check Vault (gws CLI Desktop OAuth)
    local vault_cli_status="${YELLOW}Not Set (ai-agents/gws/client_id)${RESET}"
    if has_secret "gws/client_id"; then
        vault_cli_status="${GREEN}Populated (ai-agents/gws/client_*)${RESET}"
    fi
    printf "%-26s: %b\n" "Vault (gws CLI OAuth)" "$vault_cli_status"

    # 5. Check Vault (Workspace MCP Web OAuth)
    local vault_mcp_status="${YELLOW}Not Set (ai-agents/gws/mcp_client_id)${RESET}"
    if has_secret "gws/mcp_client_id"; then
        vault_mcp_status="${GREEN}Populated (ai-agents/gws/mcp_client_*)${RESET}"
    fi
    printf "%-26s: %b\n" "Vault (MCP Web OAuth)" "$vault_mcp_status"

    # 6. Check gws Auth state
    local gws_auth_status="${YELLOW}Unauthenticated${RESET}"
    if command -v gws &>/dev/null; then
        local raw_status
        raw_status="$(gws auth status 2>/dev/null || echo "{}")"
        local auth_method user_email
        auth_method="$(echo "$raw_status" | grep -o '"auth_method": *"[^"]*"' | cut -d'"' -f4 || echo "none")"
        user_email="$(echo "$raw_status" | grep -o '"user": *"[^"]*"' | cut -d'"' -f4 || echo "")"
        if [[ "$auth_method" != "none" && -n "$auth_method" ]]; then
            if [[ -n "$user_email" ]]; then
                gws_auth_status="${GREEN}Authenticated ($user_email via $auth_method)${RESET}"
            else
                gws_auth_status="${GREEN}Authenticated (method: $auth_method)${RESET}"
            fi
        fi
    fi
    printf "%-26s: %b\n" "gws CLI Auth State" "$gws_auth_status"

    # 7. Check Workspace Remote MCP Servers in ~/.gemini/config/mcp_config.json
    local mcp_count total_mcp="${#WORKSPACE_MCP_NAMES[@]}"
    mcp_count="$(count_configured_mcp_servers)"
    local mcp_status="${YELLOW}0/${total_mcp} configured${RESET}"
    if [[ "$mcp_count" -eq "$total_mcp" ]]; then
        local mode_info=""
        if [[ -f "$MCP_CONFIG" ]]; then
            local perm
            perm="$(stat -f '%OLp' "$MCP_CONFIG" 2>/dev/null || stat -c '%a' "$MCP_CONFIG" 2>/dev/null || echo "")"
            if [[ "$perm" == "600" ]]; then
                mode_info=" (mode 0600)"
            elif [[ -n "$perm" ]]; then
                mode_info=" ${YELLOW}(mode $perm, recommend 0600)${RESET}"
            fi
        fi
        mcp_status="${GREEN}${mcp_count}/${total_mcp} servers active${mode_info}${RESET}"
    elif [[ "$mcp_count" -gt 0 ]]; then
        mcp_status="${YELLOW}${mcp_count}/${total_mcp} servers configured${RESET}"
    fi
    printf "%-26s: %b\n" "Workspace MCP Servers" "$mcp_status"

    echo "----------------------------------------------------------------------"
    echo ""

    if [[ "$gws_auth_status" == *"Unauthenticated"* || "$mcp_count" -lt "$total_mcp" ]]; then
        echo "${YELLOW}👉 Run with ${BOLD}--apply${RESET}${YELLOW} (full) or ${BOLD}--mcp${RESET}${YELLOW} (MCP only) to configure Google Workspace.${RESET}"
        echo ""
    fi
}

# ------------------------------------------------------------------------------
# Apply: Remote MCP Servers (All 9 GA Workspace MCP Servers)
# ------------------------------------------------------------------------------
apply_workspace_mcp() {
    echo ""
    echo "${BOLD}${CYAN}🔌 Configuring Google Workspace Remote MCP Servers (9 GA Servers)${RESET}"
    echo "======================================================================"

    # 1. Enable Workspace MCP APIs on GCP project if gcloud is authenticated
    if command -v gcloud &>/dev/null; then
        local active_account
        active_account="$(gcloud auth list --filter=status:ACTIVE --format="value(account)" 2>/dev/null || echo "")"
        if [[ -n "$active_account" ]] && gcloud projects describe "$PROJECT_ID" --quiet &>/dev/null; then
            log_info "Enabling Google Workspace MCP APIs on project '$PROJECT_ID'..."
            if gcloud services enable "${REQUIRED_MCP_APIS[@]}" --project="$PROJECT_ID"; then
                log_success "All 9 Google Workspace MCP APIs enabled on '$PROJECT_ID'."
            else
                log_warn "Some MCP APIs could not be enabled via gcloud (continuing; quick-setup page also enables them)."
            fi
        fi
    fi

    # 2. Hydrate from explicit JSON or existing vault credentials
    if [[ -n "$MCP_CLIENT_JSON" ]]; then
        log_info "Ingesting Web OAuth client JSON into vault and ~/.gemini/config/mcp_config.json..."
        if hydrate_mcp_from_json_or_vault "$MCP_CLIENT_JSON"; then
            log_success "Hydrated all 9 Google Workspace MCP servers into $MCP_CONFIG (mode 0600)."
            if [[ "$KEEP_CLIENT_JSON" = false ]]; then
                rm -f -- "$MCP_CLIENT_JSON"
                log_success "Removed source OAuth JSON file: $MCP_CLIENT_JSON"
            fi
        else
            log_error "Failed to hydrate MCP servers from: $MCP_CLIENT_JSON"
            return 1
        fi
    elif has_secret "gws/mcp_client_id"; then
        log_info "Hydrating all 9 Google Workspace MCP servers from vault (ai-agents/gws/mcp_client_*)..."
        if hydrate_mcp_from_json_or_vault ""; then
            log_success "Hydrated all 9 Google Workspace MCP servers into $MCP_CONFIG (mode 0600)."
        else
            log_error "Could not read MCP credentials from vault. Run interactively or pass --mcp-client-json <file>."
            return 1
        fi
    else
        echo ""
        log_warn "No Workspace MCP Web OAuth client found in vault (ai-agents/gws/mcp_client_*)."
        echo ""
        echo "${BOLD}One-Time Web OAuth Client Setup (Personal Google Account):${RESET}"
        echo "  1. Open: ${CYAN}${QUICK_SETUP_URL}${RESET}"
        echo "  2. Select existing project ${BOLD}${PROJECT_ID}${RESET} (or create a new personal project)."
        echo "  3. Confirm ${BOLD}Web application${RESET} + ${BOLD}Use this client for an AI-powered agent${RESET} are checked."
        echo "  4. Under ${BOLD}Authorized redirect URIs${RESET}, add: ${CYAN}${ANTIGRAVITY_CALLBACK_URI}${RESET}"
        echo "  5. Agree to the User Data Policy -> Click ${BOLD}Continue${RESET} -> Click ${BOLD}Download JSON${RESET}."
        echo ""
        if command -v pbcopy &>/dev/null; then
            printf '%s' "$ANTIGRAVITY_CALLBACK_URI" | pbcopy
            log_info "Copied callback URI to clipboard: $ANTIGRAVITY_CALLBACK_URI"
        fi

        read -r -p "Open Google Cloud OAuth quick-setup page in browser now? [Y/n]: " open_mcp
        if [[ ! "$open_mcp" =~ ^[Nn] ]]; then
            open_url "$QUICK_SETUP_URL"
        fi

        echo ""
        read -r -p "Path to downloaded client_secret*.json (or Enter to skip): " input_json
        input_json="${input_json/#\~/$HOME}"
        if [[ -n "$input_json" ]]; then
            if hydrate_mcp_from_json_or_vault "$input_json"; then
                log_success "Hydrated all 9 Google Workspace MCP servers into $MCP_CONFIG (mode 0600)."
                if [[ "$KEEP_CLIENT_JSON" = false ]]; then
                    rm -f -- "$input_json"
                    log_success "Removed downloaded OAuth JSON file: $input_json"
                fi
            else
                log_error "Failed to import $input_json"
                return 1
            fi
        else
            log_warn "Skipped MCP hydration. Re-run with: $0 --mcp-client-json ~/Downloads/client_secret_*.json"
            return 0
        fi
    fi

    echo ""
    log_info "Next step: Authenticate each Workspace MCP server in Antigravity:"
    echo "  • In Antigravity App: ${BOLD}Customizations -> Installed -> MCP Servers -> Authenticate${RESET}"
    echo "  • In agy CLI: run ${BOLD}/mcp${RESET} to authenticate each server."
}

# ------------------------------------------------------------------------------
# Apply: Full Google Workspace CLI + MCP Setup
# ------------------------------------------------------------------------------
apply_gws() {
    if [ "$MCP_ONLY" = true ]; then
        apply_workspace_mcp
        return 0
    fi

    echo ""
    echo "${BOLD}${CYAN}⚙️  Bootstrapping Google Workspace (gws + Remote MCP) & Zero-Disk Setup${RESET}"
    echo "======================================================================"

    # Verify gws CLI
    if ! command -v gws &>/dev/null; then
        log_error "gws CLI is not installed. Run 'brew install googleworkspace-cli' first."
        exit 1
    fi

    # Verify gcloud CLI
    if ! command -v gcloud &>/dev/null; then
        log_error "gcloud CLI is not installed. Install via 'brew install --cask google-cloud-sdk'."
        exit 1
    fi

    local active_account
    active_account="$(gcloud auth list --filter=status:ACTIVE --format="value(account)" 2>/dev/null || echo "")"
    if [[ -z "$active_account" ]]; then
        log_warn "gcloud is not authenticated. Launching 'gcloud auth login'..."
        gcloud auth login
        active_account="$(gcloud auth list --filter=status:ACTIVE --format="value(account)" 2>/dev/null || echo "")"
    fi

    log_success "Active gcloud account: $active_account"

    # 1. Check or Create GCP Project
    log_info "Verifying GCP project: $PROJECT_ID..."
    if ! gcloud projects describe "$PROJECT_ID" --quiet &>/dev/null; then
        log_info "Creating GCP project '$PROJECT_ID'..."
        gcloud projects create "$PROJECT_ID" --name="$PROJECT_ID"
        log_success "Project $PROJECT_ID created."
    else
        log_success "Project $PROJECT_ID exists."
    fi

    # 2. Enable Workspace REST APIs
    log_info "Enabling Workspace APIs on project '$PROJECT_ID'..."
    gcloud services enable "${REQUIRED_APIS[@]}" --project="$PROJECT_ID"
    log_success "Workspace REST APIs enabled."

    # 3. Resolve Desktop OAuth Credentials from vault
    local client_id
    local client_secret
    client_id="$(get_active_client_id)"
    client_secret="$(get_active_client_secret)"

    if [[ -n "$client_id" && -n "$client_secret" ]]; then
        log_success "Found active Desktop OAuth credentials in vault (ai-agents/gws)."
    else
        echo ""
        echo "${BOLD}Step 1: Configure OAuth Consent Screen${RESET}"
        local consent_url="https://console.cloud.google.com/apis/credentials/consent?project=${PROJECT_ID}"
        echo "  • Open URL: ${CYAN}${consent_url}${RESET}"
        echo "    1. Select ${BOLD}External${RESET} and click ${BOLD}Create${RESET}"
        echo "    2. Set App Name to ${BOLD}gws CLI${RESET} and enter your email for support & developer contact"
        echo "    3. Save and continue to ${BOLD}Test Users${RESET}, then add ${BOLD}${active_account}${RESET}"
        echo ""

        read -r -p "Open OAuth Consent screen in browser now? [Y/n]: " open_consent
        if [[ ! "$open_consent" =~ ^[Nn] ]]; then
            open_url "$consent_url"
        fi

        echo ""
        echo "${BOLD}Step 2: Create Desktop OAuth Client ID${RESET}"
        local creds_url="https://console.cloud.google.com/apis/credentials?project=${PROJECT_ID}"
        echo "  • Open URL: ${CYAN}${creds_url}${RESET}"
        echo "    1. Click ${BOLD}+ CREATE CREDENTIALS${RESET} -> ${BOLD}OAuth client ID${RESET}"
        echo "    2. Application type: ${BOLD}Desktop app${RESET}"
        echo "    3. Name: ${BOLD}gws CLI${RESET}"
        echo "    4. Click ${BOLD}Create${RESET} and copy the Client ID and Client Secret"
        echo ""

        read -r -p "Open Credentials screen in browser now? [Y/n]: " open_creds
        if [[ ! "$open_creds" =~ ^[Nn] ]]; then
            open_url "$creds_url"
        fi

        echo ""
        read -r -p "Enter OAuth Client ID: " input_client_id
        read -r -s -p "Enter OAuth Client Secret: " input_client_secret
        echo ""
        client_id="$(echo "$input_client_id" | xargs)"
        client_secret="$(echo "$input_client_secret" | xargs)"

        if [[ -n "$client_id" && -n "$client_secret" ]]; then
            store_secret "gws/client_id" "$client_id"
            store_secret "gws/client_secret" "$client_secret"
            store_secret "gws/project_id" "$PROJECT_ID"
            log_success "Saved Desktop OAuth credentials to vault (ai-agents/gws)"
        fi
    fi

    if [[ -z "$client_id" || -z "$client_secret" ]]; then
        log_error "Client ID and Client Secret cannot be empty."
        exit 1
    fi

    # 4. Set macOS launchctl environment
    if command -v launchctl &>/dev/null; then
        launchctl setenv GOOGLE_WORKSPACE_PROJECT_ID "$PROJECT_ID"
        launchctl setenv GOOGLE_WORKSPACE_CLI_CLIENT_ID "$client_id"
        launchctl setenv GOOGLE_WORKSPACE_CLI_CLIENT_SECRET "$client_secret"
        log_success "Updated macOS launchctl environment variables"
    fi

    # 5. Authenticate gws CLI
    echo ""
    log_info "Initiating gws OAuth login..."
    export GOOGLE_WORKSPACE_PROJECT_ID="$PROJECT_ID"
    export GOOGLE_WORKSPACE_CLI_CLIENT_ID="$client_id"
    export GOOGLE_WORKSPACE_CLI_CLIENT_SECRET="$client_secret"

    echo ""
    printf "%b\n" "${YELLOW}⚠️  OAuth Consent & Unverified App Notes:${RESET}"
    printf "%b\n" "  • If blocked by ${RED}'Access blocked: gws has not completed verification'${RESET}:"
    printf "%b\n" "    1. Open: ${CYAN}https://console.cloud.google.com/apis/credentials/consent?project=${PROJECT_ID}${RESET}"
    printf "%b\n" "    2. Under ${BOLD}'Test users'${RESET} click ${BOLD}'+ ADD USERS'${RESET} and add: ${BOLD}${active_account}${RESET}"
    printf "%b\n" "  • When Google shows ${YELLOW}'Google hasn'\''t verified this app'${RESET}:"
    printf "%b\n" "    1. Click ${BOLD}Advanced${RESET} (bottom left)"
    printf "%b\n" "    2. Click ${BOLD}Go to gws CLI (unsafe)${RESET} -> Click ${BOLD}Continue / Allow${RESET}"
    echo ""

    read -r -p "Run 'gws auth login' now? [Y/n]: " do_login
    if [[ ! "$do_login" =~ ^[Nn] ]]; then
        gws auth login
    fi

    # 6. Configure Remote Workspace MCP Servers
    apply_workspace_mcp

    echo ""
    log_success "Google Workspace setup complete! Run '$0' anytime to audit status."
}

if [ "$APPLY" = true ]; then
    apply_gws
else
    audit_gws
fi
