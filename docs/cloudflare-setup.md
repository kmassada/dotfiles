# Cloudflare Setup: CLI (`cred` + Passage) vs. Remote MCP

This guide explains how Cloudflare is wired across both Macs (MacBook Air and
Mac mini) using two complementary paths:

* **CLI Path (`wrangler` + scripts)**: Uses your Cloudflare API token stored in
  Passage (`cred`) and injected into RAM or macOS `launchctl`.
* **Remote MCP Path (`agy` / Antigravity)**: Uses Cloudflare's official managed
  remote MCP server (`https://mcp.cloudflare.com/mcp`) authenticated via
  per-machine Cloudflare OAuth.

---

## Architecture Comparison

| Aspect | CLI (`cred` + `wrangler`) | Remote MCP (`cloudflare`) |
| :--- | :--- | :--- |
| **Tool / URL** | `npx wrangler` & scripts | `mcp.cloudflare.com/mcp` |
| **Auth** | Scoped API Token | OAuth 2.0 + PKCE |
| **Storage** | Passage (`cloudflare/*`) | Local Antigravity OAuth |
| **On Disk** | Zero (RAM / `launchctl`) | Zero (URL only in JSON) |
| **Sync** | `passage git pull` | `agents/setup.sh --apply` |
| **Best For** | Deploys, D1, `dev` | DNS, D1/KV/R2, logs, docs |

---

## 1. CLI Path: Zero-Disk Credentials via `cred` & Passage

### Where Credentials Live

Your Cloudflare API token and Account ID are encrypted with `age` inside your
Passage store (`~/.passage/store/ai-agents/cloudflare/`):

* `ai-agents/cloudflare/api_token`
* `ai-agents/cloudflare/account_id`

Inspect the vault tree safely (never prints secret values):

```bash
cred list
```

### Auditing & Provisioning (`setup-cloudflare.sh`)

Run the dotfiles audit/setup wizard from a regular human terminal (outside an
`agy` process tree so `pass-wrapper.sh` does not block decryption):

```bash
# Audit current Passage vault, Wrangler, and MCP config status
~/src/dotfiles/scripts/setup-cloudflare.sh

# Verify token live, save to Passage via cred, and inject into launchctl
~/src/dotfiles/scripts/setup-cloudflare.sh --apply
```

### Running `wrangler` With In-Memory Injection

Because `cred run` decrypts secrets strictly into child-process RAM without
writing `.env` files to disk, you can run `wrangler` or scripts directly:

```bash
# Check active Cloudflare identity
cred run -- npx wrangler whoami

# Run local Workers dev server or deploy
cred run -- npx wrangler dev
cred run -- npx wrangler deploy
```

> [!NOTE]
> `pass-wrapper.sh` intentionally blocks AI agents from running `pass show` or
> `passage show` directly. Always run `cred run` or `setup-cloudflare.sh` from
> a human terminal outside an agent process tree.

---

## 2. Remote MCP Path: Official Cloudflare MCP Server

### Configuration Source of Truth

The remote MCP entry is versioned in `~/src/agent-skills/mcp/mcp_config.json`
and merged non-destructively into `~/.gemini/config/mcp_config.json` (mode
`0600`, symlinked to `~/.gemini/antigravity-cli/mcp_config.json`) by
`agents/setup.sh`:

```json
{
  "mcpServers": {
    "cloudflare": {
      "serverUrl": "https://mcp.cloudflare.com/mcp"
    }
  }
}
```

Because this config only stores the remote URL (no API token), it is safe to
commit to Git and sync across machines.

### Per-Machine Authentication

The remote Cloudflare MCP server uses **Cloudflare OAuth**, not the API token
in Passage. Antigravity stores the OAuth token locally per machine:

1. Open `agy` on the machine.
2. Run `/mcp`.
3. Select **`cloudflare`** and choose **Authenticate**.
4. Complete the one-time Cloudflare browser sign-in.

---

## 3. Syncing a Second Mac (Mac mini Checklist)

Run these steps once on the Mac mini:

```bash
# 1. Pull latest dotfiles and sync agent-skills + mcp_config.json
git -C ~/src/dotfiles pull --rebase
~/src/dotfiles/agents/setup.sh --apply --no-casks

# 2. Pull latest Passage vault (for wrangler / CLI credentials)
passage git pull --rebase

# 3. Verify Cloudflare vault & MCP config
~/src/dotfiles/scripts/setup-cloudflare.sh
```

Then open `agy` on the Mac mini, run `/mcp`, and complete the one-time
**Authenticate** click for `cloudflare`.

---

## 4. When to Use Which

* **Use Cloudflare MCP (`agy`)** when asking an agent to inspect or modify DNS
  records, query D1/KV/R2, check Worker logs, or look up Cloudflare docs.
* **Use `cred run -- npx wrangler ...`** when building, testing locally,
  running database migrations, or deploying Workers/Pages from the terminal.
* **Do not use `flarectl`**: It is deprecated and unmaintained; `wrangler` +
  Cloudflare MCP fully replace it.
