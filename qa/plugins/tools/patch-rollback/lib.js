"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/patch-rollback/lib.js — patch-based rollback core.

   Rolls the working tree back to a chosen backup version by applying
   diff-match-patch patches (vendored upstream dist in qa/vendor/) instead
   of blind overwrites: only files that actually differ are touched, so
   unchanged files keep their bytes, mtimes, and inode identity — minimal
   churn, auditable as patches. Target bytes come from the backup object
   store (backup holds bytes for restore; this tool layers patch
   semantics on top).

   Semantics:
   - target: "latest" (newest archived version) or "previous" (the one
     before it); a store with no versions has nothing to roll back to;
   - per-file ops: identical (skip — reported), rewrite (content differs:
     dmp patch from current to target, applied and sha-verified), create
     (in target, missing now), delete (present now, absent from target);
   - binary files (bytes that do not survive a UTF-8 round trip) never go
     through dmp — they are rewritten from the object store directly;
   - mode "plan-only" computes and reports the plan without touching the
     tree; mode "apply" FIRST guards every file it is about to write
     through the backup service's byte-verified guard (a rollback must
     itself be recoverable), then applies, then re-reads and verifies —
     what stands after the run is what was verified.
   ───────────────────────────────────────────────────────────────────────────── */

var fs = require("fs");
var path = require("path");
var fsx = require("../../../core/services.js");
var backupLib = require("../backup/lib.js");
var DMP = require("../../../vendor/diff-match-patch.js");

function newDmp() {
  return new DMP();
}

/* Round-trip check: bytes that survive utf8 decode/re-encode are text. */
function isTextFile(buf) {
  if (!buf || !buf.length) return true;
  return Buffer.compare(buf, Buffer.from(buf.toString("utf8"), "utf8")) === 0;
}

/* Load the store index, canonically sorted, newest last (the backup
   lib's own ordering — this tool and the backup tool can never disagree
   about which version is newest). An unknown target is a loud error —
   a typo'd target on a destructive apply must never fall through to
   "latest". */
function resolveTarget(storeDir, target) {
  if (target !== "latest" && target !== "previous") {
    return { error: 'target must be "latest" or "previous", got: ' + JSON.stringify(target) };
  }
  var idx = backupLib.loadIndex(storeDir);
  if (idx.corrupt) return { error: "backup index corrupt: " + idx.error };
  if (!idx.versions.length) return { empty: true };
  backupLib.sortVersions(idx.versions);
  var pick = null;
  if (target === "previous") {
    if (idx.versions.length < 2) return { empty: true, note: "no previous version (only one archived)" };
    pick = idx.versions[idx.versions.length - 2];
  } else {
    pick = idx.versions[idx.versions.length - 1];
  }
  var manifest = backupLib.readManifest(storeDir, pick.name);
  if (!manifest) return { error: "manifest unreadable for " + pick.name };
  return { version: pick.version, name: pick.name, manifest: manifest };
}

/* Compute the rollback plan against the live tree under root. The scope
   (include/exclude) is the caller's domain — the plugin passes backup's
   resolved protection scope, so a rollback can only ever touch (and only
   ever needs to touch) exactly what backup protects. */
function planRollback(opts) {
  var root = opts.root;
  var storeDir = opts.storeDir;
  var target = resolveTarget(storeDir, opts.target);
  if (target.error) return { error: target.error };
  if (target.empty) return { empty: true, note: target.note || "no versions archived" };

  var ops = [];
  var identical = 0;
  var currentFiles = {};
  var include = opts.include || ["**"];
  var exclude = opts.exclude || [];
  var walked = fsx.walkFiles(root, { include: include, exclude: exclude })
    .filter(fsx.makeMatcher(include, exclude));
  walked.forEach(function (rel) { currentFiles[rel] = true; });

  /* The target's file set as a Set: delete detection stays O(N) on large
     trees instead of O(N x M) rescans of the manifest. */
  var targetFiles = {};
  target.manifest.files.forEach(function (e) { targetFiles[e.path] = e; });

  /* Manifest paths are untrusted data: every entry must be a safe relative
     path that resolves strictly inside root (the backup/packager
     containment discipline). A crafted {"path": "../outside/x"} in the
     store's manifest is a loud refusal naming the entry — never a rewrite,
     create, or delete outside the tree (delete targets come from the walk
     of root itself, so they are inside by construction). */
  target.manifest.files.forEach(function (e) {
    var violation = fsx.relPathViolation(root, e.path);
    if (violation) {
      throw new Error('patch-rollback: refusing manifest entry "' + e.path + '" — ' + violation);
    }
  });

  target.manifest.files.forEach(function (e) {
    var abs = path.join(root, e.path);
    var exists = fsx.isFile(abs);
    if (!exists) {
      ops.push({ op: "create", file: e.path, targetSha: e.sha256 });
      return;
    }
    var curSha = fsx.sha256File(abs);
    if (curSha === e.sha256) {
      identical++;
      ops.push({ op: "identical", file: e.path, targetSha: e.sha256 });
      return;
    }
    ops.push({ op: "rewrite", file: e.path, targetSha: e.sha256 });
  });
  Object.keys(currentFiles).sort().forEach(function (rel) {
    if (targetFiles[rel]) return;
    ops.push({ op: "delete", file: rel });
  });

  return {
    version: target.version,
    name: target.name,
    ops: ops,
    identical: identical,
    rewrites: ops.filter(function (o) { return o.op === "rewrite"; }).length,
    creates: ops.filter(function (o) { return o.op === "create"; }).length,
    deletes: ops.filter(function (o) { return o.op === "delete"; }).length
  };
}

/* Patch computation for one rewrite: dmp.patch_make(current, target).
   Returns {patchText, viaDmp:false} for binary pairs. */
function computePatch(storeDir, root, op) {
  var objectsDir = backupLib.objectsDir(storeDir);
  var targetBuf = fs.readFileSync(path.join(objectsDir, op.targetSha));
  var abs = path.join(root, op.file);
  var curBuf = fs.readFileSync(abs);
  if (!isTextFile(targetBuf) || !isTextFile(curBuf)) {
    return { viaDmp: false, targetBuf: targetBuf };
  }
  var dmp = newDmp();
  var patches = dmp.patch_make(curBuf.toString("utf8"), targetBuf.toString("utf8"));
  return { viaDmp: true, patchText: dmp.patch_toText(patches), targetBuf: targetBuf };
}

/* Apply a computed rewrite. Dmp path: apply the patch to the current
   content and REQUIRE the result to hash to the target sha (patch
   make/apply on the same pair is exact; anything else is corruption,
   never a "close enough"). Binary path: object-store copy. Writes are
   atomic (tmp + rename — the same guarantee every writer in the harness
   gives); verification reads back what is now on disk. */
function applyRewrite(root, op, computed) {
  var abs = path.join(root, op.file);
  var out;
  if (computed.viaDmp) {
    var dmp = newDmp();
    var cur = fs.readFileSync(abs, "utf8");
    var applied = dmp.patch_apply(dmp.patch_fromText(computed.patchText), cur);
    if (!applied[1] || applied[1].some(function (ok) { return !ok; })) {
      throw new Error("patch_apply failed for " + op.file);
    }
    out = Buffer.from(applied[0], "utf8");
  } else {
    out = computed.targetBuf;
  }
  fsx.writeBufferAtomic(abs, out);
  if (fsx.sha256File(abs) !== op.targetSha) {
    throw new Error("rewrite verification failed for " + op.file);
  }
  return {
    file: op.file, viaDmp: computed.viaDmp,
    patchBytes: computed.viaDmp ? Buffer.byteLength(computed.patchText, "utf8") : 0
  };
}

/* Execute a plan in apply mode. guardDir/runId are the backup service's
   guard parameters — every file about to be MUTATED is guarded FIRST,
   including create targets that came into existence between plan and
   apply (an unguarded overwrite violates "a rollback must itself be
   recoverable"). */
function applyRollback(opts) {
  var plan = planRollback(opts);
  if (plan.error) return { error: plan.error };
  if (plan.empty) return { empty: true, note: plan.note };
  var mutating = plan.ops.filter(function (o) {
    if (o.op === "rewrite" || o.op === "delete") return true;
    if (o.op === "create") return fsx.isFile(path.join(opts.root, o.file));
    return false;
  });
  if (opts.guard && mutating.length) {
    opts.guard({
      guardDir: opts.guardDir,
      runId: opts.runId,
      files: mutating.map(function (o) { return path.join(opts.root, o.file); })
    });
  }
  var applied = [];
  plan.ops.forEach(function (op) {
    if (op.op === "identical") return;
    if (op.op === "delete") {
      try {
        fs.unlinkSync(path.join(opts.root, op.file));
      } catch (e) {
        /* no-silent-catch: only a vanished file is already-deleted
           (ENOENT); any other failure (EACCES, EBUSY, EPERM) must abort —
           recording it as deleted would be a lie the re-plan catches but
           the journal should never have to. */
        if (e.code !== "ENOENT") throw e;
      }
      applied.push({ file: op.file, viaDmp: false, patchBytes: 0, deleted: true });
      return;
    }
    if (op.op === "create") {
      var objPath = path.join(backupLib.objectsDir(opts.storeDir), op.targetSha);
      fsx.copyFileAtomic(objPath, path.join(opts.root, op.file));
      if (fsx.sha256File(path.join(opts.root, op.file)) !== op.targetSha) {
        throw new Error("create verification failed for " + op.file);
      }
      applied.push({ file: op.file, viaDmp: false, patchBytes: 0, created: true });
      return;
    }
    var computed = computePatch(opts.storeDir, opts.root, op);
    applied.push(applyRewrite(opts.root, op, computed));
  });
  /* Re-plan: what stands after the run must be all-identical. */
  var after = planRollback(opts);
  if (after.error || after.empty) {
    return { error: (after.error || "re-plan after apply is empty") };
  }
  var residue = after.ops.filter(function (o) { return o.op !== "identical"; });
  if (residue.length) {
    return { error: "re-plan after apply still shows " + residue.length + " non-identical op(s)" };
  }
  return { plan: plan, applied: applied, verified: true };
}

module.exports = {
  planRollback: planRollback,
  applyRollback: applyRollback
};
