#!/bin/bash
# Builds Ampli (build.sh) and installs it as /Applications/Ampli.app, replacing and
# relaunching a running copy. The running copy is quit first: replacing the bundle of a
# running app leaves it executing the old binary.
set -euo pipefail
cd "$(dirname "$0")"

./build.sh
pkill -x Ampli && while pgrep -xq Ampli; do sleep 0.1; done || true
rm -rf /Applications/Ampli.app
ditto .build/Ampli.app /Applications/Ampli.app
# With Launch at Login on, macOS sometimes refuses to open the just-replaced app for a
# moment (error -600): retry.
for attempt in 1 2 3 4 5; do open /Applications/Ampli.app 2>/dev/null && break; sleep 1; done
pgrep -xq Ampli || { echo "Ampli did not start" >&2; exit 1; }
echo "installed and launched /Applications/Ampli.app"
