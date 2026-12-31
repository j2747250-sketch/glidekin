#!/bin/bash
# Double-click me once. Builds Glidekin, copies it to ~/Applications and opens it.
# Nothing is installed if the build fails. The log is saved in build/report/install.txt.
cd "$(dirname "$0")" || exit 1
mkdir -p build/report
{
  sw_vers; uname -m; xcode-select -p; swift --version
  scripts/build_app.sh --install
  code=$?; echo "exit $code"
} > >(tee build/report/install.txt) 2>&1
sleep 1
if grep -q '^exit 0$' build/report/install.txt; then
  echo; echo "Glidekin is installed. Look for the two cursors in the menu bar."
else
  echo; echo "The build didn't finish, so nothing was installed. Go back to Claude and say it's done; the log has the details."
fi
