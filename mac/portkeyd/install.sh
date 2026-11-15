#!/bin/bash
# Fallback only: installs portkeyd by hand if registering it from Portkey Host Settings is refused. Run: ./install.sh
set -euo pipefail
cd "$(dirname "$0")"
UID_ALLOWED=$(id -u)
echo "Building portkeyd…"
swiftc -O main.swift -o /tmp/portkeyd.build
echo "Installing (needs your password)…"
sudo install -d -o root -g wheel -m 755 /usr/local/libexec
sudo install -o root -g wheel -m 755 /tmp/portkeyd.build /usr/local/libexec/portkeyd
rm -f /tmp/portkeyd.build
sudo tee /Library/LaunchDaemons/local.portkey.portkeyd.plist >/dev/null <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>local.portkey.portkeyd</string>
  <key>ProgramArguments</key><array><string>/usr/local/libexec/portkeyd</string><string>${UID_ALLOWED}</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>/var/log/portkeyd.log</string>
  <key>StandardErrorPath</key><string>/var/log/portkeyd.log</string>
</dict></plist>
PLIST
sudo chown root:wheel /Library/LaunchDaemons/local.portkey.portkeyd.plist
sudo chmod 644 /Library/LaunchDaemons/local.portkey.portkeyd.plist
sudo launchctl bootout system/local.portkey.portkeyd 2>/dev/null || true
sudo launchctl bootstrap system /Library/LaunchDaemons/local.portkey.portkeyd.plist
sleep 1
ls -l /var/run/portkeyd.sock && echo "portkeyd installed and running (log: /var/log/portkeyd.log)"
