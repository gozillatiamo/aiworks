# scripts/redis — deployed Redis (staging + production), read-only

`redis_triage_mcp.py` is an **on-demand, read-only MCP server** over the OFB **production** and
**staging** Redis. One process serves both; which one a tool touches is chosen **per call** by a
`target` argument, and there is **no default** — `prod` is only ever reached by naming it.

It is the cache/stream counterpart of `scripts/db/` (Postgres rows) and of the SigNoz
`telemetry-triage` flow (logs/traces): ground-truth live state for root-causing an issue,
read-only, with a clean teardown. The driving skill is `redis-triage`
(`.claude/skills/redis-triage/`).

Neither Redis is reachable from a laptop, so **the server owns its own SSH tunnel**.

| Target    | VM                    | Forward                              | Masking | Opt-in |
|-----------|-----------------------|--------------------------------------|---------|--------|
| `staging` | `ofb-staging-vm`      | `127.0.0.1:6378` → `10.148.0.84:6379` | off — staging is not the prod boundary | none |
| `prod`    | `agent-prod-redis-vm` | `127.0.0.1:6377` → `10.148.0.60:6379` | on — credentials masked at the source | `triage.prod: true` |

Neither port is `6379`, so the local dev Redis (`mcp__redis`) is never shadowed.

## Setup (one-time, per machine)

There are no credentials to configure: the access gate is **gcloud IAM on the VM**, so the only
prerequisite is being logged in.

```bash
gcloud auth login                                       # user credential (compute ssh needs it)
uv run scripts/redis/redis_triage_mcp.py --selftest       # deps + guards, no network
```

`aiworks` registers the server for you (it does the same for `pg_triage`):

```bash
./aiworks setup                     # or, on its own: scripts/triage-mcp.sh sync
scripts/triage-mcp.sh status        # policy + what is registered
```

Restart the session so it connects; the `mcp__redis_triage__*` tools then appear. `target="staging"`
works from here on — staging needs no opt-in.

**`target="prod"` does**, and the server refuses it (before spawning a tunnel) until this machine
opts in. One line in your personal, git-ignored `workspace.config.local.yaml`, read live — no
re-register, no restart:

```yaml
triage:
  prod: true
```

The server is deliberately **not** in the shared `.mcp.json`: local scope keeps registration and
production access a per-person matter, and the whole config surface stays in one place
(`docs/adr/0005`). A machine that wants neither server at all sets `triage.enabled: false` and
re-runs sync — nothing spawns, no tool names, no idle process.

By hand, if you prefer (what the script runs):

```bash
claude mcp add redis_triage --scope local -- uv run --quiet "$(pwd)/scripts/redis/redis_triage_mcp.py"
claude mcp remove redis_triage --scope local
```

Auto mode also needs the authorization paragraph in your personal settings — see **Prod triage
authorization** in the root [`README.md`](../../README.md).

## Tools

Typed read tools only. There is no `execute_command`, and no write-shaped command exists.

| Tool | Purpose |
|---|---|
| `list_targets` · `tunnel_status` · `disconnect` | session control: what is configured, what is open, teardown |
| `cluster_topology` · `keyslot_of` | the shard map, what the forwarded node covers, which slot owns a key |
| `server_info` · `dbsize` | `INFO <section>` (section required), key count on the forwarded node |
| `scan_keys` · `inspect_key` | bounded SCAN by pattern; a key's type/TTL/cardinality/encoding/memory |
| `get_value` | string value, truncated, credential-masked on prod |
| `hget_field` · `hgetall_fields` · `hscan_fields` | one field, the whole hash (guarded), or a cursor page |
| `list_length` · `list_range` | list size and a 200-element page |
| `set_card` · `set_is_member` · `set_members` · `set_scan` | set size, membership, whole set (guarded), cursor page |
| `zset_card` · `zset_score` · `zset_range` | sorted-set size, one member's score+rank, a page with scores |
| `stream_length` · `stream_range` · `stream_info` · `stream_groups` · `stream_consumers` · `stream_pending` | Streams and consumer groups: tail entries, lag, PEL summary, per-consumer idle |
| `capture_shape` | a key's *shape* with synthesized values, for a local repro (see below) |

Every data tool takes `target` (`staging` | `prod`) and an optional `db` (default 0).

## Safety model (all layers are client-side — deliberately)

Redis offers no read-only role and no read-only transaction, and this fleet has **no ACL user
and no read-only replica**. So unlike `pg_triage_mcp.py` — whose guarantee is a read-only DB role
— nothing server-side stops a write here. Every layer below *is* the guarantee, not a
convenience on top of one:

1. **Typed read tools only.** No command passthrough, so an arbitrary command string never
   reaches Redis. The read-looking commands that actually write (`GETDEL`, `GETEX`, `SPOP`,
   `LPOP`, `SORT … STORE`, `XREADGROUP`, `XAUTOCLAIM`, `EVAL`, `MIGRATE`, `RESTORE`, `COPY`,
   `SWAPDB`) have no route to the wire. `CLUSTER` is a subcommand dispatcher, so its
   subcommands are allow-listed too — `CLUSTER RESET` is rejected.
2. **A client proxy allow-list** checked at attribute access, so a careless future edit inside a
   tool still cannot call `.set` / `.delete` / `.xadd`.
3. **`--selftest` scans this file's own source** for write-command call sites — the regression
   guard for layers 1 and 2, plus masking unit cases and the "no default target" rule.
4. **Availability guards**, because an O(N) read on a single-threaded server is an outage:
   `KEYS` is absent entirely (bounded `SCAN` instead, ≤10 iterations, ≤200 keys per call), a
   cardinality check refuses a bulk read above 1000 elements and names the cursor tool, results
   page at 200, and every connection carries a 15s socket timeout plus a
   `claude-redis-triage-<user>` client name so ops can see and kill it.
5. **Secret masking at the source, prod only.** A value that is a credential by key name
   (`token:*`, `agent_tokens:*`, `sso:*`, `*password*`) or by shape (JWT, long hex, opaque
   base64) is returned as `<redis-secret:sha8>`. The digest is stable, so identity comparisons
   still work; inside a JSON payload the decision is per FIELD, so `player_code` and money stay
   readable. Staging returns raw values.
6. **Provenance.** Prod values are fingerprinted into the vault
   (`scripts/lib/pii_provenance.py`), so the tracker/notify adapters redact exactly those values
   at egress and leave identical-looking staging/local data alone
   (`docs/agents/pii-provenance.md`).
7. **The tunnel closes itself.** Lazy: no tunnel exists until the first call for a target. A
   watchdog kills any tunnel idle for 120s; `disconnect` closes on demand; atexit/SIGTERM close
<<<<<<< HEAD
   on exit; a `SessionEnd` hook (`.claude/hooks/redis-triage-tunnel-reap.sh`) reaps an orphan left
   by a hard-killed session. "Must disconnect when done" is mechanical, not remembered.
8. **Production is gated by policy.** `triage.prod` (local-first, `scripts/lib/triage_policy.py`)
   is checked in `_connect` before a prod tunnel is spawned: being able to `gcloud ssh` the VM is
   not permission. Staging is ungated (`docs/adr/0005`). The flag is read live, so flipping it
   needs no re-register and no session restart. Registration itself is a step **you** run
   (`scripts/triage-mcp.sh sync`) — `aiworks sync` only reports it (`docs/adr/0009`).
=======
   on exit; a `SessionEnd` hook (`.claude/hooks/triage-tunnel-reap.sh`, shared with pg-triage)
   reaps an MCP orphan left by a hard-killed session — a forward signed
   `-E …/triage-tunnel-<pid>-…` whose owner pid is dead. It reads no `.env` and never touches an
   unsigned forward (a person's own) or one whose MCP is still running. "Must disconnect when
   done" is mechanical, not remembered.
>>>>>>> d396cc9706bb8b12822ffa1d6c8303d4a5ef0462

The agent is never granted `gcloud`. That is on purpose: `gcloud compute ssh <vm> -- <command>`
is a shell on the production VM, so the tunnel lives inside this server where the argv is built
from a frozen target table and no tool argument can reach the command line.

## Verifying it

```bash
uv run scripts/redis/redis_triage_mcp.py --selftest            # guards + masking, no network
uv run scripts/redis/redis_triage_mcp.py --verify staging      # live read-only acceptance run
uv run scripts/redis/redis_triage_mcp.py --verify staging --verify-idle   # + prove the watchdog reaps
uv run scripts/redis/redis_triage_mcp.py --smoke prod          # 3 cheap prod reads, then teardown
REDIS_TRIAGE_FORCE_MASK=1 uv run scripts/redis/redis_triage_mcp.py --verify staging   # exercise the prod masking path on staging
```

`tunnel.sh` is the human's view of the tunnels — deliberately **not** granted to agents:

```bash
<<<<<<< HEAD
scripts/redis/tunnel.sh status          # what is open, or "nothing open"
scripts/redis/tunnel.sh kill [staging|prod]
=======
scripts/redis/tunnel.sh status          # what is open, each listener labelled by owner
scripts/redis/tunnel.sh kill [<target>…]  # clears MCP-owned / MCP orphan; a manual forward is kept
>>>>>>> d396cc9706bb8b12822ffa1d6c8303d4a5ef0462
```

### Port-in-use behaviour

The tunnel layer is `scripts/lib/gcloud_tunnel.py`, shared with pg-triage (ADR 0017, ssh-forward
adoption addendum). Every forward the MCP spawns is signed by its own argv —
`-E …/triage-tunnel-<mcp-pid>-<label>-….log` — and that signature is what every party reads:

- A `local` port already listening is **adopted** when the process table proves it is an ssh
  forward that is yours (unsigned) or another live MCP session's (signed, owner alive). Adopted
  means used for connecting only: the MCP never stops it, `tunnel_status` reports
  `owner: adopted` with the real pid and a `teardown` sentence, and `disconnect` lists it under
  `adopted_left_running`.
- A signed forward whose owner pid is **dead** is an orphan: refused, naming
  `scripts/redis/tunnel.sh status|kill`. Ending the session also clears it — the
  `.claude/hooks/triage-tunnel-reap.sh` SessionEnd hook kills exactly such orphans (by process
  group, so the gcloud wrapper dies too) and nothing else.
- Anything that is not an ssh forward is refused, naming the failed condition.

`tunnel.sh status` labels each listener `MCP-owned | MCP orphan | manual | detached manual`.

## Local repro — `replay_shape.py`

There is **no seed tool for Redis, on purpose**. Unlike a historical Postgres row, cache and
stream state is largely reconstructible by running the service, and copying a live session or
agent token onto local disk would spread a credential to widen a repro. So the order is:

1. **Fix forward with a test** — take the observed shape into a unit/integration test. Most
   cache and serialization bugs end here.
2. **`capture_shape` → `replay_shape.py`** when the repro genuinely needs keys present. What
   crosses the boundary is a *schema* (types, TTLs, cardinalities, field names, value kinds)
   with every value synthesized inside the MCP; the replay writes only to **loopback** Redis,
   under one `repro:<label>:` prefix, and tears down by that prefix.

```bash
uv run scripts/redis/replay_shape.py --selftest
uv run scripts/redis/replay_shape.py --shape shape.json --label OFB-123 --dry-run
uv run scripts/redis/replay_shape.py --shape shape.json --label OFB-123
uv run scripts/redis/replay_shape.py --label OFB-123 --teardown
```

A consumer group's pending-entry history (delivery counts, idle times) is server-side and cannot
be replayed. For a wedged-consumer bug, read the live group and fix forward.
