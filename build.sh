#!/bin/sh
# Builds one app that runs on both Macs: build/iMacDisplay.app (and a .zip to copy to the iMac).
set -e
cd "$(dirname "$0")"
app=build/iMacDisplay.app
mkdir -p $app/Contents/MacOS
for arch in arm64 x86_64; do
    swiftc -O -target $arch-apple-macos11.0 -import-objc-header private.h main.swift -o build/$arch
done
lipo -create build/arm64 build/x86_64 -output $app/Contents/MacOS/iMacDisplay
cp Info.plist $app/Contents/
codesign -f -s - $app
ditto -c -k --keepParent $app build/iMacDisplay.zip
echo "built $app"
