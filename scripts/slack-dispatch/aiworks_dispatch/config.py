"""Configuration — parse + validate environment into a typed Config, fail fast.

Required vars raise at boot so a misconfigured service never starts half-alive.
The allowlists parse into sets; an empty allowlist means DENY ALL (a loud warning
is logged at boot) — the mention text becomes an agent prompt with repo write
access, so open-by-default is never the fallback.
"""

from __future__ import annotations

import logging
import os
from dataclasses import dataclass, field
from pathlib import Path

log = logging.getLogger("aiworks_dispatch.config")


class ConfigError(RuntimeError):
    """Raised when a required env var is missing or invalid."""


def _require(name: str) -> str:
    val = os.environ.get(name, "").strip()
    if not val:
        raise ConfigError(f"missing required env var: {name}")
    return val


def _optional(name: str, default: str) -> str:
    val = os.environ.get(name, "").strip()
    return val or default


def _csv_set(name: str) -> set[str]:
    raw = os.environ.get(name, "")
    return {tok.strip() for tok in raw.split(",") if tok.strip()}


def _bool(name: str, default: bool) -> bool:
    raw = os.environ.get(name, "").strip().lower()
    if not raw:
        return default
    return raw in {"1", "true", "yes", "on"}


def _default_workspace_root() -> str:
    # scripts/slack-dispatch/aiworks_dispatch/config.py -> up 3 = the meta-repo root.
    return str(Path(__file__).resolve().parents[3])


@dataclass(frozen=True)
class Config:
    # Slack (Socket Mode)
    slack_bot_token: str          # xoxb-… — chat.postMessage for acks
    slack_app_token: str          # xapp-… — Socket Mode connection

    # Trigger allowlist (default deny)
    allowed_channel_ids: set[str] = field(default_factory=set)
    allowed_user_ids: set[str] = field(default_factory=set)

    # Paradev (local host CLI)
    paradev_project_id: str = ""     # required — the meta-repo project
    paradev_host_id: str = ""        # optional — empty => --local (this machine)
    paradev_agent_preset: str = "claude"
    paradev_base_branch: str = "develop"
    dispatch_timeout_sec: int = 1800  # ws create runs the project's setup.sh (heavy)

    # The main clone whose scripts/notify/.env holds the Slack bot token. The
    # dispatched agent posts back through THIS path (an absolute path that
    # resolves from inside any worktree on the same machine).
    workspace_root: str = field(default_factory=_default_workspace_root)

    # Dedup / correlation store (Redis — see docker-compose.yml)
    redis_url: str = "redis://localhost:6370/0"
    dedup_ttl_sec: int = 86400        # 1d — window Slack may redeliver within
    context_ttl_sec: int = 604800     # 7d — keep correlation context for tracing

    # Thread continuity: a Slack thread reuses ITS worktree so a follow-up mention
    # never re-spawns one. The mapping lives thread_ttl_sec from CREATION (fixed, not
    # sliding). While a thread's agent is running, a busy flag (busy_ttl_sec, a safety
    # cap — the Stop-hook clears it promptly) rejects concurrent mentions.
    thread_ttl_sec: int = 604800      # 7d fixed from thread creation
    busy_ttl_sec: int = 1800          # cap; defaults to dispatch_timeout_sec

    # Sticky command: the thread's standing slash command (`/ultra-review`) is replayed
    # in front of a conversational follow-up ("revisit"), because a bare follow-up leaves
    # the session to decide whether to reproduce the skill by hand — measured
    # non-deterministic. `new:` clears it; an explicit `/…` or `agent:<name>` overrides it.
    sticky_command_enabled: bool = True

    # On the FIRST mention inside a pre-existing thread (whose root did not address the
    # bot), the whole thread up to the mention is pulled in as context. Cap the number
    # of messages fetched so a giant thread can't blow up the prompt.
    thread_context_max_msgs: int = 200

    # Attachments: files on the mention + its thread are downloaded into the worktree
    # so the agent can Read them. Cap count and size so a media-heavy thread can't
    # blow up disk / the prompt (idempotent by file id; per-file soft-degrade).
    attachment_max_files: int = 20
    attachment_max_file_mb: int = 15
    attachment_total_mb: int = 50

    # Worktree GC. Every mention that starts a thread creates a worktree, and until this
    # existed nothing ever removed one — they accumulated until someone noticed the disk.
    # A background sweeper runs `aiworks gc --dispatch`, which refuses to touch a worktree
    # that is in use, so it never interferes with a running agent or a concurrent build.
    # gc_ttl_days = 0 DERIVES the age threshold from thread_ttl_sec, so a worktree a live
    # thread could still be routed back to is out of the sweeper's reach by construction.
    gc_enabled: bool = True
    gc_interval_sec: int = 21600      # 6h
    gc_ttl_days: int = 0              # 0 = derive from thread_ttl_sec

    log_level: str = "info"
    # pretty (human console) | json (machine/grep) | auto = pretty on a TTY, json when
    # stdout is redirected. Both shapes stay one line per event.
    log_format: str = "auto"
    log_name_width: int = 10   # pretty module column; 0 = no padding (ragged `│`)
    log_tz: str = "Asia/Bangkok"  # timestamp zone; "local" = the host's own

    @property
    def attachment_max_file_bytes(self) -> int:
        return self.attachment_max_file_mb * 1024 * 1024

    @property
    def attachment_total_bytes(self) -> int:
        return self.attachment_total_mb * 1024 * 1024

    @staticmethod
    def from_env() -> "Config":
        dispatch_timeout = int(_optional("DISPATCH_TIMEOUT_SEC", "1800"))
        cfg = Config(
            slack_bot_token=_require("SLACK_BOT_TOKEN"),
            slack_app_token=_require("SLACK_APP_TOKEN"),
            allowed_channel_ids=_csv_set("ALLOWED_CHANNEL_IDS"),
            allowed_user_ids=_csv_set("ALLOWED_USER_IDS"),
            # .env key names predate the Paradev rename; kept per docs/adr/0005
            paradev_project_id=_require("SUPERSET_PROJECT_ID"),
            paradev_host_id=_optional("SUPERSET_HOST_ID", ""),
            paradev_agent_preset=_optional("SUPERSET_AGENT_PRESET", "claude"),
            paradev_base_branch=_optional("SUPERSET_BASE_BRANCH", "develop"),
            dispatch_timeout_sec=dispatch_timeout,
            workspace_root=_optional("WORKSPACE_ROOT", _default_workspace_root()),
            redis_url=_optional("REDIS_URL", "redis://localhost:6370/0"),
            dedup_ttl_sec=int(_optional("DEDUP_TTL_SEC", "86400")),
            context_ttl_sec=int(_optional("CONTEXT_TTL_SEC", "604800")),
            thread_ttl_sec=int(_optional("THREAD_TTL_SEC", "604800")),
            busy_ttl_sec=int(_optional("BUSY_TTL_SEC", str(dispatch_timeout))),
            sticky_command_enabled=_bool("STICKY_COMMAND_ENABLED", True),
            thread_context_max_msgs=int(_optional("THREAD_CONTEXT_MAX_MSGS", "200")),
            attachment_max_files=int(_optional("ATTACHMENT_MAX_FILES", "20")),
            attachment_max_file_mb=int(_optional("ATTACHMENT_MAX_FILE_MB", "15")),
            attachment_total_mb=int(_optional("ATTACHMENT_TOTAL_MB", "50")),
            gc_enabled=_bool("GC_ENABLED", True),
            gc_interval_sec=int(_optional("GC_INTERVAL_SEC", "21600")),
            gc_ttl_days=int(_optional("GC_TTL_DAYS", "0")),
            log_level=_optional("LOG_LEVEL", "info"),
            log_format=_optional("LOG_FORMAT", "auto"),
            log_name_width=int(_optional("LOG_NAME_WIDTH", "10")),
            log_tz=_optional("LOG_TZ", "Asia/Bangkok"),
        )
        cfg.validate()
        return cfg

    def validate(self) -> None:
        root = Path(self.workspace_root)
        send = root / "scripts" / "notify" / "send.sh"
        if not send.is_file():
            raise ConfigError(
                f"WORKSPACE_ROOT={self.workspace_root} has no scripts/notify/send.sh — "
                "post-back would fail. Point it at the OFB meta-repo main clone."
            )
        if not self.allowed_channel_ids and not self.allowed_user_ids:
            log.warning(
                "SECURITY: no ALLOWED_CHANNEL_IDS or ALLOWED_USER_IDS set — "
                "the bot will DENY every mention (default deny). Configure at least one."
            )
