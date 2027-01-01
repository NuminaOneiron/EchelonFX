"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/platform-portability-selftest/plugin.js — the portability
   predicates, pinned.

   Every rule's detection shape (and its legal shapes) pinned as pure
   predicates, plus allowlist resolution, the unknown-key refusal at
   the scanFiles boundary, and a mixed fixture through scanFileLines.
   ───────────────────────────────────────────────────────────────────────────── */

var tassert = require("../_helpers/tassert.js");
var lib = require("../../tools/platform-portability-checker/lib.js");

module.exports = {
  name: "platform-portability-selftest",
  kind: "test",
  version: "1.1.0",
  description: "Portability predicate invariants: PP1-PP4 shapes, comment skip, allowlist resolution + validation",
  requires: ["platform-portability-checker"],
  provides: [],

  init: function () { return {}; },

  run: function () {
    var t = tassert.start();

    t.ok(lib.isCommentLine("  // note") && lib.isCommentLine(" * doc") &&
      lib.isCommentLine("/* block"),
      "isCommentLine: //, *, /* prefixes");
    t.ok(!lib.isCommentLine('var x = "/tmp/y";') &&
      !lib.isCommentLine('process.platform === "linux"'),
      "isCommentLine: code lines are not comments");

    t.ok(lib.isTmpdirLiteral('var p = "/tmp/x";') &&
      lib.isTmpdirLiteral("var p = '/tmp/y';") &&
      !lib.isTmpdirLiteral('var p = path.join(os.tmpdir(), "x");') &&
      !lib.isTmpdirLiteral("  // see /tmp/x docs"),
      "code /tmp literals fire PP1, portable spelling and comments pass");

    t.ok(lib.isTmpdirLiteral('cp.execSync("node /tmp/x.js");') &&
      !lib.isTmpdirLiteral('stderr.write("see /tmp/x for details");') &&
      !lib.isTmpdirLiteral("--out /tmp/out.test.js (usage example)") &&
      !lib.isTmpdirLiteral('spawnSync("tar", ["-C", p]);'),
      "mid-string /tmp on child_process lines fires PP1 too, prose stays legal");

    t.ok(lib.isUnguardedShellTrue("spawn(cmd, args, { shell: true });") &&
      !lib.isUnguardedShellTrue(
        'process.platform === "win32" ? { cmd: "npm", shell: true } : { cmd: "npm", shell: false };') &&
      !lib.isUnguardedShellTrue("// no shell:true here"),
      "unguarded shell:true fires PP2, the same-line win32 guard passes");

    t.ok(lib.isPosixOnlyEquality('if (process.platform === "linux") run();') &&
      !lib.isPosixOnlyEquality('if (process.platform === "win32") a(); else b();') &&
      !lib.isPosixOnlyEquality('x = process.platform !== "win32" ? 1 : 2;'),
      "bare POSIX equality fires PP3, win32-aware lines pass");

    t.ok(lib.isPosixCommandSpawn('cp.execSync("pgrep -c Xvfb 2>/dev/null || true", {});') &&
      lib.isPosixCommandSpawn('var p = cp.spawnSync("which", ["Xvfb"], {});') &&
      lib.isPosixCommandSpawn('require("child_process").execSync("pkill -f " + dir, {});') &&
      lib.isPosixCommandSpawn('spawnSync("rm", ["-rf", p]);') &&
      !lib.isPosixCommandSpawn('spawn(process.execPath, ["tool.js"]);') &&
      !lib.isPosixCommandSpawn('spawnSync("npm", ["install"], {});') &&
      !lib.isPosixCommandSpawn("spawn(node, [x]);"),
      "POSIX utility commands fire PP4, portable commands pass");

    t.ok(!lib.isPosixCommandSpawn('// spawn("rm", ["-rf"]) documented') &&
      !lib.isPosixCommandSpawn(
        'spawnSync(process.platform === "win32" ? "where" : "which", ["Xvfb"]);'),
      "comments and same-line win32 treatments never fire PP4");

    var allowlist = [
      { file: "dev/tools/lib/xvfb.js:/tmp/.X11-unix/X", rule: "PP1",
        reason: "X11 socket directory is a fixed POSIX protocol location" },
      { file: "src/core/kernel.js", rule: "*", reason: "whole file exempt" }
    ];
    t.ok(lib.allowlistEntry("dev/tools/lib/xvfb.js",
      'return "/tmp/.X11-unix/X" + n;', "PP1", allowlist) !== null,
      "allowlistEntry: the fragment site resolves for its rule");
    t.ok(lib.allowlistEntry("src/core/kernel.js", 'return "/tmp/x";', "PP1", allowlist) !== null,
      "allowlistEntry: a file-level entry excepts the whole file");
    t.ok(lib.allowlistEntry("src/other.js", 'return "/tmp/.X11-unix/X";', "PP1", allowlist) === null,
      "allowlistEntry: the same fragment in another file does not resolve");
    t.ok(lib.allowlistEntry("dev/tools/lib/xvfb.js",
      'return "/tmp/.X11-unix/X" + n;', "PP2", allowlist) === null,
      "allowlistEntry: a fragment entry never covers a different rule");

    var fixture = [
      "var a = 1;",
      'var p = "/tmp/leak";',
      "// documented: /tmp/in-comment never counts",
      'var ok = path.join(os.tmpdir(), "ok");',
      'var q = process.platform === "linux" ? 1 : 0;',
      'var g = process.platform === "win32" || process.platform === "linux" ? 1 : 0;',
      "spawn(x, y, { shell: true });",
      'var probe = cp.spawnSync("which", ["Xvfb"]);'
    ].join("\n");
    var findings = lib.scanFileLines("fixture/f.js", fixture, []);
    t.eq(findings.length, 4,
      "scanFileLines: exactly the 4 violations on a mixed fixture");
    t.ok(findings[0].checkId === "PP1" && findings[0].line === 2 &&
      findings[1].checkId === "PP3" && findings[1].line === 5 &&
      findings[2].checkId === "PP2" && findings[2].line === 7 &&
      findings[3].checkId === "PP4" && findings[3].line === 8,
      "scanFileLines: rules and line numbers are exact");
    t.ok(findings.every(function (f) { return f.severity === "error"; }),
      "findings carry the error severity by default");

    var suppressed = lib.scanFileLines("fixture/f.js", fixture,
      [{ file: "fixture/f.js:/tmp/leak", rule: "PP1", reason: "test vector allowlist" }]);
    t.eq(suppressed.length, 3, "an allowlisted fragment drops exactly its finding");

    /* Unknown allowlist keys refuse loudly at the scanFiles boundary (an
       entry shaped by stale docs cannot silently widen an exception: the
       object form's "fragment" key once sailed through and exempted the
       whole file). The nonexistent root keeps the walk empty — the
       refusal fires before any file is read. */
    t.throws(function () {
      lib.scanFiles({ root: "/nonexistent-portability-root", include: ["**/*.js"], exclude: [],
        severities: { PP1: "error", PP2: "error", PP3: "error", PP4: "error" },
        allowlist: [{ file: "src/lib.js", fragment: "/tmp/second.js", rule: "PP1", reason: "stale doc shape" }] });
    }, "an allowlist entry with an unknown key refuses loudly");
    var boundaryOk = lib.scanFiles({ root: "/nonexistent-portability-root", include: ["**/*.js"], exclude: [],
      severities: { PP1: "error", PP2: "error", PP3: "error", PP4: "error" },
      allowlist: [{ file: "src/lib.js", rule: "PP1", reason: "fine" }] });
    t.eq(boundaryOk.files, 0, "a well-formed allowlist passes the boundary (empty walk on the missing root)");

    return t.result();
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
