#!/bin/bash
set -euo pipefail
rm -rf /Library/Audio/Plug-Ins/HAL/VoxatMic.driver
killall coreaudiod || true
echo "Uninstalled."
