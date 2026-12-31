#!/bin/bash
# Packs build/Updraft.app into build/Updraft.dmg. Run scripts/build_app.sh first.
set -euo pipefail
cd "$(dirname "$0")/.."
codesign --verify --strict build/Updraft.app
stage=$(mktemp -d); trap 'rm -rf "$stage"' EXIT
ditto build/Updraft.app "$stage/Updraft.app"
ln -s /Applications "$stage/Applications"
rm -f build/Updraft.dmg
hdiutil create -volname Updraft -srcfolder "$stage" -format UDZO -ov build/Updraft.dmg
hdiutil verify build/Updraft.dmg
