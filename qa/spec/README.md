# Shared QA contract — specification v1

This directory defines the language-independent plugin lifecycle and result
behavior used by the Node.js QA harness in this repository. The files are
self-contained so a separately distributed runtime can consume the same
contract, but no second-language implementation is included or validated by
this repository's CI.

| File | Role |
| --- | --- |
| `harness-contract.json` | Required and optional lifecycle phases, ordering and report semantics. |
| `result.schema.json` | JSON Schema 2020-12 description of a plugin result. |
| `result-contract-fixtures.json` | Executable result-contract cases, including boundary values. |

## Result shape

A result is an object with these required properties:

- `status`: `pass`, `fail` or `skip`.
- `summary`: a string limited to 400 UTF-16 code units.

Optional properties are `metrics` (an object containing finite numeric
values), `artifacts` (an array of strings) and `findings` (an array of
finding objects). Every finding carries four shared keys — `type`,
`severity` (`error`, `warn` or `info`), `checkId` and `evidence`, all
strings — so report diffs and consumers of the contract can rely on them;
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

## Contract maintenance

Keep `harness-contract.json`, `result.schema.json`, and
`result-contract-fixtures.json` consistent when changing shared semantics.
Add or update fixtures before changing result behavior. The Node.js
implementation exercises the contract through its core and contract
self-tests.

A separately distributed runtime may copy and consume these files, but its
conformance is outside this repository's CI. Do not interpret a passing
Node.js run as evidence that another runtime has passed the same fixtures.
