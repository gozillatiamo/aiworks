# Onboarding doc set — build sources

`docs/onboarding.html` and its seven siblings (`docs/onboarding-*.html`) plus
`docs/onboarding-search.js` are **generated**. Do not hand-edit them — the next build
overwrites every change. Edit the sources here instead.

## Layout

| Path | What it is |
| --- | --- |
| `build.mjs` | The generator. Two passes: render + harvest, then emit. Owns `<main data-doc>`, the per-page hero, the sidebar, prev/next, the foot and the cheat FAB. |
| `pages.mjs` | The 8-page manifest — output filename, nav label, title, hero copy, and which `parts/` each page holds. |
| `parts/*.html` | The prose. Each file is one or more plain `<section class="doc-section">`s. |
| `d/*` | Mermaid diagram sources (`d1`…`d8`), referenced from a part as `{{DIAGRAM:dN}}`. |
| `style.html` | The `<head>` style block — theme tokens and the type/width scale. |
| `extra.css` | Sidebar, prev/next, overview cards and search-dialog CSS. |
| `search.js` | The ⌘K / Ctrl+K dialog, inlined into every page. |
| `foot.html` | The closing paragraph. |

The two rendering engines are **not** vendored here — the build reads them from
`.claude/skills/write-interactive-docs/assets/` at build time, so an engine fix reaches
this doc set on the next rebuild.

## Rebuild and verify

```sh
node docs/_onboarding-src/build.mjs      # regenerate all 8 pages + the search index
bash docs/_onboarding-src/verify.sh      # per-page structural verifier — 8 x ALL PASS
node docs/_onboarding-src/smoke.mjs      # real file:// Chrome: index loads, Cmd+K opens, Enter navigates
```

All three must be green before the output is considered good. `verify.sh` checks each page
on its own; `smoke.mjs` is the only check that proves the cross-page search actually works
from a `file://` URL, which is how people read these pages.

## Rules the build enforces

`build.mjs` fails the build (rather than emitting a broken page) when:

1. a `href="#…"` anchor resolves to no heading on its own page;
2. a literal `codegraph query -p .` appears — the workspace rule is an absolute
   `-p $CLAUDE_PROJECT_DIR/<repo>`;
3. a literal invocation of the chat adapter script appears — the chat row describes the
   `scripts/notify/` adapter instead of showing a command;
4. a `{{DIAGRAM:dN}}` placeholder names a diagram that does not exist under `d/`.

## Editing notes

- Adding a section: write the `<section>` into a `parts/` file and list that file in the page's
  `parts` array in `pages.mjs`. Heading ids are generated from the heading text; an existing
  `data-section-id` is left alone.
- Linking across pages: just write `href="#some-heading"`. The build rewrites it to
  `onboarding-<page>.html#some-heading` when the heading lives on another page.
- Search works from `file://` only because the index is a sibling **classic** `<script src>`.
  Never convert it to `fetch`, JSON, an ES module or a CDN load.
