"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/_helpers/slotctx.js — shared selftest slot staging.

   Not a plugin (underscore dirs are skipped by discovery). Exists so
   every selftest stages its fixtures through the SAME three lines
   instead of repeating the allocate/write block across files (which
   the duplication gate would rightly flag).
   ───────────────────────────────────────────────────────────────────────────── */

var fsx = require("../../../core/services.js");
var path = require("path");

/* Allocate a sandbox slot for one selftest. Returns the slot dir. */
function openSlot(ctx, id) {
  return ctx.services.sandbox.allocate({
    baseDir: ctx.paths.locations.sandbox,
    runId: ctx.harness.runId,
    id: id
  });
}

/* Write a fixture map {rel: content} under dir. Content may be a string
   or a Buffer. */
function writeFixtures(dir, map) {
  Object.keys(map).forEach(function (rel) {
    var abs = path.join(dir, rel);
    fsx.ensureDir(path.dirname(abs));
    var v = map[rel];
    if (typeof v === "string") fsx.writeTextAtomic(abs, v);
    else require("fs").writeFileSync(abs, v);
  });
}

module.exports = {
  openSlot: openSlot,
  writeFixtures: writeFixtures
};
