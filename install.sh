#!/bin/bash
# Code Beacon installer: no admin password needed.
#   ./install.sh                     install and start at login
#   ./install.sh --build             compile from source instead of using the bundled app (needs Xcode Command Line Tools)
#   ./install.sh --folder ~/Code     tell it which folder holds your projects (otherwise it detects this)
set -e
cd "$(dirname "$0")"

APP="$HOME/Library/Application Support/CodeBeacon"
LABEL="com.codebeacon.widget"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
BUILD=0; FOLDER=""
while [ $# -gt 0 ]; do
  case "$1" in
    --build) BUILD=1 ;;
    --folder) FOLDER="$2"; shift ;;
    *) echo "Unknown option: $1"; exit 1 ;;
  esac
  shift
done

major=$(sw_vers -productVersion | cut -d. -f1)
if [ "$major" -lt 13 ]; then echo "Code Beacon needs macOS 13 or newer (you have $(sw_vers -productVersion))."; exit 1; fi

if [ ! -d "$HOME/Library/Application Support/Claude/claude-code-sessions" ]; then
  echo "Note: I can't find any Claude Code chats yet. Open the Claude desktop app, use the Code tab at least once,"
  echo "      then the widget will start filling in."
fi

mkdir -p "$APP" "$HOME/Library/LaunchAgents"

# Stop an older copy first
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
pkill -x CodeBeacon 2>/dev/null || true

[ -f CodeBeacon ] || BUILD=1     # a source checkout has no prebuilt binary: compile it
if [ "$BUILD" = 1 ]; then
  command -v swiftc >/dev/null || { echo "swiftc not found. Run:  xcode-select --install   then try again."; exit 1; }
  echo "Compiling…"
  swiftc -O CodeBeacon.swift -o "$APP/CodeBeacon"
else
  rm -f "$APP/CodeBeacon"        # a fresh file, never an in-place overwrite: macOS kills a signed binary that was rewritten in place
  cp CodeBeacon "$APP/CodeBeacon"
fi
chmod +x "$APP/CodeBeacon"
xattr -cr "$APP/CodeBeacon" 2>/dev/null || true      # removes the "downloaded from the internet" flag
codesign -s - --force "$APP/CodeBeacon" >/dev/null 2>&1 || true

if [ -n "$FOLDER" ]; then
  defaults write CodeBeacon projectsRoot "$FOLDER"
  echo "Projects folder set to: $FOLDER"
fi

cat > "$PLIST" <<PLISTEOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>$APP/CodeBeacon</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
</dict>
</plist>
PLISTEOF

if [ "$NO_LAUNCH" != "1" ]; then
  launchctl bootstrap "gui/$(id -u)" "$PLIST"
  echo ""
  echo "Code Beacon is running (look at the right edge of your screen and for 🔔⚡ in the menu bar)."
  echo "It will start by itself every time you log in."
  echo "If macOS asks to let CodeBeacon access your Documents folder, click Allow. That is only for the Storage tab."
else
  echo "Installed (not launched)."
fi
