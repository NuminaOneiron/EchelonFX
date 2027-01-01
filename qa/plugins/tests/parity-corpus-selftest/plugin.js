"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/parity-corpus-selftest/plugin.js — the corpus is truth.

   The shared parity corpus (qa/spec/parity-corpus, byte-identical across
   both harness runtimes) carries the cross-runtime contract: what must
   parse, what must be rejected, and which references stay free after
   import binding. This selftest pins the corpus to ITS truth source —
   the vendored acorn parser — so the expected-verdicts.json file can
   never drift from what acorn actually does:
     - every corpus/ file parses under acorn (module goal);
     - every invalid/ file throws under acorn;
     - expected-verdicts.json covers exactly the on-disk files, once;
     - every entry is well-formed (parses boolean, optional noUndef
       string array).
   The C# parity-gate consumes the same files against ITS parser — one
   corpus, two enforcements, no third copy of the truth.
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var fs = require("fs");
var tassert = require("../_helpers/tassert.js");
var acorn = require("../../../vendor/acorn.js");

function corpusDir(ctx) {
  return path.join(ctx.paths.qaRoot, "spec", "parity-corpus");
}

function listJs(dir) {
  var out = [];
  fs.readdirSync(dir).sort().forEach(function (name) {
    if (/\.js$/.test(name)) out.push(name);
  });
  return out;
}

module.exports = {
  name: "parity-corpus-selftest",
  kind: "test",
  version: "1.0.0",
  description: "Parity corpus pinned to acorn truth; expected-verdicts.json is complete and well-formed",
  requires: [],
  provides: [],

  init: function () { return {}; },

  run: function (ctx) {
    var t = tassert.start();
    var base = corpusDir(ctx);
    var specPath = path.join(base, "expected-verdicts.json");
    var spec = JSON.parse(fs.readFileSync(specPath, "utf8"));

    /* ── The spec file is an object with well-formed entries ── */
    t.ok(spec && typeof spec === "object" && !Array.isArray(spec),
      "expected-verdicts.json is a JSON object");
    Object.keys(spec).forEach(function (key) {
      var e = spec[key];
      t.ok(e && typeof e === "object" && typeof e.parses === "boolean",
        "entry " + key + " has a boolean parses");
      if (e.noUndef !== undefined) {
        t.ok(Array.isArray(e.noUndef) && e.noUndef.every(function (s) {
          return typeof s === "string";
        }), "entry " + key + " noUndef is a string array");
      }
    });

    /* ── Spec coverage is exact: every file, once, no strays ── */
    var onDisk = {};
    ["corpus", "invalid"].forEach(function (sub) {
      listJs(path.join(base, sub)).forEach(function (name) {
        onDisk[sub + "/" + name] = sub === "invalid" ? false : true;
      });
    });
    var specKeys = Object.keys(spec).sort();
    t.eq(specKeys.join(","), Object.keys(onDisk).sort().join(","),
      "spec covers exactly the on-disk corpus files");
    Object.keys(onDisk).forEach(function (key) {
      t.ok(Object.prototype.hasOwnProperty.call(spec, key),
        "spec has an entry for " + key);
    });

    /* ── Verdicts match acorn — the corpus is pinned to truth ── */
    Object.keys(onDisk).forEach(function (key) {
      var src = fs.readFileSync(path.join(base, key), "utf8");
      var ok = true;
      try {
        acorn.parse(src, { ecmaVersion: 2022, sourceType: "module" });
      } catch (e) {
        ok = false;
      }
      t.eq(ok, spec[key].parses, "acorn verdict for " + key);
    });

    return t.result();
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
