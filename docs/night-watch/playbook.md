# Night Watch playbook (OFB)

The Tick agent reads this file each slot and follows it. Read-only, production, ALL sites. Purpose:
catch any anomaly, bug, fraud or attack, in any realm, not only payments.

## 1. Environment

- Production label for observability `--env`: `prod` (staging is `staging`; never mix them)
- Production label for the pg and redis triage `env`: `prod`
- Database targets: `mad` (master), `shard_0` .. `shard_9`, `shard_a` .. `shard_f` (query all 16 in parallel)
- Stored amounts are scaled by 1,000,000: divide before comparing to a THB threshold.
- SQL through `pg_triage` must not contain a literal percent sign: use `position()` or `left()`, not LIKE.
- Always call `pg_triage` `disconnect` at the end of the Tick.
- Trace span `http_request` carries tags `uri`, `method`, `identity`, `role`. An admin identity is a UUID;
  a player identity is a player code; `unknown` is unauthenticated.

## 2. Window

The script supplies the window start and end. Use exactly that window for traces. For database rows use
the window plus the previous slot, so a row written at a slot edge is not missed.

## 3. Realms and checks

| Realm | Check |
|---|---|
| auth | `admin` rows created in the window and total admin count; role or status changes; `bo_auth_log` logins by SUSPENDED admins; `POST /admins` by identity; login failures and 401 bursts per identity |
| payments | `player_transaction` grouped by `transaction_type` and `status`: count, sum, max, negatives; `payment_auto_withdrawal_method` and `payment_method` rows changed; admin write routes on the payment service (`agent-webservice-sse`) with ids collapsed: force-complete, admin withdraw-create, `P2P/approve`, `dapay/approve`, `reject`, `manual-transfer`, `/transfer-test` |
| wallet | Negative amounts; one player with withdrawals far above deposits; `PUT /admin/player-bank` volume; deposit bank account records changed (`PUT /banks/agency/deposit/:id`, `PUT /true-money-wallet`): read status, `site_code` and account last 4 only |
| bets | Settlement or payout rows with amount far above the stake pattern of that site; provider callbacks failing in bulk |
| callbacks | Unauthenticated routes: `confirm-core-p2p`, `confirm-core-qr`, `confirm-amp`, `check-amp`, `true-money-wallet`, `bank-transaction/callback`; `player_deposit_core_qr_transaction` completed after `expires_at` |
| enumeration | One admin identity over 1500 requests in the window; sequential `GET /admin/search-players` bursts; one identity calling many distinct player ids |
| content | `/sites/announcement` and other site-content writes by identity |
| infrastructure | Pod restarts and crash loops (`k8s_triage`), stream consumer lag (`redis_triage`), database or cache saturation (`monitoring_triage`) |
| errors | 5xx count and share per service; a route whose error share jumps; new error messages not seen before |

## 4. Fixed rules

A breach mentions people from Tick 1.

| rule_id | realm | condition | severity | auto_revoke | auto_lock | auto_ban | auto_ban_ip |
|---|---|---|---|---|---|---|---|
| `neg-amount` | payments | any `player_transaction` row with `amount < 0` | `ALERT` |  |  |  |  |
| `new-admin` | auth | an `admin` row created in the window, or `POST /admins` by anyone | `ALERT` |  |  |  |  |
| `suspended-active` | auth | a SUSPENDED admin logs in, has traces, or returns to ACTIVE | `ALERT` | yes |  |  |  |
| `auto-withdraw-change` | payments | any `payment_auto_withdrawal_method` row ACTIVE or changed | `ALERT` |  |  |  |  |
| `force-complete` | payments | any force-complete, `/transfer-test`, admin withdraw-create, or any `POST /admin/player-payment/<provider>/approve` call (`P2P`, `dapay`, any other provider), except the routines in section 6 (cap: 10,000 THB for every payment provider (raised from 5,000 for `dapay` on 2026-12-11, then set for all providers, Night Watch thread request); per-key frequency, behaviour and the high band still watched) | `ALERT` |  |  |  |  |
| `big-single` | payments | one COMPLETED DEPOSIT or WITHDRAW of 100,000 THB or more | `ALERT` |  |  |  |  |
| `reject-burst` | payments | more than 5 `POST /admin/player-payment/reject` in the window | `ALERT` |  |  |  |  |
| `admin-burst` | enumeration | one admin identity over 1500 requests in the window | `ALERT` |  |  |  |  |
| `dead-callback` | callbacks | `confirm-core-qr`, non-sse `confirm-core-p2p`, `confirm-amp` or `check-amp` receives traffic (baseline is zero) | `ALERT` |  |  |  |  |
| `shared-device-key` | auth | one device key digest (`jkt`) present in the cache keys `admin_session:*` for 4 or more accounts | `ALERT` | yes |  |  |  |
| `unauth-register-active` | auth | an account created by `POST /auth/agent/register` on a span whose role is `unknown` (no token), which then calls backoffice routes in the window; a register by the Remote role is NOT this rule | `ALERT` | yes |  |  |  |
| `orphan-approve` | payments | an approved BANK WITHDRAW whose `player_transaction` has no create row in `player_transaction_log`: a create row is `สร้างรายการ` (player request, `Auto`, nil id), `สร้างรายการโดยแอดมิน` (admin request), or, for an agency request, the first row with `admin_name` `agency`, NULL `admin_id` and NULL `remark`; deposits are out of this rule | `ALERT` | yes |  |  |  |
| `fast-approve-burst` | payments | one identity approves 5 or more withdrawals in the window, each within 10 seconds of the row being created; service actors (`Auto`, nil id: auto-withdraw and provider callbacks) are excluded | `ALERT` | yes |  |  |  |
| `withdraw-dest-mismatch` | payments | a withdraw paid to an account that differs from the player's registered `player_bank`, AND no `PUT /admin/player-bank` trace for that player after the withdraw request time (with such a trace it is routine) | `ALERT` | yes |  |  |  |
| `slip-reused` | payments | one slip / `core_transaction_id` applied to more than one player | `ALERT` | yes |  |  |  |
| `slip-mismatch-flagged` | payments | a manual slip match where the payer account differs from the player's registered account AND the acting identity also matches an auth rule in the same Tick | `ALERT` | yes |  |  |  |
| `attacker-session-reuse` | auth | an agent or admin identity already named as attacker-held or compromised in an earlier ALERT (state notes, or an account that was locked and is ACTIVE again) has backoffice traces in the window, whether on an existing session (no new `bo_auth_log` row) or a fresh login; a rejected call (`ADA-001`) still counts | `ALERT` | yes | yes |  |  |
| `attacker-ip-login` | auth | a successful login (`bo_auth_log`) to any agent or admin account from a client IP already named as the attacker's in an earlier ALERT or in the state notes; every account that IP logged into in the window is evidence, whatever its status now; the same holds for a player login or registration from that IP (player audit tables on the shard), whose player is evidence too | `ALERT` | yes | yes | yes |  |
| `cross-agency-read` | auth | an agent reads `/agency/<id>/...` of an agency that is not its own and gets 200 | `ALERT` |  |  |  |  |
| `mid-single` | payments | one COMPLETED DEPOSIT or WITHDRAW of 50,000 THB or more | `SUSPICIOUS` |  |  |  |  |
| `deposit-account-change` | wallet | a deposit bank record set ACTIVE with an account not seen before | `SUSPICIOUS` |  |  |  |  |
| `new-write-route` | any | an admin write route never recorded in the state file | `SUSPICIOUS` |  |  |  |  |
| `crash-loop` | infrastructure | a production pod restarting repeatedly in the window | `SUSPICIOUS` |  |  |  |  |
| `slip-mismatch` | payments | a manual slip match where payer and registered account differ, alone (manual match is the designed path for unregistered payers) | `SUSPICIOUS` |  |  |  |  |
| `deposit-provider-cycling` | payments | one player (or one client IP) creates deposits through 3 or more distinct payment providers in the window (for example SECUREPAY, SWIFTPAY, PAYDAY, P2PAY, JKPAYMENT), every one FAILED or REJECTED, no COMPLETED deposit and no bet; a repeated amount (for example 100 THB), or one attempt of 20,000 THB or more, is extra evidence | `SUSPICIOUS` |  |  | yes |  |
| `sequential-synthetic-signup` | auth | 3 or more player registrations on one site within 10 minutes that share a pattern: sequential or arithmetic phone numbers, a bank account number differing only in a counter (for example `550-0-00000-N`), or sign-ups seconds apart from one client IP; confirm on the shard player tables, then list every player of the pattern | `SUSPICIOUS` |  |  |  |  |
| `free-credit-farm` | payments | 5 or more player registrations from one client IP (across any sites) in the window or the day before, every one with 0 COMPLETED deposits, that claimed the same free-credit promotion (for example `WOF_OPEN`, WHEEL_OF_FORTUNE, seconds after signup); a COMPLETED free-credit WITHDRAW by any of them is extra evidence; one IP with several real-looking players alone (NAT, mobile carrier) is not this rule | `SUSPICIOUS` |  |  | yes | yes |

Auto-lock (requested in the Night Watch thread, 2026-12-19): an account an attacker used is locked, not only reported. A rule marked `yes` in `auto_lock` makes the script lock each account in the finding's identity evidence (`agent.status = DISABLED`, `admin.status = SUSPENDED`) and then revoke its sessions, when `night_watch.lock_command` is set; until then the same rule only revokes. So for `attacker-ip-login` and `attacker-session-reuse`, name EVERY account the attacker used as its own `kind: identity` item, never a sample of them and never only in the text: mostly agents, but check `admin` for the same IP and the same sessions too, and write an admin as `role: admin` with `admin.id`. Use these two rule ids exactly; a finding under another name is not locked. The agent never locks anything itself.

Auto-ban: a player an attacker used is banned. A rule marked `yes` in `auto_ban` (`attacker-ip-login`, `deposit-provider-cycling` and `free-credit-farm`) makes the script ban each player in the finding's identity evidence, when `night_watch.ban_command` is set. Write a player as its own `kind: identity` item with `role: player`, `id` = `player.id` (the UUID) and `target` = the shard (`shard_<hex>`). A trace `identity` is a player CODE, not `player.id`: select `player.id` on the shard first, and if you cannot, write the player as "player unknown" and it is not banned (a non-UUID id is never banned; a person is mentioned). Staff evidence is never banned and player evidence is never locked or revoked. A ban stops new logins only; the script never unbans. Money rules (`withdraw-dest-mismatch`, `slip-reused`, `orphan-approve`) and `attacker-session-reuse` are not marked: a customer can trigger them. The agent never bans anything itself.

Auto-ban-ip: the client address a farm signs up from is put on the blocklist. A rule marked `yes` in `auto_ban_ip` (`free-credit-farm` only) makes the script ban each address in the finding's identity evidence, when `night_watch.ban_ip_command` is set. Write the address as its own `kind: identity` item with `role: ip` and `id` = the address; an IPv6 client is written as its `/64`. An address is eligible only when ALL hold: the finding itself scores 80 or more under the `free-credit-farm` conditions below; NO player who registered or logged in from that address, on any of the 16 shards, has a COMPLETED deposit; and at least one farm signup from it is inside the window. If a shard could not be read, or any condition fails, leave the item out, name the address in the text and say why; the player bans of the same finding are not affected. Never write a proxy, load balancer or server address, and never write a range other than an IPv6 `/64`. The ban blocks phone lookup, signup and login from that address on every site, has no expiry, and the script never unbans; live sessions continue. The agent never bans an address itself.

Confidence (requested in the Night Watch thread, 2026-12-20, after `attacker-session-reuse` locked an agent on a new IP with no link to the attacker): every finding for a rule marked in `auto_revoke`, `auto_lock`, `auto_ban` or `auto_ban_ip` carries `confidence` 0-100, how sure you are the evidence is the attacker and not the account owner or a customer. The script acts on it: 80 or more is CONFIRMED, severity `ALERT`, and the marked lock and ban run (agents, admins and players alike); 50 to 79 is SUSPICIOUS, severity `SUSPICIOUS`, and only the session revoke runs, with no lock and no ban, only the mark in the post; under 50 nothing runs. A finding without `confidence` only revokes. 80 or more needs a direct link to the attacker, one of: a client IP already named as the attacker's, an attacker-held session or device key reused, a request pattern only the attacker made (enumeration, the attacker's known routes), or the account used right after the attacker's own foothold with no ops hand-over. For `deposit-provider-cycling`, 80 or more needs the cycling player to match the attacker pattern too: a synthetic signup (`sequential-synthetic-signup`), or a client IP already named as the attacker's; cycling alone by a player with real history (a COMPLETED deposit or a bet before the window) is 50 to 79 at most, because a customer can trigger it. For `free-credit-farm`, 80 or more needs ALL of: 5 or more accounts on the one client IP, every one with 0 COMPLETED deposits, the same free-credit promotion claimed, and a withdraw of free credit by one of them or a signup pattern (`sequential-synthetic-signup`); fewer accounts or any mixed evidence is 50 to 79 at most. Ban only the zero-deposit players, each as its own `kind: identity` item (`role: player`, `id` = `player.id`, `target` = shard); a player on that IP with a COMPLETED deposit is never an identity item, name it in the text for ops review, and ask ops to hold the pending WD of the farm. A previously compromised account with a login from a NEW IP that no earlier ALERT names, no attacker session or device reuse, and ops having re-enabled it, is 50 to 79 at most: the owner may be back. Say in the title which of these the score rests on. A person who confirms the owner was not the one raises it by locking by hand.

Auto-revoke evidence: a finding for a rule marked `yes` in `auto_revoke` must carry evidence `kind: identity` for WHO ACTED, with `role` (`agent` or `admin`), `id` (`agent.id` for an agent, `admin.id` for an admin) and `bo_user_id` whenever it can be read. The agent never revokes anything itself. An identity it cannot name is written as "actor unknown" and is not revoked. Actor sources: agency approve stores `agent.id` in the approve log row's `admin_id` column; admin actions stamp `action_user` as `name (admin_id)`; agency match-slip stores no actor (the log says `Auto` with the nil id), so match it from traces or write "actor unknown".

## 5. Count rules

Store each measured value under its `baseline_key` in `state_update.baselines`, keyed per hour of day
where traffic follows the clock.

| rule_id | metric | baseline_key | SUSPICIOUS at | ALERT at |
|---|---|---|---|---|
| `withdraw-vs-deposit` | withdraw total divided by deposit total, per shard | `wd_ratio.<shard>` | 2x baseline | 4x baseline |
| `p2p-callback` | `confirm-core-p2p` callbacks | `cb.p2p` | 2x baseline | 600 per hour |
| `player-bank-edit` | `PUT /admin/player-bank` | `adm.player_bank` | more than 10 | 3x that |
| `payment-method-toggle` | `PUT /admin/player-payment/payment-method` | `adm.pm_toggle` | more than 5 | several methods at once |
| `late-settle` | core QR rows completed after expiry, per shard | `late.<shard>` | 3x baseline | 6x baseline |
| `err-5xx` | 5xx count per service | `err.<service>` | 3x baseline | 10x baseline |
| `login-fail` | failed admin logins and 401 responses | `auth.fail` | 3x baseline | 10x baseline |
| `announcement-edit` | site announcement writes | `content.announce` | more than 20 | text that is not a test or notice |

## 6. Known routine

Do not flag these.

- Traffic falls overnight; lower counts are normal. CASHBACK rows jump after 00:00 local (daily payout run).
- `auth/agent/register` and `auth/agent/login` by the Remote role arrive in pairs and stay routine. A register on a span with role `unknown` (no token) is never routine: see `unauth-register-active`.
- A single `reject` by a working admin; `rejected-to-pending`; `DELETE /reconcile-transaction`; manual
  `deposit/confirm-core-p2p` by an admin below 20,000 THB and at most 5 per window.
- A deposit bank record going to `suspended` by a working admin.
- Deposit method toggles, 2 to 9 per day.
- Late-settled core QR rows at the learned level are normal on busy shards.
- `POST /players/ban` by an Owner role.
- `POST /admin/player-payment/P2P/approve` by a working DM admin (e.g. `03518ef7`) at 8 to 30 per hour in working
  hours, each at most 10,000 THB (raised from 5,000 on 2026-11-29, Night Watch thread request), one client IP, BGB
  attempt 1. A `503 BP-008 insufficient_credit` from a provider (JKPAYMENT) followed by a re-approve on another
  provider is normal. Still ALERT: the same payment id approved with 200 twice, an amount over 10,000 THB, a new
  admin identity or IP, or a negative amount. The cap is an amount limit only: it never excuses the actor, the
  IP, the count or the pattern.
  Frequency watch: within the cap, still flag an abnormal count per player code, per receiving bank
  account, per client IP, per admin, or per agent/site (compare with the learned baseline in the same window: a
  burst on one key, the same player or account approved repeatedly, or many small approvals summing past the
  cap). Name the key and the count in the finding.
  High-band watch (`P2P/approve` above 5,000 up to 10,000 THB): the amount alone is routine, but read the
  player's `player_transaction` rows for every such approval and judge it as section 8b judges
  `manual-transfer`: real stakes and payouts before the withdrawal, and a working DM with a known id. Flag it
  when the withdrawal is not explained by play (deposit or credit in, little or no betting, then out), when
  one player, receiving account, admin or IP takes several high-band approvals in the window, when amounts
  cluster just under the cap (e.g. repeated 9,500 to 10,000), or when one withdrawal looks split into parts
  that each stay under the cap. Learn the high-band count per admin and per site in
  `state_update.baselines` (`p2p.high.<admin>`, `p2p.high.<site>`) and flag 2x that baseline.
  Behaviour watch: within the cap, still flag money in followed at once by money out, repeated: a
  player whose balance rises (deposit, manual credit, bonus, transfer in) and who withdraws most of it within
  minutes with little or no betting between, more than once in the window or again across Ticks. Also flag a
  fixed pattern that repeats: the same amount or amount sequence, the same interval, or the same
  player-to-account pairing, on one key or copied across several players. Read the player's
  `player_transaction` rows around each approval to check. Name the key, the pattern and the count in the
  finding; record the pattern in `state_update.notes` so the next Tick can see it recur.
- `POST /admin/player-payment/dapay/approve` by any working DM admin while
  `payment_auto_withdrawal_method` DAPAY is ACTIVE (set on 2026-11-24 by an operator, directly in the database):
  a sanctioned withdrawal flow, each at most 10,000 THB (raised from 5,000 on 2026-12-11, Night Watch thread request). There is no approver allow-list (dropped on 2026-11-29,
  Night Watch thread request): an ACTIVE DM admin approving DAPAY for the first time is routine. Do not flag
  the identity and do not ask whether the admin is sanctioned; record the admin id in `state_update.notes`.
  Only the allow-list is dropped, the IP check is not: a new IP still raises, a first-time approver's included.
  Still ALERT on the actor when the identity is not a working DM admin: not ACTIVE, another role, or an `admin`
  row created in the window (`new-admin`, `suspended-active`). Count per hour has no fixed band yet: learn it
  per admin in `state_update.baselines` (about 5 per hour in the first days). Everything else the `P2P/approve`
  routine above still raises applies here unchanged, to detect attack and fraud: the same payment id approved
  with 200 twice, an amount over 10,000 THB, a new IP, a negative amount, and the full Frequency watch and
  Behaviour watch.
- `POST /admin/player-payment/<provider>/approve` on any other payment provider (not `P2P`, not `dapay`): same cap,
  10,000 THB for all payment providers (Night Watch thread request, 2026-12-11), and the same checks as the
  `dapay/approve` routine: working ACTIVE DM admin, no new IP, no double 200 on one payment id, no negative amount,
  full Frequency watch and Behaviour watch. An amount over 10,000 THB is ALERT.
- OG team scraping on site `OGSP8` ("OGScraping", bulk players `OGSP800000002`..`OGSP800000032`, PGSOFT2
  EurekaLegends, about 32 bets/s): a known sampling script. It drives high CPU on Cloud SQL `agent-prod-ass-2`
  (`shard_2`), seen Oct 22/23, Nov 11/12 and Nov 19. Do not flag this CPU or this traffic alone. Still flag it
  when the load reaches another service, another shard (not `shard_2`) or another database instance, or when
  traffic comes from a site or players outside this set.
- `/v1/ashx/*` on `agent-webservice` (added 2026-12-05, Night Watch thread request): the affiliate transfer
  API, not a probe. The routes exist in `agent-webservice/src/routes/affiliate_route.rs` (`setScore.ashx`
  deposit/withdraw, `account.ashx`, `common.ashx`, the report and query routes). A caller authenticates with
  `authcode` + `sign` in the request, not a session, so `role=unknown` is expected here; about 6 to 30
  `setScore.ashx` calls per day. Routine only when confirmed as legitimate use, so confirm before dropping
  it: open one sample trace per caller, read the response body (`code: 0`; this API answers HTTP 200 even on
  a refusal, so the status alone proves nothing) and match the `authcode` to an ACTIVE `site_affiliate` row.
  Still flag: an `authcode` that matches no ACTIVE `site_affiliate` row, repeated refusals (`code` not 0,
  e.g. `-99`, or a failed `sign`) from one caller, an `/ashx/` path that is not in the route file, a count
  far above the learned baseline (`affiliate.ashx.<site>`), a negative amount, and money in followed at once
  by money out with no bets, more than once in the window or again across Ticks (the Behaviour watch above).
  Never write the `authcode` or `sign` value in a finding: name the site code and agency id instead.

## 7. Leads

If a check shows something the rules do not cover, follow it for a few queries: open a sample trace with
`scripts/observability/get-trace.sh <id> --env prod`, or read the related rows. A lead finding uses
`rule: "lead"` and must cite evidence ids (trace id, row id, admin id, player code). No evidence id, no
finding. Record identities and routes carried over from earlier Ticks in `state_update.notes`, and do not
report the same unchanged item twice.

## 8. Re-authentication

| Realm | Re-authenticate |
|---|---|
| database (`pg_triage`), cache (`redis_triage`) | Google account login for the triage tunnel, then restart the tunnel |
| cluster (`k8s_triage`), metrics (`monitoring_triage`) | `gcloud` login by a person |
| traces | observability adapter credentials in its local config |

Return `BLIND` only when the database or traces cannot be read at all. One unreadable minor realm is a
gap, not `BLIND`.

## 8a. Who and where

Every finding names, whenever it applies and the data shows it: the player code, the `site_code`, and the
actor account: the full admin id plus `username`, display name and e-mail from `admin` (for an agent: the
same from the agent table). Take them from the evidence rows or
trace tags (`identity`, `role`); join `player_transaction`, `admin` or the site tables when a row has only
an internal id. Write `site_code`, player code and actor in the finding text, not only in the evidence
list. If one cannot be found, write `unknown` for it; never guess.

## 8b. Who completed a withdrawal

A withdrawal missing from the `P2P/approve` / `dapay/approve` trace list is not an `unknown` approver, and
not auto-withdraw by default. Before writing `unknown`, read the shard rows, then the payment service:

1. `player_transaction` on the shard: `editing_by` holds the admin **name** (not the id) or `Auto`;
   `action_user` holds `<name> (<admin id>)` when an approve route recorded it.
2. `player_transaction_log` by `player_transaction_id`: `admin_id`, `admin_name`, `remark`. The row after
   `สร้างรายการ` (`Auto`, nil id) is the actor who completed it. Join `admin` on mad for username, role, status.
3. `player_withdraw_transaction`: `channel`, `payment_method_code`.
4. `agent-webservice-sse` span `http_request` filtered by `--tag identity=<admin id>` and grouped
   `--by uri` (this service fills `uri`, not `http.target` or `http.route`).
5. Traces are lossy: a request can be logged with zero spans stored. When step 4 finds nothing, read the
   service logs: `get-logs.sh --env prod --service agent-webservice-sse --body-contains <player_transaction_id>`
   (the `=== Request body` line). Cite the log timestamp as evidence; never quote the body.

Signatures:

| Path | `editing_by` | `action_user` | `transferred_at` | channel / method |
|---|---|---|---|---|
| `POST /admin/player-payment/manual-transfer` | admin name | NULL | whole second, typed by the admin, seconds before `updated_at` | `BANK` / NULL |
| `P2P/approve`, `dapay/approve` | `Auto` | `<name> (<admin id>)` | equals `updated_at` | `P2P` or `DAPAY` / provider code |

Name the path and the admin in the finding. `manual-transfer` is the common bank path (`shard_5`: 324 of
716 completed withdrawals over 2026-11-23..26) and has no cap in section 6: judge it by the player's play
(real stakes and payouts before the withdrawal) and by the admin (working DM, known id).

## 9. Never

- No call to a deployed endpoint.
- No write of any kind: no row, key, ticket, comment, post or merge request. The script, not the agent, may run an Auto-revoke, Auto-lock, Auto-ban or Auto-ban-ip for a marked rule (ADR 0050, 0051, 0052).
- No player or end-customer personal data in the output: no email, phone, bank account number, holder name
  or raw log body. Use player codes, trace ids, account last 4 and counts.
- A client or admin IP address (IPv4 or IPv6) is NOT masked: always write it in full, every time it matters to a
  finding (the attacker's, the customer's, the shared signup IP). Never "foreign IP" or "new IP" without the address.
  The categories allowed in full are set by `night_watch.allow_pii` (default: IP addresses; set `[]` to mask them).
- Internal staff are the exception: name an admin or agent actor by full id, username, display name and
  e-mail (identity evidence with `role` admin or agent).
