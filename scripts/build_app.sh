#!/bin/bash
# Builds and signs build/Glidekin.app. Usage: scripts/build_app.sh [--install]
set -euo pipefail
cd "$(dirname "$0")/.."
command -v swift >/dev/null && xcrun --find swiftc >/dev/null 2>&1 || { echo "Apple's Command Line Tools are missing. Run: xcode-select --install"; exit 1; }
# GLIDEKIN_ARCHS="arm64 x86_64" makes a universal build (needs full Xcode).
FLAGS=(-c release); for a in ${GLIDEKIN_ARCHS:-}; do FLAGS+=(--arch "$a"); done
swift build "${FLAGS[@]}" --product Glidekin
BIN="$(swift build "${FLAGS[@]}" --show-bin-path)/Glidekin"
APP="build/Glidekin.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Resources/AppIcon.icns LICENSE THIRD_PARTY_LICENSES.txt "$APP/Contents/Resources/"
cp "$BIN" "$APP/Contents/MacOS/Glidekin"
cat > "$APP/Contents/Info.plist" <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>dev.glidekin.mac</string>
<key>CFBundleName</key><string>Glidekin</string>
<key>CFBundleExecutable</key><string>Glidekin</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.3.2</string>
<key>CFBundleVersion</key><string>5</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
<key>NSHighResolutionCapable</key><true/>
<key>NSMicrophoneUsageDescription</key><string>Glidekin listens to your requests while the microphone button is on.</string>
<key>NSSpeechRecognitionUsageDescription</key><string>Glidekin turns your speech into requests.</string>
</dict></plist>
P
# macOS ties permissions to the signature. A stable identity keeps them across rebuilds.
ID="${GLIDEKIN_SIGN_ID:-$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Glidekin Local[^"]*\|Apple Development[^"]*\)".*/\1/p' | head -1)}"
if [ -z "$ID" ]; then
  ID="-"
  echo "NOTE: signing ad hoc. After each rebuild macOS will ask for permissions again. README explains the one-time fix."
fi
codesign --force --sign "$ID" --identifier dev.glidekin.mac "$APP"
codesign --verify --strict "$APP"
echo "Built $APP (signed: $ID)"
if [ "${1:-}" = "--install" ]; then
  # Draw the interface and simulate typing before replacing a working copy. Needs no permissions.
  mkdir -p build/report; rm -f build/report/glidekin-*
  "$APP/Contents/MacOS/Glidekin" --smoke "$PWD/build/report" || true
  if grep -q "smoke ok" build/report/glidekin-smoke.txt 2>/dev/null; then echo "Interface check passed"; else echo "Interface check FAILED; not installing"; exit 1; fi
  pkill -x "Glidekin|Updraft" 2>/dev/null && sleep 1 || true      # otherwise "open" would just bring back the old version
  mkdir -p "$HOME/Applications"; ditto "$APP" "$HOME/Applications/Glidekin.app"
  echo "Installed to ~/Applications/Glidekin.app"; open "$HOME/Applications/Glidekin.app"
fi
