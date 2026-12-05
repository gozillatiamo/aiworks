# The framework checks the auto-mode context and never writes it

**Status:** Accepted. Follows [ADR 0046](0046-the-framework-follows-the-paradev-rename.md).

## Context

Worktrees moved from `~/.superset/worktrees` to `~/.paradev/worktrees` with the rename. A machine's personal Claude Code auto-mode context (prose under `autoMode` in `~/.claude/settings.json`) can still name the old root as the only tree a session may touch. A session in a new worktree is then fenced out of its own working directory, and it degrades silently: denied reads and writes with no explanation.

## Decision

Make it loud; never repair it.

- `scripts/automode-worktree-check.sh <path>` reads the personal context. It exits 0 when a named tree covers the path, 1 when a `*/worktrees` root is named but nothing covers the path, and 2 when the check does not apply.
- `aiworks doctor` warns on exit 1 and names the paths in `~/` form.
- The `SessionStart` hook prefixes an `[auto-mode]` line to its output, so the session tells the user in its first reply. This happens even when no repos are declared.
- The framework never writes the personal settings file. `aiworks fix -y` is often run by an agent, and an agent must not widen its own fence. The context is also prose, so any rewrite would be a guess.

## Consequences

- A finding has no `aiworks fix` command. The person adds the worktree home to the context by hand.
- The check is advisory. A context that names no worktrees root, or no file fence at all, is not applicable and stays silent.
- A context that restricts access to trees without any `*/worktrees` root is not detected.
