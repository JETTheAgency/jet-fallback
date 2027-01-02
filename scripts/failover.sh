#!/usr/bin/env bash
# The emergency page switch for bash: cloud sessions, or any machine with curl and jq.
# Same behavior as failover.ps1, which explains how and why. Change both together, and run
# scripts/test-failover.sh after.
#
#   scripts/failover.sh jetexhibits.com on|off|status|test [--dry-run]
#
# Key: a "JET Operations" cloud session needs nothing, the network adds it. Elsewhere set CF_TOKEN.
set -euo pipefail

domain=${1:-}; mode=${2:-}; dry=""
[ "${3:-}" = "--dry-run" ] && dry=1
die() { echo "$*" >&2; exit 1; }
case "$domain" in jettheagency.com|jet.furniture|jetexhibits.com) ;; *) die "Use: failover.sh jettheagency.com|jet.furniture|jetexhibits.com on|off|status|test [--dry-run]" ;; esac
case "$mode" in on|off|status|test) ;; *) die "Mode must be on, off, status or test." ;; esac
[ -z "${3:-}" ] || [ -n "$dry" ] || die "Unknown option: $3"

api=https://api.cloudflare.com/client/v4
worker=jet-outage-page
grey=""; [ "$domain" = jetexhibits.com ] && grey=1
test_name="outage-test.$domain"
test_comment="jet-outage-page test"

cf() { # method path [json]
  local out args=(-sS -m 20 -X "$1" -H "Authorization: Bearer ${CF_TOKEN:-proxy-injected}" -H "content-type: application/json")
  [ -n "${3:-}" ] && args+=(-d "$3")
  out=$(curl "${args[@]}" "$api$2") || { echo "No answer from Cloudflare on $1 $2" >&2; return 1; }
  if [ "$(jq -r .success <<<"$out" 2>/dev/null)" != true ]; then
    echo "Cloudflare error on $1 $2: $(jq -c .errors <<<"$out" 2>/dev/null || echo unreadable)" >&2; return 1
  fi
  jq -c .result <<<"$out"
}

status=$(cf GET /user/tokens/verify | jq -r .status)
[ "$status" = active ] || die "Cloudflare key status is '$status', not active."
zone=$(cf GET "/zones?name=$domain" | jq -r '.[0].id // empty')
[ -n "$zone" ] || die "Zone $domain is not visible to this key. Check the key's zone list."

records() { cf GET "/zones/$zone/dns_records?name=$1" | jq -c '[.[]|select(.type=="A" or .type=="AAAA" or .type=="CNAME")]'; }
get_routes() { cf GET "/zones/$zone/workers/routes"; }

show_state() {
  local r n
  r=$(get_routes)
  jq -r --arg w "$worker" --arg d "$domain" '[.[]|select(.script==$w)] | if length==0 then "\($d) : emergency page is OFF, visitors get the real site." else .[]|"\($d) : emergency page answers on \(.pattern)" end' <<<"$r"
  [ -n "$grey" ] || return 0
  for n in "$domain" "www.$domain"; do
    r=$(records "$n")
    jq -r --arg n "$n" '.[]|"\($n) : cloud is \(if .proxied then "orange (through Cloudflare)" else "grey (straight to Vercel)" end), \(.type) \(.content)"' <<<"$r"
  done
}

set_cloud() { # true = orange, false = grey
  local n recs id word body
  if [ "$1" = true ]; then word=orange; body='{"proxied":true}'; else word=grey; body='{"proxied":false,"ttl":60}'; fi
  for n in "$domain" "www.$domain"; do
    recs=$(records "$n") || return 1
    for id in $(jq -r --argjson want "$1" '.[]|select(.proxied==$want)|.id' <<<"$recs"); do echo "Cloud already $word : $n"; done
    for id in $(jq -r --argjson want "$1" '.[]|select(.proxied!=$want)|.id' <<<"$recs"); do
      if [ -n "$dry" ]; then echo "[DryRun] Would turn the cloud $word : $n"; continue; fi
      cf PATCH "/zones/$zone/dns_records/$id" "$body" >/dev/null || return 1
      echo "Cloud turned $word : $n"
    done
  done
}

if [ "$mode" = status ]; then show_state; exit 0; fi
routes=$(get_routes)

if [ "$mode" = off ]; then
  while read -r id pattern; do
    [ -n "$id" ] || continue
    if [ -n "$dry" ]; then echo "[DryRun] Would remove $pattern"; continue; fi
    cf DELETE "/zones/$zone/workers/routes/$id" >/dev/null
    echo "Removed $pattern"
  done < <(jq -r --arg w "$worker" '.[]|select(.script==$w)|"\(.id) \(.pattern)"' <<<"$routes")
  if [ -n "$grey" ]; then
    set_cloud false
    recs=$(records "$test_name")
    for id in $(jq -r --arg c "$test_comment" '.[]|select(.comment==$c)|.id' <<<"$recs"); do
      if [ -n "$dry" ]; then echo "[DryRun] Would remove the spare name $test_name"; continue; fi
      cf DELETE "/zones/$zone/dns_records/$id" >/dev/null
      echo "Removed the spare name $test_name"
    done
  fi
  [ -n "$dry" ] || show_state
  exit 0
fi

# Look at everything before changing anything, so a clash never leaves the switch half on.
before='[]'
for n in "$domain" "www.$domain"; do
  recs=$(records "$n")
  before=$(jq -c --argjson r "$recs" '. + $r' <<<"$before")
  [ "$(jq length <<<"$recs")" -gt 0 ] || die "$n has no A, AAAA or CNAME record in Cloudflare. Nothing was changed."
  if [ -z "$grey" ] && [ "$(jq '[.[]|select(.proxied|not)]|length' <<<"$recs")" -gt 0 ]; then
    die "$n is not behind Cloudflare's orange cloud, so the page cannot answer there. Turn the cloud on in Cloudflare DNS first."
  fi
done
if [ "$mode" = test ] && [ -n "$grey" ]; then want=("https://$test_name/*")
elif [ "$mode" = test ]; then want=("https://$domain/outage-page-test*")
else want=("https://$domain/*" "https://www.$domain/*" "http://$domain/*" "http://www.$domain/*"); fi
for p in "${want[@]}"; do
  clash=$(jq -r --arg p "$p" --arg w "$worker" '.[]|select(.pattern==$p and .script!=$w)|.script // "none"' <<<"$routes")
  [ -z "$clash" ] || die "$p is already used by worker '$clash'. Nothing was changed."
done
spare='[]'
if [ "$mode" = test ] && [ -n "$grey" ]; then
  spare=$(records "$test_name")
  [ "$(jq --arg c "$test_comment" '[.[]|select(.comment!=$c)]|length' <<<"$spare")" = 0 ] || die "$test_name already exists and is not ours. Nothing was changed."
fi

if [ -n "$grey" ] && [ -z "$dry" ]; then
  # A record of how things were, for a person to read. "off" does not need it.
  mkdir -p "$HOME/.claude/outage-switch"
  file="$HOME/.claude/outage-switch/$domain-$(date +%Y%m%d-%H%M%S).json"
  jq -n --argjson records "$before" --argjson routes "$routes" '{records:$records,routes:$routes}' >"$file"
  echo "Saved how it was: $file"
fi

half() { die "STOPPED HALF WAY. Run the same command again to finish, or 'off' to undo. Both are safe."; }
for p in "${want[@]}"; do
  if [ "$(jq --arg p "$p" '[.[]|select(.pattern==$p)]|length' <<<"$routes")" -gt 0 ]; then echo "Already on: $p"; continue; fi
  if [ -n "$dry" ]; then echo "[DryRun] Would add $p"; continue; fi
  cf POST "/zones/$zone/workers/routes" "$(jq -nc --arg p "$p" --arg w "$worker" '{pattern:$p,script:$w}')" >/dev/null || half
  echo "Added $p"
done
if [ -n "$grey" ] && [ "$mode" = on ]; then set_cloud true || half; fi
if [ -n "$grey" ] && [ "$mode" = test ] && [ "$(jq length <<<"$spare")" = 0 ]; then
  # 192.0.2.1 is a reserved dummy address. The worker answers, so nothing ever connects to it.
  if [ -n "$dry" ]; then echo "[DryRun] Would add the spare name $test_name"
  else
    cf POST "/zones/$zone/dns_records" "$(jq -nc --arg n "$test_name" --arg c "$test_comment" '{type:"A",name:$n,content:"192.0.2.1",proxied:true,comment:$c}')" >/dev/null || half
    echo "Added the spare name $test_name"
  fi
fi
[ -n "$dry" ] || show_state
