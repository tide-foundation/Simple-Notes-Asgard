#!/usr/bin/env bash
# Start the Notes app at http://localhost:3000 (after ./scripts/init.sh has run once).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

if [ ! -f server/appsettings.Tide.json ] || [ ! -f client/src/tidecloak.json ]; then
  echo "Not set up yet. Run ./scripts/init.sh first." >&2
  exit 1
fi

# Rebuild the web client so the server serves the current page.
( cd client && npm run build --silent )
exec dotnet run --project server --urls http://localhost:3000
