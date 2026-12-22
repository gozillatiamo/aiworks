# Night Watch playbook (template)

Copy to the path set in `night_watch.playbook` (default `docs/night-watch/playbook.md`) and fill in
every `<placeholder>`. The Tick agent reads this file each slot and follows it; it adds no rules of
its own. Keep rules short and testable: a rule the agent cannot check with a read-only query belongs
in "Known routine" or nowhere.

## 1. Environment

- Production label for observability `--env`: `<production-env-label>`
- Production label for the pg and redis triage `env`: `prod`
- Database targets: `<master target>`, `<shard targets or "none">`
- Name the production environment here, and nowhere else in the framework. Pass this label on every
  observability call: a call without it mixes other environments into the evidence.

## 2. Window

The script supplies the window start and end for each Tick. Use exactly that window. Do not widen it
to chase a hunch; follow a lead only as in section 7.

## 3. Realms and checks

| Realm | Check |
|---|---|
| auth | New administrators, privileged role changes, logins by disabled identities |
| payments | Changes to payout or auto-withdrawal methods, forced completions |
| wallet | Negative amounts, a single amount over `<threshold>` (stored amounts are scaled: divide first) |
| callbacks | Unauthenticated callback routes with traffic where the baseline is zero |
| infrastructure | Pod restarts, consumer lag, a database or cache at its ceiling |
| errors | 5xx share per service against its baseline |

## 4. Fixed rules

A fixed rule has a hard condition. A breach mentions people from Tick 1.

| rule_id | realm | condition | severity | auto_revoke | auto_lock | auto_ban | auto_ban_ip |
|---|---|---|---|---|---|---|---|
| `<fixed-1>` | `<realm>` | `<condition, e.g. a new administrator appeared in the window>` | `ALERT` | no | no | no | no |

`auto_revoke` = `yes` makes the Night Watch script (never the agent) revoke the sessions of the staff identities in a
breach's evidence, when `night_watch.auto_revoke` is `apply`. Any other value, or no such column, means no revoke.

`auto_lock` = `yes` makes the script lock those accounts instead (status change, then the revoke), when
`night_watch.lock_command` is also set. Without `lock_command` the rule falls back to its `auto_revoke` mark. Mark only
rules whose evidence is an account an attacker used: the lock is not undone by the script.

`auto_ban` = `yes` makes the script ban the players in a breach's evidence (`kind` `identity`, `role` `player`, `id` =
`player.id`, `code` = `player.code`: posts name the player by code), when `night_watch.ban_command` is set. A ban stops new logins only and the script never unbans. Mark only
rules whose player evidence is an attacker, never a customer who merely triggered the rule.

`auto_ban_ip` = `yes` makes the script ban the addresses in a breach's evidence (`kind` `identity`, `role` `ip`, `id` =
a full address or an IPv6 `/64`), when `night_watch.ban_ip_command` is set. Real customers can share an address and the
script never unbans, so the rule's condition must say when an address is eligible.

## 5. Count rules

A count rule compares a measured number to a learned baseline. For the first 24 successful Ticks a
count finding is labelled "baseline learning" and mentions nobody. Store each measured value under its
`baseline_key` in `state_update.baselines`.

| rule_id | metric | baseline_key | SUSPICIOUS at | ALERT at |
|---|---|---|---|---|
| `<count-1>` | `<metric, e.g. 5xx per hour for service X>` | `<key>` | `<x baseline>` | `<y baseline>` |

## 6. Known routine

Patterns that look odd but are normal. Do not flag them.

- `<pattern>`

## 7. Leads

If a check shows something the rules do not cover, you may follow it for a few queries. A lead finding
uses `rule: "lead"` and must cite evidence ids. No evidence id, no finding. Every evidence item has a
label saying what it is.

## 8. Re-authentication

When a realm cannot be read, return `BLIND` and name what to re-authenticate:

| Realm | Re-authenticate |
|---|---|
| `<realm>` | `<e.g. the tunnel or login command a person must run>` |

## 9. Never

- No call to a deployed endpoint (no curl, wget or HTTP client).
- No write of any kind: no row, key, ticket, comment, post or merge request.
- No end-customer personal data in the output: no email, phone, wallet, bank account, national id or name.
  Use identifiers (`*_code`, UUIDs, trace ids) and counts. Internal staff are the exception: for an admin or
  agent actor, identity evidence carries the full id, username, display name and e-mail.
- A client or admin IP address (IPv4 or IPv6) is NOT masked: always write it in full, every time it matters to a
  finding (the attacker's, the customer's, the shared signup IP). Never "foreign IP" or "new IP" without the address.
  The categories allowed in full are set by `night_watch.allow_pii` (default: IP addresses; set `[]` to mask them).
- Name every site and promotion in full. A site is `<site name>` / `<site code>` (never a bare site id). A promotion is
  `<promotion name>` / `<promotion code>` plus its type (free-credit, cashback, WOF, ...). Read them from the site and
  promotion tables; if one cannot be read, say so, never leave a bare uuid or prefix.
