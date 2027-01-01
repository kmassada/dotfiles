#!/usr/bin/env bash
# Creates an atomic, read-only SQLite snapshot of macOS WhatsApp Desktop's
# ChatStorage.sqlite into ~/.local/share/whatsapp-readonly/ChatStorage.sqlite.
set -euo pipefail

SRC="$HOME/Library/Group Containers/group.net.whatsapp.WhatsApp.shared/ChatStorage.sqlite"
DST_DIR="$HOME/.local/share/whatsapp-readonly"
DST="$DST_DIR/ChatStorage.sqlite"
TMP="$DST_DIR/ChatStorage.sqlite.tmp"

mkdir -p "$DST_DIR"
chmod 700 "$DST_DIR"
rm -f "$TMP"

/usr/bin/sqlite3 -readonly "$SRC" ".timeout 5000" ".backup '$TMP'"
chmod 600 "$TMP"
mv -f "$TMP" "$DST"

echo "Snapshot updated: $DST"
