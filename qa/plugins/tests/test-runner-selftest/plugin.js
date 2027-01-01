"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/test-runner-selftest/plugin.js — suite execution, pinned.

   Exit 0 is the only green; non-zero exit fails with captured tails;
   timeouts are classified as timeouts (never as silent hangs); a missing
   entry is an error; aggregation counts every class.

   v2 additions: greedy-LPT placement determinism, shard-count caps,
   membership keys (order-independent), content-stamped generations, the
   all-pass-only cache contract, and an end-to-end sharded run whose
   all-pass shard is served from cache on the second pass while a
   failing shard always re-runs.
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var tassert = require("../_helpers/tassert.js");
var fsx = require("../../../core/services.js");
var slotctx = require("../_helpers/slotctx.js");

module.exports = {
  name: "test-runner-selftest",
  kind: "test",
  version: "1.1.0",
  description: "Test-runner invariants: exit codes, timeouts, tails, LPT sharding, all-pass cache",
  requires: ["test-runner", "sandbox"],
  provides: [],

  init: function () { return {}; },

  run: function (ctx) {
    var t = tassert.start();
    var lib = ctx.services["test-runner"];
    var slot = slotctx.openSlot(ctx, "test-runner-selftest");

    var proj = path.join(slot, "proj");
    fsx.ensureDir(proj);
    fsx.writeTextAtomic(path.join(proj, "pass.js"), "process.exit(0);\n");
    fsx.writeTextAtomic(path.join(proj, "fail.js"), "process.stderr.write(\"boom\\n\");\nprocess.exit(1);\n");
    /* The hang fixture must hold BOTH engine conventions: under a direct
       script run the pending test + timer keep the loop alive; under a
       test-runner launch (bun test) the never-resolving test keeps the
       runner alive. Either way the suite is still running when the
       bounded timeout fires — which is the behavior being pinned. */
    fsx.writeTextAtomic(path.join(proj, "slow.js"),
      "var t = require('node:test');\n" +
      "t.test('hangs', function () { return new Promise(function () {}); });\n" +
      "setTimeout(function () {}, 10000);\n");

    function suite(entry, timeoutMs) {
      return {
        suite: { name: path.basename(entry), entry: entry, timeoutMs: timeoutMs },
        projectRoot: proj, engine: process.execPath
      };
    }

    var sp = lib.runSuite(suite("pass.js"));
    t.eq(sp.status, "pass", "exit 0 is green");

    var defaultRuntime = lib.runSuite({
      suite: { name: "default-runtime", entry: "pass.js" },
      projectRoot: proj
    });
    t.eq(defaultRuntime.status, "pass",
      "an omitted engine resolves to the current Node.js or Bun executable");

    var absoluteSuite = path.resolve("suite.js");
    var absoluteScript = path.resolve("script.js");
    var bunEngine = path.join("bin", "bun");
    var nodeEngine = path.join("bin", "node");
    t.eq(lib.buildCommandArgs({ args: ["--reporter=dot"] }, absoluteSuite, bunEngine),
      ["test", absoluteSuite, "--reporter=dot"],
      "Bun test files launch through the Bun test runner");
    t.eq(lib.buildCommandArgs({ bunTest: false }, absoluteScript, bunEngine),
      [absoluteScript], "bunTest=false preserves direct script execution");
    t.eq(lib.buildCommandArgs({}, absoluteSuite, nodeEngine),
      [absoluteSuite], "Node.js test files launch directly");

    /* Windows engine resolution. On POSIX the engine is returned untouched
       (execvp already searches PATH; shims are shebang scripts) and the
       comspec branch can never engage — cmdMode false is the invariant the
       shim path's correctness hangs on. cmdQuoteArg wraps exactly the args
       cmd.exe would word-split. */
    var npmRes = lib.resolveEngineSpawn("npm");
    if (process.platform === "win32") {
      t.ok(npmRes.file !== "npm" && path.isAbsolute(npmRes.file),
        "on Windows a bare engine resolves to a cwd/PATH candidate");
      t.eq(npmRes.cmdMode, /\\.(?:cmd|bat)$/i.test(npmRes.file),
        "only Windows command shims use the comspec route");
    } else {
      t.eq(npmRes.file, "npm", "on POSIX the engine resolves to itself (PATH stays execvp's job)");
      t.ok(npmRes.cmdMode === false, "on POSIX cmdMode is never set (no comspec route)");
    }
    t.eq(lib.resolveEngineSpawn(process.execPath).file, process.execPath,
      "an absolute runtime engine passes through unchanged on every platform");
    t.eq(lib.cmdQuoteArg("plain"), "plain", "bare args pass through cmd quoting untouched");
    t.eq(lib.cmdQuoteArg("a b"), '"a b"', "args with whitespace are cmd-quoted");
    t.eq(lib.cmdQuoteArg('a"b'), '"a""b"', "embedded quotes double (cmd's own escape)");

    var sf = lib.runSuite(suite("fail.js"));
    t.eq(sf.status, "fail", "exit 1 is red");
    t.ok(/boom/.test(sf.stderrTail || ""), "stderr tail captured");

    var st = lib.runSuite(suite("slow.js", 500));
    t.eq(st.status, "timeout", "timeout classified as timeout");

    var se = lib.runSuite(suite("nope.js"));
    t.eq(se.status, "error", "missing entry is an error");

    var agg = lib.runSuites({
      suites: [
        { name: "p", entry: "pass.js" },
        { name: "f", entry: "fail.js" },
        { name: "s", entry: "slow.js", timeoutMs: 300 },
        { name: "g", entry: "gone.js" }
      ],
      projectRoot: proj,
      engine: process.execPath
    });
    t.eq(agg.counts, { pass: 1, fail: 1, timeout: 1, error: 1 }, "aggregation counts every class");

    /* ── v2: sharding ─────────────────────────────────────────────────── */

    t.eq(lib.shardCountFor(0, { maxFilesPerShard: 5, maxShards: 4 }), 1,
      "zero files still yields one shard");
    t.eq(lib.shardCountFor(7, { maxFilesPerShard: 5, maxShards: 4 }), 2,
      "ceil(7/5) = 2 shards");
    t.eq(lib.shardCountFor(100, { maxFilesPerShard: 5, maxShards: 4 }), 4,
      "the maxShards cap wins");

    var placed = lib.lptPlace([
      { rel: "a", bytes: 10 },
      { rel: "b", bytes: 30 },
      { rel: "c", bytes: 20 },
      { rel: "d", bytes: 5 }
    ], 2);
    t.eq(placed.map(function (s) { return s.total; }), [35, 30],
      "LPT: b(30)+d(5) vs c(20)+a(10) — heaviest first, lightest shard next");
    t.eq(placed[0].files.map(function (f) { return f.rel; }), ["b", "d"],
      "placement order inside shards is deterministic");
    var tie = lib.lptPlace([
      { rel: "x", bytes: 10 },
      { rel: "y", bytes: 10 }
    ], 2);
    t.eq(tie[0].files.map(function (f) { return f.rel; }), ["x"],
      "ties go to the lowest index (x before y)");

    t.ok(lib.chunkKey(0, ["b", "a"]) === lib.chunkKey(0, ["a", "b"]),
      "membership keys ignore file order");
    t.ok(lib.chunkKey(0, ["a"]) !== lib.chunkKey(1, ["a"]),
      "the shard index participates in the key");
    t.ok(lib.chunkKey(0, ["a"]) !== lib.chunkKey(0, ["a", "b"]),
      "membership changes change the key");

    var shardProj = path.join(slot, "shard");
    fsx.ensureDir(shardProj);
    /* Sizes chosen so LPT isolates the failing file: bad is the heaviest
       (it lands alone in shard 0), ok1 and ok2 pair up in shard 1 — the
       pair is the all-pass shard the cache test replays. */
    fsx.writeTextAtomic(path.join(shardProj, "ok1.test.js"),
      "process.exit(0);\n" + new Array(40).join("// filler\n"));
    fsx.writeTextAtomic(path.join(shardProj, "ok2.test.js"),
      "process.exit(0);\n" + new Array(40).join("// filler\n"));
    fsx.writeTextAtomic(path.join(shardProj, "bad.test.js"),
      "process.exit(3);\n" + new Array(120).join("// heavy filler\n"));
    var cacheFile = path.join(slot, "shard-cache.json");
    var shardRels = ["ok1.test.js", "ok2.test.js", "bad.test.js"];

    var ok1Before = require("fs").readFileSync(path.join(shardProj, "ok1.test.js"), "utf8");
    var gen1 = lib.generationFor(shardProj, shardRels);
    fsx.writeTextAtomic(path.join(shardProj, "ok1.test.js"), ok1Before + "// touched\n");
    t.ok(lib.generationFor(shardProj, shardRels) !== gen1,
      "a content change anywhere resets the generation");
    fsx.writeTextAtomic(path.join(shardProj, "ok1.test.js"), ok1Before);
    t.ok(lib.generationFor(shardProj, shardRels) === gen1,
      "restoring the content restores the generation");

    t.ok(lib.entryIsReusable(null, "k", 0, 1000) === false, "a null entry is not reusable");
    t.ok(lib.entryIsReusable({ key: "k2", status: "pass", at: new Date().toISOString(), suites: [{}] },
      "k", Date.now(), 60000) === false, "a key mismatch is not reusable");
    t.ok(lib.entryIsReusable({ key: "k", status: "fail", at: new Date().toISOString(), suites: [{}] },
      "k", Date.now(), 60000) === false, "a non-pass entry is never reusable");
    t.ok(lib.entryIsReusable({
      key: "k", status: "pass",
      at: new Date(Date.now() - 120000).toISOString(), suites: [{}]
    }, "k", Date.now(), 60000) === false, "a stale entry is not reusable");

    var run1 = lib.runShardedSuites({
      root: shardProj, files: shardRels, engine: process.execPath,
      perFileTimeoutMs: 5000, chunkBudgetMs: 30000,
      maxFilesPerShard: 2, maxShards: 4, cacheFile: cacheFile
    });
    t.eq(run1.counts, { pass: 2, fail: 1, timeout: 0, error: 0 }, "run 1: fresh, all files executed");
    t.eq(run1.fromCache, 0, "run 1 serves nothing from cache");

    var run2 = lib.runShardedSuites({
      root: shardProj, files: shardRels, engine: process.execPath,
      perFileTimeoutMs: 5000, chunkBudgetMs: 30000,
      maxFilesPerShard: 2, maxShards: 4, cacheFile: cacheFile
    });
    t.eq(run2.counts, { pass: 2, fail: 1, timeout: 0, error: 0 }, "run 2: same verdicts, cache-served");
    t.ok(run2.fromCache >= 2, "run 2 replays the all-pass shard from cache");
    t.ok(run2.results.some(function (r) { return r.cached === true; }),
      "cached results are marked cached");
    t.ok(run2.results.filter(function (r) { return r.name === "bad.test.js" && r.cached; }).length === 0,
      "the failing file is never served from cache");

    var boxed = lib.runShardedSuites({
      root: shardProj, files: ["ok1.test.js", "ok2.test.js", "bad.test.js"], engine: process.execPath,
      perFileTimeoutMs: 5000, chunkBudgetMs: 1,
      maxFilesPerShard: 2, maxShards: 4, cacheFile: null
    });
    t.ok(boxed.results.some(function (r) { return r.status === "error" && /box exhausted/.test(r.summary); }),
      "a file starting past the box is a box-exhaustion error, never a silent skip");

    return t.result();
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
