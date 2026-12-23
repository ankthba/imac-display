#!/bin/bash
# Builds both apps into ./build. The receiver targets Catalina on Intel (and runs natively here for tests).
set -euo pipefail
cd "$(dirname "$0")"; rm -rf build; mkdir build
make_app() { # name, bundle id, executable, minimum macOS, extra plist
  local c="build/$1.app/Contents"; mkdir -p "$c/MacOS"
  cat > "$c/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>$1</string><key>CFBundleIdentifier</key><string>$2</string><key>CFBundleExecutable</key><string>$3</string>
<key>CFBundlePackageType</key><string>APPL</string><key>CFBundleVersion</key><string>1</string><key>CFBundleShortVersionString</key><string>1.0</string>
<key>LSMinimumSystemVersion</key><string>$4</string><key>NSHighResolutionCapable</key><true/>
<key>NSLocalNetworkUsageDescription</key><string>Connects your MacBook and iMac to each other.</string>
<key>NSBonjourServices</key><array><string>_imacdisplay._tcp</string></array>
</dict></plist>
P
}
F="-fobjc-arc -O2 -Wall -Wno-unused-parameter -Isrc -framework Cocoa -framework Network -framework Security -framework VideoToolbox -framework CoreMedia -framework CoreVideo -framework IOKit"
make_app "iMac Display Sender" local.imacdisplay.sender sender 14.0
make_app "iMac Display Receiver" local.imacdisplay.receiver receiver 10.15
clang $F -arch arm64 -mmacosx-version-min=14.0 src/Common.m src/Sender.m -framework ScreenCaptureKit -framework CoreAudio -framework CoreGraphics -o "build/iMac Display Sender.app/Contents/MacOS/sender"
clang $F -arch x86_64 -arch arm64 -mmacosx-version-min=10.15 src/Common.m src/Receiver.m -framework Metal -framework QuartzCore -framework AVFoundation -o "build/iMac Display Receiver.app/Contents/MacOS/receiver"
# A stable signature keeps macOS from asking for Screen Recording again after each rebuild.
ID=$(security find-identity -v -p codesigning | awk '/Apple Development/{print $2; exit}')
codesign -f -s "${ID:--}" "build/iMac Display Sender.app"
codesign -f -s - "build/iMac Display Receiver.app"
echo built
