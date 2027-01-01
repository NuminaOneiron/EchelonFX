"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/_helpers/tassert.js — the shared check helper for test
   plugins. Not a plugin (no plugin.js — the harness skips underscore dirs);
   it exists so every selftest reports the same result shape with zero
   boilerplate. A failed check is recorded, never thrown: the test plugin's
   own result goes red with the failure list.
   ───────────────────────────────────────────────────────────────────────────── */

function start() {
  var state = { passed: 0, failed: 0, failures: [] };
  function record(ok, msg) {
    if (ok) {
      state.passed++;
    } else {
      state.failed++;
      state.failures.push(msg);
    }
    return ok;
  }
  return {
    ok: function (cond, msg) {
      return record(!!cond, msg);
    },
    eq: function (actual, expected, msg) {
      return record(
        JSON.stringify(actual) === JSON.stringify(expected),
        msg + " — expected " + JSON.stringify(expected) + ", got " + JSON.stringify(actual)
      );
    },
    throws: function (fn, msg) {
      try {
        fn();
        return record(false, msg + " — expected a throw, none came");
      } catch (e) {
        return record(true, msg);
      }
    },
    result: function () {
      var summary = state.passed + " check(s)";
      if (state.failed) {
        summary += ", " + state.failed + " FAILED: " + state.failures.slice(0, 5).join(" | ");
        if (state.failures.length > 5) summary += " …";
      }
      if (summary.length > 400) summary = summary.slice(0, 397) + "…";
      return {
        status: state.failed === 0 ? "pass" : "fail",
        summary: summary,
        metrics: { passed: state.passed, failed: state.failed }
      };
    }
  };
}

module.exports = { start: start };
