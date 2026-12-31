#!/bin/bash
# Core tests. Needs only Swift; uses python3 for the streaming tests when it is available.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build --product glidekin-checks
if command -v python3 >/dev/null && python3 -c '' 2>/dev/null; then
  port_file=$(mktemp); python3 scripts/mock_provider.py >"$port_file" & mock=$!
  trap 'kill $mock 2>/dev/null; rm -f "$port_file"' EXIT
  for _ in $(seq 50); do [ -s "$port_file" ] && break; sleep 0.1; done
  export GLIDEKIN_MOCK_URL="http://127.0.0.1:$(cat "$port_file")/v1"
fi
"$(swift build --show-bin-path)/glidekin-checks"
