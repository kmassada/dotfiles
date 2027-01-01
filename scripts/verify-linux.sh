#!/usr/bin/env bash
# Functional smoke test and unit test runner for Linux dotfiles environments.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="$HOME/.local/bin:$HOME/bin:$HOME/bin/google-cloud-sdk/bin:$PATH"

SKIP_TESTS=false
for arg in "$@"; do
    case "$arg" in
        --skip-tests)
            SKIP_TESTS=true
            ;;
        -h|--help)
            echo "Usage: $0 [--skip-tests]"
            echo ""
            echo "Runs functional CLI/config smoke checks and the dotfiles unit test suite."
            echo "  --skip-tests  Skip running python3 -m unittest discover -s tests"
            exit 0
            ;;
        *)
            echo "Unknown option: $arg" >&2
            exit 2
            ;;
    esac
done

PASS=0
FAIL=0
SKIP=0

check() {
    local name="$1"
    shift
    local out
    if out=$("$@" 2>&1); then
        printf "  [PASS] %-26s\n" "$name"
        PASS=$((PASS + 1))
    else
        printf "  [FAIL] %-26s -> %s\n" "$name" "$(echo "$out" | head -n 3 | tr '\n' ' ')"
        FAIL=$((FAIL + 1))
    fi
}

skip() {
    local name="$1"
    local reason="$2"
    printf "  [SKIP] %-26s (%s)\n" "$name" "$reason"
    SKIP=$((SKIP + 1))
}

echo "=== 1. Functional CLI & Config Smoke Tests ==="
check "zsh interactive load"     zsh -i -c "exit 0"
check "fzf --zsh"                bash -c "fzf --zsh >/dev/null"
check "fzf --filter"             bash -c 'printf "alpha\nbeta\n" | fzf --filter=alp | grep -qx alpha'
check "rg + .rgignore"           bash -c "rg -l stow \"$REPO_ROOT/README.md\" >/dev/null"
check "eza"                      eza -la --icons=always "$REPO_ROOT"
check "batcat"                   batcat --paging=never --line-range :5 "$REPO_ROOT/README.md"
check "jq"                       bash -c 'echo "{\"a\":1}" | jq -e .a'
check "yq"                       bash -c 'printf "a: 1\n" | yq -e .a'
check "jless --version"          jless --version
check "git + delta"              bash -c 'printf "diff --git a/f b/f\n--- a/f\n+++ b/f\n@@ -1 +1 @@\n-old\n+new\n" | delta >/dev/null'
check "lazygit --version"        lazygit --version
check "nvim --headless +q"       nvim --headless +q
check "tmux config & session"    bash -c "tmux -L dotfiles-smoke new-session -d -s test && tmux -L dotfiles-smoke ls | grep -q test && tmux -L dotfiles-smoke kill-server"
check "tpm installed"            test -d "$HOME/.tmux/plugins/tpm"
check "podman info (rootless)"   podman info --format "{{.Host.OS}}"
check "gcloud --version"         gcloud --version
check "kubectl --client"         kubectl version --client
check "kubectx --help"           kubectx --help
check "k9s version"              k9s version --short
check "gh --version"             gh --version
check "age roundtrip"            bash -c 'k=$(mktemp -u); trap "rm -f $k" EXIT; age-keygen -o "$k" 2>/dev/null && pub=$(grep public "$k" | awk "{print \$NF}") && echo hi | age -r "$pub" | age -d -i "$k" | grep -qx hi'
check "gpg --version"            gpg --version
check "gpg-agent.conf perms"     bash -c '[[ $(stat -c %a ~/.gnupg) == 700 && $(stat -c %a ~/.gnupg/gpg-agent.conf) == 600 ]]'
check "passage wrapper"          test -x "$HOME/.local/bin/passage"
check "kitty --version"          kitty --version
check "nerd fonts installed"     bash -c "fc-list | grep -qi HackNerdFont"

KITTY_SOCK=$(ls /tmp/mykitty* 2>/dev/null | head -n 1 || true)
if [ -n "$KITTY_SOCK" ]; then
    check "kitty remote control" kitten @ --to "unix:$KITTY_SOCK" ls
else
    skip "kitty remote control" "no running kitty socket in /tmp/mykitty*"
fi

echo ""
echo "Smoke summary: $PASS passed, $FAIL failed, $SKIP skipped"

TEST_RC=0
if [ "$SKIP_TESTS" = false ]; then
    echo ""
    echo "=== 2. Dotfiles Unit Test Suite (tests/) ==="
    (cd "$REPO_ROOT" && python3 -m unittest discover -s tests) || TEST_RC=$?
fi

if [ "$FAIL" -ne 0 ] || [ "$TEST_RC" -ne 0 ]; then
    exit 1
fi
exit 0
