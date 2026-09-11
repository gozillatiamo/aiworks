# Integration test performance guideline

Source: `game` repo, branch `perf/parallel-testing` (18+ commits). Reusable checklist
for speeding up any repo's custom `testcontainers`-based integration-test runner
(next target: `agent-webservice`, `bin/tests.rs`).

## 1. Diagnose before optimizing — measure, don't assume

Parallelism is not automatically the bottleneck. In `game`, the suite was not even
running (missing env vars, silent 0.03s failure) — fix that class of bug first,
it dwarfs anything else.

Break total wall time into phases and measure each before touching code:
- container cold boot (image pull + Liquibase migration)
- container warm boot (containers already exist/cached)
- test binary compile (`cargo test --no-run`)
- test execution itself, per binary/group

Use the repo's own env vars / `docker exec` to check real Postgres query-planning
cost (`EXPLAIN`) before assuming "parallel = faster" — a slow test can be a slow
query (see slices 1-2 below), not a serialization problem.

## 2. Fix order (highest-confidence win first, parallelism last and gated)

1. **Any bug making the suite not run at all** — always first, not delta-zero
   verified against a "known false red"; verify current behavior yourself,
   don't trust a stale rules doc (`.claude/rules/testing.md` was itself wrong
   about root cause here).
2. **Prune expensive teardown/setup queries** — an unqualified
   `DELETE FROM <partitioned_table> WHERE x=y` with no partition-key bound forces
   Postgres to plan across every partition. Bound it to also filter the
   partition key (e.g. a date range) even in test teardown code.
3. **Pin date-dependent test fixtures/windows** — a `2020..2100`-style wide
   range on a partitioned table costs real planning time; narrow it and pin a
   literal date. Verify the literal against the changelog's actual seeded
   partition range so it isn't a landmine on a fresh DB.
4. **Overlap compile with container boot** — spawn `cargo test --no-run` in the
   background before/while containers start, instead of serially after. Biggest
   single win when it applies — but re-measure: on an incrementally-cached build
   this can be near-zero (compile time ~3s vs the projected ~26s cold), and it
   can contend with Docker for CPU. Keep it anyway if it's not a net loss — it's
   correct in the cold-compile case.
5. **Boot containers concurrently** (`tokio::join!` the Postgres×N + Redis
   setup calls) instead of sequential awaits. Straightforward, low-risk.
   **Watch for a `Drop` impl that blocks the executor stalling its siblings
   in the same `join!`.** A container wrapper whose `Drop` synchronously
   tears itself down (e.g. `block_in_place(|| block_on(rm()))` to run async
   cleanup from a sync `Drop`) parks that call's OS thread until the removal
   completes. If a sibling task in the same `tokio::join!` is waiting on a
   bollard/Docker-API call over the same runtime, it can starve behind the
   parked thread and hit its own wait-strategy timeout — intermittently,
   only when both finish close together (a faster image or a warm cache
   makes the race more likely, not less). Symptom looks like a flaky
   container-startup timeout with no other explanation; reproduces poorly
   because timing-dependent. Fix: make cleanup an explicit `async fn` called
   and awaited where you actually want to wait for it, not something that
   happens implicitly and synchronously inside `Drop`.
6. **Parallel test binaries — GATED, do last, only if steps 1-5 leave real time
   on the table.** Requires:
   - A measured DB-table collision matrix: which tests/fixtures touch which
     tables. Tests that share tables must stay in the same serial group.
   - Isolate shared infra per group without paying for it: Redis logical DB
     index per group (`REDIS_URL/<n>`, up to 16) is near-free. Per-worker
     Postgres databases via `CREATE DATABASE ... TEMPLATE` were measured and
     **rejected** — the copy cost (6.8-7.9s each) exceeded the whole test
     phase's runtime. Don't reach for it.
   - **Watch for seed-data coupling**: an unqualified teardown wipe
     (`DELETE FROM ofb_game;`) may be silently relying on removing
     Liquibase-seeded rows on a fresh DB. Scoping the wipe to "only this
     group's own rows" (e.g. filter by a group-owned marker id) changes
     fresh-DB semantics for every other group. This is only provable by an
     actual cold (`--clean-db` / fresh volume) run — a warm run reusing
     containers will not catch it.
   - Expect real-world gains to be smaller than projected on a laptop: local
     Docker Desktop CPU/IO contention ate roughly half the projected win here
     (~2s realized vs ~4-5s projected). Re-measure on the actual target
     (CI runner hardware differs from a dev laptop) before deciding it's worth
     the added complexity.

## 3. Runner output hygiene (do alongside, cheap)

- Default output should be quiet: print a one-line pass/fail/count summary per
  test group, not the full captured stdout/stderr — but only print the summary
  line via a pattern the surrounding wrapper script (`scripts/dev.sh`) actually
  parses (e.g. cargo's own `test result: ...` line). Breaking that pattern
  breaks the wrapper's "N passed, N failed" reporting even if tests still pass.
- Always dump full output when a group fails, regardless of quiet mode —
  never hide a failure's detail.
- Gate the noisy stuff (tracing `info!` container-setup chatter) behind a
  `--debug` flag by lowering the default tracing level (e.g. `WARN` by
  default, `DEBUG` under `--debug`).
- **Don't accidentally gate load-bearing signal behind that same flag.**
  Database migration progress (Liquibase apply logs) is something you want to
  see on every run, not just `--debug` — print those via `println!`
  unconditionally rather than through the level-filtered tracing macro. Only
  gate genuinely-optional chatter (routine container-startup info) that way.
- **Print per-test-case result lines, not just the group summary.** Filter
  each group's captured stdout for cargo's own `test <full::module::path> ...
  ok/FAILED` line (starts with `"test "`, contains `" ... "`), not only the
  `test result:` summary. Lets a failing case's full path be copied straight
  into a filtered individual run instead of re-reading `--debug` output to
  find it.
- **A subscriber/logger initialized once per test, not once per process,
  spams a warning on every test after the first**
  (`SetGlobalDefaultError`/`SetLoggerError`-shaped). If test setup calls an
  `init_tracing()`-style function per test case, wrap the body in
  `std::sync::Once::call_once` so it actually runs once per binary process;
  don't just silence or downgrade the resulting warning.
- **Print one combined pass/fail total, not just per-group/per-worker lines.**
  Once the suite runs as N concurrent groups or worker processes, each prints
  its own `test result:` line — nobody prints the whole picture. Sum
  passed/failed/ignored off every one of those lines (a group running
  `--lib --bins --test ...` together prints more than one) and print a single
  `TOTAL: N passed; N failed; N ignored across M groups/workers` line from the
  runner binary itself, not only from the wrapper script — a caller invoking
  the binary directly (`cargo run --bin tests`, bypassing `scripts/dev.sh`)
  must still see one total. Update the wrapper's own summary the same way: if
  it already sums the `failed;` field across every `test result:` line, it
  must sum `passed;` the same way — a wrapper that only ever counted failures
  silently stops reporting a total pass count the moment the suite stops
  being one binary with one summary line.
- **A thread/task that returns only its *last* sub-run's result silently
  drops every earlier sub-run's counts.** A common shape: one worker runs
  target A, then (only if A passed) runs target B, and returns just B's
  result object. A's own pass/fail counts never reach the aggregate above,
  even though A's cases actually ran and its per-case lines were already
  printed live — the miscount is silent because the run still went green.
  Track every sub-run as its own entry (e.g. return a `Vec` of results, not
  one), not just the final one.
- **Piping a child's stdout to filter/aggregate it kills its own color.**
  Cargo/libtest only colors `ok`/`FAILED` when *its own* stdout is a tty;
  `Stdio::piped()` makes it see a pipe and print plain text, so quiet-mode
  filtering silently loses color. Don't fix this with `--color=always` on the
  child — that colors the `test result: ok` summary line too and breaks a
  wrapper's exact-string match on it (the same "don't break the wrapper's
  parse pattern" trap as above, in a new shape). Instead recolor the handful
  of lines you already print yourself, gated on whether *your own* stdout is
  a real terminal (`std::io::IsTerminal`) — a redirected/logged run then stays
  plain and parseable while an interactive run stays colored.
- **A `--watch` mode that is its own code path silently drifts from the
  main run — make it call the same run function instead.** A `--watch` that
  wraps `cargo watch -x "test -- ..."` on one worker with inherited stdio
  diverges from the common path on every axis nobody re-checks: target
  scope (`cargo test`'s default target selection instead of the runner's
  explicit `--bin`), output (cargo's raw stream instead of the runner's
  relayed per-case lines and combined `TOTAL`), and parallelism (one worker
  with `--test-threads=1`, so a module-wide filter that the common path
  buckets across N workers runs serially under watch). None of it crashes,
  so it is found only when someone watches a run and finds it slower or
  broader than the same filter run normally. The fix that removes the whole
  class is to stop having a second path: loop over the existing
  `run_suite(options, slots)` — run once immediately, then again after each
  settled change — with a stdlib mtime poll over `src/**/*.rs` (a few
  hundred ms, one quiet poll as the settle window; the tree is small and a
  file-watching crate buys nothing for a dev-only convenience). Bucketing,
  formatting and the external-tool prerequisite all come for free, and here
  it was less code than the shell-out it replaced. Only when the runner's
  architecture genuinely cannot reuse its run function should the
  divergence be accepted — and then at minimum the `--bin` target scope must
  match, since that one is a real speed regression rather than a cosmetic
  difference. *Confirmed to generalize:* the same pattern was ported as-is to
  a second, differently-shaped runner (`game`'s fixed `TEST_GROUPS` of cargo
  targets run as parallel threads, vs `agent-webservice`'s per-case
  duration-balanced buckets across N worker processes). Only the run function
  being looped changed (`run_test_groups` vs `run_suite`); the mtime-poll,
  settle-wait and changed-paths helpers were copied verbatim. Two
  repo-specific adaptations were needed, both to *what* is watched rather
  than *how*: a runner whose cases are integration tests must watch `tests/`
  as well as `src/`, and one whose cases load SQL/Redis fixture files must
  include those extensions — `src/**/*.rs` alone would miss the files a dev
  iterating on a test actually edits, which the old `cargo watch` (whole
  project dir) never did. Once named as explicit constants
  (`WATCHED_DIRS`/`WATCHED_EXTENSIONS`) rather than inlined into the
  snapshot function, this stopped being a one-off `game`-specific
  adaptation: `agent-webservice`'s own fixtures also turned out to live
  under `src/` (`src/tests/mock_pg/**/*.sql`, `src/tests/mock_redis/**/*.redis`)
  and it also has a `tests/` integration-test target (`instrument_hygiene.rs`)
  — the exact same two-dir, three-extension list applied there too, ported
  back after the fact. Default new repos to `["src", "tests"]` /
  `["rs", "sql", "redis"]` and only narrow from there if a repo genuinely
  has no fixture files or no separate `tests/` directory, rather than
  starting from `src/**/*.rs` and rediscovering the gap per repo.
- **`Command::output()` captures stderr too, silently — a slow step's own
  progress output disappears with it.** Anything that shells out to `cargo`
  (or another tool that prints its own "working..." progress on stderr,
  e.g. compile messages) and only needs stdout for parsing should NOT use
  `.output()` as-is: it buffers stdout AND stderr and hands both back only
  after the process exits, so a 20-30s recompile produces zero visible
  output in the meantime — indistinguishable from a hang, especially in a
  loop (a `--watch` re-run, say) where the user has no other cue that
  something restarted. Fix: `.stdout(Stdio::piped()).stderr(Stdio::inherit())`
  (via `.spawn()` + `.wait_with_output()`, since `.output()` doesn't accept
  a pre-set stdio override cleanly) — only the piece you actually need to
  parse gets captured, everything else streams live same as it would with
  no redirection at all. *Does not always apply:* auditing `game`'s runner
  for the same bug found no instance — its `--watch` used `.status()`
  (inherits all three streams) and its only `.output()` call is a fast
  `docker ps -aq --filter` whose stderr carries nothing worth streaming. The
  gotcha is specific to `.output()` on a *slow* child whose stderr *is* the
  progress cue; a runner that never lists cases via `cargo test -- --list`
  simply has no such call site. Check before "fixing".

## 4. CI pipeline for a testcontainers-based suite (Docker-outside-of-Docker)

Running the exact same `cargo run --bin tests` runner in CI, on a shell-executor
runner with only a Docker daemon (no native cargo), means wrapping it in a
`docker run` that talks to that same daemon over the mounted socket (DooD) so
testcontainers-rs can boot its own sibling containers. Source of truth for both
CI and local validation is one script (`scripts/ci-test.sh`, called by both
`.gitlab-ci.yml` and `make ci-test`) — never duplicate the `docker run` inline
in the CI file and again in a Makefile, they will drift.

- **Validate locally before every push, in the real container, not just
  `cargo run` on the host.** `make ci-test` (wrapping the same script CI
  calls) catches permission/path/network bugs that only exist in the
  containerized DooD path — several of these bugs were invisible running the
  suite directly on a dev machine.
- **Any path built inside the nested container and handed to the Docker
  daemon for a sibling bind mount must be a path that's real on the actual
  host.** A test binary building a bind-mount source from
  `CARGO_MANIFEST_DIR` (compile-time = wherever the container's `cargo build`
  ran) breaks if that container is mounted at a renamed path like `/app` —
  the daemon resolves bind sources against the real host filesystem, not the
  nested container's private view, and 400s with "bind source path does not
  exist". Fix: mount the job container at the **same path** as the host
  (`-v "$PWD":"$PWD" -w "$PWD"`), not a renamed alias.
- **A reused runner workspace accumulates files owned by whatever uid wrote
  them (container root, a sibling image's own uid, `docker login`'s own
  config), and git's own pre-checkout clean — run as the unprivileged runner
  user — can't remove them, failing the WHOLE job before `before_script` even
  starts.** This is a different failure from a normal test failure: no
  `step_script`/`after_script` section appears in the job trace at all, only
  `get_sources` failing. Fix per path, cheapest first:
  - Prefer never touching the host checkout for it at all: a Docker-managed
    **named volume** (`-v some-name:/path`, removed explicitly after) sidesteps
    the whole host/container uid question for build output (`target/`).
  - For paths that must stay real host paths (a wrapper's `cache:` key
    archives straight from the checkout; a test's own bind-mounted data
    dirs), `chown -R` them back to the caller after every run, and add them to
    `GIT_CLEAN_FLAGS` (e.g. `-e .cargo/ -e .testdb-data/ -e .docker/`) so git's
    clean skips them entirely instead of choking on whatever's already there
    — this also retroactively heals any legacy poison already sitting on a
    long-lived runner, since the recursive chown doesn't care who owned the
    files before. **This list drifts silently when copied between repos**:
    copying the exclusion for a path a repo doesn't currently write (harmless)
    is much safer than a repo adding a new bind-mounted/host-written path
    later and someone forgetting to extend both the `chown -R` line and
    `GIT_CLEAN_FLAGS` for it — that's the exact same failure mode reappearing
    for the one path that didn't get added. When adopting this pattern in a
    new repo, copy the full exclusion list even for paths that don't apply
    yet, not just the ones the repo happens to use today.
  - `--user`/`--group-add` to avoid running as root at all sounds cleaner but
    isn't portable: the mounted socket's real group lives inside the daemon's
    own VM on Docker Desktop/Colima, not the host filesystem. Root-then-chown
    is simpler and works the same on Mac and Linux.
- **A custom image referenced by tag needs to actually exist for every
  platform the runner uses.** "no matching manifest for linux/amd64" means
  the image was built single-arch (e.g. pushed from Apple Silicon without
  `--platform`). Push multi-arch with one `docker buildx build --platform
  linux/amd64,linux/arm64 ... --push` instead of separate tags per arch.
- **A private registry pull from inside the nested container needs
  `docker login` run inside that same container** (registry auth is resolved
  client-side when the pull request is made, not by the daemon), guarded so
  it's skipped when the CI variable is unset (local runs). A CI variable
  containing a JSON key may be base64-encoded to survive GitLab's variable
  UI/masking — decode it (`base64 -d`) before piping to `docker login`, and
  print the login's own pass/fail explicitly (don't let a login failure hide
  behind a confusing downstream "unauthenticated pull" error two steps later).
  Handle both GitLab variable kinds if not sure which was used: File-type
  (value is a host path to the key) vs plain Variable-type (value is the key
  content itself) — try reading it as a path first, fall back to the literal
  value.
- **testcontainers-rs's `get_bridge_ip_address()` can 404 on a network named
  "default" even though the container is running fine.** Docker reports an
  unspecified container's `HostConfig.NetworkMode` as the literal string
  `"default"`, but the real network map key is `"bridge"` — the library uses
  the former as a lookup key into the latter's map. Pin the container to an
  explicit network (`.with_network("bridge")`) so the two agree; unrelated to
  whichever network mode the *calling* container uses.
- **`docker run` without `-t` gives the contained process a plain pipe for
  stdout, not a pty** — an `IsTerminal`-gated self-recoloring scheme (see §3)
  will always see "not a terminal" and drop color, regardless of whether the
  human running the wrapper script has a real interactive shell. Force one
  with `-t` on the `docker run`; GitLab's own job log already renders ANSI,
  so this restores color there too, not just locally.
- **An image the test runner references by a locally-built tag (e.g.
  `<org>/postgres:<ver>-locally`, built by some sibling repo's
  `docker compose build`) exists in no registry, so the CI runner's daemon
  has never seen it** and testcontainers' implicit pull dies with "pull
  access denied". Before reaching for a `docker build` in the wrapper (or a
  build-and-push scheme), check whether the organisation ALREADY publishes
  that base image — a custom postgres + extension, a patched redis — under
  a shared registry namespace some other suite pulls (`docker images` on a
  dev machine that has run the sibling repo's suite; the sibling's runner
  code). If so, point the runner at that exact image + tag and add the
  same pull-token `docker login` the sibling's wrapper uses (same variable
  name, so one credential serves every suite). A common base image is
  built once by whoever owns it, not compiled from source by every repo's
  CI on every run, and two suites drifting onto differently-built
  "same-version" images is a class of false red nobody should debug.
  Verify the shared image actually carries what the migrations need (the
  extension files under `/usr/share/postgresql/<major>/extension`) and
  that its real server version matches the tag closely enough — then run
  the suite once with `--clean-db`, since a warm volume migrated on the
  old image proves nothing about the new one.
- **A CI runner's Docker daemon is one namespace shared by EVERY project's
  jobs on that host — not just this project's parallel MRs.** A runner
  that starts by sweeping leftovers with a substring filter
  (`--filter name=test_db_`) also matches a sibling project's
  `test_db_<path>-<job id>` containers and `docker rm -f`s its live run.
  Anchor such filters to the exact own names (`name=^/test_db_(a|b)(_w[0-9]+)?$`)
  in both the runner and the `after_script`. And when the runner keeps fixed
  container names/host ports (instead of job-id suffixes + free ports),
  give the CI job a `resource_group:` so two of the project's own pipelines
  are serialised rather than colliding.
- **A private git dependency is fetched INSIDE the nested container, so
  the token rewrite the other jobs do in `before_script` (on the runner
  host) is not there.** Pass it in as env — `GIT_CONFIG_COUNT=1` /
  `GIT_CONFIG_KEY_0=url.https://gitlab-ci-token:$TOKEN@gitlab.com/.insteadOf`
  / `GIT_CONFIG_VALUE_0=ssh://git@gitlab.com/` (cargo honours it once
  `net.git-fetch-with-cli = true`) — rather than `git config --global`
  writes, which land a root-owned `.gitconfig`/`.git-credentials` holding
  the token on the bind-mounted host checkout. For the local run, mount the
  host's `~/.ssh` read-only plus the SSH agent socket (Docker Desktop
  exposes it inside its VM at `/run/host-services/ssh-auth.sock`; Linux
  mounts `$SSH_AUTH_SOCK` directly) so a passphrase-protected key still works.
  **Rewrite every URL SHAPE the fetch chain actually uses, not just the one
  the top-level dependency has.** `ssh://git@gitlab.com/...` and the SCP-like
  `git@gitlab.com:group/...` are different strings to git's `insteadOf`
  matcher even though they resolve to the same remote — a dependency that
  itself has a git submodule (registered in its own `.gitmodules` under
  whichever syntax that repo happens to use) can need the *other* shape
  rewritten too. One rule covering only the top-level dependency's URL
  leaves the transitive submodule fetch on bare SSH with no key, and the
  failure ("Permission denied (publickey)") only surfaces once that specific
  nested fetch actually runs — easy to miss if the top-level fetch alone was
  what got tested. Add one `GIT_CONFIG_KEY_n`/`VALUE_n` pair per URL shape in
  use, mirroring however many `insteadOf` rules the host-side jobs already
  carry.
- **Every job that runs a `cargo` command touching dependency resolution
  needs the private-git-dependency rewrite, not just the ones a copied
  template happened to include it on.** A prep/dependency-warmup job
  (`cargo chef prepare`/`cook`) resolves the full dependency graph exactly
  like a real build — if the repo has a private `ssh://` git dependency, this
  job needs the same `CI_GROUP_TOKEN` HTTPS-rewrite `before_script` as the
  lint/build jobs, or it fails with "Host key verification failed" (no SSH
  key on the runner). This is easy to miss when the job template was copied
  from a repo with no private git dependencies (where the same rewrite in
  its other jobs is dead code that happens to do nothing) into one that has
  them — the rewrite silently isn't needed in the source repo, so its
  absence from one specific job template goes unnoticed until that job
  actually tries to resolve the dependency for real, which may only happen
  on the first real pipeline run.
- **A suite that `dotenv()`s its non-DB application config from `./.env`
  has no such file in a CI checkout (gitignored).** First ask whether any
  value in it has to be REAL for the suite to pass — usually none does
  (secrets for aggregators the tests never call, URLs on a closed port,
  numeric thresholds). Then commit a `.env.example` with mock values for
  EVERY variable the code reads (sweep `env::var`/`dotenvy::var`/the
  `*_ENV_KEY` constants across `src/`, not just the ones that already
  panicked; mind the typed ones — hex addresses, JSON arrays, numerics,
  `"true"`), un-ignore it (`.env*` patterns catch it — add
  `!.env.example`), and have the wrapper `cp .env.example .env` when the
  checkout has none. That is cheaper than a File-type CI secret variable
  and removes a manual "someone with project access must configure X"
  dependency from the green path entirely. Keep the File-type variable
  only as an optional override, for the rare value that genuinely cannot
  be mocked; either way write the file as the runner user's own uid
  (`install -m 0600`/`cp`) before the `docker run` and remove it after —
  never bind-mount a file over a path inside the checkout mount, which
  creates a root-owned mountpoint file on the host. dotenv never overrides
  an existing variable, so the runner's own per-worker DB/Redis env still
  wins over the file.

### 4.1 Adding lint / code-quality / dependency-prep stages next to it

Adding a `cargo fmt`/`clippy` gate, a GitLab Code Quality report and a
`cargo-chef` dependency pre-build alongside the test job is mostly YAML — and
GitLab CI's YAML has several silent-exclusion semantics that make a job *look*
configured while it never runs. Verify each of these before pushing; none of
them can be caught by a YAML syntax check, and most cannot be caught locally at
all, only by reading GitLab's documented `stages:`/`rules:`/`needs:`/`cache:`
semantics against the file.

- **Every job's `stage:` must appear in the top-level `stages:` list, in run
  order.** A job naming a stage that isn't declared fails *pipeline creation*
  — nothing runs, not just that job. Put a dependency-prep stage first, since
  the jobs that `needs:` it come later.
- **`rules:` gotcha: no matching rule EXCLUDES the job — it does not default
  to running.** A single kill-switch rule (`- if: $DISABLE_VAR` /
  `when: never`) and nothing else means the job is created *only* when
  nobody wants it (when the variable is set, and then `never` drops it) —
  i.e. it never exists. A job meant to run "always, unless disabled" needs an
  explicit trailing `- when: on_success` after the disable check; rules are
  evaluated top-to-bottom, first match wins.
- **`needs:` on a job whose own `rules:` can exclude it must be
  `- job: <name>` / `optional: true`.** A hard `needs: - <name>` on a job
  that isn't in a given pipeline (different `rules:`, disabled via variable,
  push vs MR pipeline) breaks pipeline creation. Use the optional form for
  every dependency on a rule-gated job, consistently — one job using the
  optional form and a sibling using the hard form is a bug waiting for the
  first pipeline where the dependency is excluded.
- **ONE cache-key strategy per kind of cached content, across the whole
  pipeline.** If the test job already keys its dependency cache on
  `files: [Cargo.lock]` (one content-addressed archive shared by every branch
  and job — deliberately, so it stays bounded), a new job introducing
  `key: ${CI_COMMIT_REF_SLUG}` for the same directory splits the cache in
  two, defeats sharing between jobs, and reintroduces the per-branch
  disk-growth problem the original key was chosen to avoid. Reuse the
  existing key; put it in one `.template` that every job `extends:`.
- **Same key + different `paths:` lists = jobs overwriting each other's
  archive.** GitLab stores one archive per key; a pull-push job uploads
  *its* `paths:` and replaces whatever was there, so a tool binary cached by
  job A under `.cargo/bin` vanishes the next time job B (same key, no
  `.cargo/bin` in its list) uploads. Every job sharing a key must share the
  exact same `paths:` list — another reason for the single `extends:`
  template.
- **A cached path must be where the tool actually writes.** `CARGO_HOME`
  (`.cargo/`: registry, git checkouts, `bin/` tools) and `CARGO_TARGET_DIR`
  (`target/`: build output) are different directories; `.cargo/target` is
  nothing. Caching a wrong path silently caches nothing — zero cost, zero
  benefit, until someone asks why the cache "isn't helping." Check the
  `variables:` block at the top of the file for what each var points at.
  Also decide *deliberately* whether build output is cached at all: a
  per-branch multi-GB `target/` cache is the anti-pattern above, and a
  `cargo chef cook` whose output isn't cached or passed on only warms the
  registry for later jobs — still useful, but don't expect compiled deps to
  survive into them.
- **A cache only helps if some job actually WRITES it.** `policy: pull` is
  read-only. If every job touching a key declares `policy: pull`, the
  archive can never be populated and every run cold-starts regardless of the
  cache config's presence. Exactly one job (the prep job, default pull-push
  policy) should write; and it must actually *produce* everything the
  readers expect from it — e.g. if readers rely on a cached
  `.cargo/bin/<tool>`, the writer has to `cargo install <tool>` too, not
  just fetch registry sources. **Confirmed on a real run:** GitLab's cache
  backend is a shared, centrally-stored archive (e.g. a GCS-backed presigned
  URL), not something each runner host keeps its own private copy of — a
  writer job on one pod and a reader job on a different pod, same key, saw
  the same archive. Don't assume per-host isolation without checking; it
  costs nothing to verify against the actual job log's "Restoring cache" /
  "Downloading cache from ..." lines on the first run.
- **A tool the prep job installs into the cache must tolerate being
  installed again from a restored copy.** `cargo install <tool>` errors
  ("binary already exists in destination") if the cache already contains
  it — which it will, the very next run, once the writer job succeeds once.
  This bit even the writer job itself on its own second run, not just a
  downstream reader. Guard with a file-existence check
  (`test -x "$CARGO_HOME/bin/<tool>" || cargo install <tool>`), not a
  `command -v` PATH check — the tool's directory may not be on `PATH` even
  though the binary is right there on disk.
- **A lint gate (`clippy -D warnings`) and a GitLab Code Quality report both
  run clippy — combine them into one job, `merge_request_event` only.** A
  pass/fail gate belongs on `merge_request_event` (it should block the
  merge); a Code Quality report *could* also run on plain `push` so the
  target branch (e.g. `main`/`develop`) keeps generating its own report —
  GitLab's MR Code Quality widget diffs the source branch's report against
  the target branch's *latest* one, so without a push-triggered report on
  the target branch there's no baseline and the widget shows every finding
  as new instead of a new-vs-fixed delta. **In practice, across two repos,
  the answer was MR-only both times** — the extra push-triggered run's
  actual value (a slightly better MR widget diff) didn't justify a second
  trigger path on the merged job, or the double bookkeeping of a rule that
  differs per branch. Default to MR-only; only add the push rule back if
  someone concretely asks for the delta view and is willing to pay for it.
  Once it's MR-only, merge the gate and the report into one job — same
  clippy invocation, twice the previous redundant compute for nothing
  otherwise:
  - Never pipe `cargo clippy --message-format=json ... -- -D warnings`
    straight into the report tool. The pipe's own exit code (the report
    tool's, always 0) becomes the line's exit code, silently turning the
    gate into a no-op the next time someone adds a lint. `set -o pipefail`
    fixes it but depends on the job's shell being bash, not a given on
    every runner/image. Capture clippy's exit code explicitly instead —
    but NOT with `cmd; clippy_rc=$?`. GitLab's own job shell runs under
    `set -eo pipefail`, and under `set -e` a bare `cmd; next` aborts the
    *whole script* the instant `cmd` fails — `next` (and everything after
    it, including the report-generation step and the final `exit`) never
    runs. The failing gate still fails (GitLab reads the job's own exit
    code), but the codequality artifact silently never gets written on the
    one run where it mattered. Use the `||` form instead, with the
    variable pre-initialized so the success path also has a value:
    `clippy_rc=0` on its own line, then
    `cargo clippy --message-format=json --all-targets -- -D warnings >
    clippy.json || clippy_rc=$?`, feed `clippy.json` to the report tool on
    its own line, then `exit "$clippy_rc"` as the last line — portable to
    any POSIX shell (verified under both `bash -eo pipefail` and `sh -e`:
    the report step is reached and the exit code is preserved on both the
    pass and fail path), and easy to unit-test in isolation (a scratch
    crate with one real lint should exit 101; a clean tree, 0).
  - `artifacts: reports: codequality: ... \n when: always` — otherwise a
    failing (gated) run never uploads the report, so the one run where the
    findings actually matter is the one where you can't see them.
- **On a mixed shell-executor / docker-executor runner fleet, `image:` is
  silently ignored by a shell executor.** Any job that specifies `image:`
  (or that needs a toolchain the shell host lacks — `cargo`, `cargo-chef`)
  must also carry `tags:` routing it to a real docker-executor runner.
  Without the tag it either hangs Pending forever (no matching runner) or an
  untagged shell runner picks it up, ignores `image:`, and runs under
  whatever that host happens to have installed. Whether a runner with a
  given tag exists is an infra fact outside the repo — confirm it in the
  GitLab project/group settings before relying on it.
- **Give developers one local command that runs everything the MR pipeline
  gates on, in pipeline order, failing fast** (e.g. `make ci-check`:
  `cargo fmt --all --check`, `cargo clippy --all-targets -- -D warnings`,
  then the DooD test wrapper). Skip stages with no useful local equivalent
  (runner-cache warm-up; a Code Quality report that only renders in
  GitLab's UI) rather than replicating them. A red `fmt` should stop the
  run before Docker boots for the test job. Use the raw `cargo`/wrapper
  commands directly in the `Makefile`, even if the repo already has its own
  dev-tooling wrapper (e.g. a `scripts/dev.sh analyze` that runs the same two
  commands with nicer logging) that would do the same job — this Makefile is
  meant to be copy-pasted as-is into every repo adopting this guideline, and
  a repo-specific wrapper call breaks that if the next repo doesn't have the
  same wrapper. Consistency across repos beats a marginally nicer local
  experience in one of them.
- **Remember what a local check can and cannot prove.** `fmt`/`clippy`/the
  test wrapper and `make -n` prove the commands themselves; a YAML parse
  proves syntax. Everything in this list — stage declaration, rule matching,
  optional needs, cache key/paths/policy, runner tags — is only proved by
  the first pipeline run. Say so explicitly when handing the change over.

## 5. Process discipline

- Work on a dedicated branch prepared ahead of time; commit **frequently** —
  one commit per file/fixture touched, never a single giant commit. Every
  commit must leave the test suite green standalone (never "commit now, fix
  it two commits later").
- Run the repo's `analyze` (fmt + clippy `-D warnings`) and `test` wrapper
  after every commit, not just at the end.
- Re-measure timings empirically after each slice; report actual deltas, not
  projected ones — projections about compile time and container-boot overlap
  were both wrong in practice here (in opposite directions).
- Treat the riskiest step (step 6, parallel binaries) as a checkpoint: stop
  and report before pushing through if new facts emerge (e.g. seed-data
  coupling) that the plan didn't anticipate, rather than proceeding on
  assumption.
