#!/usr/bin/env bash
# Upload the emergency page to Cloudflare. Visitors see nothing until failover.ps1 turns it on.
# Run after changing index.html, exhibits.html, an image or cloudflare/worker.js.
# Laptop: set CF_TOKEN from the key file first. Cloud session: the network adds the key itself.
set -euo pipefail
cd "$(dirname "$0")/.."
api=https://api.cloudflare.com/client/v4
auth="Authorization: Bearer ${CF_TOKEN:-proxy-injected}"
account=$(curl -sS -m 20 -H "$auth" "$api/zones?name=jet.furniture" | grep -oE '"account":\{"id":"[0-9a-f]{32}' | grep -oE '[0-9a-f]{32}$')
curl -sS -m 60 -X PUT -H "$auth" "$api/accounts/$account/workers/scripts/jet-outage-page" \
  -F 'metadata={"main_module":"worker.js","compatibility_date":"2026-12-01"};type=application/json' \
  -F 'worker.js=@cloudflare/worker.js;filename=worker.js;type=application/javascript+module' \
  -F './index.html=@index.html;filename=./index.html;type=text/plain' \
  -F './logo.svg=@logo.svg;filename=./logo.svg;type=text/plain' \
  -F './puppy.jpg=@puppy.jpg;filename=./puppy.jpg;type=application/octet-stream' \
  -F './exhibits.html=@exhibits.html;filename=./exhibits.html;type=text/plain' \
  -F './exhibits-logo.png=@exhibits-logo.png;filename=./exhibits-logo.png;type=application/octet-stream' \
  | grep -oE '"success": ?(true|false)|"message": ?"[^"]*"'
