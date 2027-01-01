"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/silent-catch-checker/lib.js — no silent catches.

   Built on the
   canonical AST parse instead of brace-matching: every CatchClause node
   is found structurally (both `catch (e) {}` and the ES2019 bindingless
   `catch {}`), so a string literal containing the word "catch" or a
   nested object literal can never fabricate or truncate a block.

   Checks (severities as data):
     SC1 EMPTY_CATCH      (error) — the catch body is empty or comment-only
     SC2 UNLOGGED_CATCH   (warn)  — statements but no log/rethrow/acceptable
                                     swallow pattern

   "Logging" and "acceptable swallow" are configurable pattern families
   (regex data in config.json — the project's vocabulary, not the tool's).
   Suppression: a comment carrying "catch-ok: SC1"/"catch-ok: SC2" on the
   catch's own line (or the line above) silences that finding — the same
   boundary-suppression grammar as the reference gate.
   ───────────────────────────────────────────────────────────────────────────── */

var fs = require("fs");
var path = require("path");
var fsx = require("../../../core/services.js");
var syntaxLib = require("../syntax-gate/lib.js");
var lintLib = require("../lint-gate/lib.js");

/* Severities as data (the header-lint/encoding-gate precedent): the
   shipped table is the defaults; a partial map from config overrides it
   per checkId. READ keeps the shared error policy. */
var DEFAULT_SEVERITIES = { SC1: "error", SC2: "warn" };

function severityOf(table, checkId) {
  var chosen = table && table[checkId];
  return chosen || DEFAULT_SEVERITIES[checkId] || "warn";
}

function toRe(pattern, where) {
  try {
    return new RegExp(pattern);
  } catch (e) {
    throw new Error("silent-catch-checker: invalid " + where + " pattern " +
      JSON.stringify(pattern) + ": " + e.message);
  }
}

/* Normalize the pattern families from config data. */
function normalizePatterns(raw, where) {
  var out = [];
  (Array.isArray(raw) ? raw : []).forEach(function (p) {
    if (typeof p !== "string" || !p) {
      throw new Error("silent-catch-checker: " + where +
        " entries must be non-empty regex strings");
    }
    out.push(toRe(p, where));
  });
  return out;
}

/* lineOfIndex via the shared offset belt, computed once per file. */
function makeLoc(content) {
  var lineOffsets = [];
  for (var i = 0; i < content.length; i++) {
    if (content.charAt(i) === "\n") lineOffsets.push(i);
  }
  return function (pos) {
    var lo = 0;
    var hi = lineOffsets.length;
    while (lo < hi) {
      var mid = (lo + hi) >> 1;
      if (lineOffsets[mid] < pos) lo = mid + 1;
      else hi = mid;
    }
    return lo + 1;
  };
}

/* Comment-stripped view of a catch body (comment-only bodies are SC1). */
function stripCommentsFromBody(text) {
  return text.replace(/\/\*[\s\S]*?\*\//g, " ").replace(/\/\/[^\n]*/g, " ");
}

/* "catch-ok: SC1" (or SC2) on the catch line or the line above. */
function suppressed(lines, line, checkId) {
  var probe = new RegExp("catch-ok:\\s*" + checkId + "(?![\\w-])");
  var windowText = (lines[line - 2] || "") + " " + (lines[line - 1] || "");
  return probe.test(windowText);
}

/* One file's content. opts: {file, content, logPatterns, swallowPatterns,
   severities} — patterns are ALREADY compiled (normalizePatterns output);
   severities is the optional {SC1: "error", SC2: "warn"} data table. */
function analyzeContent(opts) {
  var content = opts.content;
  var findings = [];
  var ast;
  try {
    ast = syntaxLib.parseContent(content);
  } catch (e) {
    /* A file that does not parse is syntax-gate's finding, not ours. */
    return findings;
  }
  var loc = makeLoc(content);
  var lines = content.split("\n");
  lintLib.walkAst(ast, function (n) {
    if (n.type !== "CatchClause") return;
    var bodyNodes = n.body && n.body.body ? n.body.body : [];
    var line = loc(n.start);
    var bodyText = content.slice(n.body.start + 1, n.body.end - 1);
    /* The codebase's own convention for intentional catches: a comment
       carrying "no-silent-catch: <reason>" documents the swallow where it
       happens. */
    if (/no-silent-catch:/.test(bodyText)) return;
    var code = stripCommentsFromBody(bodyText).trim();
    var checkId;
    if (bodyNodes.length === 0 || code === "") {
      checkId = "SC1";
    } else {
      var logged = opts.logPatterns.some(function (re) { return re.test(bodyText); });
      if (logged) return;
      var swallowed = opts.swallowPatterns.some(function (re) { return re.test(code); });
      if (swallowed) return;
      checkId = "SC2";
    }
    if (suppressed(lines, line, checkId)) return;
    var evidence = code
      ? code.split("\n").map(function (l) { return l.trim(); }).filter(Boolean).join(" ")
      : "(empty catch body)";
    if (evidence.length > 90) evidence = evidence.slice(0, 87) + "…";
    findings.push({
      type: "silent-catch", checkId: checkId, severity: severityOf(opts.severities, checkId),
      file: opts.file, line: line, symbol: "catch {}",
      evidence: evidence,
      verdict: checkId === "SC1"
        ? "empty catch — the error is silently swallowed"
        : "catch body has statements but no log/rethrow/acceptable swallow"
    });
  });
  return findings;
}

/* Full scan: {files, findings}. */
function scanFiles(opts) {
  var matcher = fsx.makeMatcher(opts.include, opts.exclude);
  var files = fsx.walkFiles(opts.root, { include: opts.include, exclude: opts.exclude }).filter(matcher);
  var findings = [];
  var logPatterns = normalizePatterns(opts.logPatterns, "logPatterns");
  var swallowPatterns = normalizePatterns(opts.swallowPatterns, "swallowPatterns");
  files.forEach(function (rel) {
    var abs = path.join(opts.root, rel);
    var content;
    try {
      content = fs.readFileSync(abs, "utf8");
    } catch (e) {
      findings.push({
        type: "silent-catch", checkId: "READ", severity: "error", file: rel, line: 0,
        evidence: "file could not be read (" + e.message + ")", verdict: "unreadable"
      });
      return;
    }
    findings = findings.concat(analyzeContent({
      file: rel, content: content,
      logPatterns: logPatterns, swallowPatterns: swallowPatterns, severities: opts.severities
    }));
  });
  return { files: files.length, findings: findings };
}

module.exports = {
  analyzeContent: analyzeContent,
  scanFiles: scanFiles,
  normalizePatterns: normalizePatterns
};
