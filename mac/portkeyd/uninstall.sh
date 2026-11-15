#!/bin/bash
# Removes portkeyd. AWDL is brought back up as it stops.
set -euo pipefail
sudo launchctl bootout system/local.portkey.portkeyd 2>/dev/null || true
sudo rm -f /Library/LaunchDaemons/local.portkey.portkeyd.plist /usr/local/libexec/portkeyd /var/run/portkeyd.sock
sudo ifconfig awdl0 up || true
echo "portkeyd removed"
