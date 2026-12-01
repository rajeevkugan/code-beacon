#!/bin/bash
# Removes Code Beacon completely.
LABEL="com.codebeacon.widget"
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
pkill -x CodeBeacon 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/$LABEL.plist"
rm -rf "$HOME/Library/Application Support/CodeBeacon"
defaults delete CodeBeacon 2>/dev/null || true
echo "Code Beacon removed."
