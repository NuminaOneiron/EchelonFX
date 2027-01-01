"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/log-checker-selftest/plugin.js — log-checker, pinned.

   Every check class fires on its inline log fixture and every clean shape
   stays clean: the level-aware LC1 (the harness's own INFO finish lines
   contain the word "error" in their counts and must never fire), the
   debug-mention LC2 family, the repeat and state windows (midnight-
   spanning clock stamps included), stack attribution (mid-log and
   end-of-log), both timestamp forms, the level normalizations, module
   and file:line extraction, the torn-line rule, and the loud
   compile-time throw on bad pattern data.
   ───────────────────────────────────────────────────────────────────────────── */

var tassert = require("../_helpers/tassert.js");
var lib = require("../../tools/log-checker/lib.js");

/* Mirrors the shipped log-checker config vocabulary (pattern families and
   windows as data). */
var COMPILED = lib.compileConfig({
  errorLevels: ["error"],
  errorPatterns: [
    "\\berror\\b", "\\buncaught\\b", "\\bTypeError\\b", "\\bReferenceError\\b",
    "\\bSyntaxError\\b", "\\bRangeError\\b", "\\bInvalidStateError\\b",
    "\\bSecurityError\\b", "\\bDOMException\\b", "\\bthrow\\b"
  ],
  silentFailurePatterns: [
    "debug.*\\b(?:failed|error|threw|exception)\\b",
    "\\b(?:failed|error|threw|exception)\\b.*debug"
  ],
  warningPatterns: ["\\bwarn\\b", "\\bwarning\\b"],
  statePatterns: [
    {
      re: "\\b(?:enabled|disabled|started|stopped|attached|detached|connected|disconnected|paused|resumed)\\b",
      state: "$1"
    }
  ],
  repeatWindowMs: 1000,
  repeatThreshold: 5,
  stateWindowMs: 100
});

/* Every fixture line ends in a newline (complete lines, nothing torn). */
function logText(arr) {
  return arr.join("\n") + "\n";
}

function count(result, checkId) {
  var n = 0;
  result.findings.forEach(function (f) { if (f.checkId === checkId) n++; });
  return n;
}

function first(result, checkId) {
  for (var i = 0; i < result.findings.length; i++) {
    if (result.findings[i].checkId === checkId) return result.findings[i];
  }
  return null;
}

function scan(text) {
  return lib.analyzeLogText(text, COMPILED, "fixture.log");
}

function warnAt(stamp) {
  return "2026-10-07T" + stamp + "Z [WARN] [module-a] retry schedule slipped by 3ms";
}

/* The bare clock form (HH:MM:SS.mmm, anchored to one calendar day) — the
   form whose midnight span the wrap repair exists for. */
function clockWarnAt(stamp) {
  return stamp + " [WARN] [module-a] retry schedule slipped by 3ms";
}

module.exports = {
  name: "log-checker-selftest",
  kind: "test",
  version: "1.1.0",
  description: "Log-checker invariants: LC1-LC5 classes, level-awareness, windows, stack attribution, parsing",
  requires: ["log-checker"],
  provides: [],

  init: function () { return {}; },

  run: function () {
    var t = tassert.start();

    /* LC1 — level-aware. */
    var structured = scan(logText([
      "2026-10-07T23:25:02.487Z [ERROR] [reference-gate] run() returned a malformed result: pass|fail|skip"
    ]));
    var lc1 = first(structured, "LC1");
    t.ok(count(structured, "LC1") === 1 && lc1 !== null && lc1.severity === "error" &&
      lc1.line === 1, "a structured [ERROR] line fires LC1 at error severity on its own line");

    var finish = scan(logText([
      "2026-10-07T23:25:02.487Z [INFO] [harness] run 42 finished: fail (0 pass, 1 fail, 56 skip, 0 error)"
    ]));
    t.eq(count(finish, "LC1"), 0,
      "a structured [INFO] finish line containing the word error never fires LC1");

    var unstructured = scan(logText(["Uncaught TypeError: x is not a function"]));
    t.ok(count(unstructured, "LC1") === 1 &&
      first(unstructured, "LC1").verdict === "error",
      "an unleveled Uncaught TypeError line fires LC1 via the patterns");

    /* LC2 — debug-mentioning failures only. */
    var debugFail = scan(logText([
      "2026-10-07T23:25:02.487Z [DEBUG] [plugin-x] sync failed"
    ]));
    var infoFail = scan(logText([
      "2026-10-07T23:25:02.487Z [INFO] [plugin-x] sync failed"
    ]));
    t.ok(count(debugFail, "LC2") === 1 && count(infoFail, "LC2") === 0 &&
      infoFail.findings.length === 0,
      "a debug-level failure mention fires LC2, an INFO one does not");

    /* LC3 — the repeat window. */
    var six = scan(logText([
      warnAt("23:25:02.100"), warnAt("23:25:02.150"), warnAt("23:25:02.200"),
      warnAt("23:25:02.250"), warnAt("23:25:02.300"), warnAt("23:25:02.350")
    ]));
    t.eq(count(six, "LC3"), 1, "six same-message warns within 1s fire LC3 exactly once");

    var three = scan(logText([
      warnAt("23:25:02.100"), warnAt("23:25:02.150"), warnAt("23:25:02.200")
    ]));
    t.eq(count(three, "LC3"), 0, "three same-message warns do not fire LC3");

    var far = scan(logText([
      warnAt("23:25:00.000"), warnAt("23:25:02.000"), warnAt("23:25:04.000"),
      warnAt("23:25:06.000"), warnAt("23:25:08.000"), warnAt("23:25:10.000")
    ]));
    t.eq(count(far, "LC3"), 0, "same-message warns more than the window apart do not fire LC3");

    /* Midnight parity: the clock form anchors to one calendar day, so a
       burst spanning 23:59:59.x → 00:00:00.y would differ by −24h without
       the wrap repair. With it, the same-day control's verdict holds. */
    var midnight = scan(logText([
      clockWarnAt("23:59:59.700"), clockWarnAt("23:59:59.775"), clockWarnAt("23:59:59.850"),
      clockWarnAt("23:59:59.925"), clockWarnAt("00:00:00.000"), clockWarnAt("00:00:00.075")
    ]));
    t.eq(count(midnight, "LC3"), 1,
      "six same-message warns spanning midnight within 1s fire LC3 exactly like the same-day control");

    var untimestamped = [];
    for (var u = 0; u < 6; u++) {
      untimestamped.push(lib.parseLogLine("[WARN] [module-a] retry schedule slipped", u + 1));
    }
    var noTs = lib.analyzeEntries(untimestamped, COMPILED, "fixture.log");
    t.eq(noTs.findings.length, 0, "untimestamped warnings never fire LC3");

    /* LC4 — the state conflict window. */
    var toggle = scan(logText(["12:00:00.000 target enabled", "12:00:00.050 target disabled"]));
    var lc4 = first(toggle, "LC4");
    t.ok(lc4 !== null && lc4.severity === "error" && lc4.line === 2,
      "target enabled → target disabled within 100ms fires LC4 on the later line");

    var sameState = scan(logText(["12:00:00.000 target enabled", "12:00:00.050 target enabled"]));
    var slowToggle = scan(logText(["12:00:00.000 target enabled", "12:00:00.500 target disabled"]));
    t.ok(count(sameState, "LC4") === 0 && count(slowToggle, "LC4") === 0,
      "enabled → enabled, and conflicts more than 100ms apart, never fire LC4");

    var vocab = scan(logText(["12:00:00.000 worker started", "12:00:00.040 worker stopped"]));
    t.eq(count(vocab, "LC4"), 1, "started → stopped fires LC4 (universal vocabulary)");

    /* LC5 — stack runs. */
    var midStack = scan(logText([
      "12:00:00.000 something went wrong",
      "    at foo (foo.js:10)",
      "    at bar (bar.js:20)",
      "    at baz (baz.js:30)",
      "12:00:01.000 recovered"
    ]));
    var lc5 = first(midStack, "LC5");
    t.ok(lc5 !== null && lc5.line === 2 &&
      lc5.evidence.indexOf("starting at line 2") !== -1,
      "a 3-line stack fires LC5 once, attributed to its start line");

    var twoStack = scan(logText([
      "12:00:00.000 something went wrong",
      "    at foo (foo.js:10)",
      "    at bar (bar.js:20)",
      "12:00:01.000 recovered"
    ]));
    t.eq(count(twoStack, "LC5"), 0, "a 2-line stack run does not fire LC5");

    var endStack = scan(logText([
      "12:00:00.000 boom",
      "    at foo (foo.js:10)",
      "    at bar (bar.js:20)",
      "    at baz (baz.js:30)"
    ]));
    t.eq(count(endStack, "LC5"), 1, "a stack at the end of the log (no following line) fires LC5");

    /* parseLogLine — the extraction forms. */
    var isoEntry = lib.parseLogLine("2026-10-07T23:25:02.487Z [INFO] [harness] hello", 1);
    var clockEntry = lib.parseLogLine("[12:34:56.789] [WARN] [x] careful", 1);
    t.ok(typeof isoEntry.timestamp === "number" && typeof clockEntry.timestamp === "number",
      "both timestamp forms parse to numbers (ISO and HH:MM:SS.mmm)");

    var bracketWarn = lib.parseLogLine("2026-10-07T23:25:02.487Z [warn] [x] careful", 1);
    var leadingErr = lib.parseLogLine("error: something went wrong", 1);
    t.ok(bracketWarn.level === "warn" && leadingErr.level === "error",
      "the level comes from the [warn] bracket form and the leading error word");

    t.eq(lib.parseLogLine("[WARNING] [x] careful", 1).level, "warn",
      "the word warning normalizes to warn");

    t.eq(lib.parseLogLine("12:00:00.000 module-name: doing work", 1).module, "module-name",
      "a hyphenated module-name: prefix yields the module");

    var fileEntry = lib.parseLogLine("    at foo (foo.js:42)", 1);
    t.ok(fileEntry.file === "foo.js" && fileEntry.fileLine === 42,
      "file:line is extracted from stack shapes like foo.js:42");

    /* The torn-line rule. */
    var torn = lib.analyzeLogText(
      "12:00:00.000 [INFO] [harness] run 9 finished: fail (0 pass, 1 fail, 2 skip, 0 error)\n" +
        "12:00:00.050 [ERROR] [reference-gate] torn mid-write",
      COMPILED, "fixture.log");
    t.ok(torn.stats.lines === 1 && torn.findings.length === 0,
      "a trailing line without a final newline is torn and ignored (the line before it survives)");

    /* Bad pattern data refuses to compile. */
    t.throws(function () { lib.compileConfig({ errorPatterns: ["("] }); },
      "an invalid errorPattern throws loudly at compile");
    t.throws(function () { lib.compileConfig({ statePatterns: [{ re: "[", state: "$1" }] }); },
      "an invalid statePatterns re throws loudly at compile");

    return t.result();
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
