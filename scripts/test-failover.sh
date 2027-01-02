#!/usr/bin/env bash
# Tests both switches against a fake Cloudflare on this machine. Touches nothing real.
#   scripts/test-failover.sh      (needs python3, curl, jq; also tests failover.ps1 when pwsh is present)
set -uo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d); export HOME="$tmp" USERPROFILE="$tmp" CF_TOKEN=fake no_proxy=127.0.0.1 NO_PROXY=127.0.0.1
mkdir -p "$tmp/.claude/secrets"; echo fake >"$tmp/.claude/secrets/cloudflare-jet-dns-token.txt"

cat >"$tmp/fake.py" <<'PY'
import json
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import urlparse, parse_qs
def rec(i,t,n,c,p,ttl=60): return dict(id=i,type=t,name=n,content=c,proxied=p,ttl=1 if p else ttl,comment=None)
def fresh():
    x,f="jetexhibits.com","jet.furniture"
    return {"fail":0,"log":[],
     x:{"dns":[rec("a1","A",x,"216.150.1.1",False),rec("w1","CNAME","www."+x,"v.vercel-dns-017.com",False),
               rec("m1","MX",x,"mx.example",False,1800),rec("t1","TXT",x,"v=spf1 -all",False,1800)],"routes":[]},
     f:{"dns":[rec("a2","A",f,"1.2.3.4",True),rec("w2","CNAME","www."+f,f,True)],
        "routes":[{"id":"keep","pattern":"*jet.furniture/*","script":"other-worker"}]}}
S=fresh(); N=[0]
class H(BaseHTTPRequestHandler):
    def log_message(self,*a): pass
    def out(self,r,ok=True,code=200):
        b=json.dumps({"success":ok,"errors":[] if ok else [{"message":"injected"}],"result":r}).encode()
        self.send_response(code); self.send_header("content-type","application/json"); self.send_header("content-length",str(len(b))); self.end_headers(); self.wfile.write(b)
    def go(self):
        global S
        u=urlparse(self.path); q={k:v[0] for k,v in parse_qs(u.query).items()}; p=u.path.strip("/").split("/")
        n=int(self.headers.get("content-length") or 0); body=json.loads(self.rfile.read(n)) if n else {}
        m=self.command
        if p[0]=="ctl":
            if p[1]=="reset": S=fresh()
            if p[1]=="fail": S["fail"]=int(p[2]); S["log"]=[]
            if p[1]=="clash": S[p[2]]["routes"].append({"id":"c","pattern":"https://www.%s/*"%p[2],"script":"someone-else"})
            if p[1]=="taken": S[p[2]]["dns"].append(rec("z","A","outage-test."+p[2],"9.9.9.9",False))
            return self.out(S)
        if p[0]=="user": return self.out({"status":"active"})
        if len(p)==1: return self.out([{"id":q["name"],"name":q["name"]}] if q["name"] in S else [])
        z=S[p[1]]; kind="routes" if p[2]=="workers" else "dns"
        rid=p[4] if kind=="routes" and len(p)>4 else p[3] if kind=="dns" and len(p)>3 else None
        if m=="GET": return self.out([r for r in z[kind] if "name" not in q or r.get("name")==q["name"]])
        S["log"].append(m+" "+kind)
        if S["fail"] and len(S["log"])==S["fail"]: return self.out(None,False,500)
        if m=="POST":
            N[0]+=1; r=dict(body,id="n%d"%N[0])
            if kind=="dns": r.setdefault("ttl",1)
            z[kind].append(r); return self.out(r)
        r=next(r for r in z[kind] if r["id"]==rid)
        if m=="DELETE": z[kind].remove(r)
        if m=="PATCH":
            r.update(body)
            if r["proxied"]: r["ttl"]=1
        self.out(r)
    do_GET=do_POST=do_PATCH=do_DELETE=go
s=HTTPServer(("127.0.0.1",0),H); print(s.server_port,flush=True); s.serve_forever()
PY
python3 "$tmp/fake.py" >"$tmp/port" & fake=$!
trap 'kill $fake 2>/dev/null; rm -rf "$tmp"' EXIT
for _ in $(seq 50); do [ -s "$tmp/port" ] && break; sleep 0.1; done
url="http://127.0.0.1:$(cat "$tmp/port")"
for f in failover.sh failover.ps1; do sed "s#https://api.cloudflare.com/client/v4#$url#" $f >"$tmp/$f"; done

ctl() { curl -sS "$url/ctl/$1" | jq -cS .result; }
state() { ctl show | jq -cS 'del(.log,.fail)'; }
log() { ctl show | jq -r '.log|join(",")'; }
bad=0; n=0
ok() { n=$((n+1)); if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1"; echo "       want: $3"; echo "       got:  $2"; bad=$((bad+1)); fi; }
R="POST routes"; P="PATCH dns"; D="DELETE routes"
X=jetexhibits.com; F=jet.furniture
mail() { jq -c --arg x $X '[.[$x].dns[]|select(.type=="MX" or .type=="TXT")]'; }

suite() {
  local start rc k
  echo "$1"
  ctl reset >/dev/null; start=$(state)
  run $X on dry; ok "dry run on changes nothing" "$(log)" ""
  run $X on; ok "on: exits clean" "$?" 0
  ok "on: routes first, then the cloud" "$(log)" "$R,$R,$R,$R,$P,$P"
  ok "on: both names orange" "$(state | jq -c --arg x $X '[.[$x].dns[]|select(.type=="A" or .type=="CNAME").proxied]')" "[true,true]"
  ok "on: email records untouched" "$(state | mail)" "$(mail <<<"$start")"
  ctl fail/0 >/dev/null; run $X on; ok "on twice changes nothing more" "$(log)" ""
  run $X off dry; ok "dry run off changes nothing" "$(log)" ""
  run $X off; ok "off: routes first, then the cloud" "$(log)" "$D,$D,$D,$D,$P,$P"
  ok "off: everything identical to the start" "$(state)" "$start"
  ctl fail/0 >/dev/null; run $X off; ok "off twice changes nothing more" "$(log)" ""
  for k in 1 2 3 4 5 6; do
    ctl reset >/dev/null; ctl fail/$k >/dev/null; run $X on; rc=$?; ctl fail/0 >/dev/null; run $X off
    ok "on breaks at step $k: reports it, off restores all" "$([ $rc -ne 0 ] && echo reported) $(state)" "reported $start"
  done
  ctl reset >/dev/null; run $X on; ctl fail/6 >/dev/null; run $X off; rc=$?; ctl fail/0 >/dev/null; run $X off
  ok "off breaks: reports it, second off restores all" "$([ $rc -ne 0 ] && echo reported) $(state)" "reported $start"
  ctl reset >/dev/null; ctl clash/$X >/dev/null; run $X on; rc=$?; ok "clash: refuses, changes nothing" "$rc $(log)" "1 "
  ctl reset >/dev/null; run $X test; ok "test: only the spare name" "$(log)" "$R,POST dns"
  run $X off; ok "test then off: identical to the start" "$(state)" "$start"
  ctl reset >/dev/null; ctl taken/$X >/dev/null; run $X test; rc=$?; ok "spare name taken: refuses, changes nothing" "$rc $(log)" "1 "
  ctl reset >/dev/null; run $F on; ok "$F on: routes only, never DNS" "$(log)" "$R,$R,$R,$R"
  run $F off; ok "$F off: identical, other worker kept" "$(state)" "$start"
}
run() { bash "$tmp/failover.sh" "$1" "$2" ${3:+--dry-run} >"$tmp/out" 2>&1; }
suite failover.sh
if command -v pwsh >/dev/null; then
  run() { pwsh -NoProfile -File "$tmp/failover.ps1" -Domain "$1" -Mode "$2" ${3:+-DryRun} >"$tmp/out" 2>&1; }
  suite failover.ps1
else echo "failover.ps1 NOT TESTED: pwsh is not installed here"; fi
echo "$((n-bad)) of $n passed"; [ $bad = 0 ]
