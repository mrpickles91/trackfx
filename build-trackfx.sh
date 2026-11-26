#!/bin/sh
# Builds ./trackfx (Apple Silicon) with Info.plist embedded (needed for Bluetooth permission).
set -e
cd "$(dirname "$0")"
swiftc -O -target arm64-apple-macos13 trackfx.swift -o trackfx.new \
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker Info.plist
codesign -s - -f -i local.trackfx trackfx.new 2>/dev/null
mv -f trackfx.new trackfx
echo "built ./trackfx"
