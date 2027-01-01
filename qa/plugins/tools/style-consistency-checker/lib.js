"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/style-consistency-checker/lib.js — style drift core.

   Built on the shared
   two-view scan belt: every line predicate below runs on the CODE view
   (comments AND string contents blanked, quotes kept), so a snake_case
   word inside a string or comment can never fire and the
   hand-rolled "line has no quotes / not a comment" guards become
   structural. The views are offset-aligned — code lines and raw lines
   carry identical line numbers.

   Checks (severities as data):
     S1 DECL_MIX            (warn) — a var file with stray let/const lines,
                                     the let/const count below esMixRatio of
                                     the var count (a leak, not a migration)
     S2 TEMPLATE_CONCAT_MIX (info) — template literals and + concat in one
                                     file
     S4 NAMING              (warn) — a snake_case word in a declaration
                                     position

   S4 keeps the false-positive guards (they retired a first
   attempt with a 100% false-positive rate): the word must sit on a line
   that looks like a declaration or assignment (a var|let|const|function
   keyword or an = present), must NOT be preceded by "." (property
   access), must NOT sit after the = on its line (RHS — likely a property
   being assigned), and must not be a configured naming exception.
   Suppression: a comment carrying "style-ok: S4" on the finding's line
   or the line above; the file-level S1/S2 findings read the same marker
   window across lines 1-2.
   ───────────────────────────────────────────────────────────────────────────── */

var fs = require("fs");
var path = require("path");
var fsx = require("../../../core/services.js");
var refLib = require("../reference-gate/lib.js");

var KNOWN_CHECKS = ["S1", "S2", "S4"];
var DEFAULT_SEVERITIES = { S1: "warn", S2: "info", S4: "warn" };
var VAR_LINE_RE = /\bvar\s/;
var LET_LINE_RE = /\blet\s/;
var CONST_LINE_RE = /\bconst\s/;
var DECL_LINE_RE = /\b(?:var|let|const|function)\s/;
var CONCAT_LINE_RE = /\+.*["'].*["']|["'].*["'].*\+/;
var SNAKE_RE = /\b[a-z]+_[a-z]+\b/g;

/* "style-ok: S4" (or S1/S2) on the finding's line or the line above.
   The probe runs against the ORIGINAL lines: the code view blanks
   comments, so the marker itself would be invisible there. File-level
   findings call this with line 2 — that window covers lines 1-2. */
function suppressed(rawLines, line, checkId) {
  var probe = new RegExp("style-ok:\\s*" + checkId + "(?![\\w-])");
  var windowText = (rawLines[line - 2] || "") + " " + (rawLines[line - 1] || "");
  return probe.test(windowText);
}

/* Partial severity maps fall back to the shipped defaults. */
function resolveSeverities(severities) {
  var out = {};
  KNOWN_CHECKS.forEach(function (id) {
    out[id] = (severities && severities[id]) || DEFAULT_SEVERITIES[id];
  });
  return out;
}

/* Config boundary, called from the plugin's run top (right before the
   scan): loud refusal — a typo can never silently disable a check or
   bend the ratio. */
function validateConfig(cfg) {
  var c = cfg || {};
  if (typeof c.esMixRatio !== "number" || !isFinite(c.esMixRatio) ||
      c.esMixRatio <= 0 || c.esMixRatio > 1) {
    throw new Error("style-consistency-checker.config.esMixRatio must be a finite number" +
      " in (0, 1], got: " + JSON.stringify(c.esMixRatio));
  }
  var sevs = c.severities || {};
  if (typeof sevs !== "object" || Array.isArray(sevs) || !sevs) {
    throw new Error("style-consistency-checker.config.severities must be an object");
  }
  Object.keys(sevs).forEach(function (k) {
    if (KNOWN_CHECKS.indexOf(k) === -1) {
      throw new Error("style-consistency-checker.config.severities key must be one of " +
        KNOWN_CHECKS.join("|") + ", got: " + JSON.stringify(k));
    }
    fsx.assertOneOf(sevs[k], ["error", "warn", "info"],
      "style-consistency-checker.config.severities." + k);
  });
  var ex = c.namingExceptions || [];
  if (!Array.isArray(ex)) {
    throw new Error("style-consistency-checker.config.namingExceptions must be an array");
  }
  ex.forEach(function (w) {
    if (typeof w !== "string" || !w) {
      throw new Error("style-consistency-checker.config.namingExceptions entries must" +
        " be non-empty strings");
    }
  });
  return true;
}

/* One file's content. opts: {file, content, esMixRatio, namingExceptions,
   severities} — pure: everything is derived from opts, nothing is read. */
function analyzeContent(opts) {
  var content = opts.content;
  var violations = [];
  var ratio = typeof opts.esMixRatio === "number" ? opts.esMixRatio : 0.2;
  var exceptions = opts.namingExceptions || [];
  var sevs = resolveSeverities(opts.severities);

  /* The key universalization: line analysis on the code view. */
  var code = refLib.scanJsMasks(content).code;
  var codeLines = code.split("\n");
  var rawLines = content.split("\n");

  var varLines = 0;
  var letLines = 0;
  var hasTemplate = false;
  var hasConcat = false;

  for (var i = 0; i < codeLines.length; i++) {
    var line = codeLines[i];
    var lineNum = i + 1;
    if (VAR_LINE_RE.test(line)) varLines++;
    if (LET_LINE_RE.test(line) || CONST_LINE_RE.test(line)) letLines++;
    if (line.indexOf("`") !== -1) hasTemplate = true;
    if (CONCAT_LINE_RE.test(line)) hasConcat = true;

    var eqIdx = line.indexOf("=");
    SNAKE_RE.lastIndex = 0;
    var m;
    while ((m = SNAKE_RE.exec(line)) !== null) {
      var word = m[0];
      var at = m.index;
      /* Not a property access (obj.foo_bar) — the origin's first attempt
         flagged these and they were all it ever found. */
      if (at > 0 && line.charAt(at - 1) === ".") continue;
      /* The line must look like a declaration or an assignment — a bare
         mention in a call or condition names nothing this file chose. */
      if (!DECL_LINE_RE.test(line) && eqIdx === -1) continue;
      /* Not positioned after the = (RHS — likely an object property being
         assigned, e.g. x = { my_key: 1 }). */
      if (eqIdx !== -1 && at > eqIdx) continue;
      if (exceptions.indexOf(word) !== -1) continue;
      if (suppressed(rawLines, lineNum, "S4")) continue;
      violations.push({
        type: "style-consistency", checkId: "S4", severity: sevs.S4,
        file: opts.file, line: lineNum, symbol: word,
        evidence: "snake_case identifier '" + word + "' — convention is camelCase",
        verdict: "style-violation"
      });
    }
  }

  /* S1 — file-level: a var file with stray let/const below the ratio. */
  if (varLines > 0 && letLines > 0 && (letLines / varLines) < ratio) {
    if (!suppressed(rawLines, 2, "S1")) {
      violations.push({
        type: "style-consistency", checkId: "S1", severity: sevs.S1,
        file: opts.file, line: 1, symbol: "let/const in a var file",
        evidence: "File uses var (" + varLines + "x) with stray let/const (" + letLines +
          "x) — mixed declaration styles",
        verdict: "style-violation"
      });
    }
  }

  /* S2 — file-level: template literals and + concatenation in one file. */
  if (hasTemplate && hasConcat && !suppressed(rawLines, 2, "S2")) {
    violations.push({
      type: "style-consistency", checkId: "S2", severity: sevs.S2,
      file: opts.file, line: 1, symbol: "template + concat",
      evidence: "File uses both template literals and + string concatenation — " +
        "inconsistent style",
      verdict: "style-violation"
    });
  }
  return violations;
}

/* Full scan: {files, findings}. Unreadable files surface as READ findings —
   an unreadable file must never read as "clean". */
function scanFiles(opts) {
  var matcher = fsx.makeMatcher(opts.include, opts.exclude);
  var files = fsx.walkFiles(opts.root, { include: opts.include, exclude: opts.exclude })
    .filter(matcher);
  var findings = [];
  files.forEach(function (rel) {
    var abs = path.join(opts.root, rel);
    var content;
    try {
      content = fs.readFileSync(abs, "utf8");
    } catch (e) {
      findings.push({
        type: "style-consistency", checkId: "READ", severity: "error", file: rel,
        line: 0, evidence: "unreadable: " + e.message, verdict: "unreadable"
      });
      return;
    }
    findings = findings.concat(analyzeContent({
      file: rel, content: content,
      esMixRatio: opts.esMixRatio,
      namingExceptions: opts.namingExceptions,
      severities: opts.severities
    }));
  });
  return { files: files.length, findings: findings };
}

module.exports = {
  scanFiles: scanFiles,
  analyzeContent: analyzeContent,
  validateConfig: validateConfig
};
