"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/core-selftest/plugin.js — the harness testing itself.

   Pins the core invariants the whole plugin architecture stands on:
   the contract (bad shapes can never run — findings included), the
   sequencer (deterministic order, input-order independence, skip chaining,
   cycle refusal), the config layering (master tailoring beats plugin
   defaults, macros expand, unknown keys are rejected, unknown plugin
   sections refuse), the run lock policy (a live holder always refuses,
   force is the explicit override, a dead holder is stolen), the error
   normalizer (the crash site survives — V8 stacks run innermost-first),
   the central summary clamp, manifest-path containment, symlink-safe
   walks, and the findings passthrough/cap through a real mini run. Uses
   the REAL core modules — never a re-implementation.
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var fs = require("fs");
var tassert = require("../_helpers/tassert.js");
var contract = require("../../../core/contract.js");
var seqLib = require("../../../core/sequence.js");
var configLib = require("../../../core/config.js");
var fsx = require("../../../core/services.js");
var harnessLib = require("../../../core/harness.js");

function goodPlugin() {
  return {
    name: "good-tool", kind: "tool", version: "1.0.0", description: "fine",
    init: function () {}, run: function () {}
  };
}

module.exports = {
  name: "core-selftest",
  kind: "test",
  version: "1.0.0",
  description: "Core invariants: contract enforcement, deterministic sequencing, config layering",
  requires: [],
  provides: [],

  init: function () { return {}; },

  run: function (ctx) {
    var t = tassert.start();

    /* ── Contract ── */
    t.ok(contract.validatePlugin(goodPlugin(), "good-tool").ok, "valid plugin passes the contract");
    var bad;
    bad = goodPlugin(); bad.name = "Bad_Name";
    t.ok(!contract.validatePlugin(bad, "Bad_Name").ok, "invalid name rejected");
    bad = goodPlugin(); bad.kind = "widget";
    t.ok(!contract.validatePlugin(bad, "good-tool").ok, "unknown kind rejected");
    bad = goodPlugin(); bad.version = "1.0";
    t.ok(!contract.validatePlugin(bad, "good-tool").ok, "non-semver version rejected");
    bad = goodPlugin(); bad.name = "other-name";
    t.ok(!contract.validatePlugin(bad, "good-tool").ok, "name must equal directory name");
    bad = goodPlugin(); delete bad.init;
    t.ok(!contract.validatePlugin(bad, "good-tool").ok, "missing init rejected");
    bad = goodPlugin(); bad.verify = "nope";
    t.ok(!contract.validatePlugin(bad, "good-tool").ok, "non-function optional hook rejected");
    bad = goodPlugin(); bad.requires = ["good-tool"];
    t.ok(!contract.validatePlugin(bad, "good-tool").ok, "self-require rejected");

    t.ok(contract.validateResult({ status: "pass", summary: "s" }).ok, "valid result accepted");
    t.ok(!contract.validateResult({ status: "maybe", summary: "s" }).ok, "unknown status rejected");
    t.ok(!contract.validateResult({ status: "pass" }).ok, "missing summary rejected");
    t.ok(!contract.validateResult({
      status: "pass", summary: "s", metrics: { x: "NaN" }
    }).ok, "non-numeric metric rejected");
    t.ok(contract.validateResult({
      status: "pass", summary: "s",
      findings: [{ type: "t", checkId: "C1", severity: "warn", file: "f.js", evidence: "e", verdict: "v" }]
    }).ok, "a result with well-formed findings passes the contract");
    t.ok(!contract.validateResult({ status: "pass", summary: "s", findings: "nope" }).ok,
      "non-array findings are a contract error");
    t.ok(!contract.validateResult({ status: "pass", summary: "s", findings: [42] }).ok,
      "non-object finding entries are a contract error");
    t.ok(!contract.validateResult({ status: "pass", summary: "s", findings: [null] }).ok,
      "null finding entries are a contract error");

    /* The same fixture corpus is checked by the C# runtime at startup. */
    var fixtureFile = path.join(ctx.paths.qaRoot, "spec", "result-contract-fixtures.json");
    var fixtureDoc = JSON.parse(fs.readFileSync(fixtureFile, "utf8"));
    var fixtureCheck = contract.validateResultFixtures(fixtureDoc);
    t.ok(fixtureCheck.ok, "shared result-contract fixtures pass: " + fixtureCheck.errors.join("; "));
    t.eq(fixtureDoc.cases.length, 26, "shared result-contract corpus has the expected cases");
    var harnessContract = JSON.parse(fs.readFileSync(
      path.join(ctx.paths.qaRoot, "spec", "harness-contract.json"), "utf8"));
    var harnessContractCheck = contract.validateHarnessContract(harnessContract);
    t.ok(harnessContractCheck.ok,
      "shared lifecycle contract passes: " + harnessContractCheck.errors.join("; "));

    /* ── Sequencing ── */
    function mk(name, kind, priority, requires) {
      return { name: name, kind: kind, priority: priority, requires: requires };
    }
    var set = [
      mk("a", "tool", 100, []),
      mk("b", "tool", 100, ["a"]),
      mk("c", "test", 500, ["b"]),
      mk("d", "tool", 50, [])
    ];
    var p1 = seqLib.planOrder(set, ["tool", "test"]);
    var p2 = seqLib.planOrder(set.slice().reverse(), ["tool", "test"]);
    t.ok(p1.ok && p2.ok, "plan succeeds");
    var names1 = p1.order.map(function (p) { return p.name; });
    var names2 = p2.order.map(function (p) { return p.name; });
    t.eq(names1, names2, "plan is input-order independent");
    t.eq(names1, ["d", "a", "b", "c"], "kind rank, then priority, then requires");
    var cyc = seqLib.planOrder([mk("x", "tool", 1, ["y"]), mk("y", "tool", 1, ["x"])], ["tool", "test"]);
    t.ok(!cyc.ok && /cycle/.test(cyc.error), "cycle refused with a path");
    var sk = seqLib.resolveSkips([
      { name: "a", enabled: false, requires: [] },
      { name: "b", enabled: true, requires: ["a"] },
      { name: "c", enabled: true, requires: [] }
    ]);
    t.ok(sk.ok, "skip resolution succeeds");
    t.ok(sk.status.a.skipped && sk.status.b.skipped && !sk.status.c.skipped, "skips chain through requires");
    t.ok(sk.status.b.reason.indexOf("a") !== -1, "skip reason names the requirement");
    t.ok(!seqLib.resolveSkips([{ name: "z", enabled: true, requires: ["ghost"] }]).ok,
      "unknown requirement is a hard error");

    /* ── Config layering ── */
    var merged = configLib.deepMerge({ a: { b: 1, c: 2 }, arr: [1, 2] }, { a: { c: 3 }, arr: [9] });
    t.eq(merged, { a: { b: 1, c: 3 }, arr: [9] }, "deepMerge merges objects, replaces arrays");
    t.eq(
      configLib.expandMacros({ p: "$QA/x", q: ["$PROJECT/y"], n: 5 }, { $QA: "/q", $PROJECT: "/p" }),
      { p: "/q/x", q: ["/p/y"], n: 5 },
      "path macros expand in every string"
    );
    t.eq(JSON.stringify(configLib.sortKeys({ b: 1, a: { d: 2, c: 3 } })),
      '{"a":{"c":3,"d":2},"b":1}', "sortKeys is canonical");
    var self = configLib.loadPluginConfig(
      path.join(ctx.paths.pluginDir),
      "test",
      { priority: 999, config: { injected: true } },
      { $QA: ctx.paths.qaRoot, $PROJECT: ctx.paths.projectRoot }
    );
    t.ok(self.ok, "self config loads");
    t.eq(self.layer.priority, 999, "master layer wins priority");
    t.ok(self.layer.config.injected === true, "master config merges over plugin defaults");
    t.ok(!configLib.validateMaster({ oops: true }).ok, "unknown top-level master key rejected");

    /* ── Scan layering ── */
    var scan = { include: ["src/**", "qa/**"], exclude: ["**/node_modules/**", ".git/**", "qa/locations/**"] };
    var scanCfg = configLib.applyScan(
      { include: ["**/*.js"], exclude: ["dist/**"], nested: { exclude: [] }, rules: { a: 1 } },
      scan
    );
    t.eq(scanCfg.include, ["**/*.js"], "scan keeps a tool's typed include");
    t.eq(scanCfg.exclude, ["**/node_modules/**", ".git/**", "qa/locations/**", "dist/**"],
      "scan excludes union into every exclude list (scan first, deduped)");
    t.eq(scanCfg.nested.include, ["src/**", "qa/**"],
      "an exclude-only object inherits the scan universe as its include");
    t.eq(scanCfg.nested.exclude, scan.exclude, "nested exclude lists receive the scan excludes too");
    t.eq(scanCfg.rules, { a: 1 }, "objects without file-selection keys are untouched");
    t.ok(!configLib.validateMaster({ scan: { include: "x" } }).ok, "scan.include must be an array");
    t.ok(!configLib.validateMaster({ scan: { oops: true } }).ok, "unknown scan key rejected");

    /* ── Locations ── */
    t.ok(!configLib.validateMaster({ locations: { sandboxx: { path: "$QA/x" } } }).ok,
      "unknown location key rejected (a typo can never silently disable a store)");
    var qaDefaultRoot = path.resolve("/q");
    var projectRoot = path.resolve("/p");
    var defLocs = configLib.resolveLocationsMap({}, { $QA: "/q" }, "/q");
    t.eq(defLocs, {
      backups: path.resolve(qaDefaultRoot, "locations", "backups"),
      sandbox: path.resolve(qaDefaultRoot, "locations", "sandbox"),
      snapshots: path.resolve(qaDefaultRoot, "locations", "snapshots"),
      vc: path.resolve(qaDefaultRoot, "locations", "vc"),
      state: path.resolve(qaDefaultRoot, "locations", "state"),
      logs: path.resolve(qaDefaultRoot, "locations", "logs")
    }, "missing locations fall back to platform-resolved $QA/locations defaults");
    var locs = configLib.resolveLocationsMap(
      { sandbox: { path: "$PROJECT/.qa-sandbox", create: true } }, { $QA: "/q", $PROJECT: "/p" }, "/q"
    );
    t.eq(locs.sandbox, path.resolve(projectRoot, ".qa-sandbox"),
      "a custom location path overrides the default on every platform");
    t.eq(locs.backups, path.resolve(qaDefaultRoot, "locations", "backups"),
      "unspecified locations keep their platform-resolved defaults");

    /* ── Retention values are validated in the master config ── */
    t.ok(!configLib.validateMaster({ report: { retention: "garbage" } }).ok,
      "report.retention garbage refuses (pruning would silently vanish)");
    t.ok(!configLib.validateMaster({ logs: { retention: 0 } }).ok,
      "logs.retention 0 refuses (rotation would grow without bound)");
    t.ok(configLib.validateMaster({ report: { retention: 20 }, logs: { retention: 50 } }).ok,
      "positive-integer retentions pass");

    /* ── Unknown plugin sections refuse ── */
    t.eq(configLib.validatePluginSections(
      { tools: { "ghost-tool": { enabled: true } } },
      { tools: { "real-tool": true }, tests: {} }
    ).length, 1, "an unknown tools.<name> section is refused (a typo can never silently tailor nothing)");
    t.ok(configLib.validatePluginSections(
      { tools: { "ghost-tool": {} } }, { tools: { "real-tool": true }, tests: {} }
    )[0].indexOf("ghost-tool") !== -1, "the refusal names the unknown plugin");
    t.eq(configLib.validatePluginSections(
      { tools: { "real-tool": {} }, tests: { "real-test": {} } },
      { tools: { "real-tool": true }, tests: { "real-test": true } }
    ).length, 0, "discovered plugins' sections pass");

    /* ── Error normalization: the crash site survives ── */
    /* V8 stacks run innermost-first: the HEAD of the stack is where the
       throw happened. A tail slice kept the outermost harness plumbing and
       lost the crash location — the head slice keeps it. */
    var stackErr = new Error("boom");
    stackErr.stack = [
      "Error: boom",
      "    at innermost (crash-site.js:12:9)",
      "    at middle (middle.js:34:5)",
      "    at outermost (outer.js:56:3)"
    ].join("\n");
    var norm = fsx.normalizeError(stackErr);
    t.ok(norm.stackTail.indexOf("crash-site.js:12:9") !== -1,
      "stackTail keeps the innermost (crash-site) frame");
    var deepErr = new Error("deep");
    var deepFrames = ["Error: deep"];
    for (var fi = 1; fi <= 6; fi++) deepFrames.push("    at f" + fi + " (f" + fi + ".js:1:1)");
    deepErr.stack = deepFrames.join("\n");
    var normDeep = fsx.normalizeError(deepErr);
    t.eq(normDeep.stackTail.split("\n").length, 5, "stackTail is the message plus four frames");
    t.ok(normDeep.stackTail.indexOf("f6.js") === -1,
      "the outermost plumbing frames are dropped, never the crash site");
    t.ok(normDeep.stackTail.indexOf("f1.js") !== -1, "the innermost frames ride along");

    /* ── Central summary clamp ── */
    t.eq(fsx.clampSummary("short"), "short", "clampSummary keeps short summaries");
    var s400 = new Array(401).join("x");
    t.eq(fsx.clampSummary(s400), s400, "exactly 400 code units is untouched");
    var s500 = new Array(501).join("y");
    var clamped = fsx.clampSummary(s500);
    t.eq(clamped.length, 398,
      "an over-long summary clamps under the 400-unit contract (the shared 397 + ellipsis pattern)");
    t.ok(clamped.charAt(397) === "\u2026", "the clamp appends the ellipsis suffix");
    t.eq(clamped.slice(0, 397), s500.slice(0, 397), "the clamp keeps the head of the summary");

    /* ── Run lock policy: live refuses, force steals, dead is stolen ── */
    var lockDir = path.join(ctx.paths.pluginState, "lock-pin");
    fsx.rmrf(lockDir);
    fsx.ensureDir(lockDir);
    fsx.writeJsonAtomic(path.join(lockDir, "payload.json"), {
      pid: process.pid, token: "held", runId: "held-run",
      startedAtMs: Date.now() - 3600000 /* an hour old: age must not matter */
    });
    var refused = fsx.acquireLock(lockDir, { pid: process.pid, token: "t1" }, 0);
    t.ok(!refused.ok && refused.stolen === false,
      "a LIVE holder refuses regardless of age (a long legitimate run is never hijacked)");
    var forced = fsx.acquireLock(lockDir,
      { pid: process.pid, token: "t2", startedAtMs: Date.now(), runId: "forced-run" }, 0, { force: true });
    t.ok(forced.ok && forced.stolen === true, "force is the explicit live-holder override (stolen reported)");
    fsx.releaseLock(lockDir, "t2");
    fsx.ensureDir(lockDir);
    fsx.writeJsonAtomic(path.join(lockDir, "payload.json"), {
      pid: 999999999, token: "dead", runId: "dead-run", startedAtMs: Date.now()
    });
    var steal = fsx.acquireLock(lockDir, { pid: process.pid, token: "t3" }, 0);
    t.ok(steal.ok === true && steal.stolen === true,
      "a DEAD holder is stolen as before (ok=" + steal.ok + ", stolen=" + steal.stolen +
      (steal.holder ? ", holder=" + JSON.stringify(steal.holder) : "") + ")");
    fsx.releaseLock(lockDir, "t3");
    fsx.rmrf(lockDir);

    /* ── walkFiles: directory symlinks are skipped, file symlinks listed ──
       Symlink creation needs privilege on Windows (EPERM without admin or
       Developer Mode) and a directory link needs type "junction" there —
       the default "file" type builds a mismatched reparse point with
       undefined traversal behavior. Each creation is probed separately and
       refusal DEGRADES the pinned assertion (with the reason in its text)
       instead of throwing: the walk property still holds on POSIX and on
       privileged Windows, and an unprivileged Windows box keeps a green
       run that names the capability it could not exercise. The "junction"
       type argument is Windows-only; POSIX ignores it. */
    var walkDir = path.join(ctx.paths.pluginState, "walk-pin");
    fsx.rmrf(walkDir);
    fsx.ensureDir(walkDir);
    fsx.writeTextAtomic(path.join(walkDir, "a.txt"), "a\n");
    var fileLinkOk = false;
    var dirLinkOk = false;
    try {
      fs.symlinkSync(path.join(walkDir, "a.txt"), path.join(walkDir, "a-link.txt"));
      fileLinkOk = true;
    } catch (eS) {
      /* no-silent-catch: capability probe — refusal is asserted below */
    }
    /* A directory symlink pointing at the walk root itself: following it
       would replicate the tree forever — the walk must terminate. */
    try {
      fs.symlinkSync(walkDir, path.join(walkDir, "loop"), "junction");
      dirLinkOk = true;
    } catch (eS2) {
      /* no-silent-catch: capability probe — refusal is asserted below */
    }
    if (fileLinkOk && dirLinkOk) {
      t.eq(fsx.walkFiles(walkDir, { include: ["**"], exclude: [] }),
        ["a-link.txt", "a.txt"],
        "a directory symlink is skipped entirely (no loop); file symlinks are listed");
    } else {
      t.eq(fsx.walkFiles(walkDir, { include: ["**"], exclude: [] }),
        ["a.txt"],
        "symlink creation unavailable here (file=" + fileLinkOk + ", dir=" + dirLinkOk +
        ") — walk lists plain files only; skip/loop semantics unexercised on this host");
    }
    fsx.rmrf(walkDir);

    /* ── Windows-authored glob patterns normalize onto the "/" currency ──
       A Windows operator edits scan.exclude with backslash separators
       ("qa\\spec\\**"). Subjects are always "/"-separated, so the pattern
       must be normalized before compilation — otherwise the glob compiles
       with literal \\ and silently matches NOTHING (an exclude that
       excludes nothing). */
    var mBack = fsx.makeMatcher([], ["qa\\spec\\**"]);
    t.ok(!mBack("qa/spec/contract.json"),
      "a backslash exclude pattern excludes a /-separated rel (no silent no-op)");
    t.ok(mBack("qa/core/config.js"),
      "a backslash exclude pattern leaves unrelated rels alone");
    var mInc = fsx.makeMatcher(["qa\\core\\*.js"], []);
    t.ok(mInc("qa/core/config.js"),
      "a backslash include pattern matches a /-separated rel");
    t.ok(!mInc("qa/spec/contract.json"),
      "a backslash include pattern rejects unrelated rels");
    var mFwd = fsx.makeMatcher([], ["qa/spec/**"]);
    t.ok(!mFwd("qa/spec/contract.json") && mFwd("qa/core/config.js"),
      "forward-slash patterns behave exactly as before (no regression)");

    /* ── Manifest-path containment (restore/rollback boundary) ── */
    t.ok(fsx.relPathViolation("/dest", "../outside/x.js") !== null, "a .. entry is refused");
    t.ok(fsx.relPathViolation("/dest", "/abs/x.js") !== null, "an absolute entry is refused");
    t.ok(fsx.relPathViolation("/dest", "a\\b.js") !== null, "a backslash entry is refused");
    t.ok(fsx.relPathViolation("/dest", "C:/x.js") !== null, "a drive-letter entry is refused");
    t.ok(fsx.relPathViolation("/dest", "~/x.js") !== null, "a home-relative entry is refused");
    t.ok(fsx.relPathViolation("/dest", "sub/x.js") === null, "a safe relative entry passes");

    /* ── Findings passthrough + cap + clamp + lock ordering: a real mini run ── */
    /* A minimal but REAL harness deployment (its own qa.json, one fixture
       plugin, its own locations) — the managed lifecycle runs in-process,
       so the report can be pinned end to end. */
    var miniRoot = path.join(ctx.paths.pluginState, "mini-harness");
    fsx.rmrf(miniRoot);
    fsx.ensureDir(path.join(miniRoot, "plugins", "tools", "mini-tool"));
    var miniQa = {
      harness: { name: "mini", version: "1.0.0" },
      plugins: { discovery: ["plugins/tools"] },
      scan: { include: ["**"], exclude: ["**/node_modules/**"] },
      locations: { sandbox: { path: "$QA/no-sandbox", create: false } }
    };
    fsx.writeJsonAtomic(path.join(miniRoot, "qa.json"), miniQa);
    fsx.writeTextAtomic(path.join(miniRoot, "plugins", "tools", "mini-tool", "plugin.js"), [
      "\"use strict\";",
      "module.exports = {",
      "  name: \"mini-tool\", kind: \"tool\", version: \"1.0.0\",",
      "  description: \"findings passthrough fixture\",",
      "  init: function () { return {}; },",
      "  run: function () {",
      "    var findings = [];",
      "    for (var i = 0; i < 505; i++) {",
      "      findings.push({ type: \"mini\", checkId: \"M1\", severity: \"info\",",
      "        file: \"f\" + i + \".js\", line: i, evidence: \"e\" + i, verdict: \"v\" });",
      "    }",
      "    return { status: \"pass\", summary: new Array(501).join(\"s\"),",
      "      metrics: { n: findings.length }, findings: findings };",
      "  }",
      "};"
    ].join("\n"));
    fsx.writeJsonAtomic(path.join(miniRoot, "plugins", "tools", "mini-tool", "config.json"),
      { enabled: true, priority: 100, config: {} });

    /* Lock ordering: a pre-held lock refuses the run and the shared state
       is untouched — no state file, no consumed sequence number. */
    fsx.ensureDir(path.join(miniRoot, "locations", "state", "run.lock"));
    fsx.writeJsonAtomic(path.join(miniRoot, "locations", "state", "run.lock", "payload.json"),
      { pid: process.pid, token: "held", runId: "held", startedAtMs: Date.now() });
    /* quiet: the refusal path stays silent (exit code only) and the mini
       report JSON never leaks onto the outer run's stdout. */
    var refusedRun = harnessLib.createHarness({ qaRoot: miniRoot }).run({ quiet: true });
    t.eq(refusedRun.exitCode, 1, "a held lock refuses the mini run (exit 1)");
    t.ok(!fsx.pathExists(path.join(miniRoot, "locations", "state", "harness-state.json")),
      "a refused run writes no state file (the sequence counter is never consumed)");
    fsx.rmrf(path.join(miniRoot, "locations", "state", "run.lock"));

    /* An unknown tools.<name> section refuses the run (exit 2 posture). */
    fsx.writeJsonAtomic(path.join(miniRoot, "qa.json"), (function (q) {
      q.tools = { "ghost-tool": { enabled: true } };
      return q;
    })({ harness: miniQa.harness, plugins: miniQa.plugins, scan: miniQa.scan }));
    var ghostPrep = harnessLib.createHarness({ qaRoot: miniRoot }).prepare(null);
    t.ok(!ghostPrep.ok && ghostPrep.errors.join(" ").indexOf("ghost-tool") !== -1,
      "an unknown tools.<name> section refuses with the plugin named");
    fsx.writeJsonAtomic(path.join(miniRoot, "qa.json"), miniQa);

    var miniRun = harnessLib.createHarness({ qaRoot: miniRoot }).run({ quiet: true });
    t.eq(miniRun.exitCode, 0, "the mini run is green");
    var miniReport = JSON.parse(fs.readFileSync(
      path.join(miniRoot, "locations", "state", "reports", "run-1.json"), "utf8"));
    var miniEntry = miniReport.plugins.filter(function (p) { return p.name === "mini-tool"; })[0];
    t.ok(!!miniEntry, "the mini report carries the fixture plugin");
    t.eq(miniEntry.findings.length, 500, "findings pass through capped at 500 entries");
    t.eq(miniEntry.findingsTruncated, true, "the cap marks the entry findingsTruncated");
    t.eq(miniEntry.summary.length, 398,
      "an over-long tool summary is clamped centrally (never a RESULT_CONTRACT error)");
    t.ok(miniEntry.summary.charAt(397) === "\u2026", "the central clamp appends the ellipsis");
    t.eq(miniEntry.metrics.n, 505, "metrics stay unchanged by the findings cap");
    t.eq(miniReport.aggregate.status, "pass", "the mini run aggregate is pass");
    t.ok(!fsx.pathExists(path.join(miniRoot, "no-sandbox")),
      "a create:false location that does not exist stays nonexistent (the keeper never conjures it)");
    t.ok(fsx.isDir(path.join(miniRoot, "locations", "state", "reports")),
      "default create:true locations are still ensured");
    fsx.rmrf(miniRoot);

    return t.result();
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
