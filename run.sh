#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"

pkill -f Bloom || true
swift build

mkdir -p Bloom.app/Contents/MacOS Bloom.app/Contents/Resources
cp .build/debug/Bloom Bloom.app/Contents/MacOS/Bloom
cp Sources/Bloom/Info.plist Bloom.app/Contents/Info.plist
if [ -f Assets/AppIcon.icns ]; then
  cp Assets/AppIcon.icns Bloom.app/Contents/Resources/AppIcon.icns
fi
SIGN_IDENTITY="-"
if security find-identity -v -p codesigning | grep -q '"BloomDev"'; then
  SIGN_IDENTITY="BloomDev"
fi
codesign --force --deep --sign "$SIGN_IDENTITY" Bloom.app

rm -f /tmp/bloom.log
open -n --stdout /tmp/bloom.log --stderr /tmp/bloom.log "$PWD/Bloom.app"
tail -f /tmp/bloom.log
