"""pg_staging — how a triage target maps to a database name on the STAGING Postgres instance.

Staging is ONE instance holding every database, so a target is just a dbname on the single
`PGSTG_DSN` base connection. Which dbnames those are is deployment-specific — one org runs
`mad` + `shard_0…f`, another `master` + `players_a…`, another a single database for everything —
so the mapping is CONFIGURED, not compiled in:

    PGSTG_DSN          the base DSN (host/user/params). Its dbname is irrelevant and replaced.
    PGSTG_DB_MAD       database for target="mad"                        (default `mad`)
    PGSTG_DB_ASS_FMT   database for a shard, with `%s` = the shard hex  (default `shard_%s`)

Examples:

    PGSTG_DB_MAD=master        PGSTG_DB_ASS_FMT=players_%s   -> master, players_a
    PGSTG_DB_MAD=ofb_staging   PGSTG_DB_ASS_FMT=ofb_staging  -> one database for every target
                                                                (no `%s` = no substitution)

It lives in `scripts/lib/` because two tools must agree on it exactly: the read-only triage MCP
(`scripts/db/pg_triage_mcp.py`) and the repro seeder (`scripts/db/prod_repro_seed.py`). Two copies
of this mapping would mean the seeder pulling from a different database than the one triage read.

`%s` is substituted by plain string replacement, not `%`-formatting, so a dbname containing a
stray `%` cannot raise mid-triage.

  python3 scripts/lib/pg_staging.py            # the mapping as the CURRENT SHELL env resolves it
  python3 scripts/lib/pg_staging.py --selftest # mapping cases, no DB access

The standalone view above reads the process environment only — it does NOT load
`scripts/db/.env` (that file is the servers' to read). To see the mapping the servers will
actually use, run `uv run scripts/db/pg_triage_mcp.py --selftest`.
"""

from __future__ import annotations

import os
import sys

DSN_VAR = "PGSTG_DSN"  # base DSN for a single staging instance
TARGET_PREFIX = "PGSTG_"  # per-target DSN: PGSTG_<NAME>
DB_PREFIX = "PGSTG_DB_"  # database for a target on the base DSN: PGSTG_DB_<NAME>
# Shard targets (`shard_<hex>`, declared on the prod side) map to one database pattern instead
# of sixteen PGSTG_DB_SHARD_<HEX> lines: `%s` is the hex. An explicit PGSTG_DB_<NAME> still wins.
DB_SHARD_FMT_VAR = "PGSTG_DB_SHARD_FMT"
DEFAULT_DB_SHARD_FMT = "shard_%s"
_SHARD_KEY_RE = re.compile(r"^shard_([0-9a-f])$")

DEFAULT_DB_MAD = "mad"
DEFAULT_DB_ASS_FMT = "shard_%s"

SHARD_TOKEN = "%s"
HEX = "0123456789abcdef"


def db_mad() -> tuple[str, bool]:
    """(database for MAD, came_from_env)."""
    v = os.environ.get(DB_MAD_VAR)
    return (v, True) if v else (DEFAULT_DB_MAD, False)


def db_ass_fmt() -> tuple[str, bool]:
    """(shard database pattern, came_from_env)."""
    v = os.environ.get(DB_ASS_FMT_VAR)
    return (v, True) if v else (DEFAULT_DB_ASS_FMT, False)


def dbname(key: str) -> str:
    """The staging database for a target key ('mad' | 'ass_<hex>' | a bare hex)."""
    if key == "mad":
        return db_mad()[0]
    shard = key[4:] if key.startswith("ass_") else key
    return db_ass_fmt()[0].replace(SHARD_TOKEN, shard)


def dbname(name: str) -> str:
    """The staging database for a target — the configured override, else the shard pattern for
    a `shard_<hex>` key, else the target name."""
    override = os.environ.get(db_var(name))
    if override:
        return override
    key = name.strip().lower()
    m = _SHARD_KEY_RE.match(key)
    if m:
        return os.environ.get(DB_SHARD_FMT_VAR, DEFAULT_DB_SHARD_FMT).replace("%s", m.group(1))
    return key


def base_dsn() -> str | None:
    return os.environ.get(DSN_VAR) or None


def configured(name: str) -> bool:
    """Whether this machine can reach that staging target at all (booleans only, never a DSN)."""
    return bool(os.environ.get(target_var(name)) or base_dsn())


def configured_targets() -> list[str]:
    """Staging target names this machine declares EXPLICITLY — every `PGSTG_<NAME>` DSN plus every
    `PGSTG_DB_<NAME>` mapping. With only a base DSN set, any target name resolves, so the list is
    what was named, not what is reachable."""
    names = set()
    for k, v in os.environ.items():
        if not v or k in RESERVED:
            continue
        if k.endswith(TUNNEL_SUFFIX):
            continue  # PGSTG_<NAME>_TUNNEL is a tunnel sidecar, not a target DSN
        if k.startswith(DB_PREFIX):
            names.add(k[len(DB_PREFIX):].lower())
        elif k.startswith(TARGET_PREFIX):
            names.add(k[len(TARGET_PREFIX):].lower())
    return sorted(names)


def dsn(name: str) -> str:
    """The read-only DSN for one staging target. Raises with the variable to set when neither a
    per-target DSN nor a base DSN is configured."""
    key = name.strip().lower()
    explicit = os.environ.get(target_var(key))
    if explicit:
        return explicit
    base = base_dsn()
    if not base:
        raise ValueError(
            f"staging target {key!r} has no DSN — set {target_var(key)}, or set {DSN_VAR} once "
            f"(one instance, one database per target; override the database with {db_var(key)}). "
            "Use a read-only account, same rule as prod."
        )
    # make_conninfo rather than string surgery: it accepts both the URL and keyword DSN forms, and
    # the base DSN is written by hand into a file nobody may read back to check.
    from psycopg.conninfo import make_conninfo

    return make_conninfo(base, dbname=dbname(key))


def describe(name: str = "") -> str:
    """One line describing how staging resolves — for selftest output."""
    base = "set" if base_dsn() else "unset"
    named = configured_targets()
    out = f"{DSN_VAR} {base}; named targets: {', '.join(named) if named else 'none'}"
    if name:
        via = target_var(name) if os.environ.get(target_var(name)) else f"{DSN_VAR} + db {dbname(name)}"
        out += f"; {name} -> {via}"
    return out


def _selftest() -> int:
    failures = 0

    def check(label: str, cond: bool, detail: str = "") -> None:
        nonlocal failures
        if not cond:
            failures += 1
        print(f"  {'ok  ' if cond else 'FAIL'} {label}{(' — ' + detail) if detail else ''}")

    saved = {k: os.environ.pop(k, None) for k in (DB_MAD_VAR, DB_ASS_FMT_VAR)}
    try:
        check("default mad", dbname("mad") == "mad", dbname("mad"))
        check("default shard", dbname("ass_a") == "shard_a", dbname("ass_a"))
        check("bare hex accepted", dbname("f") == "shard_f", dbname("f"))

        os.environ[DB_MAD_VAR] = "master"
        os.environ[DB_ASS_FMT_VAR] = "players_%s"
        check("env override mad", dbname("mad") == "master", dbname("mad"))
        check("env override shard", dbname("ass_3") == "players_3", dbname("ass_3"))

        os.environ[DB_MAD_VAR] = "ofb_staging"
        os.environ[DB_ASS_FMT_VAR] = "ofb_staging"  # no %s: one database for every target
        check(
            "pattern without %s maps every target to one database",
            dbname("mad") == dbname("ass_b") == "ofb_staging",
        )

        # shard keys: one pattern, not sixteen PGSTG_DB_SHARD_<HEX> lines
        os.environ.pop(DB_SHARD_FMT_VAR, None)
        check("shard_a defaults to shard_a", dbname("shard_a") == "shard_a", dbname("shard_a"))
        os.environ[DB_SHARD_FMT_VAR] = "tenant_%s"
        check("PGSTG_DB_SHARD_FMT maps shard_3", dbname("shard_3") == "tenant_3", dbname("shard_3"))
        os.environ[DB_SHARD_FMT_VAR] = "odd%name_%s"
        check("a stray % is literal", dbname("shard_c") == "odd%name_c", dbname("shard_c"))
        os.environ.pop(DB_SHARD_FMT_VAR, None)

        os.environ[TARGET_PREFIX + "MAIN"] = "postgresql://ro:pw@other:5432/whatever"
        check("per-target DSN wins over the base", dsn("main").startswith("postgresql://ro:pw@other"))

        os.environ[DB_ASS_FMT_VAR] = "shard_%s"
        check("every hex maps to a distinct database",
              len({dbname(f"ass_{h}") for h in HEX}) == len(HEX))
    finally:
        for k, v in saved.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v

    print("selftest ok" if not failures else f"{failures} check(s) FAILED")
    return 1 if failures else 0


if __name__ == "__main__":
    if "--selftest" in sys.argv:
        raise SystemExit(_selftest())
    print(f"{DSN_VAR}: {'set' if os.environ.get(DSN_VAR) else 'unset'}")
    print(f"mapping: {describe()}")
    raise SystemExit(0)
