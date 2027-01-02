# Changelog — universal-qa-harness

This changelog records changes to the Node.js QA harness in this repository.
The lifecycle and result contract is documented in `qa/spec/` and is
validated here by the Node.js core and contract self-tests.

## 1.12.0 — 2026-11-26

### Windows hardening (audit-driven)
- Atomic writers gain the bounded-retry treatment: `writeTextAtomic`,
  `writeBufferAtomic`, and `copyFileAtomic` now route the tmp→dest rename
  through `renameAtomic` (3 attempts, sub-10 ms spins — the same posture
  `rmrf` already had). On Windows the rename destination cannot be open
  elsewhere (no delete-share): an AV/indexer sweep or a dashboard tail
  holding the previous report open surfaced transient EPERM/EBUSY that
  failed whole phases. A genuinely held file still fails fast.
- `relPathViolation` folds path case on win32 before containment
  comparison — backup restore / patch rollback no longer refuse entries
  because the root was reached through different casing (`C:\Proj` vs
  `c:\proj`). POSIX keeps the exact comparison.
- Backslash glob patterns (`qa\spec\**`) normalize onto the `/` currency
  in both `patternSegments` (descent pruning) and `globToRegExp`
  (compilation) — a Windows-authored `scan.exclude` used to silently
  match nothing. Pinned in `core-selftest` with include/exclude/no-op
  regression checks.
- Engine spawns resolve Windows shims: `resolveEngineSpawn` in
  test-runner (shared by mutation-tester and benchmark-baseline) probes
  `PATH`/cwd for `.exe`/`.cmd`/`.bat` and routes shim engines through
  `comspec /d /s /c` with per-argument quoting and
  `windowsVerbatimArguments` — never `shell:true` (PP2 stays green),
  arguments cannot word-split. POSIX behavior is byte-identical
  (passthrough, pinned in `test-runner-selftest`).
- `format-gate --fix` preserves the file's line-ending convention
  (`detectEol`, mirroring the C# harness exactly): a fix on a
  `core.autocrlf=true` Windows checkout no longer rewrites every line
  ending CRLF→LF in files it only de-whitespaced. Pinned by five
  `format-gate-selftest` checks (CRLF, LF, lone-CR, both mixed
  dominances).
- `core-selftest` symlink block degrades instead of crashing: capability
  probes per creation, `"junction"` for the directory link (the default
  `"file"` type builds an undefined-behavior reparse point on Windows),
  and a named degraded assertion when creation is refused — an
  unprivileged Windows box keeps a green run.
- Report references resolve via `path.join` (`diff`, `report` commands):
  no more mixed-separator spellings of `…/state/reports/run-N.json` on
  Windows.
- Long-running surfaces (`cli dashboard/daemon` dispatch, dashboard run
  spawner, daemon pass spawner and pre-check) set `windowsHide: true` so
  headless/service contexts do not pop consoles.
- Documented limitation: SIGTERM-based teardown never fires on Windows
  (`taskkill` does not deliver signals); the daemon journals `shutdown`
  and releases its lock only on Ctrl+C there. Recovery paths (dead-holder
  steal, marker overwrite) make this hygiene, not correctness.

Harness version 1.11.0 → 1.12.0.

## 1.11.0 — 2026-11-25

### Cross-platform (Linux + Windows)
- CI template matrix is now `ubuntu-latest` × `windows-latest` × Node 20/22
  (`.github/workflows/qa.yml`) — the full managed verify runs on both OSes.
- Repo `.gitattributes`: `* text=auto eol=lf` plus `qa/spec/** -text` — a
  Windows checkout with `core.autocrlf=true` can no longer rewrite the spec
  tree's line endings and break the cross-runtime spec digest.
- `isSafeRelPath` is exported from `qa/core/services.js` and pinned by the
  `version-control-selftest` with 10 platform-independent path-shape checks
  (traversal, absolute, backslash, drive, UNC, home-relative, empty
  segments) — the manifest discipline is the same verdict on every runtime.
- README gains a "Cross-platform support" section documenting the doctrine
  (no shellouts, forward-slash path discipline, CRLF-safe gates, CI matrix)
  and the Windows invocation.

Harness version 1.10.0 → 1.11.0.

## 1.10.0 — 2026-11-24

### New commands
- `qa diff --cross <A> <B>`: cross-runtime findings parity. Only plugins
  present in BOTH reports are compared (a runtime's own test family is
  absence, not evidence); findings under the mirrored `qa/` tree are
  dropped on both sides; signature sets must match exactly — any A-only or
  B-only signature exits 1. Turns the manual parity audit ritual into an
  enforced gate.
- `qa report <ref> [--html]`: print one run report as JSON, or a
  self-contained static HTML page (inline styles, entity-escaped, no
  scripts) for CI artifacts and archives.
- `qa schema`: the master-config grammar as JSON Schema, generated from the
  SAME key tables config.js validates against — a key the validator refuses
  cannot appear in the schema and vice versa (pinned by report-selftest).
- `qa changed`: project files changed since the last FULL managed run
  (state/file-manifest.json baseline, refreshed after every full verify;
  `--only` partial runs never move the baseline). The added/removed/changed
  lists feed `verify --only a,b` loops.

### Diff discipline
- `qa diff` now refuses (exit 2) when the two reports were produced under
  different `harness.specDigest` values — finding identity is not
  guaranteed across spec versions. `--allow-spec-drift` overrides; a
  missing digest (pre-digest report) warns instead of refusing.
- `diff --cross` drops run-report artifact anchors (bare `run-N.json`
  findings from suite-timing/test-stats) on both sides: they describe one
  runtime's run history — host-dependent durations and pass counts — and
  can never be parity evidence. Real project files under a run-like name
  (`src/run-1.json`) are unaffected; pinned by report-selftest.

### Report surface
- Reports carry `harness.partial` (true when the run was narrowed by
  `--only`), and every run-report write rebuilds `state/reports/index.json`
  (newest-first, capped by the same retention as the reports themselves).

### Self-tests
- New `report-selftest` (the suite is now 39 test-kind plugins): diff
  partition + spec guard, cross-runtime parity semantics, HTML escaping,
  schema/validator key agreement, retention + index consistency.

## 1.9.0 — 2026-11-24

### Root anchoring (P0)
- New `--project-root PATH` flag on every harness command (layer 1).
- New `harness.projectRoot` key in `qa.json` (layer 2).
- The climb now honors a `.qa-root` marker file before `package.json`
  (layer 3) and warns on a deep adoption (`onNotice`, one operator-facing
  line, respects `--quiet`/`--json`) — a foreign project's `package.json`
  silently hijacking the scan is a real failure mode.
- The deployable zip ships a root `package.json` and a `.qa-root` marker so
  a standalone tree self-anchors.

### Findings contract (P0/P1)
- `result.schema.json` now defines the shared finding shape: every finding
  carries `type`, `severity` (`error`|`warn`|`info`), `checkId`, `evidence`
  (all strings); `file`, `line`, `symbol`, `verdict` and friends stay
  optional. Enforced by `contract.validateResult` on every plugin result.
- `result-contract-fixtures.json` grows 16 → 26 executable conformance
  cases (finding shape, file-level `line: 0`, unknown severity, non-string
  keys). The C# runtime executes the same corpus at startup.
- Run reports persist per-plugin findings (capped 500, `findingsTruncated`
  flag), so `qa diff` and cross-runtime comparisons work on real evidence.

### New: `qa diff <A> <B>` (P1)
- Findings diff between two run reports (run ids or report paths).
  Identity is `(plugin, type, checkId, file, line)`; added findings exit 1,
  resolved-only diffs exit 0; truncated sides are flagged, never silently
  compared.

### Dashboard & daemon (P1)
- Dashboard token auth: `--token-file PATH` / `QA_DASHBOARD_TOKEN` guards
  the mutating `POST /api/run` with an `x-qa-token` header check (401).
- New bind policy: a non-loopback `--host` (0.0.0.0, a LAN IP, `::`)
  refuses to start (exit 2) without token auth — `bindRefusal`/
  `isLoopbackBind` in `dashboard-lib.js`, unit-tested in the selftest.
- The daemon's singleton lock now uses the hardened `acquireLock`
  (PID-liveness verdict, token-guarded release, force override) instead of
  a bespoke pidfile scheme.

### Cross-runtime parity (P1/P2)
- `qa/spec/parity-corpus/` + `parity-corpus-selftest`: the ESM/destructuring/
  template/optional-chain/class-field/generator corpus (plus a must-reject
  invalid set) runs in both runtimes; verdicts must match `expected-verdicts.json`.
- Reports carry a `specDigest` (sha256 over the two contract files) so spec
  drift between runtimes is detectable byte-for-byte.

### Fixes carried from the 1.8.x line
- Dashboard `body.only` crash on malformed input; PID-liveness run lock
  with `--force` operator override and token-guarded release; nested
  unknown config keys refuse; innermost stack frame in error reports;
  backup traversal guard; symlink-safe walking; JS number normalization
  (`1e-7` and friends); `create: false` location honoring; phase `ms`
  timing fields.

## 1.8.0 — 2026-11-23

- Hardened run lock (liveness verdict + steal + force), dashboard and
  daemon wiring on the shared services layer, report findings persistence,
  contract/config refusal discipline (unknown keys anywhere), and the
  self-test suite expansion that took the green run to 64 pass / 5 skip.
