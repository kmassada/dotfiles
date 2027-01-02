# Zero-Disk Credentials Walkthrough (`cred` + Passage + Bouncer)

This guide explains how secrets are stored, protected from AI agents, injected
into tools at runtime, and synced between your MacBook Air and Mac mini without
leaving plaintext `.env` or `*_auth.zsh` files on disk.

---

## 1. Architecture Overview

```text
  +-----------------------------------------------------------------------+
  |  1. Encrypted Vault (~/.passage/store/ai-agents/<service>/<key>.age)  |
  |     Age-encrypted files tracked in Git (synced Air <-> Mac mini)      |
  +----------------------------------+------------------------------------+
                                     |
                                     v
  +-----------------------------------------------------------------------+
  |  2. Hardware / Biometric Unlock (~/.passage/identities)               |
  |     - Local macOS GUI: Touch ID Secure Enclave (age-plugin-se)        |
  |     - Fallback / Headless: USB FIDO2 Key (age-plugin-fido2-hmac)      |
  +----------------------------------+------------------------------------+
                                     |
                                     v
  +-----------------------------------------------------------------------+
  |  3. Zero-Inspection Bouncer (~/.local/bin/passage & ~/.local/bin/pass)|
  |     Symlinked to ~/src/dotfiles/scripts/pass-wrapper.sh               |
  |     - Human terminal  -> forwards to real passage/pass                |
  |     - AI agent / tree -> BLOCKS show/grep ("Access Denied")           |
  +----------------------------------+------------------------------------+
                                     |
                                     v
  +-----------------------------------------------------------------------+
  |  4. Daily CLI (~/.local/bin/cred & ~/.local/bin/creds)                |
  |     Symlinked to managing-credentials/scripts/get_credential.py       |
  |     - cred list / cred set / cred get / cred run -- <command>         |
  +-----------------------------------------------------------------------+
```

---

## 2. The Only 5 Commands You Need Day-to-Day

```bash
# 1. List secret names safely (never decrypts or prints values)
cred list

# 2. Store or update a secret (prompts silently; never hits shell history)
cred set slack/bot_token

# 3. Ingest a downloaded OAuth JSON / .env file and delete the download
cred set gws --from-file ~/Downloads/client_secret_*.json --delete-after

# 4. Run any CLI or agent with secrets injected into RAM only (no .env files)
cred run -- npx wrangler whoami
cred run -- agy

# 5. Sync your encrypted Passage vault between Macs
passage git push
passage git pull --rebase
```

> [!IMPORTANT]
> Never pass a secret as a literal CLI argument (e.g., `cred set key "secret"`).
> Omit the value to be prompted silently, or pipe via `stdin` when scripting.

---

## 3. How the AI Agent Bouncer Works

`~/.local/bin/pass` and `~/.local/bin/passage` sit ahead of Homebrew's binaries
on `PATH` and point to `~/src/dotfiles/scripts/pass-wrapper.sh`.

Before allowing any secret-reading command (`show`, `grep`, or implicit path
lookup), the wrapper checks two signals:

1. **Agent environment variables**: `ANTIGRAVITY_AGENT`, `CLAUDE_CODE`,
   `CLAUDE_AGENT`, `CURSOR_AGENT`, `AI_AGENT`, or `AGENT_NAME`.
2. **Process ancestry walk to PID 1**: Checks whether any parent process name
   contains `agy`, `antigravity`, `claude`, or `cursor`.

* **Allowed for agents**: Safe metadata and write commands (`ls`, `find`,
  `git`, `help`, `version`, `insert`).
* **Blocked for agents**: Any plaintext read (`show`, `grep`).
* **Consequence for tmux**: If a tmux session was launched inside an `agy`
  terminal (or inherits an agent env var), panes in that session also trip the
  bouncer. Run vault-reading setup scripts from a normal Kitty/Terminal window
  outside `agy`.

Additional defense-in-depth rules in `agents/targets.json` also deny direct
`pass`, `passage`, and `age -d` shell invocations in Antigravity and Claude
Code settings.

---

## 4. How Each Service Consumes Credentials

| Service | Vault Key (`ai-agents/`) | Runtime Delivery |
| :--- | :--- | :--- |
| **`gws` CLI** | `gws/client_*` | macOS Keychain |
| **Workspace MCP** | `gws/mcp_client_*` | `mcp_config.json` + `/mcp` |
| **Slack MCP** | `slack/bot_token`, `team_id` | `launchctl getenv` |
| **Cloudflare CLI** | `cloudflare/api_token` | `cred run -- wrangler` |
| **Cloudflare MCP** | *(none, OAuth)* | Local OAuth (`/mcp`) |
| **Gemini Key** | *(`~/.local/KEY.zsh`)* | Shell env |

Notes on runtime delivery:

* **Bootstrap isolation**: `cred run` intentionally skips `bitwarden/*` and
  `bws/*` entries so a child process can never steal your upstream vault key.
* **Reserved variables**: `cred run` refuses to overwrite process-control
  variables like `PATH`, `HOME`, `SHELL`, or `DYLD_INSERT_LIBRARIES`.
* **Slack MCP**: Because terminal shells and long-running `agy` daemons do not
  automatically inherit `launchctl setenv`, the `slack` entry in
  `mcp_config.json` reads `${SLACK_BOT_TOKEN:-$(launchctl getenv ...)}` at
  launch time (zero secrets on disk).

---

## 5. Multi-Mac & Headless SSH Notes (Air <-> Mac mini)

* **Multi-recipient encryption**: `~/.passage/store/.age-recipients` lists the
  public `age` keys for your enrolled Macs and hardware tokens so both machines
  can decrypt the same Git-synced store.
* **Touch ID over SSH (`OSStatus -25308`)**: macOS blocks Secure Enclave Touch
  ID prompts over non-GUI SSH sessions (`errSecInteractionNotAllowed`). Over
  SSH, `age` automatically falls back to your enrolled USB FIDO2 key plugged
  into the **remote** machine (SSH does not forward USB FIDO2 keys from your
  MacBook Air to the Mac mini).
* **Bootstrap scripts**:
  * `~/src/dotfiles/scripts/setup-passage.sh --status` audits keys and
    recipients.
  * `~/src/dotfiles/scripts/setup-gws.sh --mcp` hydrates all 9 Workspace MCP
    entries from Passage into `~/.gemini/config/mcp_config.json` (`0600`).
  * `~/src/dotfiles/scripts/setup-slack.sh --apply` validates your Slack bot
    token and loads `SLACK_BOT_TOKEN` + `SLACK_TEAM_ID` into `launchctl`.
  * `~/src/dotfiles/scripts/setup-cloudflare.sh --apply` validates your
    Cloudflare API token, saves it to Passage, and loads it into `launchctl`.
