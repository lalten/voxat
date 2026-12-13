#!/bin/bash
# Installs the driver and restarts CoreAudio. Run with sudo.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="/Library/Audio/Plug-Ins/HAL/VoxatMic.driver"
rm -rf "$DEST"
cp -R "$ROOT/build/VoxatMic.driver" "$DEST"
chown -R root:wheel "$DEST"
killall coreaudiod || true
echo "Installed. CoreAudio restarted."
