# Night Watch may lock accounts and ban players for marked rules

**Status:** Accepted. Supersedes the "Also disable the account" rejection in
[ADR 0050](0050-night-watch-may-revoke-backoffice-sessions.md), for marked rules only.

## Context

[ADR 0050](0050-night-watch-may-revoke-backoffice-sessions.md) let Night Watch revoke sessions and
rejected disabling accounts, because a false positive would lock a real customer out until a person
undid it. In practice a revoke only delays an attacker whose account stays active and who logs in
again, and a person still had to lock the account by hand. Two rules now have evidence that is
reliably an attacker's: `attacker-session-reuse` and `attacker-ip-login`. The second also reaches
players that logged in or registered from the attacker's IP.

## Decision

Night Watch may, for a rule a person marked in the Playbook, **lock** a staff account (**Auto-lock**)
and **ban** a player (**Auto-ban**), in the same Tick that found it. Everything in ADR 0050 about who
acts and how still holds: the agent only returns a Verdict, the script reads the marks from the
Playbook and runs a configured command, a cap and a mode (`off | report | apply`) fence it, a failure
never fails the Tick, and every attempt is appended to `revokes.jsonl`.

- **Auto-lock.** A rule marked `yes` in `auto_lock` runs `night_watch.lock_command <id>` for each
  `agent` or `admin` identity in the evidence: `agent.status = DISABLED`, `admin.status = SUSPENDED`,
  then the revoke. Without `lock_command` the rule falls back to its `auto_revoke` mark.
- **Auto-ban.** A rule marked `yes` in `auto_ban` runs `night_watch.ban_command <id>` for each
  `player` identity in the evidence whose `id` is a `player.id` UUID. A trace identity is a player
  code and is not enough: the agent must select `player.id` on the shard first. A non-UUID id is not
  banned and a person is mentioned. Without `ban_command` the mark is ignored.
- **Roles never cross.** Staff evidence is never banned; player evidence is never locked or revoked.
- **Marks stay narrow.** Only `attacker-session-reuse` (lock) and `attacker-ip-login` (lock and ban)
  are marked, plus `free-credit-farm` (ban only, zero-deposit players on a 5+ account one-IP farm, confidence-gated) and `deposit-provider-cycling` (ban only, confidence-gated: 80+ needs a synthetic-signup or attacker-IP link). The money rules (`withdraw-dest-mismatch`, `slip-reused`, `orphan-approve`) are not,
  because a customer can trigger them.
- **Bans share the revoke cap** and the command timeout, so a runaway rule cannot ban without limit.
- **Nothing unlocks or unbans.** Neither command can undo itself; a person does that by hand.

## Considered options

- **Keep ADR 0050's ban on disabling accounts.** Rejected for marked rules: the manual lock arrived
  an hour or more after the attack, which is the gap this work closes.
- **Ban on any ALERT in a realm.** Rejected: the marks stay per rule so a person decides each one.
- **Ban by player code from the trace.** Rejected: the code is resolved to `player.id` on a shard,
  and guessing the shard from a code is the agent's job to prove, not the script's to assume.

## Consequences

- A false positive on a marked rule locks a real staff account or bans a real customer until a person
  unlocks or unbans by hand. Marking a rule accepts that cost; mark only rules whose evidence is an
  attacker.
- A ban stops new logins only. `player_auth` in the agent web service accepts an ACTIVE token in
  `player_session_token`, and `ban_players` does not revoke it, so a live player session stays valid.
  Revoking player sessions is a non-goal here and a follow-up.
- The ban script's database function must be installed and executable by the shard roles before
  `ban_command` is set in production.
