#!/bin/bash
set -eu
cd "$(dirname "$0")"
app=build/VoiceMemoExport.app
mkdir -p "$app/Contents/MacOS"
cp Info.plist "$app/Contents/"
swiftc -target arm64-apple-macosx26.0 -parse-as-library -module-cache-path "$PWD/build/cache" VoiceMemoExport.swift -o "$app/Contents/MacOS/VoiceMemoExport"
codesign --force --sign - --options runtime "$app"
codesign --verify --strict --verbose "$app"
