"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/duplication-gate/lib.js — structural duplication core.

   Mechanism:
   - comment-masked source (the reference-gate lib owns the canonical
     masker — one implementation, two consumers, never two drifting
     copies);
   - line normalization: trim, strip semicolons, collapse whitespace,
     single to double quotes; identifiers stay case-sensitive;
   - empty normalized lines are skipped (they create false matches);
   - rolling N-line windows hashed into a map; hash hits are VERIFIED
     against the window text (a hash collision is never a finding);
   - cross-file duplicates report at the default threshold; same-file
     internal duplicates only at minInternal (a repeated helper inside
     one file is ordinary factoring, a cross-file copy is drift);
   - longer blocks subsume shorter ones starting inside their span;
   - a comment carrying "dup-ok" on the finding's start line suppresses
     that finding (suppression is a code review
     decision, expressed in the code it covers).
   ───────────────────────────────────────────────────────────────────────────── */

var fs = require("fs");
var path = require("path");
var fsx = require("../../../core/services.js");
var refLib = require("../reference-gate/lib.js");

function maskComments(content) {
  return refLib.maskComments(content);
}

/* Normalize one line for comparison. Does NOT lowercase — JS identifiers
   are case-sensitive; "var Foo" and "var foo" are different variables. */
function normalizeLine(line) {
  if (!line) return "";
  var s = line.trim();
  s = s.replace(/;/g, "");
  s = s.replace(/\s+/g, " ");
  s = s.replace(/'/g, '"');
  return s;
}

/* Normalize a whole file: masked, split, empties skipped. Each entry keeps
   its 1-based source line number and the raw line for evidence text. */
function normalizeFile(code) {
  var stripped = maskComments(code);
  var lines = stripped.split("\n");
  var result = [];
  for (var i = 0; i < lines.length; i++) {
    var normalized = normalizeLine(lines[i]);
    if (normalized === "") continue;
    result.push({ raw: lines[i].replace(/^\s+/, ""), normalized: normalized, lineNum: i + 1 });
  }
  return result;
}

/* Simple 31-bit hash for window comparison (verified after hit — a
   collision is grouped apart, never a finding). */
function hashString(s) {
  var hash = 0;
  for (var i = 0; i < s.length; i++) {
    hash = ((hash << 5) - hash + s.charCodeAt(i)) | 0;
  }
  return hash;
}

/* Build the hash -> window list map over all files. contents (optional)
   is a rel -> pre-read source map — each file is read exactly once per
   scan even when two passes need its text. */
function buildWindowMap(files, threshold, root, contents) {
  var windowMap = {};
  for (var fi = 0; fi < files.length; fi++) {
    var abs = files[fi];
    var rel = path.relative(root, abs).replace(/\\/g, "/");
    var code = contents && contents[rel] !== undefined ? contents[rel] : fs.readFileSync(abs, "utf8");
    var normalized = normalizeFile(code);
    for (var i = 0; i <= normalized.length - threshold; i++) {
      var parts = [];
      for (var j = 0; j < threshold; j++) parts.push(normalized[i + j].normalized);
      var windowStr = parts.join("\n") + "\n";
      var hash = hashString(windowStr);
      if (!windowMap[hash]) windowMap[hash] = [];
      windowMap[hash].push({
        file: rel,
        lineNum: normalized[i].lineNum,
        lines: normalized.slice(i, i + threshold),
        windowStr: windowStr,
        rawLine: normalized[i].raw
      });
    }
  }
  return windowMap;
}

/* Was the finding suppressed by a dup-ok comment on its start line?
   fileComments: map rel -> array of comment texts with their line. */
function isSuppressed(allowComments, rel, lineNum) {
  var list = allowComments[rel] || [];
  for (var i = 0; i < list.length; i++) {
    if (list[i].line === lineNum && /(^|\s)dup-ok(\s|$|\*)/.test(list[i].text)) return true;
  }
  return false;
}

/* Find duplicates over the file set. opts: {files, threshold, minInternal,
   root, allowComments, contents}. Buckets with hash collisions are
   grouped by exact window text — one colliding window never hides real
   duplicates that share the bucket. Returns deduplicated (subsumption)
   findings. */
function findDuplicates(opts) {
  var findings = [];
  var windowMap = buildWindowMap(opts.files, opts.threshold, opts.root, opts.contents);

  Object.keys(windowMap).forEach(function (h) {
    var bucket = windowMap[h];
    if (bucket.length < 2) return;
    /* Group by exact window text: each group is evaluated on its own. */
    var groups = {};
    bucket.forEach(function (w) {
      (groups[w.windowStr] = groups[w.windowStr] || []).push(w);
    });
    Object.keys(groups).forEach(function (text) {
      var windows = groups[text];
      if (windows.length < 2) return; /* a lone colliding window is not a duplicate */

      var fileSet = {};
      for (var k = 0; k < windows.length; k++) fileSet[windows[k].file] = true;
      var fileCount = Object.keys(fileSet).length;

      /* Internal-only duplication counts only at the elevated threshold. */
      if (fileCount === 1 && opts.threshold < (opts.minInternal || 6)) return;

      var firstWindow = windows[0];
      if (isSuppressed(opts.allowComments || {}, firstWindow.file, firstWindow.lineNum)) return;

      var evidenceLines = firstWindow.lines.slice(0, 3).map(function (l) {
        return l.raw;
      }).join(" | ");
      findings.push({
        type: "duplication",
        checkId: "D1",
        severity: opts.severity || "warn",
        file: firstWindow.file,
        line: firstWindow.lineNum,
        symbol: opts.threshold + "-line block",
        evidence: "Duplicate " + opts.threshold + "-line block in " + windows.length +
          " place(s) across " + fileCount + " file(s): " + Object.keys(fileSet).sort().join(", ") +
          " — " + evidenceLines,
        verdict: "duplication",
        duplicates: windows.map(function (w) { return { file: w.file, line: w.lineNum }; })
      });
    });
  });

  /* Subsumption: a block's finding covers later findings inside its
     span, per file (a map of file -> seen ranges keeps the scan linear
     in the finding count instead of quadratic). */
  findings.sort(function (a, b) {
    if (a.file !== b.file) return a.file < b.file ? -1 : 1;
    return a.line - b.line;
  });
  var deduped = [];
  var seenByFile = {};
  for (var fi2 = 0; fi2 < findings.length; fi2++) {
    var f = findings[fi2];
    var seen = seenByFile[f.file] = seenByFile[f.file] || [];
    var isSubsumed = false;
    for (var si = 0; si < seen.length; si++) {
      if (f.line >= seen[si].line && f.line < seen[si].line + seen[si].span) {
        isSubsumed = true;
        break;
      }
    }
    if (!isSubsumed) {
      deduped.push(f);
      seen.push({ line: f.line, span: opts.threshold + 2 });
    }
  }
  return deduped;
}

/* Collect comments (for dup-ok suppression) per file. contents (optional)
   is the same pre-read rel -> source map — one read per file per scan. */
function collectComments(files, root, contents) {
  var out = {};
  files.forEach(function (abs) {
    var rel = path.relative(root, abs).replace(/\\/g, "/");
    var content;
    if (contents && contents[rel] !== undefined) {
      content = contents[rel];
    } else {
      try {
        content = fs.readFileSync(abs, "utf8");
      } catch (e) {
        return; /* no-silent-catch: unreadable files contribute no suppressions */
      }
    }
    out[rel] = refLib.extractJsComments(content);
  });
  return out;
}

/* Full scan. opts: {root, include, exclude, threshold, minInternal,
   severity}. Returns {files, findings}. Every file is read exactly once
   and its text shared by the suppression pass and the window pass. */
function scanFiles(opts) {
  var matcher = fsx.makeMatcher(opts.include, opts.exclude);
  var files = fsx.walkFiles(opts.root, { include: opts.include, exclude: opts.exclude })
    .filter(matcher).map(function (rel) { return path.join(opts.root, rel); });
  var contents = {};
  var unreadable = [];
  files.forEach(function (abs) {
    var rel = path.relative(opts.root, abs).replace(/\\/g, "/");
    try {
      contents[rel] = fs.readFileSync(abs, "utf8");
    } catch (e) {
      delete contents[rel];
      unreadable.push({
        type: "duplication", checkId: "READ", severity: "error", file: rel, line: 0,
        evidence: "file could not be read (" + e.message + ")", verdict: "unreadable"
      });
    }
  });
  var allowComments = collectComments(files, opts.root, contents);
  var findings = findDuplicates({
    files: files,
    threshold: opts.threshold,
    minInternal: opts.minInternal,
    root: opts.root,
    severity: opts.severity,
    allowComments: allowComments,
    contents: contents
  });
  return { files: files.length, findings: unreadable.concat(findings) };
}

module.exports = {
  scanFiles: scanFiles
};
