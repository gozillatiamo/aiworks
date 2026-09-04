# The doc graph is not committed — the harness ships the machinery, each org keeps its own graph

## Context

[ADR 0013](0013-codegraph-keeps-the-code-graphify-maps-the-prose.md) put graphify in this workspace
to map the prose, and took upstream's team-setup shape along with it: *"the per-repo graph committed
for the team."* `graph.json`, `manifest.json`, `GRAPH_REPORT.md` and the `.graphify_labels.json` pair
were tracked so a teammate's first pull got the map without re-spending a semantic pass that costs
roughly 1M tokens on this corpus.

That trade held while this was one company's workspace. It stopped holding once the repo became a
harness other orgs clone and point at their own products.

A rebuild during a routine `/graphify` run surfaced what it actually costs. Three separate failures,
none of them a bug in graphify:

**The diff is unreviewable and unreproducible.** `develop` had already drifted 93,422 lines from
`main` on `graph.json` alone. It is not a merge anyone reads. Worse, it is not a merge anyone can
*redo*: this doc already records clustering re-partitioning 49 → 53 → 52 → 53 → 54 on an unchanged
corpus, and concept node ids are minted fresh by the LLM on every extraction pass. Two people
running the same pipeline over the same files produce graphs that do not correspond. Version control
has nothing to grip.

**The merge machinery does not survive distribution.** `.gitattributes` binds `graph.json` to a
union merge driver, but the driver itself lives in `.git/config` as an absolute path to the
installing machine's `graphify` binary. Every clone must run `graphify hook install` or the binding
is dead config and the conflict lands raw. And no forge runs a custom merge driver server-side — a
GitLab or GitHub web merge of an MR touching `graph.json` either conflicts or resolves wrong. Union
merging also only ever adds, so parallel rebuilds grow the file without bound.

**The graph is org content, not framework content.** Counted in the tracked `graph.json` of this
workspace: 43 occurrences of `OFB`, 35 `OFB-<n>` ticket ids, 22 of `bluepi`, 34 product repo names,
390 mentions of the chat vendor. Node sources are `.claude` 2608, `docs` 840, `scripts` 369,
`CLAUDE.md` 39. It is a semantic map of one company's internal process. An adopting org inherits it
as noise; if this repo is ever public it is a leak. ADR 0013's own reasoning for keeping
`agent_logs/` out of the index — *"the graph is committed"* — was load-bearing on exactly this.

And it is hostile to the adopter in the ordinary case: fork the harness, run `/graphify` on your own
workspace, and every upstream pull is a five-figure conflict on a file you cannot merge.

Two additional facts, both consequences of the same shape, were found in the same pass:
`graphify-out/.graphify_analysis.json` was tracked despite this repo's own doc calling it intra-run
scratch that Step 9 deletes — a guaranteed permanently dirty tree. And `.graphify_labels.json.sig`
had gone stale (101 entries against 443 labels) with no error, because regenerating it is a manual
step no commit can enforce.

## Decision

**Nothing under `graphify-out/` is committed.** The directory is gitignored whole.

The harness ships the machinery: the `/graphify` skill, `docs/agents/graphify.md`, ADR 0013, and the
`.gitattributes` union-merge binding. Each org runs `/graphify` once after cloning and keeps its own
graph, on its own disk.

`.gitattributes` stays. It costs nothing while the path is ignored, and it remains the one shareable
artifact of `hook install` for an org that decides to commit its own graph in its own fork — which
is that org's call to make, with the caveats above written down where they will find them.

## Consequences

Each teammate spends the semantic pass themselves — roughly 1M tokens for a full build on this
corpus, less on `--update`. That cost is real and it is not recovered here. It is a *team* problem
rather than a *framework* problem, and the place to solve it is an org's own overlay: a private
workspace repo that does track its graph, a release artifact, or a shared rebuild lane where one
person or CI rebuilds and nobody runs `/graphify` on a side branch.

In exchange, five recurring conflict surfaces disappear, the tree stops being permanently dirty, the
stale-`.sig` failure mode stops being a thing git can carry between people, and a fork of this
harness no longer inherits somebody else's company in its knowledge graph.

ADR 0013 is not superseded. Its decision — codegraph keeps the code, graphify maps the prose — is
untouched. Only the distribution of the artifact changes.
