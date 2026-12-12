#!/bin/bash
set -euo pipefail
rm -rf /Library/Audio/Plug-Ins/HAL/DenoiseMic.driver
killall coreaudiod || true
echo "Uninstalled."
