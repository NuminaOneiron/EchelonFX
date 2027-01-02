# Universal QA Harness — Node.js and Bun runtime

A self-contained, plugin-based quality-assurance harness. Copy the `qa/`
directory into a project repository, initialize it, then verify:

**Harness:** `universal-qa-harness` version `1.12.0` (`qa.json`).

```sh
cp -r qa/ <your-project>/qa/
cd <your-project>
node qa/bin/cli.js init
node qa/bin/cli.js verify

# Or use Bun (the same CommonJS CLI and plugin tree):
bun qa/bin/cli.js init
bun qa/bin/cli.js verify
```

The archive contains the runtime, tools, test plugins, configuration, and
vendored single-file libraries. It does not require an npm install, a build
step, or project-side wiring. The adopting project supplies its own source
files and any test suites configured in `qa/qa.json`.

**Runtime compatibility:** Node.js 22 or later is the verified baseline. Bun is
also a supported compatibility target; its runtime was not available in the
audit environment, so a direct Bun execution is still required before treating
Bun as release-verified. The nested `qa/package.json` explicitly marks the
harness package as CommonJS, so it remains loadable when the adopting project
uses a parent `package.json` with `"type": "module"`. The harness uses runtime
built-ins and ships its third-party single-file distributions in `qa/vendor/`;
it does not resolve dependencies from `node_modules/`. It is designed for
Linux and Windows and avoids shell-dependent path handling. Run verification
on each operating system you intend to support; the portability checker
enforces the project's configured cross-platform rules.

## ReShade tool plugins

ReShade validation is implemented as first-class plugins discovered by the
universal QA harness. The main `qa/plugins/tools/reshade-shader-harness/`
tool owns the compiler, shader validation engine, fixtures, native tools,
configuration, regression data and supporting documentation. Focused tools
under `qa/plugins/tools/` expose source audits, compiler analysis, GPU
validation, performance analysis, visual regression and asset processing.

ReShade self-tests and EchelonFX contract tests are individual
`kind: "test"` plugins under `qa/plugins/tests/`. They participate in the
same discovery, dependency sequencing, lifecycle, configuration, reporting
and standalone invocation model as the harness's existing tests. They are not
delegated to the generic project test-runner suite list.

The shader tool's configuration resolves the adopting repository's
`Shaders/` and `Textures/` trees relative to its own plugin root. The
universal QA runtime remains responsible for orchestration; ReShade-specific
code is implementation owned by the corresponding plugins.

## Cross-platform support (Linux and Windows)

The harness runs unmodified on both Linux and Windows, and the doctrine is
enforced rather than aspirational:

- **No shellouts.** Every subprocess is spawned as `process.execPath` (or an
  explicit executable) with an explicit argv array. The platform-portability
  checker refuses an unguarded `shell: true` and flags POSIX-only commands in
  command position, so shell variance cannot drift between the shells.
- **Forward-slash path discipline.** Walks, manifests, and reports use
  `"/"`-separated relative paths. `isSafeRelPath` refuses backslash, absolute,
  home-relative, drive (`C:/...`), and UNC (`\\server\share`) forms on every
  runtime — a manifest authored on one OS cannot smuggle a Windows-absolute
  path past the other OS's containment checks.
- **CRLF-safe gates.** The format gate strips a trailing `\r` after the `\n`
  split, so verdicts are identical for LF and CRLF files. The shipped repo
  `.gitattributes` pins `eol=lf` for text files and disables end-of-line
  conversion for `qa/spec/**` — the spec digest is computed over file text
  and must stay byte-stable across OS checkouts. Adopting repositories should
  keep that `.gitattributes`; without it, a Windows checkout with
  `core.autocrlf=true` rewrites `qa/spec/` line endings and breaks
  cross-runtime report comparison.
- **CI matrix.** This repository runs the managed verify on
  `ubuntu-24.04` and `windows-2025` with Node.js 22, the verified runtime
  baseline for this QA harness.
- **Windows-resilient state writes.** Every atomic write retries its
  tmp→dest rename (3 attempts, short spins): Windows cannot rename over a
  file another process holds open (no delete-share), so an AV/indexer sweep
  or a dashboard tail would otherwise surface transient EPERM/EBUSY and
  fail whole phases. Containment checks fold path case on Windows (the
  filesystem is case-insensitive there); glob patterns authored with
  backslash separators (`qa\spec\**`) normalize onto the `"/"` currency
  before compilation instead of silently matching nothing.
- **Windows-resilient engine spawns.** `suite.engine` resolves Windows
  shims: a bare `npm` finds `npm.cmd` on PATH and runs through
  `cmd.exe /d /s /c` with per-argument quoting — never `shell:true`, so
  arguments cannot word-split. Absolute executables and POSIX engines are
  untouched. The default engine stays `process.execPath`, which needs no
  resolution anywhere.

Two documented Windows limitations, both hygiene rather than correctness:

1. **Daemon teardown.** `taskkill`/service-stop never delivers SIGTERM on
   Windows, so the daemon journals `shutdown` and releases its run lock
   only via Ctrl+C there. Recovery paths (dead-holder steal, marker
   overwrite) make an ungraceful kill survivable.
2. **Symlink privilege.** Creating symlinks needs admin or Developer Mode;
   the walk skips directory links either way, and the core selftest
   degrades to a named skip when the capability is refused.

On Windows, invoke the CLI exactly as on Linux, from the project root:

```sh
node qa\bin\cli.js init
node qa\bin\cli.js verify
```

## Companion implementations

The C#/.NET companion implementation referenced by earlier material is not
included in this repository's source tree. This README, the inventory below
and the GitHub Actions results describe only the Node.js implementation (with
Bun compatibility as described above). A separate .NET distribution must be
evaluated against its own sources and CI; its tool counts and runtime status
are not established by this repository.

## What verify runs

| Plugin | Kind | One line |
| ------ | ---- | -------- |
| backup | tool | Content-addressed archive: byte-verified objects, fingerprint dedupe, retention, revert refusal |
| sandbox | tool | Transient directories: strict allocation, verbatim staging, release, sweep |
| snapshot | tool | Deterministic tree manifests, canonical digests, capped history, previous-diff |
| version-control | tool | Version marker + adoption chain: baseline diff, advance-on-change, adopt-on-green |
| patch-rollback | tool | Patch-based rollback to a backup version (operator tool, disabled by default) |
| syntax-gate | tool | Every scanned JS-family file must parse (vendored acorn) |
| encoding-gate | tool | Byte-level hygiene: UTF-8 validity, BOM policy, LF-only, JSON/XML syntax |
| format-gate | tool | Whitespace/format rules with a content-addressed verdict cache, guarded fix mode |
| reference-gate | tool | Dangling relative imports, stale path mentions, pattern families |
| header-lint | tool | Standardized block-comment headers: path mention, purpose, no marker debris |
| lint-gate | tool | AST lint engine on vendored acorn; rules as data |
| platform-portability-checker | tool | Linux+Windows contract: /tmp, shell:true, POSIX-only branches and commands |
| silent-catch-checker | tool | No silent catches: empty catches are errors, unlogged ones warns |
| global-pollution-checker | tool | No implicit globals: undeclared assignments, global-member writes |
| typeerror-checker | tool | TypeError patterns: loop-captured vars, await misuse, unguarded derefs, prototype reads |
| style-consistency-checker | tool | Declaration-style mix, template/concat mix, snake_case naming (code view) |
| duplication-gate | tool | Cross-file copy-paste drift finder, informational by default |
| event-contract-checker | tool | Event drift: dead contract entries, dead emits, dead listeners, payload contracts |
| dependency-graph | tool | Module graph: cycles are errors; optional layer rules as data |
| dead-code-analyzer | tool | Dead exports (errors), orphan files, dead local functions |
| stale-reference-checker | tool | Comment path mentions that resolve nowhere; named imports missing from targets |
| api-surface-checker | tool | Export surface vs. baseline: removals break, additions re-baseline |
| log-checker | tool | Runtime log analysis over recorded logs: errors, silent failures, repeat warnings, state races |
| test-runner | tool | The adopting project's suites in bounded subprocesses; optional sharding |
| suite-timing | tool | Per-plugin duration budgets over run reports (median/p90/p95 + slow tail) |
| test-stats | tool | Run-over-run trends over run reports: duration/pass regressions between same-scope runs |
| fuzz-runner | tool | Seeded property campaigns over the harness belts + sandbox round-trips |
| flake-detector | tool | Rerun-matrix classification (disabled by default) |
| mutation-tester | tool | Mutation testing with the operator table as data (disabled by default) |
| benchmark-baseline | tool | Wall-clock regressions against committed baselines (disabled by default) |
| deployment-packager | tool | Byte-deterministic deployable zip, self-verified (operator tool, disabled by default) |
| reshade-asset-pipeline | tool | EchelonFX texture, catalog, generated-atlas and unused-asset checks |
| reshade-shader-harness | tool | ReShade FX compiler, shader-group compile matrix, permutations and validation |
| reshade-source-audits | tool | EchelonFX source, UI, family and resource-contract audits |
| reshade-compiler-analysis | tool | Compiler diagnostics, numerical, portability, resource and control-flow analysis |
| reshade-gpu-validation | tool | Capability-gated software Vulkan execution and backend validation |
| reshade-performance-analysis | tool | Shader-cost, register-pressure, compiler timing and warning-trend analysis |
| reshade-visual-regression | tool | EchelonFX compile/regression/stress validation and captured-image comparison |
| test plugins | test | 57 tests for harness, ReShade and EchelonFX contracts |

The managed verify discovers all 38 tool plugins and 57 test plugins.
Operator campaigns and the seven ReShade-specific tool plugins are disabled in
the generic run by default; tool self-tests and integration test plugins remain
in the managed sequence. The dedicated shader and deep-validation workflows
invoke the ReShade tool plugins explicitly on their supported platforms.

## Design principles

1. **Everything is a plugin.** Tools and tests implement one contract. The
   harness manages wiring, configuration, sequencing, and reporting — plugin
   authors write zero boilerplate for any of it.
2. **Deterministic by construction.** Sorted walks, stable tiebreaks, sorted
   JSON keys, content-addressed caches. The same plugin set always plans and
   reports identically; readdir order can never decide anything.
3. **Loud over silent.** Unknown config keys and unknown config values abort
   (exit 2 posture). A plugin that throws never kills the run — the error is
   normalized, recorded, and the aggregate goes red. Every catch is annotated
   (`no-silent-catch`) or logs.
4. **Byte-verified before believed.** Backups re-hash after write; staged
   sandbox files are verified against their sources; reports re-check
   artifacts they depend on. A green without verification is a bug.
5. **Self-hosting verification.** A full verify exercises the enabled
   plugin population against the repository's own sources. Disabled tools are
   reported as skipped; their self-tests and dedicated workflow checks provide
   coverage without forcing expensive campaigns into every managed run.
6. **No install-time dependencies.** Node.js 22+ built-ins (or Bun's
   Node-compatibility layer) plus the vendored single-file libraries; no
   package-manager install or `node_modules` lookup. The harness deploys by
   copy and relocates by existing.

## Scope of the bundled checks

The runtime and plugin contract are project-neutral; the shipped static-analysis
rules are not all language-neutral. The syntax, AST, import, module-graph,
event, and export-surface tools analyze JavaScript-family files (`.js`, `.mjs`,
`.cjs`). The byte-encoding and whitespace/format gates cover a wider text
corpus, including common C#, C/C++, Rust, Python, shell, markup, configuration,
and documentation files. The test runner can launch project-defined commands
for other ecosystems, but the archive does not bundle Roslyn, a TypeScript
type-checker, or native analyzers for every listed extension. Add or configure
language-specific tools where semantic analysis outside JavaScript is needed.

## Directory layout

```
qa/
├── README.md               this file
├── spec/                   plugin lifecycle/result contract, JSON Schema and fixtures
├── qa.json                 master config: scan profile, locations map,
│                           plugin tailoring, sequence, retention, daemon
├── bin/
│   ├── cli.js             the main CLI: list/info/run/plan/sequence/
│   │                       init/verify/package/dashboard/daemon
│   ├── init.js             autonomous initialization (idempotent, --check)
│   ├── verify.js           the full managed run
│   ├── daemon.js           the driver loop (see Standalone processes)
│   ├── daemon-lib.js       pure daemon decisions (selftest-pinned)
│   ├── dashboard-server.js the dashboard: HTTP + SSE, plugin inventory,
│   │                       sequence view, runs, live log, POST /api/run
│   ├── dashboard-lib.js    pure server core (selftest-pinned)
│   ├── dashboard.js        the dashboard client app (served at /dashboard.js)
│   └── sequence.js         the execution-order view (served at /sequence.js)
├── vendor/                 vendored single-file dists (acorn, dmp) —
│                           copied in, never installed; excluded from the
│                           text gates, covered by backup and snapshot
├── core/
│   ├── harness.js          the manager: discover -> validate -> configure ->
│   │                       sequence -> init -> run -> verify -> finalize -> commit ->
│   │                       cleanup -> report
│   ├── contract.js         plugin/result/finding validation (exit 2)
│   ├── config.js           layered JSON config, $QA/$PROJECT macros, scan
│   │                       layering, location-map resolution
│   ├── sequence.js         skip resolution + deterministic topological plan
│   ├── services.js         fsx (atomic writes, sorted walks, globs, hashing,
│   │                       config-value validation), logger, state store,
│   │                       run lock, error normalization
│   └── report.js           run reports, retention with rotation traces
├── plugins/
│   ├── tools/              kind "tool" — one directory per tool
│   └── tests/              kind "test" — one directory per test
│       └── _helpers/       shared code (underscore dirs are not plugins)
└── locations/              default runtime state (relocatable — see
                            Configuration): backups/ sandbox/ snapshots/
                            vc/ state/ logs/
```

A plugin directory is any directory under a discovery root that contains
`plugin.js`. Underscore-prefixed directories and stray files are skipped.

## The managed lifecycle

One verify run:

1. **discover** — scan discovery roots (sorted), require each plugin.js.
2. **validate** — enforce the contract; any violation refuses the run
   (exit 2) with the exact errors.
3. **configure** — layer each plugin's config: shipped `config.json`
   defaults <- qa.json tailoring; macros expand; the scan profile layers
   in; unknown keys refuse.
4. **sequence** — disabled plugins skip with reasons; dependents of skipped
   plugins skip (reasons chain); Kahn's algorithm over `requires` with the
   pick order (kindOrder rank, priority asc, name asc) — input-order
   independent; an edge to an unknown plugin refuses, and cycles refuse
   with the actual cycle path. Default priorities: tools 100..490, tests
   500..610 in the shipped test population, overridable.
5. **init** (each plugin, in order) — autonomous setup, may register a
   service; a failed init marks the plugin broken and the run continues.
6. **run** (in order) — the result contract is enforced; malformed results
   are errors, never passes.
7. **verify** (optional hook) — post-run integrity checks; a failed verify
   fails the plugin.
8. **finalize** (optional hook, in order) — sees the provisional aggregate;
   finalizer failures can still turn the run red.
9. **commit** (optional hook, in order) — runs only if every pre-commit phase
   is green; version-control adopts its pending baseline here.
10. **cleanup** (optional hook, reverse order) — best-effort transient
    teardown; sandbox releases its run directory.
11. **report** — one JSON artifact per run (sorted keys), retention-capped
    with rotation traces; console summary; exit code.

Plugin hooks execute synchronously in the harness process; the harness cannot
forcibly interrupt a plugin that blocks the Node.js event loop. Subprocesses
started by tools use bounded spawn operations with explicit timeouts. The
`spec/` directory defines the language-neutral lifecycle and result contract;
the Node.js core self-tests validate the contract and its fixtures. Other
language runtimes may consume the same files, but they are not built or tested
by this repository's workflows. This in-process hook limitation is intentional
and should be treated as a trust boundary: only load plugins you trust.

## The plugin contract

`plugin.js` must export:

```js
module.exports = {
  name: "my-tool",            // kebab-case, MUST equal the directory name
  kind: "tool",               // "tool" | "test"
  version: "1.0.0",           // semver x.y.z
  description: "one line",
  requires: ["backup"],       // optional: plugins that must run before
  provides: ["my-capability"],// optional: capability tags
  cli: {                      // optional: standalone-CLI options (flags)
    options: [                //   that override config keys (dot targets)
      { name: "strict", type: "flag", target: "strict",
        description: "warns become fatal" },
      { name: "budget", type: "value", target: "budgetMs", parse: "int",
        description: "budget in milliseconds" }
    ]
  },

  init: function (ctx) {      // required, idempotent; may return {service}
    return { service: myLib };
  },
  run: function (ctx) {       // required
    return { status: "pass", summary: "…", metrics: { n: 1 },
             artifacts: ["path"] };
  },
  verify: function (ctx) {},  // optional — may return null
  finalize: function (ctx) {},// optional — pre-commit; may return null
  commit: function (ctx) {},  // optional — green runs only; may return null
  cleanup: function (ctx) {}  // optional — called in reverse order
};

/* The standalone tail: every plugin is a CLI of its own. */
if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
```

Result: `status` pass|fail|skip, `summary` (<= 400 UTF-16 code units — the
harness clamps an over-long one centrally rather than refusing), optional
`metrics` (finite numbers), `artifacts` (path strings), and `findings` (an
array of plain finding objects — malformed findings are a contract error).
The lifecycle/result contract and executable fixtures live in `spec/` and are
validated by this Node.js implementation. Findings (gate plugins) use the
repo-wide shape:
`{type, checkId, severity: error|warn|info, file, line?, symbol?, evidence, verdict}`;
the run report carries them through, capped at 500 entries per plugin.

CLI option types: `flag` (true, or an explicit `value: false` for
negation flags like `--no-x`), `value` (one string, `parse: int|number`
coerces), `array` (comma-split). Option names must be kebab-case, must not
collide with the reserved standard flags (--help/--version/--json/--quiet/
--label/--fix), and targets are dot paths into the plugin config.

### The wired ctx

Every hook receives one ctx — the plugin's entire view of the world:

```js
{
  harness: { name, version, runId, qaRoot, projectRoot, startedAt,
             fixMode, aggregate },          // aggregate set before finalize
  config,                                   // layered + macro-expanded
                                            //   + scan-merged
  paths: { qaRoot, projectRoot, locations, pluginDir, pluginState },
  services,                                 // shared registry (by init order)
  results,                                  // prior plugins' results: .get(name)
  state,                                    // persistent store: .data, .save()
  logger,                                   // namespaced child logger
  fsx, now                                  // helpers
}
```

`services` is how composition works: backup registers its lib plus its
resolved protection scope, so format-gate's fix mode guards files and
patch-rollback scopes itself through the exact same verified code path;
sandbox registers its lib, so every test plugin stages fixtures through it.
`results` lets later plugins read earlier outcomes.

## Configuration

Two JSON layers, later wins:

1. `<pluginDir>/config.json` — `{enabled?, priority?, requires?, config}`
   (shipped defaults; macros expand here too).
2. `qa/qa.json` `tools.<name>` / `tests.<name>` — same shape, project
   tailoring.

A third layer sits above both: CLI flags on `run`/`package` invocations
(`--strict`, `--include a,b`, …) override the merged config through the
plugin's declared `cli` options — an explicit flag always wins, and running
a plugin by name or path force-enables it even when disabled by default.
Harness-level flags (`--fix` sets fix mode) act on top. Unknown keys anywhere
refuse (exit 2) — the typo-can't-silently-disable-a-tool discipline — and
every plugin validates its own config VALUES loudly at init (unknown rule
ids, bad severities, non-positive integers, unknown enum values all refuse
with the config key named in the message). Two schema keys are accepted
but inert — `plugins.defaults` and `sequence.tiebreak` (schema
compatibility; the comparator is kindOrder rank → priority → name). Path
macros `$QA` (the qa/
directory) and `$PROJECT` (the adopting project root — nearest ancestor of
qa/ containing package.json, falling back to qa/'s parent) expand inside any
string value, so a harness copied anywhere relocates by existing.

### 1. The scan profile — which files the harness looks at

```json
"scan": {
  "include": ["**"],
  "exclude": ["**/node_modules/**", "**/.git/**", "**/fixtures/negative/**"]
}
```

- `scan.include` is the project file universe — the default include for
  every tool that does not carry its own (backup inherits it, so backup
  protects the whole project by default, plus two backup-specific
  guarantees — see the backup section).
- `scan.exclude` is applied globally: every include/exclude list in every
  plugin's layered config (top level, capture scopes, sharding) receives
  these patterns unioned in, deduplicated.
- The harness also excludes its own resolved runtime locations
  automatically, wherever the location map moved them — runtime state is
  never project content (a backup store must never back itself up).
- The shipped default also quarantines `**/fixtures/negative/**`: the
  corpus convention this harness is certified against keeps known-bad
  payloads (malformed data, oversized lines, BOM probes) in an inert
  directory that must never enter a clean-baseline scan. A targeted
  negative-scenario run still scans a staged payload — CLI `--include`
  with an explicit `--exclude ''` lift the configured set for that one
  invocation.

Individual tools ship their own typed includes (the JS gates scan
`**/*.js`, `**/*.mjs`, `**/*.cjs`; the byte/format gates scan the text-type
corpus) and may add their own excludes. To narrow or widen what ONE tool
looks at, override that tool's `include`/`exclude` in qa.json; to exclude a
folder from EVERYTHING (a `dist/` build output, `coverage/`), add it to
`scan.exclude` once.

### 2. The location map — where runtime state lives

Six stores (backups, sandbox, snapshots, vc, state, logs), each
`{path: string, create: boolean}`; the defaults live under
`$QA/locations/<name>` (macros expand, relative paths anchor at qa/).
Omit a key and its default applies — only override what you want to move:

```json
"locations": {
  "backups": { "path": "$PROJECT/.qa/backups", "create": true },
  "state":   { "path": "$PROJECT/.qa/state",   "create": true }
}
```

moves the backup and state stores into the adopting project's `.qa/`
directory while the other four stay at `qa/locations/`. Unknown location
keys are rejected. Every consumer — plugins, the daemon, the dashboard —
resolves this one map through one shared function, so a relocation applies
everywhere at once. Locations the harness creates get a `.gitignore`
(`*` + `!.gitignore`) so runtime state stays out of version control.

### 3. Version-control file naming — the version marker

```json
"tools": {
  "version-control": {
    "config": { "markerDir": "$PROJECT", "markerPattern": "vN" }
  }
}
```

- `markerDir` — where the sentinel lives. Default: the project root.
- `markerPattern` — the marker naming convention: a file name containing
  exactly one `N`, the version-number placeholder. Version 14's marker
  under the default `"vN"` is the file `v14` (version 0 is `v0`); any
  pattern works (`"release-N"` names markers `release-1`, `release-2`, ...).

Marker rules (unchanged by naming): exactly one 0-byte sentinel; zero
markers seed version 1; one advances to N+1; a violation (two or more)
consolidates to the highest WITHOUT incrementing (the canonical marker is
written before the others are removed — a crash mid-consolidation leaves a
recoverable violation, never a reseed-from-v1); non-zero-size files with
marker names are NEVER touched. Marker files are excluded from every content
capture (backup sets, rollback scopes, the adoption capture) — the sentinel
is metadata, not content, so advancing it can never manufacture a content
change.

`backup` carries the same two keys (`markerDir`, `markerPattern`) because
its archive versions follow the tree marker — keep them equal.

### 4. Plugin tailoring, sequence, and retention

`tools.<name>` / `tests.<name>` — enable/disable, priority, and each tool's
own config (rules, severities, suites, operators, baselines — all DATA: the
vocabulary is project governance, the mechanism is the harness's).
`plugins.discovery`, `sequence.kindOrder`, `report.retention`,
`logs.retention`, and `daemon` timing ship as shown in qa.json.

## The essential tools

**backup** — content-addressed archive at `locations/backups`:
`objects/<sha256>` (byte-verified on write: the stored object must re-hash
to its name) + `versions/vN/manifest.json` + `index.json` in version-major
canonical order (a revert-created older archive can never outrank the
newest). Whole-set fingerprint (sha-256 over sorted relpath+content-sha
lines) dedupes: an unchanged tree writes nothing. Retention evicts
canonically-oldest after a successful write, then garbage-collects
unreferenced objects (reference sets travel in the index; legacy entries
fall back to manifest reads). Regression guard: a tree version marker OLDER
than the newest archived version blocks the backup (a reverted tree must
not become "newest"). Version axis: the project's version marker when
present, else the archive's own counter; archived numbers are never reused.
Two protection-scope guarantees are backup-specific and on by default:

- `includeQa` (true) — the harness folder itself is always protected
  content, computed from the actual qa location at run time (relocates with
  the deployment; out-of-tree harnesses carry no glob).
- `excludeGitignoreDirs` (true) — a directory that directly contains a
  `.gitignore` is a self-declared ignore scope (the runtime-locations
  convention) and never enters the archive: ignored resources are not
  duplicated into backups. The project root itself is exempt — a root
  `.gitignore` selects patterns, it does not ignore the whole project.
  Detection covers the whole tree minus the already-excluded stores. The
  rule is backup-scoped by design: snapshots and version control still see
  such directories as ordinary project content.

Division of labor: backup holds bytes for restore (`restoreVersion`);
snapshots record what changed when.

**sandbox** — transient operational directories:
`locations/sandbox/<runId>/<slot>`. Allocation is strict (double-allocate is
an error); staging is verbatim (every staged file byte-verified against its
source — what runs in the sandbox IS the real code); release is idempotent
and asserts the directory is really gone; the janitor sweep is age-gated,
capped, best-effort; the cleanup hook releases the whole run directory
after the run.

**snapshot** — manifests of `{path, bytes, sha256}` per configured scope
plus a canonical digest (tree identity). Names are run-stamped with numeric
collision suffixes and ALWAYS ordered by (stamp, numeric suffix) — readdir
insertion order can never decide which snapshot is "newest". Caps enforce
after a successful write. Each run diffs against the previous snapshot
(added/removed/changed). verify re-reads the latest manifest and recomputes
its digest.

**version-control** — the project's version marker (see above) plus the
adoption chain: a baseline manifest is the last known-good state; every run
diffs current vs baseline; a genuinely new content fingerprint advances the
marker exactly once and stages the capture as pending; a green aggregate
adopts the pending capture (baseline moves forward only through green runs
— the journal records marker-advance, adopt-green, adopt-blocked,
pending-cleared).

## The text gates

**syntax-gate** — every matched `.js`/`.mjs`/`.cjs` file must parse,
in-process, on the vendored acorn dist (no per-file subprocess). Parse
options accept both CommonJS and ESM shapes; a leading shebang is stripped
(line numbers preserved) by the canonical parse shared with the lint engine
and the mutation tester. A parse failure is re-read and re-parsed ONCE: a
real syntax error fails identically twice, a file caught mid-write by a
concurrent writer parses clean on the second attempt (torn-read debounce).
ENOENT between walk and read means the file left the tree — counted
honestly in the summary, never a finding. Any OTHER read error (EACCES,
EISDIR, …) is a loud error finding (SY2 — unreadable), never a silent
vanish: a gate cannot read a missing file as clean.

**encoding-gate** — byte-level hygiene on raw buffers across the text-type
corpus (code, markup, config, docs): E1 invalid UTF-8 (an incremental state
machine: bad leading bytes, bad/truncated continuations, overlong
encodings, surrogate halves, beyond-U+10FFFF), E2 UTF-16 BOM (a byte order
mark that changes the byte width is a convention break, an error),
E3 CRLF, E4 lone CR, E5 unreadable (an unreadable file must never read as
clean), E6 CJK/fullwidth code points (OFF by default — language policy is
project governance; the count is honest past the sample cap), E7 UTF-8 BOM
(warn — tolerated, because every downstream tool reads it as UTF-8 fine,
but the convention break stays visible; harden the severity when a project
bans it), E8 JSON/JSONL syntax (a `.json` payload must parse, a `.jsonl`
stream must parse per non-blank line — malformed structured data is an
error, never a silent pass), E9 XML well-formedness (a bounded iterative
parser: elements, attributes, comments, CDATA, processing instructions,
DOCTYPE with internal subset, entity references, end-tag matching, and a
256-depth cap). The structured checks also cover the `.fixture` probe
convention by content sniff (first byte decides: `{`/`[` → JSON, `<` →
XML, anything else is prose, never misparsed); the extension map is config
data (`structured`). Every severity except the E5 unreadable refusal is
data; strict hardens warns into fatals.

**lint-gate** — AST static analysis on the vendored acorn, rules as data,
empty by default (parse-only; the shipped qa.json activates the classic
set). Implemented rules: no-debugger, no-undef (scope-resolved, globals
from config), no-unused-vars (args/vars ignore patterns; destructuring
bindings count as binding sites, never self-references; catch params and
function-expression names exempt by design), no-redeclare (reported at the
newest site), eqeqeq (null: ignore), semi (acorn onInsertedSemicolon —
exact parser knowledge of every ASI), no-console (allow list),
no-trailing-spaces. Unknown rule ids and unknown severities refuse loudly;
malformed ignore patterns refuse loudly.

**format-gate** — deterministic rules (trailingWhitespace, finalNewline,
tabIndentation policy, maxLineLength, doubleBlankLines) over the text-type
corpus, with a content-addressed verdict cache: key = sha1(content),
generation = sha1(canonical rules) — any rule change resets everything;
only clean verdicts are cached; writes are atomic; pruned to the visited
set on full scans; and scope-cache retention (cacheRetention, default 3)
keeps the newest per-scope cache files so config history cannot
accumulate orphaned state. Lines are rule-visible with the trailing CR
of a CRLF file stripped (line-ending policy stays encoding-gate's E3),
and a single EOF blank line is legal. Fix mode (`--fix` or config
`fixMode: "check-and-fix"`) guards every file through the backup service
BEFORE rewriting, then re-scans; long lines are reported, never rewrapped.

**reference-gate** — R1 dangling relative imports (Node resolution: exact,
.js, .json, /index.js; every specifier shape — require, from, dynamic
import, side-effect import — matched on the CODE view, where comments and
string contents are masked, so a documentation example or a quoted fixture
string is never an import), R2 stale path mentions (path-like tokens in
comments that resolve nowhere, reported at the token's physical line —
warn severity; resolution roots default to $PROJECT and $QA), R3+
configurable pattern families `{name, pattern, flags?, severity?,
message?}`. Suppression: a comment carrying `ref-ok: <family>` (or
`ref-ok: path` for R2, `ref-ok: import` for R1's rare genuinely-in-code
deliberate danglers) suppresses that finding on the same comment, matched
on a name boundary.

**header-lint** — standardized documentation headers: every matched file
must open (after blanks, one shebang, and the allowedPrefixes lines —
default `"use strict";`) with a block comment that mentions its scan-
relative path and carries a purpose line beyond the path, with no
TODO/FIXME/HACK/XXX debris. HL2 line-comment headers, HL3 missing
headers, HL4 path not mentioned, HL5 no description, HL6 forbidden
markers, HL1 unreadable — every severity and the marker list are data.
The JSDoc star is stripped per line; only a real `*/` terminates a block
(a spaced `* /` never terminates). The headerless synthetic fixtures
corpus stays out by config (`fixtures/**`).

**duplication-gate** — comment-masked source, line normalization (trim,
strip semicolons, collapse whitespace runs, single-to-double quotes; case
stays), N-line windows hashed and VERIFIED (a hash collision is grouped
apart, never a finding and never a hidden duplicate). Cross-file duplicates
report at the default threshold (4), same-file internal duplication only at
the elevated one (6). Longer blocks subsume shorter findings inside their
span; a comment carrying dup-ok on the finding's start line suppresses it.
Duplicate blocks are D1. Informational by default (failOn: never); failOn
hardens as data.

## The analysis gates

Six checkers share one belt: the canonical parse (syntax-gate), the scope
analyzer and AST walker (lint-gate), the comment/string-mask lexer with its
aligned code view (reference-gate), the module graph (dependency-graph),
the export extractor (api-surface-checker), and the run-report reader with
its counts and scope fingerprints (suite-timing) — one implementation
each, every consumer.

**platform-portability-checker** — the harness's own Linux+Windows contract
as a gate (PP1–PP4): hardcoded `/tmp` literals, `shell:true` without a
same-line win32 guard, POSIX-only `process.platform` equalities, and
child_process commands that are POSIX-only utilities. Comments are skipped;
the allowlist is config data and every entry carries its reason.

**silent-catch-checker** — SC1 (error): a catch that is empty or
comment-only; SC2 (warn): statements but no log/rethrow/acceptable-swallow
pattern. Found structurally on the AST (both `catch (e)` and bindingless
`catch {}`), so strings containing the word "catch" never fabricate blocks.
What counts as handling is pattern data. Suppression: `catch-ok: SC1` /
`catch-ok: SC2` on the catch line or the line above; the codebase
convention `/* no-silent-catch: reason */` documents intentional swallows.

**global-pollution-checker** — GP1 (warn): an assignment or update to an
identifier no scope declares (implicit global creation), resolved through
the real scope chain — and explicit `window.X`/`globalThis.X`/`global.X`
writes held to the same bar via a writable-globals list. GP2 (info): local
declarations shadowing well-known global API names. Suppression:
`global-ok: GP1` / `global-ok: GP2` on the finding's line or the line above.

**typeerror-checker** — static TypeError bug patterns on the vendored
acorn (no execution): T1 (error) a `var` declared in a loop and captured
by an async callback reads the LAST iteration's value; T4 (error)
`await` outside any async function — top-level await is exempt in `.mjs`
files (legal ES2022), never in `.js`/`.cjs`; T5 (warn) a variable once `?.`-
accessed later dereferenced without a guard — path-sensitive analysis
that recognizes the whole guard idiom family (guard-returns, if/else
branches, short-circuit chains, ternaries, loop conditions, switch
cases, chain-protected access, reassignment resets, coalescing
fallbacks; fresh scope per closure, so a guard never covers a closure
that may run later); T6 (info) a `<Ctor>.prototype.<prop>` VALUE read —
the wrong-receiver TypeError class — with the safe idioms (direct call,
.call/.apply/.bind, assignment, delete, `typeof === "function"` probes,
save-for-later reads) held exempt. The tool parses with its own policy
(locations + a module-mode retry) because rule line attribution needs
both; `type-ok: <id>` on the finding's line or above suppresses.

**style-consistency-checker** — declaration-style uniformity on the
shared lexer's CODE view (comments and string contents masked, quotes
kept — an identifier inside a string or comment can never fire, no
hand-rolled guards): S1 (warn) stray `let`/`const` in a `var` file below
the configured ratio (a deliberate modern file stays clean); S2 (info)
template literals and `+` concatenation mixed in one file; S4 (warn)
snake_case identifiers in declaration position — property accesses and
RHS object keys are exempt, with a naming-exception list as data.
`style-ok: <id>` suppresses at the line. The equality/debugger/
console/trailing-whitespace groups stay retired — the lint gate is
their single authority.

**event-contract-checker** — event drift between the two sides of a bus:
EC1 (error) a contract entry nothing emits or subscribes; EC2 (warn) an
emit nobody subscribes; EC3 (warn) a listener nothing emits; EC4 (error)
an event PAYLOAD file that violates the JSON-Schema payload contract.
Payload scope is data: `payloadGlobs` (default `**/event-*.json` — event
sample documents, not JSONL streams) matched against the payload contract
`payloadContractFile` (default `contracts/event-contract.json` — absent
file leaves the payload checks off, a non-schema contract refuses loudly).
The contract file itself is never a payload. The validator is the
deterministic JSON-Schema subset (type, const, enum, required,
properties, additionalProperties:false, items, minLength/maxLength,
minimum/maximum, format "date-time"); a payload that does not parse is
also EC4. The event API shapes (`.emit(`, `.on(`, …) and the
platform-event exemption list (data, error, end, …) are config data; call
sites are matched on the code view (comments never emit, quoted fixture
code never calls); an optional contract JSON declares the canonical
universe.

**dependency-graph** — the intra-project require graph (relative requires
only): DG1 cycles are errors (canonicalized — rotated to their
lexicographic start, deduplicated, sorted); DG2 layer inversions when the
project declares an ordered layer list (dependencies may only point down
the stack; unlayered files are exempt; the shipped config declares none).

**dead-code-analyzer** — DC1 (error) an export no OTHER file consumes
(usage is word-bounded token search over masked sources; test files count
as consumers by default; entry files are exempt via globs); DC2 (warn) an
orphan file nothing requires and no entry pattern matches; DC3 (info) a
top-level local function called nowhere.

**stale-reference-checker** — adjacent to the reference gate: SR1 (warn) a
file-shaped token in a comment that resolves nowhere, reported at the
token's physical line (the classification ladder — prose
stems like Node.js, placeholders like foo.js, absolute paths,
runtime-state names, and generated-artifact paths are all classified, not
flagged; bare filenames resolve against the scanned set's basename index,
so convention names like plugin.js never warn); SR2 (error) a named import
(`import {x} from` or CommonJS destructuring, matched on the code view so
quoted fixture code never imports) whose target does not export that name
(unparseable targets such as TypeScript are an honest census skip). SR1
suppression markers (`stale-ok: SR1`, `ref-ok: path`) are honored anywhere
in the carrying comment — the reference gate's whole-comment grammar, one
marker for both gates.

**api-surface-checker** — the export surface of every scanned file vs. a
stored baseline (deterministic, sorted): AS1 (error) a removed export is a
breaking change; AS2 (warn) an added export needs re-baselining
(`--update-baseline`, or automatic on first run — the baseline lives in
the state location, never project content).

**log-checker** — runtime log analysis over recorded log files (default:
the harness logs location, newest first, lookback 1 — during a managed
run that is the current run's own log, so earlier plugins' genuine
errors are findings): LC1 (error) structured lines judge by their parsed
level (the harness's own INFO finish lines contain the word "error" in
their counts and never fire); unstructured lines fall back to the
pattern families. LC2 (info) debug-level failure mentions (silent
suppression smell); LC3 (info) the same warning repeated past the
threshold inside the time window; LC4 (error) rapid conflicting state
transitions (enabled→disabled within the window — the state vocabulary
is config data); LC5 (info) multi-line stack traces grouped and
attributed. The line parser carries the timestamp, level, module, and
file:line grammars (the module regex is linear-time by construction); a
trailing torn line is ignored. No log files yet
is a skip, never a green.

**suite-timing** — per-plugin duration budgets as a read model over the
harness's own persisted run reports (default: the newest). The MEASURED
contract, last-wins dedup, median/p90/p95 nearest-rank grammar, and a
strictly-over-budget slow tail (ST1) at the configured severity (warn by
default — durations vary by host; a deliberate not-a-gate
posture, expressed as data). No reports yet is a skip, never a green.
The report reader is the shared belt: every meta carries the plugin
outcome counts and the run's scope fingerprint (a sha1 over the sorted
active-plugin names).

**test-stats** — run-over-run trends over the same persisted reports: a
capped history ring (newest-LAST, runId dedup, atomic writes, idempotent
re-runs) plus a regressions-only compare of the last two same-scope
rows — TS2 (warn) duration strictly over the regression percent (a
faster run is an improvement, never a finding; prev 0 is no verdict),
TS3 (warn) fewer plugins passed. Scope fingerprints keep partial runs
(--only, standalone) out of the compare: a subset run is not a
full-suite verdict. Under two runs is an honest not-yet.

**fuzz-runner** — deterministic seeded fuzzing: a hand-rolled xoroshiro128+
(zero dependencies; same seed → same stream),
order-independent subseed derivation, a strict `--seed` contract, and the
campaign driver (opGen → apply → invariant; violations carry their seed and
iteration). The built-in campaigns fuzz the harness's OWN pure belts — the
glob matcher (determinism, include-empty, subset properties) and
sortKeys/deepMerge (idempotence, identity) — plus sandbox round-trips of
seeded valid programs under node. The seed surface is a service every other
tool may consume.

## The runner and the operator tools

**test-runner** — the ADOPTING PROJECT's test suites, each in a bounded
subprocess: exit 0 is the only green; non-zero fails with captured output
tails; timeouts are classified as timeouts (ETIMEDOUT/SIGTERM/SIGKILL —
never silent hangs); a missing entry is an error; no suites configured is a
skip, reported. If `engine` is omitted, it resolves to `process.execPath`,
meaning the same Node.js or Bun executable currently running the harness. For
Bun, suites use `bun test <entry>` by default so files using `node:test` run
through Bun's test runner; set `bunTest: false` for a plain script entry. An
optional `prefixArgs` array supplies additional arguments before the entry.
Sharded mode (opt-in) balances suite files across chunk boxes by greedy-LPT
over file sizes with a cumulative budget per box (default 900 s) and an
incremental all-pass cache keyed by the tree's content fingerprint.

**patch-rollback** — disabled by default: an operator tool, not a run
gate. Rolls the working tree back to a chosen backup version by applying
diff-match-patch patches (vendored dist) instead of blind overwrites: only
differing files are touched, so unchanged files keep their bytes, mtimes,
and inodes. Its scope is exactly backup's resolved protection scope, so a
rollback can only ever touch what backup protects — the version marker
never becomes a rollback casualty. mode plan-only reports the ops
(rewrite/create/delete/identical); mode apply guards every mutated file
(including create targets that appeared since the plan) through the backup
service FIRST, applies via dmp (binary files bypass dmp and copy from the
object store) with atomic writes, sha-verifies every write, and re-plans
to all-identical. An unknown target refuses — a typo never falls through
to "latest" on a destructive apply.

**flake-detector** — reruns the project suites N times and classifies:
stable (all pass), flaky (some fail; flakeRate = the minority outcome
fraction — FL1), failing (all fail — deterministically failing, never
flaky — FL2). Disabled by default (campaigns are nightly scale).

**mutation-tester** — the operator table as data (six kinds: eq/lt/gt/and/
or/not, with the string-literal fence on the relational flips). Sites come
from the acorn AST as exact OPERATOR-token spans — a mutant changes only
the operator, so every mutant parses and a kill is a semantic verdict, not
a syntax error. Each mutant is staged in a sandbox slot and handed to the
project's kill-suite through an env var (mutantEnv, default QA_MUTANT);
the suite must exit non-zero for a KILL. A surviving mutant is a finding:
tests that cannot tell the mutant from the real code. Disabled by default.

**benchmark-baseline** — wall-clock timing of project-declared commands:
N samples per benchmark (default 3), summarized by median and MAD, judged
against a variance-aware band (median + max(madK x MAD, minPct% of
median); defaults 3 and 12). Baselines are committed data: an unbaselined
benchmark is a warn (BM3), a regression an error (BM1), a sample that
cannot run an unmeasurable error (BM2); failOn decides fatality. Disabled
by default.

**deployment-packager** — disabled by default (packaging on every verify
would churn): the deployable zip, built by the harness's own pure-Node zip
engine (CRC32, DEFLATE level 9 with stored fallback, zip-slip-guarded
extraction, entry-by-entry verification). Entry timestamps are FIXED so an
archive of the same tree is byte-identical every time — a package you can
hash and diff. The default configuration packages the qa/ tree (runtime
store payloads excluded, the locations .gitignore convention markers kept
via the keep list) to `$PROJECT/qa-harness.zip`; every path is data. Run
it through the CLI: `node qa/bin/cli.js package [--output PATH]`.

## The CLI

`qa/bin/cli.js` is the single entry point for the entire harness — every
command goes through the same discovery, configuration layering, and
sequencing a real run uses:

```
node qa/bin/cli.js help [command]     # help (or one command's detail)
node qa/bin/cli.js version
node qa/bin/cli.js init [--check]     # autonomous initialization
node qa/bin/cli.js verify [--fix] [--label NAME] [--only a,b] [--force]
node qa/bin/cli.js plan               # the planned sequence, no run
node qa/bin/cli.js sequence           # execution order + skips (harness.js)
node qa/bin/cli.js list [tools|tests] # every plugin (--json adds config)
node qa/bin/cli.js info <plugin>      # manifest + merged config + CLI usage
node qa/bin/cli.js run <plugin> [flags]   # one plugin (+ its requirements)
node qa/bin/cli.js package [flags]    # the deployable zip
node qa/bin/cli.js diff <A> <B>       # findings diff between two run reports
node qa/bin/cli.js diff <A> <B> --cross  # cross-runtime findings parity
node qa/bin/cli.js report <ref> [--html]  # one report as JSON or static HTML
node qa/bin/cli.js schema             # qa.json grammar as JSON Schema
node qa/bin/cli.js changed            # files changed since the last full run
node qa/bin/cli.js dashboard [--host H] [--port P]
node qa/bin/cli.js daemon [--once]
```

`diff` compares the persisted findings arrays of two run reports (run ids
or .json paths). Identity is (plugin, type, checkId, file, line); new
findings exit 1 (regressions for CI), resolved-only diffs exit 0. A side
whose findings were capped (500 per plugin) is flagged in the output.
Reports under different `harness.specDigest` values are refused (exit 2) —
`--allow-spec-drift` overrides; a missing digest only warns.

`diff --cross` compares two RUNTIME reports over the same tree: only
plugins present in BOTH reports are compared, findings under the mirrored
`qa/` tree are dropped on both sides, and signature parity must be exact
(any A-only/B-only signature exits 1).

`changed` diffs the current tree against the manifest written by the last
full verify (state/file-manifest.json); its added/removed/changed lists
feed `verify --only a,b` loops. Partial (`--only`) runs never move the
baseline.

Every harness command accepts `--project-root PATH` to pin the adopting
project root explicitly. Without it the root resolves through four layers:
the CLI flag, then `harness.projectRoot` in qa.json, then a `.qa-root`
marker file at the root, then the nearest ancestor with a `package.json`
(a deep climb prints a warning — a foreign project's package.json
silently hijacking the scan is a real failure mode the layers exist to
prevent). The deployment-packager ships the root anchors (`package.json`,
`.qa-root`) alongside `qa/` so the deployable zip is deterministic.

`run` pulls the named plugin's requirements along automatically (the
--only closure), applies the plugin's own CLI flags as the third config
layer, and force-enables a disabled plugin — running a plugin by name IS
the intent. Per-plugin flags: `run <plugin> --help`.

Every plugin is ALSO a standalone CLI (the plugin.js standalone tail
through core/cli.js): `node qa/plugins/tools/encoding-gate/plugin.js
--strict` runs exactly that tool with its requirements. One convention set
everywhere — --help and --version exit 0 with usage (every main CLI command
included), unknown flags/commands exit 2, --json machine output, --quiet
exit-code-only — and the cli-conventions-selftest enforces it across the
whole plugin population and the main command table on every verify run.

The archive does not ship or modify the adopting project's `package.json`.
You can add optional npm aliases yourself; for example:

```json
{
  "scripts": {
    "qa": "node qa/bin/cli.js verify",
    "qa:init": "node qa/bin/cli.js init",
    "qa:plan": "node qa/bin/cli.js plan",
    "qa:dashboard": "node qa/bin/cli.js dashboard"
  }
}
```

These aliases are conveniences only; invoking `node qa/bin/cli.js` directly
remains the supported entry point.

## The dashboard

`qa/bin/dashboard-server.js` (the CLI's `dashboard` command) serves the
harness over HTTP + SSE, zero dependencies:

- **sequence** — the execution order exactly as the harness planned it
  (served by the sequence.js view; the plan comes from harness.js's own
  prepare(), never a copy);
- **tools / tests** — auto-listed from the plugins folder through the same
discovery a run uses (a dropped-in plugin appears on the next inventory
  refresh); TTL-cached with a throttled `?fresh=1` rescan;
- **runs** — the persisted JSON run reports with per-plugin detail;
- **log** — the live SSE tail of the newest run log;
- **run verify** — POST /api/run spawns one managed verify at a time
  (409 while one runs; run-start/run-finish arrive as SSE events). Optional
  token auth: `dashboard --token-file PATH` (or `QA_DASHBOARD_TOKEN`) makes
  the POST require a matching `x-qa-token` header (401 otherwise) — GET
  endpoints stay open, they are read-only. Token auth stops being optional
  the moment the bind leaves loopback: a non-loopback `--host` (0.0.0.0, a
  LAN IP, `::`) refuses to start (exit 2) without a token. The request must be
  `content-type: application/json` (415 otherwise), and
  `only` (when present) must be an array of plugin names — a malformed
  body is a loud 400, never silently nulled.

Method-strict routing (405 + Allow), traversal-guarded report reads, a
capped request body, a Host-header allow-list (requests whose `Host` is
not the bound `host:port` or one of the loopback aliases are refused 403 —
a DNS-rebinding guard), and an SSE client cap — universal discipline,
nothing project-specific.

## Standalone processes

A synchronous-hook harness run never yields to an event loop, so two
surfaces live OUTSIDE verify as standalone processes (both spawned by the
CLI's `daemon` / `dashboard` commands):

```
node qa/bin/daemon.js            # the driver loop: budgeted passes (--once
                                 #   for a single tick), heartbeat, confirmed
                                 #   -death snapshots, settle-retry, drift
                                 #   verdicts — decisions all in daemon-lib;
                                 #   pidfile-guarded single instance
node qa/bin/dashboard-server.js  # the dashboard (see The dashboard)
```

Both read qa.json (daemon timing, the location map) through the same
resolution as the harness. The browser assets `dashboard.js` and
`sequence.js` are served, not run.

## Exit codes and reports

`0` all green · `1` findings/failures (or lock held) · `2` usage/config/contract refusal.
Every run writes `locations/state/reports/run-<seq>.json` (harness block,
sequence, per-plugin phases/results/errors, aggregate, exit code) and
`locations/logs/run-<id>.log`; both retention-capped with rotation counters
traced in the state store (absent never means "never"). Gate tools attach
their findings array to their results, and the report carries them through
per plugin (the documented finding shape), capped at 500 entries — a
longer scan marks the entry `findingsTruncated: true`; summaries and
metrics stay unchanged.

One run at a time: a mkdir-atomic run lock (the atomic primitive that works
on every filesystem, including object-storage mounts that reject hard
links). A LIVE pid holder ALWAYS refuses — regardless of age, a long
legitimate run is never hijacked; a DEAD pid holder is stolen as before;
`--force` (verify only) is the explicit operator override that steals a
live holder. Release is token-guarded and runs LAST — after the report and
state writes — so an unexpected throw can neither skip the report nor leak
the lock. A refused run leaves the shared state untouched (no sequence
number consumed).

## Extension guide — add a plugin in three steps

1. Create `qa/plugins/tools/my-tool/` (or `qa/plugins/tests/...`).
2. Write `plugin.js` implementing the contract above and `config.json` with
   shipped defaults.
3. Run `node qa/bin/verify.js` — the harness discovers, validates, wires,
   sequences, and runs it. Nothing else changes.

Example — the smallest useful tool:

```js
"use strict";
var fsx = require("../../../core/services.js");

module.exports = {
  name: "line-counter", kind: "tool", version: "1.0.0",
  description: "Counts the project's lines",
  requires: [], provides: [],
  init: function () { return {}; },
  run: function (ctx) {
    var matcher = fsx.makeMatcher(ctx.config.include, ctx.config.exclude);
    var files = fsx.walkFiles(ctx.paths.projectRoot, {
      include: ctx.config.include, exclude: ctx.config.exclude
    }).filter(matcher);
    return { status: "pass", summary: files.length + " files",
             metrics: { files: files.length } };
  }
};
```

with `config.json`:

```json
{ "enabled": true, "priority": 350,
  "config": { "include": ["**/*.js"], "exclude": [] } }
```

(The exclude list is where the scan layering anchors: this plugin
automatically also skips `node_modules/`, `.git/`, and every runtime
location.)

Give it a test plugin (kind "test", `requires: ["line-counter", "sandbox"]`)
that exercises its lib against fixtures staged in a sandbox slot — see any
`*-selftest` for the pattern.

## Parser-conformance fixtures

`qa/spec/parity-corpus/` contains JavaScript parser fixtures:
`corpus/*.js` files must parse, while `invalid/*.js` files must be rejected.
`expected-verdicts.json` records the expected parse verdict for every file
and may carry additional `noUndef` scope expectations for consumers that
implement that analysis. The `parity-corpus-selftest` test plugin uses the
vendored Acorn parser to verify the positive/negative parse verdicts and
ensure the manifest covers every fixture exactly once; it also validates the
shape of optional `noUndef` entries, but does not execute a separate
cross-language scope analyzer.

Run reports include `harness.specDigest`, a SHA-256 digest of the shared
contract files, so reports produced against different spec revisions can be
identified before comparison. A companion runtime may replay the same corpus
independently, but no second parser implementation or cross-language
conformance run is included in this repository.

## Deliberate design decisions

- Backup store is a directory of content-addressed objects + per-version
  manifests instead of zip archives (same verification, ordering,
  retention, and revert-guard semantics; the zip engine itself ships in
  the deployment-packager, where archives ARE the deliverable).
- Snapshots are manifest-only (diffs via hashes); content restore belongs
  to backup, and patch-based rollback is layered on the backup store.
- No daemon INSIDE verify: hooks are synchronous (determinism over
  convenience), so a run never yields to an event loop. The daemon
  semantics are the standalone qa/bin/daemon.js; the dashboard surface is
  the standalone qa/bin/dashboard-server.js.
- Lint without ESLint: upstream ships no single-file distro (the npm tree
  is hundreds of interdependent files), which is incompatible with this
  harness's copy-to-deploy contract. lint-gate re-implements the classic
  rule set on the vendored acorn AST; scope semantics follow ESLint's
  defaults (catch params never reported unused, for-in without var counts
  a reference, function-expression names exist for recursion). The lint
  globals list carries the ambient vocabulary for both Node and the
  browser (the dashboard client assets are linted as browser code).
- Call-site masking instead of fixture exclusion: selftests embed fixtures
  as string literals, so the shared lexer produces a second, code-only
  view (comments AND string contents masked, byte-offset aligned) and
  every call-site detector — imports, named imports, event calls —
  matches its prefix there, reading string arguments from the
  comment-masked view. Quoted fixture code never imports, emits, or
  requires; no exclusion lists to maintain.
- Directory symlinks are skipped on walks (lstat, never stat): a
  symlinked directory loop would otherwise replicate its content on every
  visit and explode the walk; file symlinks keep the follow behavior.
- Manifest paths are untrusted data: backup restore and patch rollback
  resolve every entry and refuse unless it stays strictly inside the
  destination root (the packager's isSafeEntryName discipline).
- Five tools deviate where project-boundness would otherwise leak in —
  typeerror-checker, header-lint, log-checker, test-stats,
  style-consistency-checker; each deviation is documented in its own
  tool section above.

## EchelonFX and ReShade integration

The ReShade integration follows the same plugin architecture as the rest of
the harness. The 38 managed tools are discovered from `qa/plugins/tools/`;
the 57 test plugins are discovered from `qa/plugins/tests/`, including the
`reshade-gpu-detection-selftest` vendor-selection checks. There is no
separate standalone runtime subtree or EchelonFX suite list wired through the
generic `test-runner` configuration.

Seven ReShade-specific tools own the specialized work:

- `reshade-shader-harness` owns the compiler, shader-group engine, compile
  matrix, fixtures, regression data, native tooling and harness documentation.
- `reshade-asset-pipeline` checks catalogs, textures, generated atlases and
  unused assets.
- `reshade-source-audits` runs EchelonFX source, UI, family and resource
  contract validators.
- `reshade-compiler-analysis` runs compiler-warning, numerical, portability,
  resource-graph, include and control-flow analysis.
- `reshade-gpu-validation` discovers physical GPUs and runs capability-gated
  native/software Vulkan and backend validation.
- `reshade-performance-analysis` checks shader cost, register pressure,
  compile timing and warning trends.
- `reshade-visual-regression` owns the integrated EchelonFX compile,
  regression-golden and stress run, plus captured-image comparison.

These seven tool plugins are disabled in the generic managed verify to keep
that run bounded. The `shader-harness` workflow invokes the asset-pipeline,
shader-harness, source-audits, compiler-analysis and GPU-validation plugins on
the Linux/Windows matrix. The `echelonfx-deep-validation` workflow invokes
visual-regression, compiler-analysis, source-audits and performance-analysis
on its pinned Ubuntu runner. Both workflows build or stage the native tools
they require and retain their reports as workflow artifacts.

The managed verify independently runs the ReShade and EchelonFX
`kind: "test"` plugins. These cover plugin discovery/layout and workflow
integrity, the command adapter and shader-harness self-tests, and EchelonFX
source, UI, family, adaptive-sampling, effect-requirement, resource,
presentation and golden-refresh contracts. They are discovered and sequenced
by the universal QA runtime; they are not generic `test-runner` command
entries.

The generic QA file-policy tools deliberately exclude
`qa/plugins/tools/reshade-shader-harness/**`, `Shaders/**` and `Textures/**`.
Those trees have dedicated format, encoding, compiler, asset and resource
contracts; generic text formatting is not a substitute for those checks.
The local shader runners focus on shader-group compilation, cross-effect
texture collision checks, source-hygiene candidates and capability-gated
software-GPU checks. EchelonFX-specific family and declared-resource audits
are owned by the corresponding managed ReShade tool plugins.
