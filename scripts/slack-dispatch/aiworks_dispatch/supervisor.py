"""Keep the Socket Mode link up when the SDK's own reconnect cannot.

slack_sdk's built-in client reads every session on ONE long-lived thread. Once that
thread sees a socket die under it (laptop sleep, a network change), every later
session it opens fails the same way within milliseconds — on Python 3.14 the read
raises a spurious ``BrokenPipeError`` while the new socket is healthy and has data
waiting. The client then "reconnects" every ``ping_interval`` forever and the
dispatcher is deaf until someone restarts it.

A fresh client has a fresh reader thread and connects at once, so that is the repair:
watch the link, and when it has stayed down past what an ordinary reconnect takes
(~1s), throw the client away and build a new one.

Stdlib only — the handler comes in through a factory, so the selftest drives this
with a fake and no network.
"""

from __future__ import annotations

import logging
import threading
from typing import Any, Callable

log = logging.getLogger("aiworks_dispatch")

POLL_SEC = 5.0
# The SDK retries every 10s; give it a few goes before deciding it is stuck.
REBUILD_AFTER_SEC = 45.0


class SocketSupervisor:
    def __init__(
        self,
        make_handler: Callable[[], Any],
        *,
        poll_sec: float = POLL_SEC,
        rebuild_after_sec: float = REBUILD_AFTER_SEC,
    ) -> None:
        self._make_handler = make_handler
        self._poll_sec = poll_sec
        self._rebuild_after_sec = rebuild_after_sec
        self._stop = threading.Event()
        self._handler: Any = None

    def run(self) -> None:
        """Connect and block until ``stop()``. The first connect fails fast (a bad
        token should stop the service, not loop); later ones are retried."""
        self._handler = self._make_handler()
        self._handler.connect()
        while not self._stop.is_set():
            self._watch()
            if self._stop.is_set():
                return
            self._rebuild()

    def stop(self) -> None:
        self._stop.set()
        self._close()

    def _watch(self) -> None:
        """Return once the link has been down for ``rebuild_after_sec``, or on stop."""
        down, was_up = 0.0, True
        while not self._stop.wait(self._poll_sec):
            up = self._handler is not None and self._handler.client.is_connected()
            # A stuck client is "connected" for a few ms per attempt; one lucky poll
            # must not reset the clock — only two in a row count as healthy.
            if up and was_up:
                down = 0.0
                continue
            was_up = up
            down += self._poll_sec
            if down >= self._rebuild_after_sec:
                return

    def _rebuild(self) -> None:
        log.warning(
            "Socket Mode down for %ds and the client is not recovering — rebuilding it",
            int(self._rebuild_after_sec),
        )
        self._close()
        try:
            handler = self._make_handler()
            handler.connect()
        except Exception as e:  # offline, Slack unreachable — watch again, retry later
            log.warning("Socket Mode rebuild failed (%s: %s) — will retry", type(e).__name__, e)
            return
        self._handler = handler
        log.info("Socket Mode client rebuilt")

    def _close(self) -> None:
        handler, self._handler = self._handler, None
        if handler is None:
            return
        try:
            handler.close()
        except Exception as e:  # a half-dead client must not block the rebuild
            log.warning("closing the old Socket Mode client failed: %s", e)
