#!/usr/bin/env bash
# Build the helper, install it to ~/.local/bin, and link the plugin into DMS.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
cargo build --release --manifest-path "$here/helper/Cargo.toml"
install -Dm755 "$here/helper/target/release/dms-docker" "$HOME/.local/bin/dms-docker"
dest="$HOME/.config/dms/plugins/dmsDocker"
[ "$here" = "$(readlink -f "$dest" 2>/dev/null || true)" ] || ln -sfn "$here" "$dest"
if command -v dms >/dev/null; then
    dms ipc call plugin-scan scan >/dev/null || true
    sleep 1  # the scan finishes asynchronously
    dms ipc call plugins enable dmsDocker || true
fi
echo ">> done. Add “Docker” to a bar in Settings → Widgets."
