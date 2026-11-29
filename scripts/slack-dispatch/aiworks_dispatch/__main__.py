"""Entrypoint — wire config -> store -> dispatcher -> Slack app, start Socket Mode.

    python -m aiworks_dispatch
"""

from __future__ import annotations

import logging
import signal
import sys

from slack_bolt.adapter.socket_mode import SocketModeHandler

from .config import Config, ConfigError
from .dispatcher import ParadevLocalDispatcher
from .logging_setup import setup_logging
from .slack_app import build_app
from .store import RedisStore
from .supervisor import SocketSupervisor
from .sweeper import start as start_sweeper

log = logging.getLogger("aiworks_dispatch")


def main() -> int:
    try:
        cfg = Config.from_env()
    except ConfigError as e:
        # Logging may not be configured yet — print plainly and fail fast.
        print(f"config error: {e}", file=sys.stderr)
        return 2

    setup_logging(cfg.log_level, cfg.log_format, cfg.log_name_width, cfg.log_tz)
    log.info("aiworks-dispatch starting (project=%s base=%s agent=%s)",
             cfg.paradev_project_id, cfg.paradev_base_branch, cfg.paradev_agent_preset)

    try:
        store = RedisStore(
            cfg.redis_url,
            dedup_ttl_sec=cfg.dedup_ttl_sec,
            context_ttl_sec=cfg.context_ttl_sec,
        )
    except Exception as e:
        log.error("cannot reach Redis at %s: %s — start it with docker compose up -d", cfg.redis_url, e)
        return 3

    dispatcher = ParadevLocalDispatcher(cfg)
    app = build_app(cfg, store, dispatcher)
    # Not handler.start(): the SDK's reconnect can wedge for good (see supervisor.py).
    supervisor = SocketSupervisor(lambda: SocketModeHandler(app, cfg.slack_app_token))

    # Reap dispatch worktrees past their TTL. A daemon thread, so a stuck sweep can never
    # hold up shutdown, and it only ever removes worktrees the GC has proven are idle.
    start_sweeper(cfg)

    def _shutdown(signum, _frame):  # noqa: ANN001
        log.info("received signal %s — shutting down", signum)
        try:
            supervisor.stop()
        finally:
            sys.exit(0)

    signal.signal(signal.SIGINT, _shutdown)
    signal.signal(signal.SIGTERM, _shutdown)

    log.info("connecting to Slack (Socket Mode)…")
    supervisor.run()  # blocks
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
