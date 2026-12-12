#!/bin/bash
# Installs the driver and restarts CoreAudio. Run with sudo.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="/Library/Audio/Plug-Ins/HAL/DenoiseMic.driver"
rm -rf "$DEST"
cp -R "$ROOT/build/DenoiseMic.driver" "$DEST"
chown -R root:wheel "$DEST"
killall coreaudiod || true
echo "Installed. CoreAudio restarted."
