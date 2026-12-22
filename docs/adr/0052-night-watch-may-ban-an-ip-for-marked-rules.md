# Night Watch may ban an IP address for marked rules

**Status:** Accepted. Extends [ADR 0051](0051-night-watch-may-lock-and-ban-for-marked-rules.md), which covers
staff accounts and players only.

## Context

A free-credit farm creates many accounts from one address. Banning those players does not stop the next signup.
The blocklist stops it, but an address is not a person: real customers can share it.

## Decision

Night Watch may, for a rule a person marked `yes` in `auto_ban_ip`, run `night_watch.ban_ip_command <address>` for each
`identity` evidence item with `role` `ip` (**Auto-ban-ip**). The fences of ADR 0051 apply unchanged: the agent only
returns a Verdict, the confidence bar is 80, the mode and cap are shared, every attempt is logged.

- **Widths.** One public IPv4 address, one public IPv6 address, or an IPv6 `/64`. The ban command refuses the rest.
- **Depositing players.** An address is eligible only when no player who registered or logged in from it, on any
  shard, has a completed deposit. The Playbook condition carries this; the agent checks it, not the script.
- **No expiry and no unban.** A person removes the blocklist key by hand.

## Considered options

- **Ban a wider range.** Rejected: it reaches too many unrelated people.
- **Expire by default.** Rejected: the person asked for a persistent ban.
- **A gateway rule.** Rejected: the application blocklist already exists.

## Consequences

- A shared address can refuse a real customer later. The depositing-player condition reduces this and does not
  remove it.
- An attacker who changes address is not stopped.
