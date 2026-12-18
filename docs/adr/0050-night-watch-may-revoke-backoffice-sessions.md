# Night Watch may revoke backoffice sessions, and nothing else

**Status:** Accepted.

## Context

Night Watch was a read-only watch: it found an attack and a person acted on it. In a live attack the
attacker kept working for the hour or more between the post and the person. The one cheap response,
ending the account's live sessions, is safe to get wrong (the owner logs in again) and was already a
script a person ran by hand.

## Decision

Night Watch may perform one write against production: an **Auto-revoke**. It ends the backoffice
sessions of an identity, in the same Tick that found it. It never changes an account's status and
never touches money.

- **The script acts, the agent proposes.** As in [ADR 0047](0047-the-night-watch-script-owns-posting.md),
  the Tick agent returns only a Verdict. The script takes the targets from the `identity` evidence of
  a finding and runs the revoke command itself. The Tick launch removes the revoke command from the
  agent's tools.
- **The Playbook decides which rules revoke.** A fixed rule carries an auto-revoke mark in the
  Playbook. The script reads the mark from the Playbook; it does not trust the Verdict to say so. An
  `ALERT` finding in the `auth` realm with no mark is posted as "would revoke if marked", and nothing
  is done.
- **The target is exactly the evidence.** Only an identity that is in the finding's evidence, with
  role `admin` or `agent`, given as a UUID. No name lookup and no accounts it created.
- **One fence: a cap per Tick** (default 20). Over the cap, nothing is revoked and people are
  mentioned. A marked Resolved case stops the Auto-revoke for its evidence.
- **Repeat while the rule matches.** The account stays active, so it can log in again; every Tick
  that matches revokes again and the post says how many times.
- **A failed revoke never fails the Tick.** The Verdict is posted as usual with a line that the
  revoke did not happen, a mention, and the command for a person to run. Each revoke is appended to a
  log under `agent_logs/night-watch/`.
- **Off by default.** `night_watch.auto_revoke` is `off | report | apply`, and the revoke command is
  configuration: the engine knows no product's script.

## Considered options

- **The agent runs the revoke itself.** Rejected: the rule becomes prompt text that drifts, and
  production data the attacker controls (a username, a remark) reaches the agent that holds the tool.
- **Also disable the account.** Rejected: it is an unattended write to the production database, and
  a false positive locks a real customer out until a person undoes it. A wrong revoke costs a login.
- **A protected list and an account-age limit.** Rejected: the attacker was seen using any account,
  old or new, so a fence keyed on who the account is becomes the attacker's blind spot.
- **A service account with a key file for the tunnel.** Rejected for now: a permanent credential that
  reaches the production cache. The revoke uses the operator's own cloud login.

## Consequences

- Night Watch is no longer read-only. The exception is one command, one kind of target.
- An Auto-revoke delays an attacker; it does not stop one. The post must still ask a person to lock
  the account, and a stateless admin token is not affected by a revoke at all.
- When the operator's cloud login has expired, the Auto-revoke does not run until a person logs in
  again. The post says so; nothing retries before the next Tick.
- A rule can revoke only when its evidence names who acted. Where the backend records no actor, the
  agent must match one from traces, and when it cannot, the finding is posted with "actor unknown,
  not revoked".
- An unmarked rule never revokes, so an attacker who avoids every marked rule is only reported.
- Evidence carries an optional `bo_user_id`, because the trace identity of an admin is `admin.id`, which is not the key the session store uses. An admin with no `bo_user_id` in evidence is reported as not revoked, never as success.
