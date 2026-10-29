#!/bin/bash
# Starts rd-server at login and again if it stops. Logs: ~/Library/Logs/remote-desk.log
# rd-server itself needs Screen Recording and Accessibility (System Settings → Privacy & Security),
# and again after every rebuild: a new build is a new app to macOS.
set -euo pipefail
cd "$(dirname "$0")"
label=local.remote-desk.server
plist="$HOME/Library/LaunchAgents/$label.plist"
mkdir -p "$HOME/Library/LaunchAgents"
cat > "$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key><array><string>$PWD/rd-server</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>5</integer>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardOutPath</key><string>$HOME/Library/Logs/remote-desk.log</string>
  <key>StandardErrorPath</key><string>$HOME/Library/Logs/remote-desk.log</string>
</dict></plist>
PLIST
launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$plist"
echo "rd-server starts at login now (log: ~/Library/Logs/remote-desk.log)"
