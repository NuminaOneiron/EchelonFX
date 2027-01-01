"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/core/manifest.js — the project file manifest behind `qa changed`.

   A full managed run records the tree it just judged (relative path ->
   {size, mtimeMs}) into locations/state/file-manifest.json. `qa changed`
   diffs the CURRENT tree against that snapshot and prints added/removed/
   changed paths — the fast input for `verify --only` loops ("what would a
   re-run actually re-examine?"). Deliberately file-statistics only: a config
   change or spec bump is not a file change, and the harness never pretends
   otherwise (the manifest records its own baseline run id + time).

   Uniqueness: "/"-separated relative paths, sorted walks (services.walkFiles),
   so the manifest is byte-stable across runs on the same tree.
   ───────────────────────────────────────────────────────────────────────────── */

var fs = require("fs");
var path = require("path");
var fsx = require("./services.js");

var MANIFEST_FILE = "file-manifest.json";

/* Walk the project universe the same way tools do (glob include/exclude via
   walkFiles), returning {rel: {size, mtimeMs}} with "/"-separated rels. */
function collectManifest(projectRoot, scan) {
  var files = fsx.walkFiles(projectRoot, {
    include: scan && scan.include || ["**"],
    exclude: scan && scan.exclude || ["**/node_modules/**", "**/.git/**"]
  });
  var out = {};
  files.forEach(function (rel) {
    var abs = path.join(projectRoot, rel);
    var st = fs.statSync(abs);
    out[rel] = { size: st.size, mtimeMs: st.mtimeMs };
  });
  return out;
}

function manifestPath(stateDir) {
  return path.join(stateDir, MANIFEST_FILE);
}

/* Persist the manifest + its provenance. Atomic like every harness write. */
function writeManifest(stateDir, projectRoot, manifest, runId) {
  fsx.ensureDir(stateDir);
  fsx.writeJsonAtomic(manifestPath(stateDir), {
    runId: runId || null,
    takenAt: new Date().toISOString(),
    projectRoot: projectRoot,
    files: manifest
  });
}

function readManifest(stateDir) {
  var res = require("./config.js").readJsonFile(manifestPath(stateDir));
  return res.ok ? res.value : null;
}

/* Diff current vs baseline: added (in current only), removed (baseline only),
   changed (both, different size or mtimeMs). */
function diffManifests(baseline, current) {
  var added = [], removed = [], changed = [];
  Object.keys(current).sort().forEach(function (k) {
    if (!baseline[k]) added.push(k);
    else if (baseline[k].size !== current[k].size ||
             baseline[k].mtimeMs !== current[k].mtimeMs) changed.push(k);
  });
  Object.keys(baseline).sort().forEach(function (k) {
    if (!current[k]) removed.push(k);
  });
  return { added: added, removed: removed, changed: changed };
}

module.exports = {
  collectManifest: collectManifest,
  writeManifest: writeManifest,
  readManifest: readManifest,
  diffManifests: diffManifests
};
