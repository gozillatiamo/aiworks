#!/usr/bin/env bash
#
# Hermetic regression for the Night Watch engine.
#
# No network, no credentials, no real agent: the engine is COPIED into a temp tree (so state lands
# in the temp tree, never in the real agent_logs/), the agent is a stub `claude` that prints a
# canned JSON envelope, and scripts/notify/send.sh is a stub that records channel, thread and
# stdin and answers `ts=<n>`. Time is injected with NIGHT_WATCH_NOW.
#
# Run:  scripts/night-watch/selftest.sh
# Exit: 0 = all green, 1 = at least one case regressed.
set -uo pipefail
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SRC/../.." && pwd)"
pass=0; fail=0
ok()  { pass=$((pass+1)); printf 'ok   %s\n' "$1"; }
bad() { fail=$((fail+1)); printf 'FAIL %s\n     %s\n' "$1" "$2"; }
ck()  { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1" "expected: $2 | got: $3"; fi; }
has() { if grep -qF -- "$2" <<<"$3"; then ok "$1"; else bad "$1" "missing '$2' in: $3"; fi; }
hasnt() { if grep -qF -- "$2" <<<"$3"; then bad "$1" "unexpected '$2' in: $3"; else ok "$1"; fi; }

T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
NW="$T/scripts/night-watch"; mkdir -p "$NW" "$T/scripts/lib" "$T/scripts/notify" "$T/scripts/observability" "$T/docs/night-watch" "$T/fx"
cp "$SRC/night_watch.py" "$SRC/prompt.md" "$SRC/verdict.schema.json" "$NW/"
cp "$REPO/scripts/lib/pii-patterns.txt" "$REPO/scripts/lib/pii_provenance.py" "$T/scripts/lib/"
echo "playbook" > "$T/docs/night-watch/playbook.md"
export TZ=UTC
export FX="$T/fx" NIGHT_WATCH_CLAUDE="$T/claude" NIGHT_WATCH_ALERT_REPEAT_SEC=0 NIGHT_WATCH_PROD_ALLOWED=1
unset NIGHT_WATCH_TIMEOUT_SEC

# send.sh stub: one line per call "<thread>|<stdin>", stdout ts=<n>; `ts=` only when FX/nots absent.
cat > "$T/scripts/notify/send.sh" <<'EOF'
#!/usr/bin/env bash
thread=""; while [[ $# -gt 0 ]]; do [[ "$1" == --thread-ts ]] && thread="$2"; shift; done
n=$(( $(cat "$FX/n" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$FX/n"
printf '%s|%s|%s\n' "${thread:--}" "$PII_GATE" "$(tr '\n' ' ')" >> "$FX/sends.log"
printf '%s\n' "$(printf '%s' "${PII_SPARE:-}" | tr '\n' ',')" >> "$FX/spare.log"
[[ -f "$FX/nots" ]] || echo "ts=$n"
EOF
cat > "$T/claude" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" > "$FX/claude.argv"
[[ -n "${FAKE_SLEEP:-}" ]] && sleep "$FAKE_SLEEP"
[[ -n "${FAKE_WRITE:-}" ]] && cp "$FAKE_WRITE" "$PWD/agent_logs/night-watch/resolved.json"
cat "$FX/claude.out"
EOF
chmod +x "$T/scripts/notify/send.sh" "$T/claude"

cfg() { # hours [extra night_watch line] [top-level line]
  cat > "$T/workspace.config.yaml" <<EOF
night_watch:
  channel: C1
  interval_minutes: 60
  active_hours: "${1:-00:00-23:59}"
  mention: ["U1"]
  tick_timeout_minutes: 20
${2:+  $2}
${3:+$3}
EOF
}
reset() { rm -rf "$T/agent_logs" "$FX/n" "$FX/sends.log" "$FX/nots" "$T/scripts/observability/ui-url.sh"; : > "$FX/sends.log"; : > "$FX/spare.log"; }
# say '<verdict json>' — wrap it the way the real CLI does: fenced JSON inside .result
say() { python3 -c 'import json,sys; print(json.dumps({"is_error":False,"result":"done\n```json\n"+sys.argv[1]+"\n```"}))' "$1" > "$FX/claude.out"; }
tick() { NIGHT_WATCH_NOW="$1" python3 "$NW/night_watch.py" tick >/dev/null 2>&1; echo $?; }
# stderr only (progress lines); stdout discarded
tickerr() { NIGHT_WATCH_NOW="$1" python3 "$NW/night_watch.py" tick 2>&1 >/dev/null; }
sends() { cat "$FX/sends.log"; }
nsends() { wc -l < "$FX/sends.log" | tr -d ' '; }
sendn() { sed -n "${1}p" "$FX/sends.log"; }
tlog() { cat "$T/agent_logs/night-watch/ticks.log" 2>/dev/null; }
py() { (cd "$NW" && python3 -c "import night_watch as n, json; $1"); }

OKV='{"state":"OK","headline":"all quiet","findings":[],"gaps":[]}'
finding() { # rule severity
  echo '{"rule":"'"$1"'","rule_id":"r1","severity":"'"$2"'","realm":"payments","title":"payout stuck","evidence":[{"kind":"trace","id":"abc123"}]}'
}
verdict() { # state rule severity
  echo '{"state":"'"$1"'","headline":"h","findings":['"$(finding "$2" "$3")"'],"gaps":[],"brief_en":"brief"}'
}
BLINDV='{"state":"BLIND","headline":"cannot read","findings":[],"gaps":[{"realm":"all","reason":"token expired"}],"reauth":"run login","brief_en":"blind"}'

# --- slots + active_hours ----------------------------------------------------------------------
cfg "08:00-20:00"
ck "plan: active slot floors to the hour" \
  "slot=2026-01-01T10:00:00 active=1 next=2026-01-01T11:00:00" \
  "$(NIGHT_WATCH_NOW=2026-01-01T10:30:00 python3 "$NW/night_watch.py" plan)"
ck "plan: after hours rolls to next morning" \
  "slot=2026-01-01T21:00:00 active=0 next=2026-01-02T08:00:00" \
  "$(NIGHT_WATCH_NOW=2026-01-01T21:30:00 python3 "$NW/night_watch.py" plan)"
cfg "22:00-06:00"
ck "plan: overnight window wraps midnight" \
  "slot=2026-01-01T03:00:00 active=1 next=2026-01-01T04:00:00" \
  "$(NIGHT_WATCH_NOW=2026-01-01T03:10:00 python3 "$NW/night_watch.py" plan)"
cfg "08:00-20:00"; reset; say "$OKV"
ck "outside active_hours: no agent, no post" "0|0" "$(tick 2026-01-01T22:10:00)|$(nsends)"
has "outside active_hours: logged" OUTSIDE "$(tlog)"
cfg "bad"; ck "bad active_hours exits 2" 2 "$(tick 2026-01-01T10:00:00)"

# --- agent invocation shape --------------------------------------------------------------------
cfg; reset; say "$OKV"; tick 2026-01-01T10:00:00 >/dev/null
argv="$(cat "$FX/claude.argv")"
has "agent: --agent oncall" "--agent oncall" "$argv"
has "agent: json output" "--output-format json" "$argv"
has "agent: posting tools disallowed" "scripts/notify/" "$argv"

# --- OK: one parent per day, replies in thread -------------------------------------------------
reset; say "$OKV"; tick 2026-01-01T10:00:00 >/dev/null; tick 2026-01-01T11:00:00 >/dev/null
ck "OK x2: parent + 2 replies" 3 "$(nsends)"
has "OK: parent is top-level day line" "-|on|Night Watch 2026-01-01" "$(sendn 1)"
has "OK: reply threads under parent" "1|on|✅ OK 10:00 UTC —" "$(sendn 2)"
has "OK: second tick reuses parent" "1|on|✅ OK 11:00 UTC —" "$(sendn 3)"
tick 2026-01-02T10:00:00 >/dev/null
has "OK: new day, new parent" "-|on|Night Watch 2026-01-02" "$(sendn 4)"
hasnt "OK: no mention" "<@U1>" "$(sends)"
ck "re-run of same slot is skipped" "6" "$(tick 2026-01-02T10:20:00 >/dev/null; nsends)"
has "re-run logged already-ran" already-ran "$(tlog)"

# --- SUSPICIOUS / ALERT ------------------------------------------------------------------------
reset; say "$(verdict SUSPICIOUS fixed SUSPICIOUS)"; tick 2026-01-01T10:00:00 >/dev/null
ck "SUSPICIOUS: one top-level post, brief not posted" 1 "$(nsends)"
has "SUSPICIOUS: top-level with mention" "-|on|🟡 *SUSPICIOUS 10:00 UTC* <@U1>" "$(sendn 1)"
has "SUSPICIOUS: numbered finding, rule, title, evidence id" '*1.* 🟡 *payments* · `r1` payout stuck > • trace: `abc123`' "$(sendn 1)"
hasnt "SUSPICIOUS: brief_en is never posted" "brief" "$(sends)"
reset; say '{"state":"SUSPICIOUS","headline":"h","findings":[{"rule":"lead","severity":"SUSPICIOUS","realm":"auth","title":"t","evidence":[{"kind":"trace","id":"a1"},{"kind":"trace","id":"a2"},{"kind":"trace","id":"a3"},{"kind":"trace","id":"a4"},{"kind":"trace","id":"a5"}]}],"gaps":[{"realm":"wallet","reason":"x"},{"realm":"wallet","reason":"y"}],"conclusion":"look at a1 first","brief_en":"brief"}'
tick 2026-01-01T10:00:00 >/dev/null
has "post: conclusion line" "*Conclusion:* look at a1 first" "$(sendn 1)"
has "post: unchecked realms, deduped" "_Not checked:_ wallet" "$(sendn 1)"
has "post: evidence lines show the first items" '• trace: `a4`' "$(sendn 1)"
has "post: no rule_id falls back to the rule kind" '`lead`' "$(sendn 1)"
reset; say "$(verdict ALERT fixed ALERT)"; tick 2026-01-01T10:00:00 >/dev/null
ck "ALERT: top, repeat" 2 "$(nsends)"
has "ALERT: mention" "🚨 *ALERT 10:00 UTC* <@U1>" "$(sendn 1)"
has "ALERT: repeated top-level" "-|on|🚨 *ALERT repeat 10:00 UTC* <@U1> h" "$(sendn 2)"

# --- baseline learning -------------------------------------------------------------------------
reset; say "$(verdict SUSPICIOUS count SUSPICIOUS)"; tick 2026-01-01T10:00:00 >/dev/null
hasnt "learning: count finding mentions nobody" "<@U1>" "$(sends)"
has "learning: labelled" "baseline learning" "$(sends)"
reset; say "$(verdict ALERT count ALERT)"; tick 2026-01-01T10:00:00 >/dev/null
ck "learning: suppressed ALERT is not repeated" 1 "$(nsends)"
reset; say "$(verdict ALERT fixed ALERT)"; tick 2026-01-01T10:00:00 >/dev/null
has "learning: fixed rule mentions from tick 1" "<@U1>" "$(sendn 1)"
reset; mkdir -p "$T/agent_logs/night-watch"
python3 - "$T" <<'EOF'
import json, sys
s = {"version": 1, "ticks_ok": 24, "last_slot": None, "last_success_slot": None,
     "day": {"date": None, "parent_ts": None}, "blind": {"active": False},
     "failures": {"consecutive": 0}, "baselines": {}, "notes": []}
json.dump(s, open(sys.argv[1] + "/agent_logs/night-watch/state.json", "w"))
EOF
say "$(verdict SUSPICIOUS count SUSPICIOUS)"; tick 2026-01-01T10:00:00 >/dev/null
has "after 24 ticks count finding mentions" "<@U1>" "$(sendn 1)"
hasnt "after 24 ticks no learning label" "baseline learning" "$(sends)"

# --- BLIND: first top-level, consecutive in thread, reset by success ---------------------------
reset; say "$BLINDV"; tick 2026-01-01T10:00:00 >/dev/null
has "BLIND first: top-level with mention" "-|on|🙈 *BLIND 10:00 UTC* — re-authenticate: run login <@U1>" "$(sendn 1)"
n1="$(nsends)"; tick 2026-01-01T11:00:00 >/dev/null
hasnt "BLIND consecutive: no mention" "<@U1>" "$(sendn $((n1+2)))"
has "BLIND consecutive: in thread" "|on|🙈 *BLIND 11:00 UTC*" "$(sendn $((n1+2)))"
say "$OKV"; tick 2026-01-01T12:00:00 >/dev/null
say "$BLINDV"; tick 2026-01-01T13:00:00 >/dev/null
has "BLIND after success: mentions again" "*BLIND 13:00 UTC* — re-authenticate: run login <@U1>" "$(sends)"
reset; NIGHT_WATCH_PROD_ALLOWED=0 tick 2026-01-01T10:00:00 >/dev/null
has "prod not allowed: BLIND without agent" "BLIND 10:00 UTC" "$(sends)"

# --- failures: gap line, mention only on the 2nd in a row --------------------------------------
reset; echo '{"is_error":false,"result":"no verdict here"}' > "$FX/claude.out"
tick 2026-01-01T10:00:00 >/dev/null
has "failed tick: gap line in thread" "|on|⚠️ *FAILED 10:00 UTC*" "$(sends)"
hasnt "failed tick 1: no mention" "<@U1>" "$(sends)"
tick 2026-01-01T11:00:00 >/dev/null
has "failed tick 2: mentions" "<@U1> ⚠️ *FAILED 11:00 UTC*" "$(sends)"
say "$OKV"; tick 2026-01-01T12:00:00 >/dev/null
echo '{"is_error":false,"result":"x"}' > "$FX/claude.out"; tick 2026-01-01T13:00:00 >/dev/null
hasnt "success resets the failure counter" "<@U1> FAILED 13:00" "$(sends)"
reset; FAKE_SLEEP=5 NIGHT_WATCH_TIMEOUT_SEC=1 tick 2026-01-01T10:00:00 >/dev/null
has "timeout is a FAILED tick" "timeout after 1s" "$(sends)"
reset; echo '{"is_error":true,"result":"boom"}' > "$FX/claude.out"; tick 2026-01-01T10:00:00 >/dev/null
has "agent error is a FAILED tick" "agent-error" "$(sends)"

# --- gap after missed slots --------------------------------------------------------------------
reset; say "$OKV"; tick 2026-01-01T10:00:00 >/dev/null; tick 2026-01-01T13:10:00 >/dev/null
has "gap: one line naming missed slots" "Missed slots, not replayed: 11:00, 12:00 UTC" "$(sends)"
ck "gap: counted once, no replay" 1 "$(grep -c 'Missed slots' "$FX/sends.log")"

# --- lock --------------------------------------------------------------------------------------
reset; say "$OKV"; mkdir -p "$T/agent_logs/night-watch"
python3 -c 'import fcntl,time,sys; f=open(sys.argv[1],"w"); fcntl.flock(f,fcntl.LOCK_EX); time.sleep(4)' \
  "$T/agent_logs/night-watch/tick.lock" & holder=$!
sleep 1
ck "lock held: slot skipped, nothing posted" "0|0" "$(tick 2026-01-01T10:00:00)|$(nsends)"
has "lock held: logged" "previous Tick still holds the lock" "$(tlog)"
has "term: lock skip shown" "SKIPPED previous Tick still holds the lock" "$(tickerr 2026-01-01T10:00:00)"
wait "$holder"

# --- posting failures --------------------------------------------------------------------------
reset; touch "$FX/nots"; say "$OKV"; tick 2026-01-01T10:00:00 >/dev/null
has "no ts= from sender: POST_FAILED logged" POST_FAILED "$(tlog)"

# --- fenced-JSON extraction (pure) -------------------------------------------------------------
ck "extract: fenced block in result" "OK" \
  "$(py 'print(n.extract_verdict(json.dumps({"result":"hi\n```json\n{\"state\":\"OK\"}\n```"}),0)[0]["state"])')"
ck "extract: last fenced block wins" "ALERT" \
  "$(py 'print(n.extract_verdict(json.dumps({"result":"```json\n{\"state\":\"OK\"}\n```\nx\n```json\n{\"state\":\"ALERT\"}\n```"}),0)[0]["state"])')"
ck "extract: bare JSON result" "OK" \
  "$(py 'print(n.extract_verdict(json.dumps({"result":"{\"state\":\"OK\"}"}),0)[0]["state"])')"
ck "extract: prose only" "unparseable" "$(py 'print(n.extract_verdict(json.dumps({"result":"nothing"}),0)[1])')"
ck "extract: non-JSON stdout" "unparseable" "$(py 'print(n.extract_verdict("garbage",0)[1])')"
ck "extract: nonzero exit" "agent-error" "$(py 'print(n.extract_verdict(json.dumps({"result":"{}"}),1)[1])')"
ck "extract: unrun tool calls keep the Verdict as a gap" "ALERT permission-check" \
  "$(py 'v=n.extract_verdict(json.dumps({"is_error":True,"subtype":"success","permission_denials":[{"tool_name":"t"}],"result":"{\"state\":\"ALERT\"}"}),1)[0]; print(v["state"], v["gaps"][-1]["realm"])')"
ck "extract: unrun tool calls without a Verdict" "agent-error" \
  "$(py 'print(n.extract_verdict(json.dumps({"is_error":True,"subtype":"success","permission_denials":[{"tool_name":"t"}],"result":"boom"}),1)[1])')"

# --- Verdict validation (pure) -----------------------------------------------------------------
v() { py "print(n.validate(json.loads('''$1''')))"; }
F="$(finding fixed ALERT)"
ck "validate: good OK" None "$(v "$OKV")"
ck "validate: good ALERT" None "$(v "$(verdict ALERT fixed ALERT)")"
has "validate: unknown state" "invalid: state" "$(v '{"state":"MAYBE","headline":"h","findings":[],"gaps":[]}')"
has "validate: OK with findings" "invalid" "$(v '{"state":"OK","headline":"h","findings":['"$F"'],"gaps":[]}')"
has "validate: state below worst severity" "does not match" \
  "$(v '{"state":"SUSPICIOUS","headline":"h","findings":['"$F"'],"gaps":[],"brief_en":"b"}')"
has "validate: finding without evidence" "evidence" \
  "$(v '{"state":"ALERT","headline":"h","findings":[{"rule":"fixed","severity":"ALERT","realm":"auth","title":"t","evidence":[]}],"gaps":[],"brief_en":"b"}')"
has "validate: ALERT without brief" "brief_en" "$(v '{"state":"ALERT","headline":"h","findings":['"$F"'],"gaps":[]}')"
has "validate: BLIND without reauth or gaps" "BLIND" "$(v '{"state":"BLIND","headline":"h","findings":[],"gaps":[],"brief_en":"b"}')"
has "validate: headline with newline" "headline" "$(v '{"state":"OK","headline":"a\\nb","findings":[],"gaps":[]}')"
ck "validate: overlong and excess notes are trimmed, not rejected" "None 50 300" "$(py "
v = {'state':'OK','headline':'h','findings':[],'gaps':[],'state_update':{'notes':['x'*353]*60}}
r = n.validate(v); print(r, len(v['state_update']['notes']), len(v['state_update']['notes'][0]))")"
has "validate: non-string note" "state_update.notes" "$(v '{"state":"OK","headline":"h","findings":[],"gaps":[],"state_update":{"notes":[1]}}')"
ck "validate: excess baselines and an overlong baseline note are trimmed, not rejected" "None 400 300" "$(py "
v = {'state':'OK','headline':'h','findings':[],'gaps':[],'state_update':{'baselines':{f'k{i}':{'value':i,'note':'x'*353} for i in range(402)}}}
r = n.validate(v); b = v['state_update']['baselines']; print(r, len(b), len(b['k0']['note']))")"
has "validate: bad baselines" "baselines" "$(v '{"state":"OK","headline":"h","findings":[],"gaps":[],"state_update":{"baselines":{"a":{"value":"x"}}}}')"

# --- PII rejection -----------------------------------------------------------------------------
has "pii: email in headline rejected" "pii-in-verdict (email)" \
  "$(v '{"state":"OK","headline":"mail jane@example.com","findings":[],"gaps":[]}')"
ck "pii: a service account in a gap is a machine identity, not an e-mail" None \
  "$(v '{"state":"OK","headline":"h","findings":[],"gaps":[{"realm":"infra","reason":"denied for k8s-triage@proj-123456.iam.gserviceaccount.com"}]}')"
has "pii: a person e-mail beside a service account still rejected" "pii-in-verdict (email)" \
  "$(v '{"state":"OK","headline":"h","findings":[],"gaps":[{"realm":"infra","reason":"sa@p.iam.gserviceaccount.com asked by jane@example.com"}]}')"
has "pii: bank account in finding title rejected" "pii-in-verdict (bank_account)" \
  "$(v '{"state":"ALERT","headline":"h","findings":[{"rule":"fixed","severity":"ALERT","realm":"auth","title":"bank account 123456789","evidence":[{"kind":"log","id":"x1"}]}],"gaps":[],"brief_en":"b"}')"
reset; say '{"state":"OK","headline":"mail jane@example.com","findings":[],"gaps":[]}'; tick 2026-01-01T10:00:00 >/dev/null
hasnt "pii: never posted" "jane@example.com" "$(sends)"
has "pii: tick is FAILED" "pii-in-verdict" "$(sends)"

# --- a credential-shaped value is cut out, the Verdict is kept ---------------------------------
CREDV='{"state":"OK","headline":"h","findings":[],"gaps":[{"realm":"other","reason":"site keys (secret_key, auth_key, signature_key) were read"}]}'
ck "cred: a list of column names keeps the Verdict, value cut, gap added" "None site keys (secret_key, [removed], signature_key) were read redaction" \
  "$(py "v=json.loads('''$CREDV'''); r=n.validate(v); print(r, v['gaps'][0]['reason'], v['gaps'][-1]['realm'])")"
ck "cred: a jwt in a finding title is cut" "None got [removed] back" \
  "$(py "v=json.loads('''$(verdict ALERT fixed ALERT)'''); v['findings'][0]['title']='got eyJhbGciOiJI.eyJzdWIiOiIx.SflKxwRJSMeKKF2Q back'; r=n.validate(v); print(r, v['findings'][0]['title'])")"
ck "cred: an e-mail beside a credential is still rejected" "pii-in-verdict (email)" \
  "$(v '{"state":"OK","headline":"password hunter_two99 of jane@example.com","findings":[],"gaps":[]}')"
reset; say '{"state":"OK","headline":"login used access_token Zx9Qm4Lp7Kt2Vb8N today","findings":[],"gaps":[]}'; tick 2026-01-01T10:00:00 >/dev/null
hasnt "cred: the value is never posted" "Zx9Qm4Lp7Kt2Vb8N" "$(sends)"
hasnt "cred: the tick is not FAILED" "pii-in-verdict" "$(sends)"
has "cred: the tick is logged with the cut headline" "access_token [removed] today" "$(tlog)"

# --- an IP address is evidence, not personal data (night_watch.allow_pii) ----------------------
IPT='{"state":"ALERT","headline":"@H@","conclusion":"@C@","findings":[{"rule":"fixed","rule_id":"r1","severity":"ALERT","realm":"payments","title":"@T@","evidence":[{"kind":"log","id":"@I@","label":"@L@","target":"@G@"}]}],"gaps":[],"brief_en":"b"}'
ipj() { # token value -> that Verdict with the value in one field (H C T I L G)
  local j="${IPT//@$1@/$2}"; j="${j//@H@/h}"; j="${j//@C@/c}"; j="${j//@T@/t}"; j="${j//@I@/i1}"; j="${j//@L@/l}"; j="${j//@G@/g}"; echo "$j"
}
for tok in H:headline C:conclusion T:title I:id L:label G:target; do
  for ip in 203.0.113.7 2001:db8::7; do
    ck "IP1 validate: $ip accepted in $tok" None "$(v "$(ipj "${tok%%:*}" "$ip")")"
  done
done
has "IP1 validate: allow set empty rejects IPv4" "pii-in-verdict (ip_address)" \
  "$(py "print(n.validate(json.loads('''$(ipj T 203.0.113.7)'''), frozenset()))")"
has "IP1 validate: an e-mail beside an IP is still rejected" "pii-in-verdict (email)" "$(v "$(ipj T 'from 203.0.113.7 by jane@example.com')")"
has "IP1 validate: a bank account beside an IP is still rejected" "pii-in-verdict (bank_account)" \
  "$(v "$(ipj T 'bank account 123456789 from 203.0.113.7')")"
ck "IP1 validate: a widened set accepts that category" None \
  "$(py "print(n.validate(json.loads('''$(ipj T 'mail jane@example.com')'''), frozenset({'email'})))")"

cfg; ck "IP2 config: absent key allows ip_address only" "['ip_address']" "$(py "print(sorted(n.load_config()['allow_pii']))")"
cfg "" 'allow_pii: []'; ck "IP2 config: [] allows nothing" "[]" "$(py "print(sorted(n.load_config()['allow_pii']))")"
reset; say "$(ipj H 203.0.113.7)"; tick 2026-01-01T10:00:00 >/dev/null
has "IP2 config: [] restores the strict gate" "pii-in-verdict (ip_address)" "$(sends)"
cfg "" 'allow_pii: ["ip_address","email"]'; ck "IP2 config: a widened list is accepted" "['email', 'ip_address']" "$(py "print(sorted(n.load_config()['allow_pii']))")"
reset; say "$OKV"
cfg "" 'allow_pii: ["ip"]'; ck "IP2 config: an unknown category exits 2" 2 "$(tick 2026-01-01T10:00:00)"
cfg "" 'allow_pii: ["jwt"]'; ck "IP2 config: jwt can never be allowed" 2 "$(tick 2026-01-01T10:00:00)"
cfg "" 'allow_pii: ["auth_token"]'; ck "IP2 config: auth_token can never be allowed" 2 "$(tick 2026-01-01T10:00:00)"
cfg "" 'allow_pii: ip_address'; ck "IP2 config: not a list exits 2" 2 "$(tick 2026-01-01T10:00:00)"
cfg

# --- evidence detail: labels, staff identity, id-only matching ---------------------------------
evv() { # evidence-array-json -> an ALERT Verdict whose single finding carries it
  echo '{"state":"ALERT","headline":"h","findings":[{"rule":"fixed","rule_id":"r1","severity":"ALERT","realm":"payments","title":"t","evidence":'"$1"'}],"gaps":[],"brief_en":"b"}'
}
STAFF='{"kind":"identity","id":"03518ef7-2c1a-4b6e-9d3f-5e8a1b2c4d6f","role":"admin","label":"acting admin","username":"ops.lead","name":"Ops Lead","email":"ops.lead@corp.example"}'
ck "E1 validate: labelled evidence accepted" None \
  "$(v "$(evv '[{"kind":"row","id":"r9","label":"order approval","table":"orders","target":"db-1"}]')")"
ck "E2 validate: staff identity e-mail accepted" None "$(v "$(evv "[$STAFF]")")"
has "E3 validate: e-mail in title still rejected" "pii-in-verdict (email)" \
  "$(v '{"state":"ALERT","headline":"h","findings":[{"rule":"fixed","severity":"ALERT","realm":"auth","title":"admin ops.lead@corp.example","evidence":[{"kind":"log","id":"x1"}]}],"gaps":[],"brief_en":"b"}')"
has "E3 validate: e-mail in a label still rejected" "pii-in-verdict (email)" \
  "$(v "$(evv '[{"kind":"log","id":"x1","label":"mail ops.lead@corp.example"}]')")"
has "E3 validate: e-mail in the id of a staff item still rejected" "pii-in-verdict (email)" \
  "$(v "$(evv '[{"kind":"identity","id":"ops.lead@corp.example","role":"admin"}]')")"
ck "E4 validate: staff fields stripped from a player identity" "None False False False" "$(py "
v = json.loads('''$(evv '[{"kind":"identity","id":"p-1","role":"player","username":"u","name":"Jane Roe","email":"jane@example.com"}]')''')
r = n.validate(v); e = v['findings'][0]['evidence'][0]; print(r, 'email' in e, 'name' in e, 'username' in e)")"
ck "E4 validate: staff fields stripped from an identity with no role" "None False" "$(py "
v = json.loads('''$(evv '[{"kind":"identity","id":"p-1","email":"jane@example.com"}]')''')
r = n.validate(v); print(r, 'email' in v['findings'][0]['evidence'][0])")"
ck "E5 validate: staff fields stripped from a non-identity item" "None False False" "$(py "
v = json.loads('''$(evv '[{"kind":"row","id":"r9","role":"admin","email":"jane@example.com","name":"Jane Roe"}]')''')
r = n.validate(v); e = v['findings'][0]['evidence'][0]; print(r, 'email' in e, 'name' in e)")"
ck "E5 validate: a staff e-mail that is not an e-mail is dropped, item kept" "None False True" "$(py "
v = json.loads('''$(evv '[{"kind":"identity","id":"a-1","role":"agent","email":"not an email","name":"Ops Lead"}]')''')
r = n.validate(v); e = v['findings'][0]['evidence'][0]; print(r, 'email' in e, 'name' in e)")"
ck "E5 validate: an e-mail with text around it is not a staff e-mail" "None False" "$(py "
v = json.loads('''$(evv '[{"kind":"identity","id":"a-1","role":"admin","email":"call me at x@y.example now"}]')''')
r = n.validate(v); print(r, 'email' in v['findings'][0]['evidence'][0])")"
has "E6 validate: phone in staff name rejected" "pii-in-verdict (phone)" \
  "$(v "$(evv '[{"kind":"identity","id":"a-1","role":"admin","name":"0891234567"}]')")"
has "E6 validate: bank account in staff username rejected" "pii-in-verdict (bank_account)" \
  "$(v "$(evv '[{"kind":"identity","id":"a-1","role":"admin","username":"bank account 123456789"}]')")"
ck "E8 validate: a hex trace id shaped like a BTC address is accepted" None \
  "$(v "$(evv '[{"kind":"trace","id":"17e9812345a6bcd7efa8b9c11def22ab"}]')")"
ck "E8 validate: a table name ahead of a row uuid is not a bank account" None \
  "$(v "$(evv '[{"kind":"config","id":"payout_bank_account 123456ce-123c-4567-bc89-eefdadf9ca12"}]')")"
ck "E8 validate: nor ahead of a uuid prefix" None \
  "$(v "$(evv '[{"kind":"config","id":"payout_bank_account 123456ce"}]')")"
has "E8 validate: a bank account in an evidence id still rejected" "pii-in-verdict (bank_account)" \
  "$(v "$(evv '[{"kind":"config","id":"payout_bank_account 1234567890"}]')")"
has "E8 validate: a BTC address in an evidence id still rejected" "pii-in-verdict (crypto_wallet_btc)" \
  "$(v "$(evv '[{"kind":"row","id":"1BoatSLRHtKNngkdXEeobR76b53LETtpyT"}]')")"
has "E7 validate: non-string label" "invalid: evidence fields" "$(v "$(evv '[{"kind":"log","id":"x1","label":5}]')")"
has "E7 validate: non-string table" "invalid: evidence fields" "$(v "$(evv '[{"kind":"row","id":"x1","table":["t"]}]')")"
has "E7 validate: unknown role" "invalid: evidence fields" "$(v "$(evv '[{"kind":"identity","id":"x1","role":"root"}]')")"
has "E7 validate: non-string staff field" "invalid: evidence fields" \
  "$(v "$(evv '[{"kind":"identity","id":"x1","role":"admin","name":7}]')")"
ck "E8 validate: label over 80 trimmed, not rejected" "None 80" "$(py "
v = json.loads('''$(evv '[{"kind":"log","id":"x1","label":"'"$(printf 'x%.0s' $(seq 1 100))"'"}]')''')
r = n.validate(v); print(r, len(v['findings'][0]['evidence'][0]['label']))")"

posted() { reset; say "$(evv "$1")"; tick 2026-01-01T10:00:00 >/dev/null; sendn 1; }
EV8=""; for i in 1 2 3 4 5 6 7 8; do EV8="$EV8${EV8:+,}{\"kind\":\"log\",\"id\":\"a$i\"}"; done
out="$(posted "[$EV8]")"
has "E9 post: sixth evidence line present" '`a6`' "$out"
hasnt "E9 post: seventh evidence line capped" '`a7`' "$out"
has "E9 post: overflow count" '> +2' "$out"
has "E10 post: row line" '• row `orders` @ db-1 — order approval: `r9`' \
  "$(posted '[{"kind":"row","id":"r9","label":"order approval","table":"orders","target":"db-1"}]')"
has "E11 post: staff identity line" '• admin — acting admin: `03518ef7-2c1a-4b6e-9d3f-5e8a1b2c4d6f` · ops.lead · Ops Lead · ops.lead@corp.example' \
  "$(posted "[$STAFF]")"
hasnt "E12 post: player identity line has no personal fields" "jane" \
  "$(posted '[{"kind":"identity","id":"p-1","role":"player","label":"player","name":"Jane Roe","email":"jane@example.com"}]')"
has "E12 post: player identity line keeps role and id" '• player — player: `p-1`' \
  "$(posted '[{"kind":"identity","id":"p-1","role":"player","label":"player","name":"Jane Roe"}]')"
has "E13 post: old evidence without a label renders kind and id" '> • log: `x1`' "$(posted '[{"kind":"log","id":"x1"}]')"
has "E14 post: label is Slack-escaped" 'a&lt;b&gt;&amp;c' "$(posted '[{"kind":"log","id":"x1","label":"a<b>&c"}]')"

# ui-url.sh stub (absent by default; reset removes it): one URL per id, or a canned broken output
stub_ui() { printf '#!/usr/bin/env bash\n%s\n' "$1" > "$T/scripts/observability/ui-url.sh"; chmod +x "$T/scripts/observability/ui-url.sh"; }
TR='[{"kind":"trace","id":"abc123","label":"approve call","target":"svc"},{"kind":"row","id":"r9","table":"orders"}]'
posted_ui() { reset; stub_ui "$1"; say "$(evv "$2")"; tick 2026-01-01T10:00:00 >/dev/null; sendn 1; }
has "E15 post: trace id is a link" '<https://obs.example/trace/abc123|abc123>' \
  "$(posted_ui 'shift; for i in "$@"; do echo "https://obs.example/trace/$i"; done' "$TR")"
out="$(posted "$TR")"
has "E16 post: helper missing gives plain code id" 'approve call: `abc123`' "$out"
ck "E16 post: helper missing, post and repeat still sent" 2 "$(nsends)"
has "E17 post: non-zero exit gives plain text" 'approve call: `abc123`' "$(posted_ui 'echo https://obs.example/x; exit 1' "$TR")"
has "E17 post: wrong line count gives plain text" 'approve call: `abc123`' "$(posted_ui 'echo https://obs.example/x; echo https://obs.example/y' "$TR")"
has "E17 post: empty line leaves that id plain" 'approve call: `abc123`' "$(posted_ui 'echo ""' "$TR")"
has "E17 post: non-https output is not linked" 'approve call: `abc123`' "$(posted_ui 'echo javascript:x' "$TR")"
out="$(posted_ui 'shift; for i in "$@"; do echo "https://obs.example/trace/$i"; done' "$TR")"
hasnt "E20 post: a row is never linked" 'obs.example/trace/r9' "$out"
has "E20 post: row stays code" '`r9`' "$out"
posted_ui 'echo' "[$STAFF]" >/dev/null
ck "E18 post: spare list is this Verdict's staff values" "ops.lead,Ops Lead,ops.lead@corp.example" "$(sed -n 1p "$FX/spare.log")"
reset; say '{"state":"OK","headline":"h","findings":[],"gaps":[]}'; tick 2026-01-01T10:00:00 >/dev/null
ck "E19 post: parent and OK carry an empty spare list" "||" "$(tr '\n' '|' < "$FX/spare.log")"
reset; say "$(evv "[$STAFF]")"; tick 2026-01-01T10:00:00 >/dev/null
ck "E19 post: the ALERT repeat carries no spare" "" "$(sed -n 2p "$FX/spare.log")"
AV='{"state":"ALERT","headline":"admin from 203.0.113.7","findings":[{"rule":"fixed","rule_id":"r1","severity":"ALERT","realm":"auth","title":"login from 2001:db8::7","evidence":[{"kind":"log","id":"x1","label":"client 203.0.113.7"},'"$STAFF"']}],"gaps":[],"brief_en":"b"}'
reset; say "$AV"; tick 2026-01-01T10:00:00 >/dev/null
ck "IP3 post: spare list is the staff values plus the IP of this post" \
  "ops.lead,Ops Lead,ops.lead@corp.example,203.0.113.7" "$(sed -n 1p "$FX/spare.log")"
ck "IP3 post: the ALERT repeat spares the IP in its headline" "203.0.113.7" "$(sed -n 2p "$FX/spare.log")"
txt="$(sendn 1 | cut -d'|' -f3-)"; spare="$(sed -n 1p "$FX/spare.log" | tr ',' '\n')"
mask() { printf '%s' "$1" | PII_GATE=on PII_SPARE="$spare" PII_VAULT_DIR="$T/vault" python3 "$T/scripts/lib/pii_provenance.py" mask - 2>/dev/null || true; }
out="$(mask "$txt")"
has "IP3 mask: IPv4 survives the real masker" "203.0.113.7" "$out"
has "IP3 mask: IPv6 survives the real masker" "2001:db8::7" "$out"
hasnt "IP3 mask: no ip_address placeholder" "<prod-pii:ip_address>" "$out"
has "IP3 mask: a non-spared e-mail is still masked" "<prod-pii:email>" "$(mask "$txt x@example.com")"
has "IP3 mask: a non-spared IP is still masked" "<prod-pii:ip_address>" "$(mask "$txt 192.0.2.5")"
printf '203.0.113.7' | PII_VAULT_DIR="$T/vault" python3 "$T/scripts/lib/pii_provenance.py" record - >/dev/null 2>&1
has "IP3 mask: a vaulted IP stays in full too" "203.0.113.7" "$(mask "$txt")"
reset; say '{"state":"OK","headline":"quiet except 203.0.113.7","findings":[],"gaps":[]}'; tick 2026-01-01T10:00:00 >/dev/null
ck "E19b post: an OK headline IP is spared on that reply only" "|203.0.113.7|" "$(tr '\n' '|' < "$FX/spare.log")"

# --- terminal progress lines -------------------------------------------------------------------
cfg "08:00-20:00"
ck "plan: nothing on stderr" "" "$(NIGHT_WATCH_NOW=2026-01-01T10:30:00 python3 "$NW/night_watch.py" plan 2>&1 >/dev/null)"
reset; say "$OKV"
ck "tick: stdout stays empty" "" "$(NIGHT_WATCH_NOW=2026-01-01T10:00:00 python3 "$NW/night_watch.py" tick 2>/dev/null)"
reset; say "$OKV"; out="$(tickerr 2026-01-01T10:00:00)"
has "term: timestamped" "2026-01-01 10:00:00 night-watch: " "$out"
has "term: start line" "2026-01-01T10:00:00 START window 08:50-10:00, timeout 20 min" "$out"
has "term: end line (state + headline)" "2026-01-01T10:00:00 OK all quiet ts=2 (took 0m" "$out"
has "term: OK posted in thread" "posted thread)" "$out"
has "term: one-shot next Tick" "next Tick at 2026-01-01 11:00" "$out"
hasnt "term: ticks.log keeps its format" "took " "$(tlog)"
reset; say "$(verdict SUSPICIOUS fixed SUSPICIOUS)"; out="$(tickerr 2026-01-01T10:00:00)"
has "term: SUSPICIOUS end line" "SUSPICIOUS h ts=1 (took 0m" "$out"
has "term: posted top-level" "posted top-level)" "$out"
hasnt "term: no finding title" "payout stuck" "$out"
hasnt "term: no evidence id" "abc123" "$out"
hasnt "term: no mention id" "U1" "$out"
reset; echo '{"is_error":false,"result":"no verdict here"}' > "$FX/claude.out"
has "term: FAILED with reason" "FAILED unparseable" "$(tickerr 2026-01-01T10:00:00)"
reset; touch "$FX/nots"; say "$OKV"; out="$(tickerr 2026-01-01T10:00:00)"
has "term: post failure shown" "POST_FAILED" "$out"
has "term: not posted" "not posted)" "$out"
reset; say "$OKV"
has "term: outside hours" "OUTSIDE outside active_hours" "$(tickerr 2026-01-01T22:10:00)"
reset; say "$OKV"; tick 2026-01-01T10:00:00 >/dev/null
has "term: gap line" "GAP 11:00, 12:00" "$(tickerr 2026-01-01T13:10:00)"
reset; say '{"state":"OK","headline":"mail jane@example.com","findings":[],"gaps":[]}'
hasnt "term: rejected PII never printed" "jane@example.com" "$(tickerr 2026-01-01T10:00:00)"
# loop: a frozen clock never reaches the slot, so only the start lines are observable offline.
reset; NIGHT_WATCH_NOW=2026-01-01T10:25:00 python3 "$NW/night_watch.py" loop 2>"$T/loop.err" >/dev/null & lp=$!
for _ in $(seq 50); do grep -q 'next Tick' "$T/loop.err" && break; sleep 0.1; done
kill "$lp" 2>/dev/null; wait "$lp" 2>/dev/null
has "loop: banner" "watch started: channel C1, every 60 min, active 08:00-20:00" "$(cat "$T/loop.err")"
has "loop: next Tick (flushed, not a TTY)" "next Tick at 2026-01-01 11:00" "$(cat "$T/loop.err")"
ck "loop: no post" 0 "$(nsends)"

# --- brief (dig-down) --------------------------------------------------------------------------
cp "$SRC/run.sh" "$NW/"
brief() { python3 "$NW/night_watch.py" brief "$@" 2>&1; }
cfg
V="$T/agent_logs/night-watch/verdicts"
reset; say "$(verdict SUSPICIOUS fixed SUSPICIOUS)"; tick 2026-01-01T10:00:00 >/dev/null
out="$(brief latest)"
has "B1 file path" "agent_logs/night-watch/verdicts/20260101T1000.json" "$out"
has "B1 brief_en" "brief_en: brief" "$out"
has "B1 finding" "1. SUSPICIOUS payments r1: payout stuck" "$out"
has "B1 evidence id" "trace abc123" "$out"
tick 2026-01-02T10:00:00 >/dev/null
out="$(brief 10:00)"
has "B2 newest day wins" "agent_logs/night-watch/verdicts/20260102T1000.json" "$out"
has "B2 other day named" "other days: 20260101T1000" "$out"
has "B3 exact stamp" "agent_logs/night-watch/verdicts/20260101T1000.json" "$(brief 20260101T1000)"
out="$(brief 09:00)"; rc=0; python3 "$NW/night_watch.py" brief 09:00 >/dev/null 2>&1 || rc=$?
ck "B4 no match exits 1" 1 "$rc"; has "B4 names the argument" "09:00" "$out"
rc=0; python3 "$NW/night_watch.py" brief nonsense >/dev/null 2>&1 || rc=$?
ck "B5 bad argument exits 2" 2 "$rc"
reset; printf '%s\n' '{"is_error":false,"result":"no verdict here"}' > "$FX/claude.out"; tick 2026-01-01T10:00:00 >/dev/null
out="$(brief latest)"
has "B6 failed tick: note" "note: FAILED Tick — no Verdict" "$out"
has "B6 failed tick: raw text" "no verdict here" "$out"
reset; python3 -c 'import json; print(json.dumps({"is_error":False,"result":"```json\n{\"state\":\"OK\",\"headline\":\"recovered\"}\n```"}))' > "$FX/claude.out"
mkdir -p "$V"; cp "$FX/claude.out" "$V/20260101T1100.json"
out="$(brief 11:00)"
has "B6b raw envelope recovered" "Verdict recovered from raw agent output" "$out"
has "B6b raw envelope headline" "headline: recovered" "$out"
reset; say "$(verdict SUSPICIOUS fixed SUSPICIOUS)"; tick 2026-01-01T10:00:00 >/dev/null
mv "$T/workspace.config.yaml" "$T/cfg.bak"; : > "$T/marker"; sleep 1
out="$(brief latest)"; has "B7 works without config" "brief_en: brief" "$out"
ck "B7 writes nothing" "" "$(find "$T/agent_logs" -newer "$T/marker")"
mv "$T/cfg.bak" "$T/workspace.config.yaml"
ck "B8 run.sh brief matches" "$(brief latest)" "$("$NW/run.sh" brief latest 2>&1)"

# --- resolved cases: the resolve / unresolve / resolved commands -------------------------------------
fx() { # realm rule severity rule_id id... -> one finding with trace evidence ids
  local realm=$1 rule=$2 sev=$3 rid=$4; shift 4; local ev="" i
  for i in "$@"; do ev+="${ev:+,}{\"kind\":\"${KIND:-trace}\",\"id\":\"$i\"}"; done
  echo '{"rule":"'"$rule"'","rule_id":"'"$rid"'","severity":"'"$sev"'","realm":"'"$realm"'","title":"t","evidence":['"$ev"']}'
}
vx() { # state finding... -> verdict
  local s=$1; shift; local IFS=,
  echo '{"state":"'"$s"'","headline":"h","findings":['"$*"'],"gaps":[],"conclusion":"c","brief_en":"b"}'
}
nw() { NIGHT_WATCH_NOW="${AT:-2026-01-01T10:30:00}" python3 "$NW/night_watch.py" "$@" 2>&1; }
nwrc() { local rc=0; NIGHT_WATCH_NOW="${AT:-2026-01-01T10:30:00}" python3 "$NW/night_watch.py" "$@" >/dev/null 2>&1 || rc=$?; echo "$rc"; }
NWD="$T/agent_logs/night-watch"; RJ="$NWD/resolved.json"
rcount() { python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["resolutions"]))' "$RJ"; }
cfg
SUSP="$(vx SUSPICIOUS "$(fx payments fixed SUSPICIOUS r1 abc123)")"
reset; say "$SUSP"; tick 2026-01-01T10:00:00 >/dev/null
out="$(nw resolve latest 1 --note "retry by design")"
has "X1 resolved line" "resolved 20260101T1000-1 until " "$out"
has "X1 undo hint" "undo: scripts/night-watch/run.sh unresolve 20260101T1000-1" "$out"
has "X1 realm stored" '"realm": "payments"' "$(cat "$RJ")"
has "X1 evidence stored" '"abc123"' "$(cat "$RJ")"
has "X1 note stored" '"note": "retry by design"' "$(cat "$RJ")"
ck "X1 UTC, expires 7 days later" "True" "$(python3 -c '
import json,sys; from datetime import datetime, timedelta
r=json.load(open(sys.argv[1]))["resolutions"][0]; a=datetime.fromisoformat(r["resolved_at"]); b=datetime.fromisoformat(r["expires_at"])
print(r["resolved_at"].endswith("+00:00") and b-a==timedelta(days=7))' "$RJ")"
ck "X2 unknown slot exits 1" 1 "$(nwrc resolve 09:00 1 --note x)"
has "X2 names the slot" "09:00" "$(nw resolve 09:00 1 --note x)"
ck "X2 malformed slot exits 2" 2 "$(nwrc resolve nonsense 1 --note x)"
ck "X3 number out of range exits 1" 1 "$(nwrc resolve latest 2 --note x)"
has "X3 says how many it has" "it has 1" "$(nw resolve latest 2 --note x)"
ck "X3 zero exits 1" 1 "$(nwrc resolve latest 0 --note x)"
ck "X3 non-integer exits 2" 2 "$(nwrc resolve latest x --note x)"
rm -f "$RJ"
ck "X4 no note exits 2" 2 "$(nwrc resolve latest 1)"
ck "X4 empty note exits 2" 2 "$(nwrc resolve latest 1 --note "")"
out="$(nw resolve latest 1 --note "ask jane@example.com")"
ck "X4 email in note exits 2" 2 "$(nwrc resolve latest 1 --note "ask jane@example.com")"
has "X4 says personal data" "personal data" "$out"
ck "X4 nothing written" "no" "$([[ -e "$RJ" ]] && echo yes || echo no)"
ck "X4 multi-line note exits 2" 2 "$(nwrc resolve latest 1 --note $'a\nb')"
ck "X4 201-char note exits 2" 2 "$(nwrc resolve latest 1 --note "$(printf 'x%.0s' $(seq 201))")"
mv "$T/scripts/lib/pii-patterns.txt" "$T/pii.bak"
ck "X4 missing PII file exits 2 (fail closed)" "2|no" "$(nwrc resolve latest 1 --note x)|$([[ -e "$RJ" ]] && echo yes || echo no)"
mv "$T/pii.bak" "$T/scripts/lib/pii-patterns.txt"
ck "IP4 resolve: a note with an IP is accepted" 0 "$(nwrc resolve latest 1 --note "office VPN 203.0.113.7")"
rm -f "$RJ"
ck "IP4 resolve: a bank account in the note is still rejected" 2 "$(nwrc resolve latest 1 --note "bank account 123456789 from 203.0.113.7")"
cfg "" 'allow_pii: []'
ck "IP4 resolve: allow_pii [] rejects the IP note" "2|no" "$(nwrc resolve latest 1 --note "office VPN 203.0.113.7")|$([[ -e "$RJ" ]] && echo yes || echo no)"
cfg
nw resolve latest 1 --note "retry by design" >/dev/null
ck "X5 resolve again exits 0" 0 "$(nwrc resolve latest 1 --note "other words")"
has "X5 says already" "already resolved 20260101T1000-1" "$(nw resolve latest 1 --note "other words")"
ck "X5 still one entry" 1 "$(rcount)"
reset; say "$(vx ALERT "$(fx payments fixed ALERT r1 abc123)")"; tick 2026-01-01T10:00:00 >/dev/null
ck "X6 ALERT without --alert exits 2" 2 "$(nwrc resolve latest 1 --note x)"
ck "X6 ALERT with --alert exits 0" 0 "$(nwrc resolve latest 1 --note x --alert)"
reset; echo '{"is_error":false,"result":"no verdict here"}' > "$FX/claude.out"; tick 2026-01-01T10:00:00 >/dev/null
ck "X7 FAILED Tick exits 1" 1 "$(nwrc resolve latest 1 --note x)"
has "X7 says FAILED Tick" "FAILED Tick" "$(nw resolve latest 1 --note x)"
reset; say "$SUSP"; tick 2026-01-01T10:00:00 >/dev/null; nw resolve latest 1 --note "retry by design" >/dev/null
ck "X8 unresolve exits 0" 0 "$(nwrc unresolve 20260101T1000-1)"
ck "X8 list is empty" "no active resolutions" "$(nw resolved)"
ck "X8 unresolve again exits 1" 1 "$(nwrc unresolve 20260101T1000-1)"
ck "X8 malformed id exits 2" 2 "$(nwrc unresolve bogus)"
nw resolve latest 1 --note "retry by design" >/dev/null
out="$(nw resolved)"
has "X9 lists the id" "20260101T1000-1" "$out"
has "X9 lists the expiry" "until " "$out"
has "X9 lists the note" "note: retry by design" "$out"
: > "$T/marker"; sleep 1; nw resolved >/dev/null
ck "X9 resolved writes nothing" "" "$(find "$NWD" -newer "$T/marker")"
echo '{not json' > "$RJ"; sleep 1; : > "$T/marker"; nw resolved >/dev/null
ck "X9 corrupt file: read-only list creates no aside" "" "$(ls "$NWD" | grep corrupt)"
nw resolve latest 1 --note "retry by design" >/dev/null
mv "$T/workspace.config.yaml" "$T/cfg.bak"
ck "X10 resolve needs no config" 0 "$(nwrc resolve latest 1 --note "again")"
mv "$T/cfg.bak" "$T/workspace.config.yaml"
reset; say "$(vx SUSPICIOUS "$(fx payments fixed SUSPICIOUS r1 a1)" "$(fx auth fixed SUSPICIOUS r2 b1)")"; tick 2026-01-01T10:00:00 >/dev/null
NIGHT_WATCH_NOW=2026-01-01T10:30:00 python3 "$NW/night_watch.py" resolve latest 1 --note one >/dev/null 2>&1 &
NIGHT_WATCH_NOW=2026-01-01T10:30:00 python3 "$NW/night_watch.py" resolve latest 2 --note two >/dev/null 2>&1 &
wait
ck "X11 concurrent resolves keep both" 2 "$(rcount)"
reset; say "$SUSP"; tick 2026-01-01T10:00:00 >/dev/null
echo '{not json' > "$RJ"
ck "C1 corrupt file + resolve exits 0" 0 "$(nwrc resolve latest 1 --note x)"
ck "C1 corrupt file kept aside" "1" "$(ls "$NWD" | grep -c 'resolved.json.corrupt-')"
ck "C1 new file has one entry" 1 "$(rcount)"

# --- resolved cases: a Tick drops a repeat ----------------------------------------------------------
resolve1() { nw resolve latest 1 --note "retry by design" "$@" >/dev/null; }
reset; say "$SUSP"; tick 2026-01-01T10:00:00 >/dev/null; resolve1; tick 2026-01-01T11:00:00 >/dev/null
ck "S1 exact repeat: parent + first post + one reply, no new top-level" 3 "$(nsends)"
has "S1 thread reply says only resolved cases" "|on|✅ OK 11:00 UTC — only cases already marked resolved (1)" "$(sendn 3)"
hasnt "S1 no mention on the reply" "<@U1>" "$(sendn 3)"
has "S1 ticks.log counts it" "OK h (resolved earlier: 1)" "$(tlog)"
has "S1 saved Verdict keeps it under suppressed" '"suppressed"' "$(cat "$V/20260101T1100.json")"
has "S1 brief shows it" "resolved earlier (20260101T1000-1)" "$(brief 11:00)"
reset; say "$(vx SUSPICIOUS "$(fx payments fixed SUSPICIOUS r1 a1 a2)")"; tick 2026-01-01T10:00:00 >/dev/null; resolve1
say "$(vx SUSPICIOUS "$(fx payments fixed SUSPICIOUS r1 a2)")"; tick 2026-01-01T11:00:00 >/dev/null
ck "S2 subset of resolved ids is dropped" 3 "$(nsends)"
say "$(vx SUSPICIOUS "$(fx payments fixed SUSPICIOUS r1 a1 new999)")"; tick 2026-01-01T12:00:00 >/dev/null
has "S3 a new evidence id posts top-level, mention, all ids" "-|on|🟡 *SUSPICIOUS 12:00 UTC* <@U1>" "$(sendn 4)"
has "S3 shows the new id" "new999" "$(sendn 4)"
reset; say "$(vx ALERT "$(fx payments fixed ALERT r9 x1)" "$(fx payments fixed SUSPICIOUS r1 abc123)")"; tick 2026-01-01T10:00:00 >/dev/null
nw resolve latest 1 --alert --note "known" >/dev/null; n0="$(nsends)"; tick 2026-01-01T11:00:00 >/dev/null
ck "S4 partial: one new top-level post, no ALERT repeat" "$((n0+1))" "$(nsends)"
has "S4 state recomputed to SUSPICIOUS" "-|on|🟡 *SUSPICIOUS 11:00 UTC*" "$(sendn "$((n0+1))")"
has "S4 remaining finding shown" '`r1`' "$(sendn "$((n0+1))")"
hasnt "S4 resolved finding hidden" "r9" "$(sendn "$((n0+1))")"
has "S4 count line" "_Already marked resolved, not repeated: 1_" "$(sendn "$((n0+1))")"
reset; say "$SUSP"; tick 2026-01-01T10:00:00 >/dev/null; resolve1
say "$(vx ALERT "$(fx payments fixed ALERT r1 abc123)")"; tick 2026-01-01T11:00:00 >/dev/null
has "S5 escalation to ALERT still posts" "🚨 *ALERT 11:00 UTC* <@U1>" "$(sends)"
reset; say "$SUSP"; tick 2026-01-01T10:00:00 >/dev/null; resolve1
say "$(vx SUSPICIOUS "$(fx auth fixed SUSPICIOUS r1 abc123)")"; tick 2026-01-01T11:00:00 >/dev/null
has "S6 other realm posts" "🟡 *SUSPICIOUS 11:00 UTC* <@U1>" "$(sends)"
say "$(vx SUSPICIOUS "$(fx payments fixed SUSPICIOUS r2 abc123)")"; tick 2026-01-01T12:00:00 >/dev/null
has "S6 other rule_id posts" "🟡 *SUSPICIOUS 12:00 UTC* <@U1>" "$(sends)"
reset; say "$(vx SUSPICIOUS "$(fx auth lead SUSPICIOUS 'odd login burst' t1)")"; tick 2026-01-01T10:00:00 >/dev/null; resolve1
say "$(vx SUSPICIOUS "$(fx auth lead SUSPICIOUS 'login burst' t1)")"; tick 2026-01-01T11:00:00 >/dev/null
ck "S7 lead matches on evidence, not on reworded rule_id" 3 "$(nsends)"
reset; say "$SUSP"; tick 2026-01-01T10:00:00 >/dev/null; resolve1
tick 2026-01-08T11:00:00 >/dev/null
has "S8 expired resolution posts again" "🟡 *SUSPICIOUS 11:00 UTC* <@U1>" "$(sends)"
reset; say "$(vx SUSPICIOUS "$(KIND=metric fx payments count SUSPICIOUS c1 pay.counter)")"; tick 2026-01-01T10:00:00 >/dev/null; resolve1
tick 2026-01-02T11:00:00 >/dev/null
has "S9 aggregate-only evidence expires after 1 day" "SUSPICIOUS 11:00" "$(sends)"
reset; say "$(vx SUSPICIOUS "$(KIND=metric fx payments count SUSPICIOUS c1 pay.counter)")"; tick 2026-01-01T10:00:00 >/dev/null; resolve1
tick 2026-01-01T12:00:00 >/dev/null
hasnt "S9 within the day it is suppressed" "SUSPICIOUS 12:00" "$(sends)"
reset; say "$SUSP"; tick 2026-01-01T10:00:00 >/dev/null; resolve1
cfg; echo 'case_report_language: th' >> "$T/workspace.config.yaml"
tick 2026-01-01T11:00:00 >/dev/null
has "S13 Thai OK reply" "มีแต่เคสที่ตรวจแล้วว่าปลอดภัย (1)" "$(sends)"
cfg
reset; say "$SUSP"; mkdir -p "$NWD"; echo '{not json' > "$RJ"; tick 2026-01-01T10:00:00 >/dev/null
has "C2 corrupt file is treated as empty: finding posts" "🟡 *SUSPICIOUS 10:00 UTC* <@U1>" "$(sends)"
ck "C2 corrupt file kept aside" 1 "$(ls "$NWD" | grep -c 'resolved.json.corrupt-')"
reset; say "$SUSP"; tick 2026-01-01T10:00:00 >/dev/null; resolve1
tick 2026-01-01T11:00:00 >/dev/null
has "S10 prompt carries the resolution id" "20260101T1000-1" "$(cat "$FX/claude.argv")"
has "S10 prompt carries the note" "retry by design" "$(cat "$FX/claude.argv")"
reset; say "$SUSP"; tick 2026-01-01T10:00:00 >/dev/null
has "S10 no resolutions: none" "none" "$(cat "$FX/claude.argv")"
argv="$(cat "$FX/claude.argv")"
has "S12 engine commands disallowed (run.sh)" "night-watch/run.sh" "$argv"
has "S12 engine commands disallowed (py)" "night_watch.py" "$argv"
RT="$(cd "$T" && pwd -P)"
has "S12 Edit on the records dir disallowed" "Edit(/$RT/agent_logs/night-watch/**)" "$argv"
has "S12 Write on the records dir disallowed" "Write(/$RT/agent_logs/night-watch/**)" "$argv"
reset; say "$SUSP"; tick 2026-01-01T10:00:00 >/dev/null; : > "$T/empty.json"
python3 -c 'import json,sys; json.dump({"version":1,"resolutions":[{"id":"20260101T0900-1","realm":"payments","rule":"fixed","rule_id":"r1","severity":"SUSPICIOUS","evidence":["abc123"],"expires_at":"2030-01-01T00:00:00+00:00"}]},open(sys.argv[1],"w"))' "$T/forged.json"
echo '{"version":1,"resolutions":[]}' > "$RJ"; : > "$T/marker"
export FAKE_WRITE="$T/forged.json"; tick 2026-01-01T11:00:00 >/dev/null; unset FAKE_WRITE
has "S11 a write during the Tick does not change that Tick" "🟡 *SUSPICIOUS 11:00 UTC* <@U1>" "$(sends)"
ck "P1 matches truth table" "True True False False False False True" "$(py "
f=lambda realm='payments',sev='SUSPICIOUS',rid='r1',ids=('a',),rule='fixed': {'realm':realm,'severity':sev,'rule_id':rid,'rule':rule,'evidence':[{'id':i} for i in ids]}
r={'realm':'payments','severity':'SUSPICIOUS','rule_id':'R1','rule':'fixed','evidence':['a','b']}
ra=dict(r,severity='ALERT')
print(n.matches(f(),r), n.matches(f(ids=('a','b')),r), n.matches(f(ids=('a','c')),r), n.matches(f(realm='auth'),r),
      n.matches(f(rid='r2'),r), n.matches(f(sev='ALERT'),r), n.matches(f(sev='SUSPICIOUS',rid='other',rule='lead'),dict(r,rule='lead')))")"
ck "P2 both findings covered: 2 dropped, state OK" "2 OK" "$(py "
mk=lambda i:{'realm':'payments','severity':'SUSPICIOUS','rule_id':'r%d'%i,'rule':'fixed','evidence':[{'id':'a%d'%i}]}
rs=[{'id':'x%d'%i,'realm':'payments','severity':'SUSPICIOUS','rule_id':'r%d'%i,'rule':'fixed','evidence':['a%d'%i]} for i in (1,2)]
v={'state':'SUSPICIOUS','findings':[mk(1),mk(2)]}
print(n.apply_resolutions(v,rs), v['state'])")"

# --- retention ---------------------------------------------------------------------------------
cfg; NWD="$T/agent_logs/night-watch"
age() { touch -t "$1" "${@:2}"; }
reset; say "$OKV"; mkdir -p "$NWD/verdicts" "$T/outside" "$T/outside2"
: > "$NWD/verdicts/20260101T1000.json"; age 202601020000 "$NWD/verdicts/20260101T1000.json"
: > "$NWD/verdicts/20260105T1000.json"; age 202601050000 "$NWD/verdicts/20260105T1000.json"
for f in state.json tick.lock ticks.log; do echo x > "$NWD/$f"; age 202512010000 "$NWD/$f"; done
echo '{"version":1,"resolutions":[]}' > "$NWD/resolved.json"; age 202512010000 "$NWD/resolved.json"
for f in state.json.corrupt-20251201T1000 agent.stderr .state.x.tmp; do : > "$NWD/$f"; age 202512010000 "$NWD/$f"; done
: > "$T/outside/f"; age 202512010000 "$T/outside/f"; ln -s "$T/outside/f" "$NWD/verdicts/old.json"
mkdir -p "$NWD/verdicts/sub"; : > "$NWD/verdicts/sub/f"; age 202512010000 "$NWD/verdicts/sub/f" "$NWD/verdicts/sub"
tick 2026-01-10T10:00:00 >/dev/null
[[ ! -e "$NWD/verdicts/20260101T1000.json" ]] && ok "R1 old verdict deleted" || bad "R1 old verdict deleted" "still there"
[[ -e "$NWD/verdicts/20260105T1000.json" && -e "$NWD/verdicts/20260110T1000.json" ]] && ok "R1 recent verdicts kept" || bad "R1 recent verdicts kept" "$(ls "$NWD/verdicts")"
[[ -e "$NWD/state.json" && -e "$NWD/tick.lock" && -e "$NWD/ticks.log" ]] && ok "R2 state, lock, log kept" || bad "R2 state, lock, log kept" "$(ls -a "$NWD")"
[[ -e "$NWD/resolved.json" ]] && ok "R8 resolved.json kept" || bad "R8 resolved.json kept" "$(ls -a "$NWD")"
[[ ! -e "$NWD/state.json.corrupt-20251201T1000"&& ! -e "$NWD/agent.stderr" && ! -e "$NWD/.state.x.tmp" ]] && ok "R3 stray old files deleted" || bad "R3 stray old files deleted" "$(ls -a "$NWD")"
[[ -L "$NWD/verdicts/old.json" && -e "$T/outside/f" ]] && ok "R4 symlink and target intact" || bad "R4 symlink and target intact" ""
[[ -e "$NWD/verdicts/sub/f" ]] && ok "R6 directory and contents intact" || bad "R6 directory and contents intact" ""
reset; say "$OKV"; mkdir -p "$NWD"; : > "$T/outside2/old.json"; age 202512010000 "$T/outside2/old.json"
ln -s "$T/outside2" "$NWD/verdicts"; tick 2026-01-10T10:00:00 >/dev/null
[[ -e "$T/outside2/old.json" ]] && ok "R5 linked verdicts/ untouched" || bad "R5 linked verdicts/ untouched" ""
reset; say "$OKV"; mkdir -p "$NWD/verdicts"; : > "$NWD/verdicts/20260101T1000.json"; age 202601020000 "$NWD/verdicts/20260101T1000.json"
cfg "08:00-20:00"; tick 2026-01-10T22:00:00 >/dev/null; cfg
[[ -e "$NWD/verdicts/20260101T1000.json" ]] && ok "R7 OUTSIDE slot does not prune" || bad "R7 OUTSIDE slot does not prune" ""

# --- linked records directory ------------------------------------------------------------------
reset; say "$OKV"; mkdir -p "$T/primary-nw" "$T/agent_logs"; ln -s "$T/primary-nw" "$NWD"
rc="$(tick 2026-01-01T10:00:00)"; ck "G1 tick exits 2" 2 "$rc"; ck "G1 no post" 0 "$(nsends)"
rc=0; NIGHT_WATCH_NOW=2026-01-01T10:00:00 python3 "$NW/night_watch.py" loop >/dev/null 2>&1 || rc=$?
ck "G2 loop exits 2" 2 "$rc"
ck "G3 primary untouched" "" "$(ls -A "$T/primary-nw")"
mkdir -p "$T/primary-nw/verdicts"; echo '{"state":"OK","headline":"x"}' > "$T/primary-nw/verdicts/20260101T1000.json"
has "G3 brief still works through the link" "headline: x" "$(brief latest)"
echo "$SUSP" > "$T/primary-nw/verdicts/20260101T1100.json"
ck "L1 resolve through the link exits 0" 0 "$(nwrc resolve latest 1 --note x)"
ck "L1 lands in the primary directory" "yes" "$([[ -e "$T/primary-nw/resolved.json" ]] && echo yes || echo no)"
ck "L1 the link is still a link" "yes" "$([[ -L "$NWD" ]] && echo yes || echo no)"
has "L1 resolved works through the link" "20260101T1100-1" "$(nw resolved)"
ck "L1 tick still exits 2" 2 "$(tick 2026-01-01T11:00:00)"
rm -f "$NWD"

# --- labelled evidence stays id-keyed ------------------------------------------------------------
rm -rf "$T/primary-nw" "$NWD"; mkdir -p "$NWD"
LAB='{"rule":"fixed","rule_id":"r1","severity":"SUSPICIOUS","realm":"payments","title":"t","evidence":[{"kind":"trace","id":"abc123","label":"first run","target":"svc"},{"kind":"identity","id":"a-1","role":"admin","label":"actor","name":"Ops Lead","email":"ops.lead@corp.example"}]}'
LAB2="${LAB//first run/second run}"
reset; say "$(vx SUSPICIOUS "$LAB")"; tick 2026-01-01T10:00:00 >/dev/null; nw resolve latest 1 --note n >/dev/null
ck "E21 resolve stores ids only" "[['abc123', 'a-1']]" "$(python3 -c 'import json,sys; print([r["evidence"] for r in json.load(open(sys.argv[1]))["resolutions"]])' "$RJ")"
hasnt "E21 resolved.json has no staff data" "ops.lead" "$(cat "$RJ")"
say "$(vx SUSPICIOUS "$LAB2")"; tick 2026-01-01T11:00:00 >/dev/null
has "E22 labelled repeat is dropped" "✅ OK 11:00 UTC — only cases already marked resolved (1)" "$(sends)"
out="$(brief 10:00)"
has "E23 brief prints label" "trace abc123 target=svc label=first run" "$out"
has "E23 brief prints role and staff fields" "identity a-1 label=actor role=admin name=Ops Lead email=ops.lead@corp.example" "$out"
argv="$(cat "$FX/claude.argv")"
has "E24 prompt carries the evidence label rule" "\`label\`" "$argv"
has "E24 prompt carries the staff role rule" "\`role\`" "$argv"
reset; say "$OKV"; tick 2026-01-01T10:00:00 >/dev/null; argv="$(cat "$FX/claude.argv")"
has "IP5 prompt names the allowed IP category" "IP addresses of admins and clients (IPv4 and IPv6), written in full" "$argv"
hasnt "IP5 prompt has no leftover placeholder" "{{ALLOWED_PII}}" "$argv"
cfg "" 'allow_pii: []'; reset; say "$OKV"; tick 2026-01-01T10:00:00 >/dev/null
has "IP5 prompt with an empty set says none" "Allowed in full in any field: none" "$(cat "$FX/claude.argv")"
cfg

# --- display_timezone --------------------------------------------------------------------------
DT='display_timezone: Asia/Bangkok'
ck "TZ1 clock: Bangkok single" "17:00 Bangkok (10:00 UTC)" \
  "$(py 'from datetime import datetime as D; print(n.clock(D(2026,1,1,10,0), "Asia/Bangkok"))')"
ck "TZ1 clock: list" "18:00, 19:00 Bangkok (11:00, 12:00 UTC)" \
  "$(py 'from datetime import datetime as D; print(n.clock([D(2026,1,1,11,0), D(2026,1,1,12,0)], "Asia/Bangkok"))')"
ck "TZ1 clock: date, same UTC date" "2026-12-05 14:30 Bangkok (07:30 UTC)" \
  "$(py 'from datetime import datetime as D; print(n.clock(D(2026,12,5,7,30), "Asia/Bangkok", date=True))')"
ck "TZ1 clock: date, UTC date differs" "2026-12-06 02:00 Bangkok (2026-12-05 19:00 UTC)" \
  "$(py 'from datetime import datetime as D; print(n.clock(D(2026,12,5,19,0), "Asia/Bangkok", date=True))')"
ck "TZ1 clock: UTC is one label" "10:00 UTC" \
  "$(py 'from datetime import datetime as D; print(n.clock(D(2026,1,1,10,0), "UTC"))')"
ck "TZ1 clock: UTC with date" "2026-01-01 10:00 UTC" \
  "$(py 'from datetime import datetime as D; print(n.clock(D(2026,1,1,10,0), "UTC", date=True))')"
ck "TZ1 clock: city with a space" "05:00 New York (10:00 UTC)" \
  "$(py 'from datetime import datetime as D; print(n.clock(D(2026,1,1,10,0), "America/New_York"))')"
ck "TZ1 clock: naive input is host-local" "07:00 UTC" \
  "$(TZ=Asia/Bangkok py 'from datetime import datetime as D; print(n.clock(D(2026,1,1,14,0), "UTC"))')"
ck "TZ1 config: absent key is UTC" "UTC" "$(cfg; py 'print(n.load_config()["tz"])')"
ck "TZ1 config: Etc/UTC is UTC" "UTC" "$(cfg "" "" 'display_timezone: Etc/UTC'; py 'print(n.load_config()["tz"])')"
ck "TZ1 config: zone read" "Asia/Bangkok" "$(cfg "" "" "$DT"; py 'print(n.load_config()["tz"])')"
cfg "" "" 'display_timezone: Mars/Olympus'
ck "TZ1 config: unknown zone exits 2" 2 "$(tick 2026-01-01T10:00:00)"
has "TZ1 config: unknown zone is named" "display_timezone: unknown zone 'Mars/Olympus'" "$(tickerr 2026-01-01T10:00:00)"
cfg "" "" 'display_timezone: ../x'; ck "TZ1 config: malformed zone exits 2" 2 "$(tick 2026-01-01T10:00:00)"

cfg "" "" "$DT"; reset; say "$OKV"; tick 2026-01-01T10:00:00 >/dev/null
has "TZ2 post: OK shows Bangkok with UTC beside" "✅ OK 17:00 Bangkok (10:00 UTC) —" "$(sends)"
hasnt "TZ2 post: day thread stays host-local" "Bangkok" "$(sendn 1)"
reset; say "$(verdict ALERT fixed ALERT)"; tick 2026-01-01T10:00:00 >/dev/null
has "TZ2 post: ALERT header" "🚨 *ALERT 17:00 Bangkok (10:00 UTC)* <@U1>" "$(sendn 1)"
reset; say "$OKV"; tick 2026-01-01T10:00:00 >/dev/null; tick 2026-01-01T13:10:00 >/dev/null
has "TZ2 post: gap line" "Missed slots, not replayed: 18:00, 19:00 Bangkok (11:00, 12:00 UTC)" "$(sends)"
ck "TZ2 storage: verdict filename stays host-local" "20260101T1000.json" \
  "$(ls "$T/agent_logs/night-watch/verdicts" | head -1)"
printf 'display_timezone: Asia/Tokyo\n' > "$T/workspace.config.local.yaml"
reset; say "$OKV"; tick 2026-01-01T10:00:00 >/dev/null
has "TZ2 local override wins" "✅ OK 19:00 Tokyo (10:00 UTC) —" "$(sends)"
rm -f "$T/workspace.config.local.yaml"

reset; say "$OKV"; tick 2026-01-01T10:00:00 >/dev/null
has "TZ3 prompt carries the directive" "TIMEZONE_DIRECTIVE — DISPLAY TIMEZONE = Asia/Bangkok" "$(cat "$FX/claude.argv")"
has "TZ3 prompt example uses the city" '"14:30 Bangkok (07:30 UTC)"' "$(cat "$FX/claude.argv")"
cfg; reset; say "$OKV"; tick 2026-01-01T10:00:00 >/dev/null
hasnt "TZ3 UTC: no directive in the prompt" "TIMEZONE_DIRECTIVE" "$(cat "$FX/claude.argv")"
cfg "" "" "$DT"; reset; say "$(verdict SUSPICIOUS fixed SUSPICIOUS)"; tick 2026-01-01T10:00:00 >/dev/null
has "TZ4 brief accepts the display HH:MM" "agent_logs/night-watch/verdicts/20260101T1000.json" "$(brief 17:00)"
has "TZ4 brief still accepts the host HH:MM" "agent_logs/night-watch/verdicts/20260101T1000.json" "$(brief 10:00)"
has "TZ4 resolve accepts the display HH:MM" "20260101T1000-1" "$(nw resolve 17:00 1 --note x)"
cfg "" "" 'display_timezone: Mars/Olympus'
has "TZ4 brief ignores an invalid zone" "agent_logs/night-watch/verdicts/20260101T1000.json" "$(brief 10:00)"
cfg

# --- Auto-revoke -------------------------------------------------------------------------------------
# Stub revoke command: logs argv, prints one counts line per uuid (plus an IP the post must never carry).
cat > "$T/scripts/revoke" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FX/revoke.argv"
[[ -n "${FAKE_REVOKE_SLEEP:-}" ]] && exec sleep "$FAKE_REVOKE_SLEEP"
[[ -n "${FAKE_REVOKE_STDERR:-}" ]] && echo "$FAKE_REVOKE_STDERR" >&2
echo "target:  prod at 10.0.0.1:6379"
for a in "$@"; do [[ "$a" =~ ^[0-9a-f]{8}- ]] && echo "revoked  x $a: 2 key(s) deleted, 0 left"; done
exit "${FAKE_REVOKE_EXIT:-0}"
EOF
chmod +x "$T/scripts/revoke"
A1=11111111-1111-1111-1111-111111111111; A2=22222222-2222-2222-2222-222222222222
B1=33333333-3333-3333-3333-333333333333; B2=44444444-4444-4444-4444-444444444444
rvcfg() { cfg 00:00-23:59 "auto_revoke: ${1:-apply}"$'\n''  revoke_command: ["scripts/revoke", "--apply"]'"${2:+$'\n'  $2}"; }
pb() { # marked rule ids... ; `other` is always listed unmarked
  { echo '## 4. Fixed rules'; echo; echo '| rule_id | realm | condition | severity | auto_revoke |'; echo '|---|---|---|---|---|'
    for r in "$@"; do echo "| \`$r\` | auth | c | \`ALERT\` | yes |"; done
    echo '| `other` | auth | c | `ALERT` | no |'; } > "$T/docs/night-watch/playbook.md"; }
idf() { # rule severity role id [bo_user_id] -> fixed finding with one identity item
  local bo=""; [[ -n "${5:-}" ]] && bo=",\"bo_user_id\":\"$5\""
  echo '{"rule":"fixed","rule_id":"'"$1"'","severity":"'"$2"'","realm":"auth","title":"t",'"${CONF:+\"confidence\":$CONF,}"'"evidence":[{"kind":"identity","role":"'"$3"'","id":"'"$4"'","label":"l","target":"mad"'"$bo"'}]}'
}
rvt() { reset; rm -f "$FX/revoke.argv"; say "$(vx "${ST:-ALERT}" "$@")"; tick "${AT2:-2026-01-01T10:00:00}"; }
rvargv() { cat "$FX/revoke.argv" 2>/dev/null; }
pb mark-rule; rvcfg apply

ck "V1 apply: agent with bo_user_id exits 0" 0 "$(rvt "$(idf mark-rule ALERT agent $A1 $B1)")"
ck "V1 argv has agent and bo-user flags" "--apply --agent $A1 --bo-user $B1" "$(rvargv)"
has "V1 post reports the counts from the command" "4 key(s) deleted, 0 left" "$(sends)"
has "V1 post counts the revoke" "revoked 1 time(s)" "$(sends)"
has "V1 post asks a person to lock the account" "please lock the account" "$(sends)"
hasnt "V1 post never carries the command's IP" "10.0.0.1" "$(sends)"
has "V1 state keeps the count" '"count": 1' "$(cat "$NWD/state.json")"
has "V1 attempt logged" '"ok": true' "$(cat "$NWD/revokes.jsonl")"
has "V1 attempt logs the id" "$A1" "$(cat "$NWD/revokes.jsonl")"
has "V15 revoke command is in the agent's disallowed tools" "Bash(*revoke*)" "$(cat "$FX/claude.argv")"

rvt "$(idf mark-rule ALERT agent $A1)" >/dev/null
ck "V2 agent without bo_user_id: agent flag only" "--apply --agent $A1" "$(rvargv)"
has "V2 post says no bo_user_id" "no bo_user_id" "$(sends)"
rvt "$(idf mark-rule ALERT admin $A1 $B1)" >/dev/null
ck "V3 admin with bo_user_id: bo-user flag only" "--apply --bo-user $B1" "$(rvargv)"
rvt "$(idf mark-rule ALERT admin $A1)" >/dev/null
ck "V4 admin without bo_user_id: nothing runs" "" "$(rvargv)"
has "V4 post says not revoked" "no bo_user_id, not revoked" "$(sends)"
hasnt "V4 never claims success" "Auto-revoke ran" "$(sends)"
rvt "$(idf mark-rule ALERT agent not-a-uuid)" >/dev/null
ck "V5 non-UUID id: nothing runs" "" "$(rvargv)"
rvt "$(idf mark-rule ALERT player $A1)" >/dev/null
ck "V6 role player ignored" "" "$(rvargv)"
rvt "$(idf mark-rule ALERT agent $A1 not-a-uuid)" >/dev/null
ck "V7 non-UUID bo_user_id dropped" "--apply --agent $A1" "$(rvargv)"
rvt "$(idf other ALERT agent $A1 $B1)" >/dev/null
ck "V8 unmarked rule: nothing runs" "" "$(rvargv)"
has "V8 unmarked ALERT in auth: would-revoke hint" "Would revoke if \`other\` were marked" "$(sends)"
ST=SUSPICIOUS rvt "$(idf mark-rule SUSPICIOUS agent $A1)" >/dev/null
rvgot="$(rvargv)"
ck "V8b marked rule at SUSPICIOUS still revokes" "--apply --agent $A1" "$rvgot"
rvt "$(idf mark-rule ALERT agent $A1 $B1)" "$(idf mark-rule ALERT agent $A1 $B1)" >/dev/null
ck "V9 same identity twice is revoked once" 1 "$(rvargv | wc -l | tr -d ' ')"
rvt "$(idf mark-rule ALERT agent $A1)" "$(idf mark-rule ALERT agent $A2)" >/dev/null
ck "V9b two identities, two runs" 2 "$(rvargv | wc -l | tr -d ' ')"

pb; rvt "$(idf mark-rule ALERT agent $A1 $B1)" >/dev/null
ck "V10 a Verdict cannot mark a rule: Playbook has no mark" "" "$(rvargv)"
printf '| rule_id | realm | condition | severity |\n|---|---|---|---|\n| `mark-rule` | auth | c | `ALERT` |\n' > "$T/docs/night-watch/playbook.md"
rvt "$(idf mark-rule ALERT agent $A1 $B1)" >/dev/null
ck "V11 Playbook without an auto_revoke column revokes nothing" "" "$(rvargv)"
pb mark-rule

rvcfg report; rvt "$(idf mark-rule ALERT agent $A1 $B1)" >/dev/null
ck "V12 report: nothing runs" "" "$(rvargv)"
has "V12 report: post says what would be revoked" "would revoke sessions: agent \`$A1\`" "$(sends)"
rvcfg off; rvt "$(idf mark-rule ALERT agent $A1 $B1)" "$(idf other ALERT agent $A2)" >/dev/null
ck "V13 off: nothing runs" "" "$(rvargv)"
hasnt "V13 off: post is silent about Auto-revoke" "revoke" "$(sends)"
rvcfg apply "revoke_cap: 1"; rvt "$(idf mark-rule ALERT agent $A1)" "$(idf mark-rule ALERT agent $A2)" >/dev/null
ck "V14 over the cap: nothing runs" "" "$(rvargv)"
has "V14 post says so and mentions people" "over the cap of 1: nothing revoked <@U1>" "$(sends)"

rvcfg apply; F1="$(idf mark-rule ALERT agent $A1 $B1)"
FAKE_REVOKE_EXIT=1 rvt "$F1" >/dev/null
ck "V16 failing command: Tick still posts" "1" "$(nsends | awk '{print ($1>=2)}')"
has "V16 post says it did NOT run, with the exit" "did NOT run for agent \`$A1\`: exit 1" "$(sends)"
has "V16 post gives the command to run" "scripts/revoke --apply --agent $A1 --bo-user $B1" "$(sends)"
has "V16 post mentions people" "<@U1>" "$(sends)"
has "V16 the Verdict itself still posted" "ALERT" "$(sends)"
has "V16 failure logged" '"ok": false' "$(cat "$NWD/revokes.jsonl")"
hasnt "V16 a failure counts nothing" '"count"' "$(cat "$NWD/state.json")"
FAKE_REVOKE_STDERR="run gcloud auth login" FAKE_REVOKE_EXIT=1 rvt "$F1" >/dev/null
has "V17 expired cloud login named" "cloud login expired" "$(sends)"
NIGHT_WATCH_REVOKE_TIMEOUT_SEC=1 FAKE_REVOKE_SLEEP=20 rvt "$F1" >/dev/null
has "V18 timeout reported, Tick finished" "did NOT run for agent \`$A1\`: timeout after 1s" "$(sends)"
mv "$T/scripts/revoke" "$T/scripts/revoke.off"; rvt "$F1" >/dev/null; mv "$T/scripts/revoke.off" "$T/scripts/revoke"
has "V19 missing command reported, Tick finished" "command missing or not executable" "$(sends)"
rvcfg apply; sed -i.bak '/revoke_command/d' "$T/workspace.config.yaml"; rm -f "$T/workspace.config.yaml.bak"
ck "V20 apply without a command is a config error" 2 "$(rvt "$F1")"
rvcfg bogus; ck "V20b unknown mode is a config error" 2 "$(rvt "$F1")"
rvcfg apply "revoke_cap: 0"; ck "V20c bad cap is a config error" 2 "$(rvt "$F1")"
rvcfg apply "revoke_agent_flag: bad flag"; ck "V20d bad flag is a config error" 2 "$(rvt "$F1")"

rvcfg apply; rvt "$F1" >/dev/null; tick 2026-01-01T11:00:00 >/dev/null
ck "V21 repeat Tick revokes again" 2 "$(rvargv | wc -l | tr -d ' ')"
has "V21 count in the post" "revoked 2 time(s)" "$(sendn 3)"
rvcfg off; reset; say "$(vx ALERT "$F1")"; tick 2026-01-01T10:00:00 >/dev/null
nw resolve latest 1 --alert --note known >/dev/null
rvcfg apply; rm -f "$FX/revoke.argv"; tick 2026-01-01T11:00:00 >/dev/null
ck "V22 a finding dropped as Resolved does not revoke" "" "$(rvargv)"
rvcfg apply; reset; say "$(vx ALERT "$F1")"; tick 2026-01-01T10:00:00 >/dev/null
touch -t 202512010000 "$NWD/revokes.jsonl"; say "$OKV"; tick 2026-01-10T10:00:00 >/dev/null
[[ -s "$NWD/revokes.jsonl" ]] && ok "V23 revokes.jsonl survives pruning" || bad "V23 revokes.jsonl survives pruning" "$(ls -a "$NWD")"
pr="$(py "print(n.marked_rules(__import__('pathlib').Path('$T/docs/night-watch/playbook.md')))")"
has "V24 marked_rules reads the Playbook" "mark-rule" "$pr"

# --- Auto-lock ---------------------------------------------------------------------------------------
CONF=90
cp "$T/scripts/revoke" "$T/scripts/lockout"
LK='lock_command: ["scripts/lockout", "--apply"]'
{ echo '| rule_id | realm | condition | severity | auto_revoke | auto_lock |'; echo '|---|---|---|---|---|---|'
  echo '| `lock-rule` | auth | c | `ALERT` | yes | yes |'; echo '| `mark-rule` | auth | c | `ALERT` | yes |  |'
} > "$T/docs/night-watch/playbook.md"
rvcfg apply "$LK"; rvt "$(idf lock-rule ALERT agent $A1 $B1)" >/dev/null
ck "V25 lock rule runs the lock command with the id alone" "--apply $A1" "$(rvargv)"
has "V25 post says locked" "Auto-lock ran: agent \`$A1\`" "$(sends)"
hasnt "V25 a locked account needs no please-lock line" "please lock the account" "$(sends)"
has "V25 attempt logged as a lock" '"action": "lock"' "$(cat "$NWD/revokes.jsonl")"
has "V25 lock command is in the agent's disallowed tools" "Bash(*lockout*)" "$(cat "$FX/claude.argv")"
rvt "$(idf lock-rule ALERT admin $A2)" >/dev/null
ck "V26 admin without bo_user_id is still locked by its id" "--apply $A2" "$(rvargv)"
rvt "$(idf mark-rule ALERT agent $A1 $B1)" >/dev/null
ck "V27 a rule without the lock mark still only revokes" "--apply --agent $A1 --bo-user $B1" "$(rvargv)"
has "V27 and still asks a person to lock" "please lock the account" "$(sends)"
rvt "$(idf mark-rule ALERT agent $A1 $B1)" "$(idf lock-rule ALERT agent $A1 $B1)" >/dev/null
ck "V28 an account under both rules is locked, once" "--apply $A1" "$(rvargv)"
FAKE_REVOKE_EXIT=1 rvt "$(idf lock-rule ALERT agent $A1)" >/dev/null
has "V29 failed lock gives the command and asks a person" "Auto-lock did NOT run" "$(sends)"
has "V29 failed lock keeps the please-lock line" "please lock the account" "$(sends)"
rvcfg report "$LK"; rvt "$(idf lock-rule ALERT agent $A1)" >/dev/null
ck "V30 report: nothing runs" "" "$(rvargv)"
has "V30 report: post says what would be locked" "would lock the account: agent \`$A1\`" "$(sends)"
rvcfg apply; rvt "$(idf lock-rule ALERT agent $A1 $B1)" >/dev/null
ck "V31 no lock_command: the lock mark falls back to the revoke" "--apply --agent $A1 --bo-user $B1" "$(rvargv)"

# --- Auto-ban ----------------------------------------------------------------------------------------
cp "$T/scripts/revoke" "$T/scripts/ban"
BN='ban_command: ["scripts/ban", "--apply"]'
P1=55555555-5555-5555-5555-555555555555; P2=66666666-6666-6666-6666-666666666666
{ echo '| rule_id | realm | condition | severity | auto_revoke | auto_lock | auto_ban |'; echo '|---|---|---|---|---|---|---|'
  echo '| `ban-rule` | auth | c | `ALERT` |  |  | yes |'; echo '| `mark-rule` | auth | c | `ALERT` | yes |  |  |'
} > "$T/docs/night-watch/playbook.md"
rvcfg apply "$BN"; rvt "$(idf ban-rule ALERT player $P1)" >/dev/null
ck "V32 ban rule runs the ban command with the id alone" "--apply $P1" "$(rvargv)"
has "V32 post says banned" "Auto-ban ran: player \`$P1\`" "$(sends)"
has "V32 post says live sessions stay valid" "Banning stops new logins only" "$(sends)"
has "V32 attempt logged as a ban" '"action": "ban"' "$(cat "$NWD/revokes.jsonl")"
has "V32 ban command is in the agent's disallowed tools" "Bash(*ban*)" "$(cat "$FX/claude.argv")"
rvt "$(idf ban-rule ALERT player not-a-uuid)" >/dev/null
ck "V33 non-UUID player id: nothing runs" "" "$(rvargv)"
has "V33 post says not banned" "Not banned: evidence is not a player.id" "$(sends)"
rvt "$(idf ban-rule ALERT agent $A1 $B1)" >/dev/null
ck "V34 staff evidence under a ban rule is not banned, revoked or locked" "" "$(rvargv)"
rvt "$(idf mark-rule ALERT player $P1)" >/dev/null
ck "V35 unmarked rule with a player: nothing runs" "" "$(rvargv)"
FAKE_REVOKE_EXIT=1 rvt "$(idf ban-rule ALERT player $P1)" >/dev/null
has "V36 failed ban says so with the command" "Auto-ban did NOT run for player \`$P1\`" "$(sends)"
has "V36 failed ban gives the command" "scripts/ban --apply $P1" "$(sends)"
PC='{"rule":"fixed","rule_id":"ban-rule","severity":"ALERT","realm":"auth","title":"t","confidence":90,"evidence":[{"kind":"identity","role":"player","id":"'$P1'","code":"OHA0042","label":"l"}]}'
rvt "$PC" >/dev/null
ck "V36b player with a code: the command still gets the id" "--apply $P1" "$(rvargv)"
has "V36b post names the player by code" "Auto-ban ran: player \`OHA0042\`" "$(sends)"
has "V36b evidence line shows the code" '• player — l: `OHA0042`' "$(sends)"
hasnt "V36b post never shows the player id" "$P1" "$(sends)"
FAKE_REVOKE_EXIT=1 rvt "$PC" >/dev/null
has "V36c failed ban names the player by code" "Auto-ban did NOT run for player \`OHA0042\`" "$(sends)"
has "V36c failed ban gives the command by code" "scripts/ban --apply OHA0042" "$(sends)"
hasnt "V36c failed ban never shows the player id" "$P1" "$(sends)"
rvcfg report "$BN"; rvt "$(idf ban-rule ALERT player $P1)" >/dev/null
ck "V37 report: nothing runs" "" "$(rvargv)"
has "V37 report: post says what would be banned" "would ban the player: \`$P1\`" "$(sends)"
rvcfg apply; rvt "$(idf ban-rule ALERT player $P1)" >/dev/null
ck "V38 no ban_command: nothing runs" "" "$(rvargv)"
rvcfg apply "$BN"$'\n''  revoke_cap: 1'; rvt "$(idf ban-rule ALERT player $P1)" "$(idf ban-rule ALERT player $P2)" >/dev/null
ck "V39 bans count against the cap: nothing runs" "" "$(rvargv)"
has "V39 post says over the cap" "over the cap of 1" "$(sends)"
# --- Confidence --------------------------------------------------------------------------------------
{ echo '| rule_id | realm | condition | severity | auto_revoke | auto_lock | auto_ban |'; echo '|---|---|---|---|---|---|---|'
  echo '| `lock-rule` | auth | c | `ALERT` | yes | yes |  |'; echo '| `ban-rule` | auth | c | `ALERT` |  |  | yes |'
} > "$T/docs/night-watch/playbook.md"
rvcfg apply "$LK"$'\n''  '"$BN"
CONF=80 rvt "$(CONF=80 idf lock-rule ALERT agent $A1 $B1)" >/dev/null
ck "C1 confidence 80 locks" "--apply $A1" "$(rvargv)"
ST=SUSPICIOUS CONF=79 rvt "$(CONF=79 idf lock-rule SUSPICIOUS agent $A1 $B1)" >/dev/null
ck "C2 confidence 79 only revokes" "--apply --agent $A1 --bo-user $B1" "$(rvargv)"
has "C2 post says not locked" "Not locked or banned: confidence 79 is under 80%" "$(sends)"
ST=SUSPICIOUS CONF=50 rvt "$(CONF=50 idf lock-rule SUSPICIOUS agent $A1 $B1)" >/dev/null
ck "C3 confidence 50 still revokes" "--apply --agent $A1 --bo-user $B1" "$(rvargv)"
ST=SUSPICIOUS CONF=49 rvt "$(CONF=49 idf lock-rule SUSPICIOUS agent $A1 $B1)" >/dev/null
ck "C4 confidence 49 runs nothing" "" "$(rvargv)"
has "C4 post says nothing done" "Nothing done: confidence 49 is under 50%" "$(sends)"
CONF= rvt "$(CONF= idf lock-rule ALERT agent $A1 $B1)" >/dev/null
ck "C5 no confidence only revokes" "--apply --agent $A1 --bo-user $B1" "$(rvargv)"
ST=SUSPICIOUS CONF=79 rvt "$(CONF=79 idf ban-rule SUSPICIOUS player $P1)" >/dev/null
ck "C6 confidence 79 does not ban" "" "$(rvargv)"
CONF=80 rvt "$(CONF=80 idf ban-rule ALERT player $P1)" >/dev/null
ck "C7 confidence 80 bans" "--apply $P1" "$(rvargv)"

# --- Auto-ban-ip -------------------------------------------------------------------------------------
cp "$T/scripts/revoke" "$T/scripts/ban-ip"
BI='ban_ip_command: ["scripts/ban-ip", "--apply"]'
V4=8.8.8.8; V6=2606:4700:4700:1::/64
{ echo '| rule_id | realm | condition | severity | auto_revoke | auto_lock | auto_ban | auto_ban_ip |'; echo '|---|---|---|---|---|---|---|---|'
  echo '| `ip-rule` | auth | c | `ALERT` |  |  |  | yes |'; echo '| `ban-rule` | auth | c | `ALERT` |  |  | yes |  |'
} > "$T/docs/night-watch/playbook.md"
ipf() { CONF="${3-80}" idf "$1" ALERT "${4:-ip}" "$2"; } # rule id [confidence] [role]
rvcfg apply "$BI"; rvt "$(ipf ip-rule $V4)" >/dev/null
ck "I1 marked rule at confidence 80 bans the address" "--apply $V4" "$(rvargv)"
has "I1 post says banned" "Auto-ban-ip ran: \`$V4\`" "$(sends)"
has "I1 post states the limits" "with no expiry" "$(sends)"
has "I1 attempt logged as an ip ban" '"action": "ban_ip"' "$(cat "$NWD/revokes.jsonl")"
has "I1 ban-ip command is in the agent's disallowed tools" "Bash(*ban-ip*)" "$(cat "$FX/claude.argv")"
rvt "$(ipf ip-rule $V6)" >/dev/null
ck "I2 IPv6 /64 is passed unchanged" "--apply $V6" "$(rvargv)"
rvt "$(ipf ip-rule $V4 79)" >/dev/null
ck "I3 confidence 79: nothing runs" "" "$(rvargv)"
rvt "$(ipf ip-rule $V4 "")" >/dev/null
ck "I4 no confidence: nothing runs" "" "$(rvargv)"
rvt "$(ipf other-rule $V4)" >/dev/null
ck "I5 unmarked rule: nothing runs" "" "$(rvargv)"
rvt "$(ipf ban-rule $V4)" >/dev/null
ck "I6 rule marked only auto_ban: nothing runs" "" "$(rvargv)"
rvt "$(ipf ip-rule $P1 80 player)" >/dev/null
ck "I7 rule marked only auto_ban_ip with player evidence: nothing runs" "" "$(rvargv)"
rvt "$(ipf ip-rule not-an-ip)" >/dev/null
ck "I8 id that is not an address: nothing runs" "" "$(rvargv)"
has "I8 post says not banned" "Not banned: evidence is not an IP address" "$(sends)"
has "I8 post mentions people" "<@U1>" "$(sends)"
FAKE_REVOKE_EXIT=1 rvt "$(ipf ip-rule $V4)" >/dev/null
has "I9 failed ip ban says so" "Auto-ban-ip did NOT run for \`$V4\`" "$(sends)"
has "I9 failed ip ban gives the command" "scripts/ban-ip --apply $V4" "$(sends)"
rvcfg report "$BI"; rvt "$(ipf ip-rule $V4)" >/dev/null
ck "I10 report: nothing runs" "" "$(rvargv)"
has "I10 report: post says what would be banned" "would ban the IP: \`$V4\`" "$(sends)"
rvcfg apply; rvt "$(ipf ip-rule $V4)" >/dev/null
ck "I11 no ban_ip_command: nothing runs" "" "$(rvargv)"
rvcfg apply "$BI"$'\n''  '"$BN"$'\n''  revoke_cap: 1'
rvt "$(ipf ip-rule $V4)" "$(ipf ban-rule $P1 80 player)" >/dev/null
ck "I12 one player and one ip over cap 1: nothing runs" "" "$(rvargv)"
has "I12 post says over the cap" "over the cap of 1" "$(sends)"
unset CONF
cfg; echo "playbook" > "$T/docs/night-watch/playbook.md"

printf '%d passed, %d failed\n' "$pass" "$fail"
[[ $fail -eq 0 ]]
