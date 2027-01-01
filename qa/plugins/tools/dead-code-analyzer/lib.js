"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/dead-code-analyzer/lib.js — defined-but-never-referenced.

   Built on the harness's own belts: the module graph (dependency-graph)
   supplies reachability and
   the require web; the export extractor (api-surface-checker) supplies
   each file's exported surface. Three tiers, all severity-as-data:

     DC1 DEAD_EXPORT (error) — an exported name whose token appears in NO
          other scanned file (word-bounded, masked source: comments and
          string contents never count as usage). Entry files are exempt —
          their surface IS the public entry.
     DC2 ORPHAN_FILE (warn)  — a scanned file that no scanned file
          requires and that is not an entry (dead weight on the tree).
     DC3 DEAD_LOCAL_FUNCTION (info) — a top-level non-exported function
          whose name appears nowhere but its own declaration (a local
          helper nothing calls).

   Usage search counts TEST files when includeTests is on (the harness's
   selftests are legitimate consumers of lib internals — the default a
   self-hosting harness needs). Turning it off narrows the usage corpus
   only: test files stay CHECKED for their own dead surface.
   ───────────────────────────────────────────────────────────────────────────── */

var fs = require("fs");
var path = require("path");
var fsx = require("../../../core/services.js");
var refLib = require("../reference-gate/lib.js");
var graphLib = require("../dependency-graph/lib.js");
var surfaceLib = require("../api-surface-checker/lib.js");

function matchesAny(rel, patterns) {
  if (!patterns || !patterns.length) return false; /* an absent entry list
     exempts nothing — makeMatcher semantics are include-empty-matches-all */
  var matcher = fsx.makeMatcher(patterns, []);
  return matcher(rel);
}

/* opts: {root, include, exclude, entryFiles, includeTests, severities}.
   Returns {files, findings, census}. */
function analyze(opts) {
  var severities = opts.severities || { DC1: "error", DC2: "warn", DC3: "info" };
  /* Data-shaped severities refuse unknown keys loudly (a typo cannot
     silently disable a check — the encoding-gate precedent). */
  Object.keys(severities).forEach(function (k) {
    if (["DC1", "DC2", "DC3"].indexOf(k) === -1) {
      throw new Error("dead-code-analyzer: unknown severity key " + JSON.stringify(k) +
        " (allowed: DC1, DC2, DC3)");
    }
  });
  ["DC1", "DC2", "DC3"].forEach(function (k) {
    if (["error", "warn", "info", "off"].indexOf(severities[k]) === -1) {
      throw new Error("dead-code-analyzer: severity for " + k +
        " must be error|warn|info|off, got " + JSON.stringify(severities[k]));
    }
  });

  var matcher = fsx.makeMatcher(opts.include, opts.exclude);
  var allFiles = fsx.walkFiles(opts.root, { include: opts.include, exclude: opts.exclude }).filter(matcher);
  var posix = allFiles.map(function (rel) { return rel.split(path.sep).join("/"); });
  var testMatcher = fsx.makeMatcher(["**/*.test.js", "**/tests/**", "**/test/**"], []);

  var graph = graphLib.buildModuleGraph({ root: opts.root, include: opts.include, exclude: opts.exclude });
  var requiredBy = {};
  Object.keys(graph.edges).forEach(function (from) {
    graph.edges[from].forEach(function (to) { requiredBy[to] = true; });
  });

  /* Usage corpus: the files whose contents count as usage EVIDENCE.
     includeTests off removes test files from this corpus only — the
     checked set below stays the whole scan. */
  var maskedByFile = {};
  var consumerFiles = posix.filter(function (rel) {
    if (opts.includeTests === false && testMatcher(rel)) return false;
    return true;
  });

  /* One read per file, one export-surface parse per file (the
     duplication-gate contents-memo pattern): the mask pass, DC1, and DC3
     all draw from these two memos; an unreadable file memos as null. */
  var textByFile = {};
  var surfaceByFile = {};
  function textOf(rel) {
    if (!Object.prototype.hasOwnProperty.call(textByFile, rel)) {
      try {
        textByFile[rel] = fs.readFileSync(path.join(opts.root, rel), "utf8");
      } catch (e) {
        /* no-silent-catch: unreadable files memo as null, skipped below */
        textByFile[rel] = null;
      }
    }
    return textByFile[rel];
  }
  function surfaceOf(rel) {
    if (!Object.prototype.hasOwnProperty.call(surfaceByFile, rel)) {
      var text = textOf(rel);
      surfaceByFile[rel] = text === null ? null : surfaceLib.exportNames(text);
    }
    return surfaceByFile[rel];
  }
  /* Mask EVERY scanned file (drawing from the textOf memo — still one
     read and one mask per file): DC1 and DC3 check test files even when
     includeTests is off; consumerFiles narrows usage evidence, never the
     checked set. An unreadable file memos as null and is skipped below. */
  posix.forEach(function (rel) {
    var text = textOf(rel);
    maskedByFile[rel] = text === null ? null : refLib.scanJsMasks(text).masked;
  });

  var findings = [];
  var census = { exportsChecked: 0, filesChecked: 0, functionsChecked: 0, entries: 0 };

  /* Entry census is DC1-independent: the pass summary reports how many
     scanned files the entry globs exempt even when DC1 is off. */
  posix.forEach(function (rel) {
    if (matchesAny(rel, opts.entryFiles)) census.entries++;
  });

  function tokenUsedElsewhere(name, ownFile) {
    var probe = new RegExp("(?:[^\\w$]|^)" + name.replace(/[$]/g, "\\$") + "(?![\\w$])");
    for (var i = 0; i < consumerFiles.length; i++) {
      var rel = consumerFiles[i];
      if (rel === ownFile) continue;
      var masked = maskedByFile[rel];
      if (masked && probe.test(masked)) return true;
    }
    return false;
  }

  /* DC1: dead exports (entry files exempt). Own-file usage NEVER counts —
     the definition line itself carries the token, and a surface only its
     own module touches is still dead surface (no external consumer);
     usage is grep'd across OTHER files. */
  if (severities.DC1 !== "off") {
    posix.forEach(function (rel) {
      if (matchesAny(rel, opts.entryFiles)) return;
      var masked = maskedByFile[rel];
      if (!masked) return;
      var ex = surfaceOf(rel);
      if (!ex || ex.parseError) return; /* unparseable files are syntax-gate's */
      census.exportsChecked += ex.names.length;
      ex.names.forEach(function (name) {
        if (name === "__default") return;
        if (!tokenUsedElsewhere(name, rel)) {
          findings.push({
            type: "dead-code", checkId: "DC1", severity: severities.DC1, file: rel, line: 0,
            evidence: 'export "' + name + '" consumed by no other file',
            verdict: "dead export — defined surface nothing consumes"
          });
        }
      });
    });
  }

  /* DC2: orphan files (never required, not entries). */
  if (severities.DC2 !== "off") {
    census.filesChecked = posix.length;
    posix.forEach(function (rel) {
      if (matchesAny(rel, opts.entryFiles)) return;
      if (requiredBy[rel]) return;
      findings.push({
        type: "dead-code", checkId: "DC2", severity: severities.DC2, file: rel, line: 0,
        evidence: "no scanned file requires this module and it is not an entry",
        verdict: "orphan file — dead weight on the tree"
      });
    });
  }

  /* DC3: dead local top-level functions (not exported, called nowhere). */
  if (severities.DC3 !== "off") {
    posix.forEach(function (rel) {
      var masked = maskedByFile[rel];
      if (!masked) return;
      var fnRe = /^function\s+([A-Za-z_$][\w$]*)\s*\(/gm;
      var ex = surfaceOf(rel);
      if (!ex) return;
      var m;
      while ((m = fnRe.exec(masked)) !== null) {
        var name = m[1];
        census.functionsChecked++;
        if (ex.names.indexOf(name) !== -1) continue; /* exported: DC1's domain */
        if (usedInOwnFileBeyondDeclaration(masked, name)) continue;
        if (tokenUsedElsewhere(name, rel)) continue;
        findings.push({
          type: "dead-code", checkId: "DC3", severity: severities.DC3, file: rel,
          line: fsx.lineOfIndex(masked, m.index),
          evidence: "function " + name + " declared, called nowhere",
          verdict: "dead local function"
        });
      }
    });
  }

  findings.sort(function (a, b) {
    if (a.file !== b.file) return a.file < b.file ? -1 : 1;
    return a.checkId < b.checkId ? -1 : 1;
  });
  return { files: posix.length, findings: findings, census: census, graph: graph };
}

/* Called somewhere in the own file beyond the declaration itself? A single
   occurrence is the declaration; two or more means a call site exists. */
function usedInOwnFileBeyondDeclaration(masked, name) {
  var probe = new RegExp("(?:[^\\w$]|^)" + name.replace(/[$]/g, "\\$") + "(?![\\w$])", "g");
  var count = 0;
  while (probe.exec(masked) !== null) {
    count++;
    if (count >= 2) return true;
  }
  return false;
}

module.exports = {
  analyze: analyze
};
