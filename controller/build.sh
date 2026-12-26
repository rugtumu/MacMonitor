#!/bin/zsh
# Builds "build/MacMonitor Server.app" from main.swift. No Xcode project needed.
set -euo pipefail
cd "$(dirname "$0")"

APP="build/MacMonitor Server.app"

rm -rf "$APP" build/AppIcon.iconset
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" build/AppIcon.iconset

swiftc -O -swift-version 5 -parse-as-library main.swift Ports.swift PortsView.swift -o "$APP/Contents/MacOS/MacMonitorServer"
"$APP/Contents/MacOS/MacMonitorServer" --render-icon build/AppIcon.iconset
iconutil -c icns build/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"
cp Info.plist "$APP/Contents/Info.plist"
cp ../server/macmonitor_server.py "$APP/Contents/Resources/"  # bundled; rebuild after editing the server
codesign --force --sign - "$APP" >/dev/null

echo "Built: $(pwd)/$APP"
