"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/syntax-gate/lib.js — every scanned file must parse.

   Semantics:
   - one in-process acorn parse per file (the vendored upstream dist in
     qa/vendor/acorn.js — no per-file subprocess, no node --check spawns);
   - parse options accept BOTH CommonJS and ESM shape (module source type
     with return/import-export/await relaxations), so a project may mix
     module and script files freely;
   - a parse failure is re-read and re-parsed ONCE: a real syntax error
     fails identically twice, a file caught mid-write by a concurrent
     writer parses clean on the immediate second attempt (torn-read
     debounce — the gate stays strict for real errors, tolerant of races);
   - ENOENT between walk and read means the file left the tree: counted
     honestly in the summary (skipped), never a finding; ANY other read
     error (EACCES, EISDIR, EPERM, ...) is an error-severity finding
     (SY2 — unreadable), never a silent vanish.

   A parse failure is an error-severity finding — a broken file can never
   be a silent green (findings shape: SY1; unreadable: SY2).
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var fsx = require("../../../core/services.js");
var acorn = require("../../../vendor/acorn.js");

/* Strip a leading shebang line, preserving line numbers: the bytes of
   the #! line become a // comment of the same length. acorn has no
   shebang option; Node itself strips them before parsing. Canonical home
   for this helper — the lint engine and the mutation tester consume the
   same function (one implementation, three parsers, never three
   drifting copies). */
function stripShebang(content) {
  if (content.charCodeAt(0) === 0x23 && content.charCodeAt(1) === 0x21) {
    var nl = content.indexOf("\n");
    var len = nl === -1 ? content.length : nl;
    return "//" + content.slice(2, len) + content.slice(len);
  }
  return content;
}

var PARSE_OPTIONS = {
  ecmaVersion: 2022,
  sourceType: "module",
  allowReturnOutsideFunction: true,
  allowImportExportEverywhere: true,
  allowAwaitOutsideFunction: true
};

/* Canonical JS parse for every gate: shebang stripped, both CommonJS and
   ESM shapes accepted. The lint engine and the mutation tester call this
   (one parse contract, three consumers — the options can never drift). */
function parseContent(content, onInsertedSemicolon) {
  return acorn.parse(stripShebang(content), {
    ecmaVersion: PARSE_OPTIONS.ecmaVersion,
    sourceType: PARSE_OPTIONS.sourceType,
    allowReturnOutsideFunction: PARSE_OPTIONS.allowReturnOutsideFunction,
    allowImportExportEverywhere: PARSE_OPTIONS.allowImportExportEverywhere,
    allowAwaitOutsideFunction: PARSE_OPTIONS.allowAwaitOutsideFunction,
    onInsertedSemicolon: onInsertedSemicolon
  });
}

/* One read attempt. Separates READ races (code set, readError carries the
   errno string) from parse verdicts (ok or the acorn error + line). */
function readForCheck(file) {
  try {
    return { code: fsx.readFileCached(file) };
  } catch (e) {
    return { readError: e.code === "ENOENT" ? "ENOENT" : String(e.code || e.message) };
  }
}

function parseWithAcorn(file) {
  var read = readForCheck(file);
  if (read.readError) return read;
  try {
    parseContent(read.code);
    return { ok: true };
  } catch (e) {
    var line = 0;
    if (e && e.loc && typeof e.loc.line === "number") line = e.loc.line;
    return { ok: false, error: e.message || "syntax error", line: line };
  }
}

/* One file verdict, with the torn-read debounce. Only ENOENT vanishes
   (counted, never a finding); any other read error is an unreadable
   verdict — a loud SY2 finding. A parse failure that reproduces on the
   second read is a finding. */
function checkFile(file) {
  var first = parseWithAcorn(file);
  if (first.ok) return { ok: true };
  var second = parseWithAcorn(file);
  if (second.ok) return { ok: true, tolerated: true };
  if (first.readError === "ENOENT" || second.readError === "ENOENT") return { ok: true, skipped: true };
  if (first.readError || second.readError) {
    return { ok: false, unreadable: first.readError || second.readError };
  }
  return { ok: false, error: second.error, line: second.line };
}

/* Full scan of the matched set. Returns per-file findings plus honest
   counters (tolerated races, vanished files, unreadable files, files that
   parsed clean — a failed parse is a finding and never counts as parsed). */
function scanFiles(opts) {
  var matcher = fsx.makeMatcher(opts.include, opts.exclude);
  var files = fsx.walkFiles(opts.root, { include: opts.include, exclude: opts.exclude }).filter(matcher);
  var findings = [];
  var parsed = 0;
  var tolerated = 0;
  var skipped = 0;
  var unreadable = 0;
  files.forEach(function (rel) {
    var abs = path.join(opts.root, rel);
    var v = checkFile(abs);
    if (v.ok) {
      if (v.tolerated) tolerated++;
      else if (v.skipped) skipped++;
      else parsed++;
      return;
    }
    if (v.unreadable !== undefined) {
      unreadable++;
      findings.push({
        type: "syntax",
        checkId: "SY2",
        severity: "error",
        file: rel,
        line: 0,
        evidence: "unreadable (" + v.unreadable + ")",
        verdict: "unreadable"
      });
      return;
    }
    findings.push({
      type: "syntax",
      checkId: "SY1",
      severity: "error",
      file: rel,
      line: v.line || 0,
      evidence: String(v.error),
      verdict: "does not parse"
    });
  });
  return {
    files: files.length, parsed: parsed, failed: findings.length,
    tolerated: tolerated, skipped: skipped, unreadable: unreadable,
    findings: findings
  };
}

module.exports = {
  parseContent: parseContent,
  checkFile: checkFile,
  scanFiles: scanFiles
};
