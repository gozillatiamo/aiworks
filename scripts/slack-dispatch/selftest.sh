#!/usr/bin/env bash
#
# Dispatcher prompt selftest — stdlib only, no venv, no network.
#
#   scripts/slack-dispatch/selftest.sh
#
# Pins the trusted-preamble block that points a dispatched session at a Night Watch Verdict.
# Exit: 0 = all green, 1 = at least one case regressed.
set -uo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

PYTHONPATH="$DIR" python3 - <<'EOF'
import sys
from aiworks_dispatch.correlation import CorrelationContext
from aiworks_dispatch.prompt import build_prompt

passed = failed = 0


def check(label, cond):
    global passed, failed
    if cond:
        passed += 1
        print(f"ok   {label}")
    else:
        failed += 1
        print(f"FAIL {label}")


def ctx(agent=""):
    return CorrelationContext(
        correlation_id="req-test", slack_channel="C1", slack_thread_ts="1.1",
        slack_user_id="U1", request_text="why was 10:00 suspicious?",
        created_at="2026-01-01T00:00:00Z", agent_name=agent,
    )


p = build_prompt(ctx(), "/ws", redis_url="redis://x", thread_context="[bot:B @ t] SUSPICIOUS 10:00")
check("D1 block and brief command present", "NIGHT WATCH FOLLOW-UP" in p and "/ws/scripts/night-watch/run.sh brief" in p)
at = p.index("NIGHT WATCH FOLLOW-UP")
check("D2 block sits before the untrusted blocks",
      at < p.index("--- BEGIN USER REQUEST ---") and at < p.index("--- BEGIN THREAD CONTEXT ---"))
check("D3 forbids tick and loop", "Never run `run.sh tick`" in p)
check("D4 follow-up and agent prompts carry it too",
      all("NIGHT WATCH FOLLOW-UP" in build_prompt(c, "/ws", redis_url="redis://x", is_followup=True)
          for c in (ctx(), ctx("oncall"))))
check("D5 resolve command present", "/ws/scripts/night-watch/run.sh resolve" in p)
check("D6 unresolve undo named", "unresolve" in p)
check("D7 unsure means do not resolve", "Do NOT resolve when you are unsure" in p)
check("D8 only resolve/unresolve may write; old read-only wording gone",
      "never hand-edit" in p and "READ-ONLY. Never run" not in p)
check("D9 --alert rule present, before the untrusted blocks",
      "--alert" in p and p.index("--alert") < p.index("--- BEGIN USER REQUEST ---"))

# ── Socket Mode supervisor: a client that cannot reconnect is rebuilt ──
import logging
import threading
from aiworks_dispatch.supervisor import SocketSupervisor

logging.disable(logging.CRITICAL)


class FakeHandler:
    def __init__(self, up, fail_connect=False):
        self.up, self.fail_connect, self.closed = up, fail_connect, False
        self.client = self

    def connect(self):
        if self.fail_connect:
            raise OSError("offline")

    def is_connected(self):
        return self.up

    def close(self):
        self.closed = True


def supervise(handlers, want):
    """Run a supervisor over `handlers` until `want` of them were built, then stop it."""
    built, enough = [], threading.Event()

    def make():
        h = handlers[len(built)]
        built.append(h)
        if len(built) >= want:
            enough.set()
        return h

    sup = SocketSupervisor(make, poll_sec=0.01, rebuild_after_sec=0.03)
    t = threading.Thread(target=sup.run, daemon=True)
    t.start()
    reached = enough.wait(2)
    threading.Event().wait(0.1)
    sup.stop()
    t.join(2)
    return built, reached and not t.is_alive()


stuck, fresh = FakeHandler(up=False), FakeHandler(up=True)
built, ok = supervise([stuck, fresh, FakeHandler(up=True)], want=2)
check("S1 a client that stays down is closed and replaced", ok and stuck.closed and built[:2] == [stuck, fresh])
check("S2 a connected client is left alone", len(built) == 2)
check("S3 stop closes the live client", fresh.closed)

stuck, offline, fresh = FakeHandler(up=False), FakeHandler(up=False, fail_connect=True), FakeHandler(up=True)
built, ok = supervise([stuck, offline, fresh], want=3)
check("S4 a failed rebuild is retried, not fatal", ok and built == [stuck, offline, fresh])

class Flapping(FakeHandler):
    """Up on every other poll — what a stuck client looks like to a lucky sampler."""
    def is_connected(self):
        self.up = not self.up
        return self.up


flapping, fresh = Flapping(up=False), FakeHandler(up=True)
built, ok = supervise([flapping, fresh], want=2)
check("S6 a momentary connect does not reset the clock", ok and flapping.closed)

try:
    SocketSupervisor(lambda: FakeHandler(up=False, fail_connect=True)).run()
    first_raises = False
except OSError:
    first_raises = True
check("S5 the first connect still fails fast", first_raises)

print(f"{passed} passed, {failed} failed")
sys.exit(1 if failed else 0)
EOF
