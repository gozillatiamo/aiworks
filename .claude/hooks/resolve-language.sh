#!/usr/bin/env bash
#
# SessionStart + UserPromptSubmit hook — mechanically resolve the workspace
# output-language policy and inject it into context.
#
# CLAUDE.md used to just tell Claude in prose to check workspace.config.local.yaml
# "before your first output each session" — that's a memory-dependent instruction,
# and it was missed twice in practice. workspace.config.local.yaml is also personal
# and git-ignored (see docs/adr/0003), so a teammate's own session never benefits
# from anything learned in someone else's conversation. This hook makes resolution
# mechanical: the harness runs it at the start of every session, for every user,
# and injects the resolved language straight into context.
#
# A SessionStart-only injection was found (2026-07-16) to not be enough: over a long,
# tool-heavy session the one-time injection gets crowded out and the model quietly
# drifts back to English even with `th` resolved. dev-cycle.js/prd.js avoid this for
# headless workflows by appending a LANGUAGE_DIRECTIVE to every agent prompt (see
# docs/agents/language.md #4) — this hook now gives the interactive CLI session the
# same per-turn reinforcement by also running on UserPromptSubmit (compact reminder,
# every turn) alongside the full SessionStart injection (once per session). Wired
# under both events in .claude/settings.json — since this file is committed, every
# teammate's session gets the same reinforcement, not just this one.
#
# Precedence: workspace.config.local.yaml (personal override) > workspace.config.yaml
# (committed default) > "en" if neither file has a `language` line.

set -uo pipefail

root="${CLAUDE_PROJECT_DIR:-$(pwd)}"
local_file="$root/workspace.config.local.yaml"
default_file="$root/workspace.config.yaml"

# extract_key FILE KEY -> the scalar value of a top-level `KEY:` line, or empty.
# One parser for both keys on purpose: a second copy is how the two resolutions drift apart.
extract_key() {
  local line val
  line=$(grep -m1 -E "^$2:" "$1" 2>/dev/null) || return 0
  [ -z "$line" ] && return 0
  val="${line#*:}"          # drop the key
  val="${val%%#*}"          # drop any trailing comment
  printf '%s' "$val" | tr -d "[:space:]\"'"
}

extract_language() { extract_key "$1" language; }

lang=""
source_file=""

if [ -f "$local_file" ]; then
  lang=$(extract_language "$local_file")
  [ -n "$lang" ] && source_file="workspace.config.local.yaml"
fi

if [ -z "$lang" ] && [ -f "$default_file" ]; then
  lang=$(extract_language "$default_file")
  [ -n "$lang" ] && source_file="workspace.config.yaml"
fi

# `case_report_language` — the language of a DEPLOYED-ENVIRONMENT CASE REPORT, independently of
# the session language. A case report is read and acted on by whoever reported the case (support,
# an operator), who is frequently not the person running the session and frequently does not read
# the session's language. Same precedence as `language`; unset = follow `language`.
#
# Keyed on the ARTIFACT, not on which agent produced it: an identical report must not arrive in a
# different language depending on whether it came from a spawned oncall agent or was answered
# inline, an implementation detail the reader cannot see.
case_lang=""
if [ -f "$local_file" ]; then
  case_lang=$(extract_key "$local_file" case_report_language)
fi
if [ -z "$case_lang" ] && [ -f "$default_file" ]; then
  case_lang=$(extract_key "$default_file" case_report_language)
fi
[ -z "$case_lang" ] && case_lang="$lang"

if [ -z "$lang" ]; then
  lang="en"
  source_file="default (no language: line found in either config)"
fi

# Persist the resolved value to a known path so non-interactive tooling that never sees
# the injected context — notably the tracker adapter's write-time language gate
# (scripts/tracker/upsert-ticket-details.sh) — can read the SAME resolution the session
# uses, without re-deriving it (and without depending on a personal, git-ignored
# workspace.config.local.yaml being reachable from a worktree). Best-effort: a failed
# write must never break the hook.
if mkdir -p "$root/.claude" 2>/dev/null; then
  printf '%s\n' "$lang" > "$root/.claude/.resolved-language" 2>/dev/null || true
  printf '%s\n' "$case_lang" > "$root/.claude/.resolved-case-report-language" 2>/dev/null || true
fi

# lang_name CODE -> a name to write in the injected prose. Unknown codes pass through as the code,
# so a new language needs no change here to work.
lang_name() {
  case "$1" in
    th) printf 'Thai' ;;
    en) printf 'English' ;;
    *)  printf '%s' "$1" ;;
  esac
}

if [ "$lang" = "th" ]; then
  full_policy="English spine, Thai prose: write prose in Thai; keep titles, headings, labels/enum values, all code + code comments + git commit messages + branch names, and technical/domain/proper-noun terms in English. Code and checked-in repo docs (docs/, README, ADRs, PRD/BRD) stay English."
  brief_policy="write THIS reply's prose in Thai (English spine: headings/labels, code, commit messages/branch names, and technical/domain terms stay English)."
else
  full_policy="Unchanged — respond in English, no localization applied."
  brief_policy="respond in English — no localization applied."
fi

# The case-report exception, appended only when it actually differs from the session language.
# Without this the session directive ("authoritative regardless of the user's input language") and
# a localized case report contradict each other every turn, and the directive wins — which is the
# same drift this hook was added on 2026-07-16 to stop. Making the exception part of the injected
# policy is what keeps it mechanical instead of a matter of remembering.
if [ "$case_lang" != "$lang" ]; then
  case_name="$(lang_name "$case_lang")"
  full_policy="$full_policy EXCEPTION — deployed-environment CASE REPORTS: the verdict, evidence and runbook of a live-environment investigation, as relayed in chat, plus the chat/Slack message handing it over, are written in $case_name prose with the same English spine (identifiers, amounts, table/column names, code, headings stay English and Arabic numerals). This holds however the report was produced — a spawned oncall agent or answered inline — because it is keyed on the artifact, not the agent. The \`.md\` case file itself stays English, like every other \`.md\`. Tickets (Jira) stay in the session language."
  brief_policy="$brief_policy EXCEPTION: a deployed-environment case report relayed in chat, and its chat notification, are written in $case_name prose (English spine)."
fi

# Thai REGISTER — how the Thai reads, once something is being written in Thai at all. Rides this
# resolver instead of getting a hook of its own: the rule has no independent trigger (it is
# meaningful only when the language is already Thai) and this script is the one thing that already
# knows that, on both events. See docs/agents/register.md and docs/adr/0016.
#
# Fires when EITHER language is Thai: `language: en` + `case_report_language: th` is the normal
# pairing, and a case report's register matters exactly as much as its language.
#
# `outbound_first_person`/`outbound_particle` are the voice a HUMAN pastes under their own name.
# Both are speaker-gender-marked and Thai has no neutral polite equivalent, so they are a per-person
# override (workspace.config.local.yaml) rather than a team value — a shared default cannot be right
# for everyone, and the failure mode is misgendering a teammate to an outside party.
if [ "$lang" = "th" ] || [ "$case_lang" = "th" ]; then
  first_person=""
  particle=""
  if [ -f "$local_file" ]; then
    first_person=$(extract_key "$local_file" outbound_first_person)
    particle=$(extract_key "$local_file" outbound_particle)
  fi
  if [ -f "$default_file" ]; then
    [ -z "$first_person" ] && first_person=$(extract_key "$default_file" outbound_first_person)
    [ -z "$particle" ] && particle=$(extract_key "$default_file" outbound_particle)
  fi
  [ -z "$first_person" ] && first_person="ผม"
  [ -z "$particle" ] && particle="ครับ"

  full_policy="$full_policy THAI REGISTER — Thai addressed to a person is written in ADDRESS mode, not the exposition mode of documentation: first person $first_person or simply omitted, NEVER เรา for \"I\" (that is the solidarity register, not the polite one — เรา survives only as ทางเรา/ฝั่งเรา, \"our side\"); NEVER คุณ — omit the second person, or use ทาง<Team>/พี่/a nickname; bare verbs, not การ-/ทำการ- nominalizations; เลย/แต่/เพราะ, not ดังนั้น/เนื่องจาก/อย่างไรก็ตาม; ทำ/เช็ค/บอก/ได้ไหม, not ดำเนินการ/ตรวจสอบ/แจ้ง/ได้หรือไม่; one $particle-class particle per clause; a question rather than a stated verdict. Three speakers, deliberately not reconciled: the assistant AS ITSELF keeps the persona's own particle and uses no first-person pronoun, a draft a human pastes under their own name is $first_person/$particle, the company's position is ทางเรา/ฝั่งเรา. Reporting a problem to an outside team: open on your OWN side's evidence (never on ฝั่งคุณ), raw payload verbatim in a fenced block, conclusion downgraded to ดูเหมือน/น่าจะ, one numbered question per line, name the imposition (รบกวน/ถ้าพอมีเวลา), close on ช่วยกัน — and shared context FIRST, the ask LAST, which is the one surface where the compression rule is deliberately overruled. The register governs framing and requests only: it never softens a number, a verdict or a warning. Full convention: docs/agents/register.md."
  brief_policy="$brief_policy Thai is ADDRESS mode: never คุณ, never เรา for \"I\", no การ-/ทำการ- padding or ดังนั้น/เนื่องจาก connectives, one particle per clause, ask rather than assert; an outbound draft a person pastes is $first_person/$particle (register.md)."
fi

# Display timezone (`display_timezone`, same precedence; unset/UTC/malformed = nothing injected, so a
# UTC workspace's context is unchanged). Same text as pretool-agent-context.sh and night_watch.py.
tz=""
if [ -f "$local_file" ]; then tz=$(extract_key "$local_file" display_timezone); fi
if [ -z "$tz" ] && [ -f "$default_file" ]; then tz=$(extract_key "$default_file" display_timezone); fi
tz_full=""
tz_brief=""
if printf '%s' "$tz" | grep -Eq '^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)*$' && [ "$tz" != "UTC" ] && [ "$tz" != "Etc/UTC" ]; then
  city="${tz##*/}"; city="${city//_/ }"
  tz_full=" TIMEZONE_DIRECTIVE — DISPLAY TIMEZONE = $tz (workspace display_timezone). Every clock time you write for a person — chat, Slack, case report, verdict headline/title/conclusion — is shown first in $tz, then UTC in parentheses: \"14:30 $city (07:30 UTC)\", with the date as \"2026-12-05 14:30 $city (07:30 UTC)\" and the UTC date repeated only when it differs. Convert UTC telemetry times before writing them. Identifiers, query arguments, ISO timestamps inside code, commands, evidence ids and log lines stay exactly as the source gives them."
  tz_brief=" [timezone: $tz] times for a person: \"14:30 $city (07:30 UTC)\" — $tz first, UTC second; ids/ISO/log lines unchanged."
fi

# SessionStart fires once per session (full explanation). UserPromptSubmit fires on
# every turn (compact reminder only, to avoid ballooning context on every message).
event=$(cat 2>/dev/null | jq -r '.hook_event_name // empty' 2>/dev/null)
[ -z "$event" ] && event="SessionStart"

if [ "$event" = "UserPromptSubmit" ]; then
  context="[language policy: '$lang'] Reminder — $brief_policy Authoritative regardless of what language the user's message just used.$tz_brief"
else
  context="Resolved workspace output language: '$lang' (source: $source_file). $full_policy This is authoritative regardless of what language the user's own messages are written in — do not mirror the user's input language. Full convention: docs/agents/language.md.$tz_full"
fi

jq -n --arg ctx "$context" --arg ev "$event" \
  '{hookSpecificOutput: {hookEventName: $ev, additionalContext: $ctx}}'
