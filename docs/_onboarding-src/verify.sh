#!/usr/bin/env bash
set -uo pipefail
cd "$(dirname "$0")/../.."
fail=0
for f in $(node -e 'import("./docs/_onboarding-src/pages.mjs").then(m=>console.log(m.default.map(p=>p.file).join(" ")))'); do
  out=$(node .claude/skills/write-interactive-docs/scripts/verify-doc.mjs "docs/$f") || fail=1
  printf '%s\n' "$out" | tail -n 3
  grep -q 'ALL PASS' <<<"$out" || { echo "✗ docs/$f"; fail=1; }
done
exit $fail
