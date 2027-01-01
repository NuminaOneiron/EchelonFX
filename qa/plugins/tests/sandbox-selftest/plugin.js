"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/sandbox-selftest/plugin.js — sandbox lifecycle, pinned.

   Strict allocation (double-allocate refused), verbatim staging (bytes
   verified against the source), idempotent release, the age-gated janitor
   sweep (stale runs removed, current run kept), and the probe round-trip.
   ───────────────────────────────────────────────────────────────────────────── */

var fs = require("fs");
var path = require("path");
var tassert = require("../_helpers/tassert.js");
var fsx = require("../../../core/services.js");

module.exports = {
  name: "sandbox-selftest",
  kind: "test",
  version: "1.0.0",
  description: "Sandbox invariants: strict allocation, verbatim staging, idempotent release, janitor sweep",
  requires: ["sandbox"],
  provides: [],

  init: function () { return {}; },

  run: function (ctx) {
    var t = tassert.start();
    var sandbox = ctx.services.sandbox;
    var base = ctx.paths.locations.sandbox;

    var dir = sandbox.allocate({ baseDir: base, runId: ctx.harness.runId, id: "sandbox-selftest" });
    t.ok(fsx.isDir(dir), "allocate creates the slot");

    t.throws(function () {
      sandbox.allocate({ baseDir: base, runId: ctx.harness.runId, id: "sandbox-selftest" });
    }, "double allocation is refused");

    var realFile = path.join(ctx.paths.qaRoot, "core", "contract.js");
    var staged = sandbox.stage({
      sandboxDir: dir,
      files: [{ src: realFile, dest: "staged/contract.js" }]
    });
    t.eq(staged.verified, 1, "staged file byte-verified");
    t.eq(
      fsx.sha256File(path.join(dir, "staged", "contract.js")),
      fsx.sha256File(realFile),
      "staged bytes are the source bytes (verbatim staging)"
    );

    var rel = sandbox.release({ sandboxDir: dir });
    t.ok(rel.released, "release removes the slot");
    t.ok(!fsx.pathExists(dir), "slot is really gone");
    t.ok(sandbox.release({ sandboxDir: dir }).alreadyGone, "release is idempotent");

    /* Janitor: a backdated stale run is swept; the current run is kept. */
    var staleRun = path.join(base, "19990101-000000-stale");
    fsx.ensureDir(staleRun);
    var old = new Date(Date.now() - 90000000);
    fs.utimesSync(staleRun, old, old);
    var sw = sandbox.sweep({
      baseDir: base, keepRunIds: [ctx.harness.runId],
      maxAgeMs: 86400000, maxCount: 64
    });
    t.ok(sw.swept >= 1, "sweep removes age-stale runs");
    t.ok(!fsx.pathExists(staleRun), "stale run is gone");
    t.ok(fsx.pathExists(path.join(base, ctx.harness.runId)), "current run is kept");

    var pr = sandbox.probe({ baseDir: base, runId: ctx.harness.runId });
    t.ok(pr.ok, "probe round-trip (allocate/write/read/release)");

    return t.result();
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
