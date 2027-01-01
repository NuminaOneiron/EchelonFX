# qa/vendor/ — vendored third-party libraries

The Node.js harness is self-contained by contract: it does not install npm
packages or resolve dependencies from `node_modules/`. It requires Node.js
22 or later and carries the single-file library distributions it uses in
this directory so the `qa/` tree can be copied as-is.

| File | Upstream | License | Used by |
| --- | --- | --- | --- |
| `acorn.js` | Acorn 8.18.0 | MIT (`acorn.LICENSE`) | syntax-gate, typeerror-checker and shared parser consumers |
| `diff-match-patch.js` | google/diff-match-patch 1.0.5 | Apache-2.0 (`diff-match-patch.LICENSE`) | patch-rollback |

`acorn.js` is the upstream UMD distribution (`dist/acorn.js`);
`diff-match-patch.js` is the upstream `index.js` distribution. The parser belt
also feeds `lint-gate`, `mutation-tester`, `silent-catch-checker`,
`global-pollution-checker`, and `api-surface-checker`.

## Vendoring rules

- Treat these files as upstream artifacts. Do not hand-edit them; update by
  copying a newer upstream distribution and its corresponding license.
- The shipped source-analysis tools exclude `qa/vendor/**`. Third-party bytes
  are instead covered by the integrity tools: backup verifies stored object
  bytes and snapshot records their hashes.
- ESLint is not vendored. Its upstream distribution depends on a large npm
  package tree, which conflicts with the harness's copy-to-deploy model.
  `lint-gate` implements its configured rule set on the vendored Acorn AST;
  see `qa/README.md` for the rules and scope behavior.
- Keep the license files beside the exact distributions they cover.
