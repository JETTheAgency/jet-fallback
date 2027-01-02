#!/usr/bin/env bash
# JET uptime check. Runs on a GitHub Actions schedule (see .github/workflows/uptime.yml).
# DOWN means: connection failure/timeout, or HTTP 5xx after retries. 4xx counts as UP,
# because a Cloudflare bot challenge or an auth wall proves the site is reachable.
# Alerts are EMAIL via Resend (Jay, 2026-12-31: phone pushes are for emergencies only): once
# on the down transition, a reminder every hour
# while still down, and once on recovery.
set -uo pipefail

SITES=(
  "https://jettheagency.com"
  "https://jet.furniture"
  "https://jetexhibits.com"
  # Also /booths: it reads from Sanity, so it can fail while the home page is fine.
  "https://jetexhibits.com/booths"
  "https://jet-crm-sepia.vercel.app"
  "https://sonar.jet.events"
  "https://jet-ops-hub.vercel.app"
  "https://compass.jet.events"
  "https://jetestimatebuilder.netlify.app"
  "https://scribe.jet.events"
  "https://jet-bematrix-calc.netlify.app"
  "https://sage.jet.events"
  "https://jet-command-center-production.up.railway.app"
  "https://coda.jet.events"
  # Not a site: the lead-pipeline canary's dead man's switch. It answers 200
  # while the canary's last fully clean run is recent and 503 once that goes
  # stale, has never happened, or cannot be read. It is here rather than in an
  # email because the canary is deliberately silent when healthy, so this is
  # the only thing that can tell "the lead pipeline is fine" apart from "the
  # thing watching it died". A 5xx is DOWN and a timeout is DOWN, which is
  # exactly the pair of failures worth hearing about. Loop L222.
  "https://jet-command-center-production.up.railway.app/api/lead-canary/health"
  # Not a site: the ops-watchdog scheduler's dead man's switch, same shape and same
  # reason as the lead-canary probe above. It answers 200 while the hourly cron has
  # stamped ops_watchdog_last_run within the last ~2h15m and 503 once that goes stale,
  # has never happened, or cannot be read. It replaces the ops-watchdog weekly
  # Monday all-clear email, which existed only to prove the same thing on a timer.
  # Loop L222, row C5 of the 2026-08-29 notification load audit.
  "https://msuhogoehzpixcnmsbzb.supabase.co/functions/v1/ops-watchdog"
  # Not a site: the Ops Hub SOP sync watchdog's dead man's switch, same shape
  # and same reason as the two probes above. The 07:30 Pacific watchdog emails
  # Jay a RED when the nightly SOP sync does not go through and is silent when
  # it does, so this is the only thing that can tell "the sync is fine" apart
  # from "the watchdog died". It answers 200 while the watchdog finished a run
  # within the last 26 hours and 503 once that goes stale, has never happened,
  # or cannot be read. Brain loop L384, jet-ops-hub PR #211.
  "https://jet-ops-hub.vercel.app/api/sync-sops/health"
  # Not a page, a static asset: jet.furniture served a 429 with a 7-day
  # Cache-Control on 2026-09-01, and Cloudflare cached and re-served that 429
  # for days while the homepage itself kept answering 200, unstyled. A
  # page-level check alone cannot see that failure, because 4xx counts as UP
  # for every other target here. This one target must answer 200 exactly, so
  # a cached error under it is caught in minutes, not days. L249.
  "https://jet.furniture/wp-content/themes/flatsome/assets/css/flatsome.css"
)
if [ -n "${EXTRA_URL:-}" ]; then SITES+=("$EXTRA_URL"); fi

UA="Mozilla/5.0 (compatible; JET-uptime; +https://github.com/jta333/jet-fallback)"

# What an alert calls a target. Everything here is a site, and its URL says so
# on a phone screen, with one exception: the canary health probe is a state
# check, not a page, so it gets a name a human can act on. Anything unlisted
# falls back to the URL, so this can never make an existing alert worse.
label_for() {
  case "$1" in
    */api/lead-canary/health) echo "Lead pipeline canary (stale, unreachable, or not deployed)" ;;
    */functions/v1/ops-watchdog) echo "Ops watchdog scheduler (stale, unreachable, or not deployed)" ;;
    */api/sync-sops/health) echo "Ops Hub SOP sync watchdog (stale, unreachable, or not deployed)" ;;
    */flatsome/assets/css/flatsome.css) echo "jet.furniture static assets (cached-error outage canary)" ;;
    *) echo "$1" ;;
  esac
}

# Which targets must answer 200 exactly, rather than merely answering.
#
# Every site here is a page, and for a page any answer proves reachability, so
# a 4xx counts as UP: a Cloudflare bot challenge or an auth wall is not an
# outage, and the real one was a 522. The canary probes are not pages. Their
# entire contract IS the status code, and the two ways they can be wrong are a
# 503 (gone stale) and a 404 (the route is gone, or was never deployed).
# Under the general rule that 404 would read as UP and the dead man's switch
# would sit green forever, which is a check that cannot fail. The flatsome.css
# asset is a page dependency, not a page: a real static asset never legitimately
# answers 4xx, so unlike the pages above, a 429/404 here means "reachable but
# wrong" and must be treated as down, not tolerated as a bot challenge. L249.
strict_200() {
  case "$1" in
    */api/lead-canary/health) return 0 ;;
    */functions/v1/ops-watchdog) return 0 ;;
    */api/sync-sops/health) return 0 ;;
    */flatsome/assets/css/flatsome.css) return 0 ;;
    *) return 1 ;;
  esac
}

# What a strict target's 200 must contain in its body to be believed, keyed
# per target since not every strict target shares one marker.
#
# A status code alone is NOT evidence for the canary probes, proven against
# the live URL on 2026-08-29: an unauthenticated request answered 307 to the
# sign-in page, and this script follows redirects, so it landed on a 200 HTML
# login page. Status-code-only logic would have called a dead man's switch
# that has never once worked UP, forever. Same family of bug as the 000000
# false-UP caught on 2026-08-14, and the same fix: make the check assert the
# thing it actually cares about. The flatsome.css asset has no such stand-in
# page to be redirected to, so its status code alone is the evidence: no
# marker required.
marker_for() {
  case "$1" in
    */api/lead-canary/health) echo '"status":"ok"' ;;
    */functions/v1/ops-watchdog) echo '"status":"ok"' ;;
    */api/sync-sops/health) echo '"status":"ok"' ;;
    *) echo "" ;;
  esac
}

REMIND_SECS=3600

check_once() {
  # curl prints the -w code even when it fails (000 on timeout/DNS/connect errors),
  # so no fallback may be appended on failure: "000" + a fallback echo made "000000",
  # which slipped past the != "000" test and read a dead site as UP (caught by the
  # negative control on 2026-08-14). Sanitize to exactly three digits instead.
  local code body marker
  if strict_200 "$1"; then
    # Strict targets are judged on their body as well as their status, so the
    # response is kept instead of discarded. The code is appended on its own
    # last line so it survives whatever the body contains.
    body=$(curl -sS -L -A "$UA" --max-time 20 -w '
%{http_code}' "$1" 2>/dev/null || true)
    code=$(printf '%s' "$body" | tail -n 1)
  else
    body=""
    code=$(curl -sS -L -A "$UA" -o /dev/null --max-time 20 -w "%{http_code}" "$1" 2>/dev/null || true)
  fi
  code=${code: -3}
  case "$code" in
    [0-9][0-9][0-9]) ;;
    *) code="000" ;;
  esac
  # A strict target that returned 200 WITHOUT its marker did not really answer:
  # that is an auth redirect followed to a login page, or some other stand-in.
  # Report it as no answer, so it can never be read as healthy.
  if [ "$code" = "200" ] && strict_200 "$1"; then
    marker=$(marker_for "$1")
    if [ -n "$marker" ]; then
      case "$body" in
        *"$marker"*) ;;
        *) code="000" ;;
      esac
    fi
  fi
  echo "$code"
}

[ -s state.json ] || echo '{}' > state.json
now=$(date -u +%s)
new_state='{}'
down_lines=""
up_lines=""

for url in "${SITES[@]}"; do
  code="000"
  status="down"
  for attempt in 1 2 3; do
    code=$(check_once "$url")
    if [ "$code" != "000" ] && [ "$code" -lt 500 ]; then
      if strict_200 "$url" && [ "$code" != "200" ]; then
        # It answered, but not with the answer that means healthy. Keep
        # retrying and leave the status down if it never becomes 200.
        status="down"
      else
        status="up"
        break
      fi
    fi
    [ "$attempt" -lt 3 ] && sleep 10
  done

  prev=$(jq -r --arg u "$url" '.[$u].status // "up"' state.json)
  since=$(jq -r --arg u "$url" '.[$u].since // 0' state.json)
  last_alert=$(jq -r --arg u "$url" '.[$u].last_alert // 0' state.json)

  if [ "$status" = "down" ]; then
    if [ "$prev" != "down" ]; then
      since=$now
      last_alert=$now
      down_lines="${down_lines}DOWN: $(label_for "$url") (HTTP ${code})"$'\n'
    elif [ $((now - last_alert)) -ge $REMIND_SECS ]; then
      last_alert=$now
      mins=$(( (now - since) / 60 ))
      down_lines="${down_lines}STILL DOWN: $(label_for "$url") (~${mins} min, HTTP ${code})"$'\n'
    fi
  else
    if [ "$prev" = "down" ]; then
      mins=$(( (now - since) / 60 ))
      up_lines="${up_lines}RECOVERED: $(label_for "$url") (was down ~${mins} min)"$'\n'
    fi
    since=0
    last_alert=0
  fi

  echo "${status} ${code} ${url}"
  new_state=$(jq --arg u "$url" --arg s "$status" --argjson la "$last_alert" --argjson si "$since" \
    '.[$u] = {status: $s, last_alert: $la, since: $si}' <<< "$new_state")
done

printf '%s' "$new_state" > state.json

# Email via Resend, same shape as make-health.sh. A failed send exits 1 so the red run makes
# GitHub email Jay: an outage alert must never vanish quietly.
send_email() {
  if [ -z "${RESEND_API_KEY:-}" ]; then
    echo "RESEND_API_KEY not set; would have sent:"; echo "SUBJECT: $1"; printf '%s\n' "$2"
    return 1
  fi
  local payload out hcode
  payload=$(jq -n --arg from "${ALERT_EMAIL_FROM:-JET Automation Watchdog <alerts@jet.events>}" \
                  --arg to "${ALERT_EMAIL_TO:-j@jet.events}" --arg subject "$1" --arg text "$2" \
                  '{from: $from, to: [$to], subject: $subject, text: $text}')
  out=$(curl -sS --max-time 20 -X POST "https://api.resend.com/emails" \
        -H "Authorization: Bearer ${RESEND_API_KEY}" -H "Content-Type: application/json" \
        -d "$payload" -w '\n%{http_code}' 2>/dev/null || true)
  hcode=$(printf '%s' "$out" | tail -n 1)
  [ "$hcode" = "200" ] && { echo "Alert email sent: $1"; return 0; }
  echo "WARNING: alert email failed to send (HTTP ${hcode}): $(printf '%s' "$out" | sed '$d')"
  return 1
}

rc=0
measured_at=$(date -u "+%Y-%m-%d %H:%M")

if [ -n "$down_lines" ]; then
  first=$(printf '%s' "$down_lines" | head -n 1)
  count=$(printf '%s' "$down_lines" | grep -c .)
  subject="RED: ${first}"
  [ "$count" -gt 1 ] && subject="RED: ${count} JET sites down"
  send_email "$subject" "WHAT HAPPENED
${down_lines}Checked 3 times, 10 seconds apart, at ${measured_at} UTC. Down means no answer or a server error.

WHY IT MATTERS
Clients or the team cannot use what is listed above. A name with no web address is a safety
check that has stopped reporting, not a site.

FIX IT
1. Open the address above on your phone with Wi-Fi off. If it loads, wait for the recovery email.
2. If it does not load, open Claude Code in the repo jet-fallback and paste:
   A JET site check failed. ${first}. Find the host, read its status and logs, and tell me the fix.
3. If jettheagency.com itself is down for more than 15 minutes, use the backup page: the steps are
   in https://github.com/JETTheAgency/jet-fallback/blob/main/README.md

DONE WHEN
You get a GREEN email for the same address. Until then this repeats every hour." || rc=1
fi

if [ -n "$up_lines" ]; then
  send_email "GREEN: JET site back up" "WHAT HAPPENED
${up_lines}Measured at ${measured_at} UTC.

FIX IT
Nothing to do." || rc=1
fi

exit $rc
