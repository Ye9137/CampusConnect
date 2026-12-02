#!/bin/zsh
set -euo pipefail
src="${0:A:h}/source"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
app="$work/DesktopTests.app/Contents"
mkdir -p "$app/MacOS" "$app/Resources"
cp "$src"/{Portal*.js,MacDesktop.js} "$src/../../Windows/source/"{Desktop.html,Portal*.js} "$app/Resources/"
xcrun swiftc -swift-version 5 -D DESKTOP_TESTS "$src"/{Core,WiFi,WiredAuthentication,Connectivity,CampusProxy,Portal,App,MacDesktop,DesktopTests}.swift -o "$app/MacOS/DesktopTests"
"$app/MacOS/DesktopTests"
