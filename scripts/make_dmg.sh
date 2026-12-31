#!/bin/bash
# Packs build/Glidekin.app into build/Glidekin.dmg. Run scripts/build_app.sh first.
set -euo pipefail
cd "$(dirname "$0")/.."
codesign --verify --strict build/Glidekin.app
stage=$(mktemp -d); trap 'rm -rf "$stage"' EXIT
ditto build/Glidekin.app "$stage/Glidekin.app"
ln -s /Applications "$stage/Applications"
rm -f build/Glidekin.dmg
hdiutil create -volname Glidekin -srcfolder "$stage" -format UDZO -ov build/Glidekin.dmg
hdiutil verify build/Glidekin.dmg
