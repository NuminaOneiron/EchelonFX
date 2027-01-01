# Shared QA contract — specification v1

This directory defines the language-independent lifecycle and result behavior
that the Node.js and C# harnesses must preserve. The contract files are
copied into each standalone `qa/` distribution so either archive can be
installed independently.

| File | Role |
| --- | --- |
| `harness-contract.json` | Required and optional lifecycle phases, ordering and report semantics. |
| `result.schema.json` | JSON Schema 2020-12 description of a plugin result. |
| `result-contract-fixtures.json` | Executable cross-runtime conformance cases, including boundary values. |

## Result shape

A result is an object with these required properties:

- `status`: `pass`, `fail` or `skip`.
- `summary`: a string limited to 400 UTF-16 code units.

Optional properties are `metrics` (an object containing finite numeric
values), `artifacts` (an array of strings) and `findings` (an array of
finding objects). Every finding carries four shared keys — `type`,
`severity` (`error`, `warn` or `info`), `checkId` and `evidence`, all
strings — so diffs and cross-runtime report comparisons can rely on them;
`file`, `line`, `symbol`, `verdict` and friends stay optional. Unknown
properties are allowed for forward compatibility.

The schema uses the `x-qa-maxUtf16CodeUnits` extension for the summary limit.
JSON Schema's standard `maxLength` counts Unicode code points, which differs
from UTF-16 code units for supplementary characters. Both implementations
must enforce the UTF-16 limit, not substitute a code-point count.

## Lifecycle

`init` and `run` are required phases. `verify`, `finalize`, `commit` and
`cleanup` are optional. `run` must return a valid result. An optional
`verify`, `finalize` or `commit` may return `null`/`undefined`; when it returns
a value, that value must satisfy the result contract. `init` and `cleanup`
do not require result objects.

The managed lifecycle executes tools in dependency order. `finalize` runs
before the commit decision. Commit hooks run only if the aggregate remains
green through all pre-commit work. Cleanup runs in reverse execution order
and is best-effort teardown.

## Cross-runtime maintenance

The Node.js and C# archives carry duplicate copies of these contract files.
Keep `harness-contract.json`, `result.schema.json`, and
`result-contract-fixtures.json` byte-identical when changing shared semantics.
Add or update fixtures before changing result behavior; the same inputs must
have the same expected validity in both runtimes.

The Node.js implementation exercises the shared contract through its
self-test plugins. The C# orchestrator validates the lifecycle contract and
result fixtures before plugin discovery. A contract change is incomplete
until both implementations have been checked.
