"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/version-control/plugin.js — the version-control plugin.

   Run phase: capture the current state (via the snapshot lib, same capture
   code), ensure the baseline exists (first run adopts), diff against the
   baseline, and — when the content fingerprint is genuinely new — advance
   the project's version marker exactly once. Changed content is staged as
   "pending" (the candidate next baseline).

   Finalize phase is a pre-commit check. The separate commit phase adopts
   only after every plugin finalizer succeeds. The baseline therefore only
   advances through fully green runs — including finalization.

   Run: managed by qa/core/harness.js (plugin kind "tool", priority 200).
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var fsx = require("../../../core/services.js");
var lib = require("./lib.js");
var snapLib = require("../snapshot/lib.js");

module.exports = {
  name: "version-control",
  kind: "tool",
  version: "1.1.0",
  description: "Version marker (single 0-byte sentinel) plus adoption chain: baseline diff, adopt-on-green, journal",
  requires: ["snapshot"],
  provides: ["version-control"],
  cli: {
    options: [
      { name: "marker-pattern", type: "value", target: "markerPattern",
        description: "marker file naming pattern (exactly one N placeholder, e.g. vN)" },
      { name: "marker-dir", type: "value", target: "markerDir", description:
        "directory the marker lives in ($PROJECT or $QA macros allowed)" }
    ]
  },

  init: function (ctx) {
    fsx.ensureDir(ctx.paths.locations.vc);
    lib.recoverAdoption(ctx.paths.locations.vc);
    var cfg = ctx.config;
    /* Policies and scopes are validated loudly — a typo must never
       silently stop the marker from advancing or the baseline from being
       adopted. One capture scope is supported; extra scopes are refused
       rather than silently ignored. */
    if (cfg.advancePolicy !== undefined) {
      fsx.assertOneOf(cfg.advancePolicy, ["on-change"], "version-control.config.advancePolicy");
    }
    if (cfg.adoptPolicy !== undefined) {
      fsx.assertOneOf(cfg.adoptPolicy, ["on-green"], "version-control.config.adoptPolicy");
    }
    if (!Array.isArray(cfg.scopes) || cfg.scopes.length !== 1 || !cfg.scopes[0] || !cfg.scopes[0].root) {
      throw new Error("version-control.config.scopes must be an array with exactly one scope " +
        "{name, root, include, exclude}");
    }
    return { service: lib };
  },

  run: function (ctx) {
    var cfg = ctx.config;
    var vcDir = ctx.paths.locations.vc;
    var markerDir = cfg.markerDir ? path.resolve(ctx.paths.qaRoot, cfg.markerDir) : null;
    var scope = cfg.scopes[0];
    var state = lib.loadState(vcDir);

    /* Marker safety first: a violation (multiple sentinels) is refused
       loudly, before any capture is taken. */
    var markerInfo = markerDir
      ? lib.readVersionMarker({ markerDir: markerDir, pattern: cfg.markerPattern })
      : { version: null };
    if (markerInfo.violation) {
      return {
        status: "fail",
        summary: "BLOCKED: version marker violation in " + markerDir + " (" + markerInfo.markers.join(", ") + ")"
      };
    }

    /* The marker is the sentinel of this chain, not tree content: every
       current marker file is excluded from the capture so advancing the
       marker can never itself change the captured state (a marker inside
       its own fingerprint would pump the version on every run). */
    var scopeRoot = path.resolve(ctx.paths.qaRoot, scope.root);
    var captureExclude = (scope.exclude || []).concat(
      markerDir ? lib.markerRelPaths({ markerDir: markerDir, pattern: cfg.markerPattern, root: scopeRoot }) : []
    );

    var capture = snapLib.capture({
      name: scope.name,
      root: scopeRoot,
      include: scope.include,
      exclude: captureExclude,
      runId: ctx.harness.runId
    });

    var baselineRes = lib.ensureBaseline({ vcDir: vcDir, capture: capture });
    if (baselineRes.missing) {
      lib.stagePending({ vcDir: vcDir, capture: capture });
      return {
        status: "pass",
        summary: "initial baseline candidate staged (" + capture.counts.files + " files); awaiting green commit",
        metrics: { files: capture.counts.files, baselinePending: 1 }
      };
    }

    var d = snapLib.diff(baselineRes.baseline, capture);
    var changes = d.added.length + d.removed.length + d.changed.length;
    if (changes === 0) {
      /* Clean tree: any stale pending (content returned to baseline) drops. */
      if (lib.readPending(vcDir)) {
        lib.clearPending(vcDir);
        lib.journalAppend(vcDir, { type: "pending-cleared", data: { reason: "content matches baseline" } });
      }
      return {
        status: "pass",
        summary: "clean vs baseline (v-marker unchanged, " + capture.counts.files + " files)",
        metrics: { files: capture.counts.files, changes: 0 }
      };
    }

    /* Changed: advance the marker once per new fingerprint, stage pending. */
    var advanced = null;
    if (cfg.advancePolicy === "on-change" && markerDir && capture.digest !== state.lastAdvancedDigest) {
      advanced = lib.advanceVersionMarker({ markerDir: markerDir, pattern: cfg.markerPattern });
      lib.journalAppend(vcDir, {
        type: "marker-advance",
        data: {
          from: advanced.from, to: advanced.to, consolidated: advanced.consolidated,
          digest: capture.digest
        }
      });
      /* Re-load after the journal append: a rotation inside it persists
       its own state, and saving the pre-append copy would erase the
       rotation trace (the lost-update window). */
      state = lib.loadState(vcDir);
      state.lastAdvancedDigest = capture.digest;
    }
    lib.stagePending({ vcDir: vcDir, capture: capture });
    lib.saveState(vcDir, state);

    return {
      status: "pass",
      summary: changes + " change(s) vs baseline (+" + d.added.length + " -" + d.removed.length +
        " ~" + d.changed.length + ")" + (advanced ? "; marker v" + advanced.from + " -> v" + advanced.to : "") +
        "; pending adoption",
      metrics: {
        files: capture.counts.files, changes: changes,
        added: d.added.length, removed: d.removed.length, changed: d.changed.length
      }
    };
  },

  finalize: function (ctx) {
    var cfg = ctx.config;
    var vcDir = ctx.paths.locations.vc;
    var pending = lib.readPending(vcDir);
    if (!pending) return { status: "pass", summary: "finalize: nothing pending" };
    if (ctx.harness.aggregate === "pass" && cfg.adoptPolicy === "on-green") {
      return { status: "pass", summary: "finalize: pending capture ready for post-finalization commit" };
    }
    lib.clearPending(vcDir);
    lib.journalAppend(vcDir, {
      type: "adopt-blocked",
      data: { aggregate: ctx.harness.aggregate, digest: pending.digest }
    });
    return {
      status: "pass",
      summary: "finalize: aggregate " + ctx.harness.aggregate + " — pending dropped, baseline unchanged"
    };
  },

  commit: function (ctx) {
    var cfg = ctx.config;
    var vcDir = ctx.paths.locations.vc;
    var pending = lib.readPending(vcDir);

    /* Preflight and seed the marker before adopting the baseline. If a
       conflicting marker file or filesystem error blocks seeding, the old
       baseline remains authoritative and pending can be retried next run. */
    var markerDir = cfg.markerDir ? path.resolve(ctx.paths.qaRoot, cfg.markerDir) : null;
    var markerSummary = "";
    if (markerDir) {
      var marker = lib.readVersionMarker({ markerDir: markerDir, pattern: cfg.markerPattern });
      if (marker.violation) throw new Error("version marker violation during commit: " + marker.markers.join(", "));
      if (marker.version === null) {
        var seeded = lib.advanceVersionMarker({ markerDir: markerDir, pattern: cfg.markerPattern });
        lib.journalAppend(vcDir, { type: "marker-seed", data: { to: seeded.to } });
        markerSummary = "; marker seeded v" + seeded.to;
      }
    }

    if (pending && cfg.adoptPolicy === "on-green") {
      lib.adopt({ vcDir: vcDir, capture: pending });
    } else if (pending) {
      lib.clearPending(vcDir);
    }
    if (!pending) return { status: "pass", summary: "commit: nothing pending" + markerSummary };
    return {
      status: "pass",
      summary: "commit: green run — pending capture adopted as baseline (" +
        (pending.counts ? pending.counts.files : "?") + " files)" + markerSummary
    };
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
