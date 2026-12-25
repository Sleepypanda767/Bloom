#!/bin/bash
set -e

REPO="Sleepypanda767/Bloom"
TMP_ZIP="/tmp/Bloom.zip"

echo "Downloading Bloom..."
curl -fsSL "https://github.com/$REPO/releases/latest/download/Bloom.zip" -o "$TMP_ZIP"

echo "Installing to /Applications/Bloom.app..."
pkill -x Bloom 2>/dev/null || true
rm -rf /Applications/Bloom.app
ditto -x -k "$TMP_ZIP" /Applications
rm -f "$TMP_ZIP"

# Strip any quarantine/extended attributes so macOS opens cleanly without cert prompts
xattr -cr /Applications/Bloom.app

echo "Launching Bloom..."
open /Applications/Bloom.app
echo "Bloom installed."
