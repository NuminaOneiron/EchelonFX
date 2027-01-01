"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/header-lint/lib.js — standardized header extraction.

   Pure content analysis. The
   header block is located after skipping leading blank lines (within the
   first 30 lines of the file), one shebang line, and any lines exactly
   matching the configured allowed prefixes (the "use strict"
   convention). The block comment is then collected (up to 50 lines; only
   a real closing sequence terminates it — a star, a space, and a slash
   is header text, not a terminator) with JSDoc stars stripped per line.

   Checks (severities as data):
     HL1 READ                          (error) — file could not be read
     HL2 LINE_COMMENT_INSTEAD_OF_BLOCK (error) — first significant line
                                          is a // line comment
     HL3 MISSING_HEADER                (error) — no block comment header
     HL4 MISSING_PATH                  (error) — the path is never
                                          mentioned in the header
     HL5 MISSING_DESCRIPTION           (error) — no line with enough
                                          content past the path mentions
     HL6 FORBIDDEN_MARKER              (error) — a configured marker in
                                          the header block

   Path acceptance and description skipping: the
   forward-slash relPath, its backslash variant, the basename with
   extension, or the bare stem all count as a path mention; empty lines,
   lines carrying the path, bare basename lines, the parent-dir line,
   and full-width section dividers never count as descriptions. The gate
   fails on any finding — severity data shapes the report, not the verdict.
   ───────────────────────────────────────────────────────────────────────────── */

var fs = require("fs");
var path = require("path");
var fsx = require("../../../core/services.js");

/* Defaults for direct lib calls; the plugin always passes config data. */
var DEFAULT_PREFIXES = ['"use strict";'];
var DEFAULT_MARKERS = ["TODO", "FIXME", "HACK", "XXX"];
var DEFAULT_MIN_CONTENT = 10;
var DEFAULT_SEVERITIES = {
  HL1: "error", HL2: "error", HL3: "error",
  HL4: "error", HL5: "error", HL6: "error"
};

function severityFor(severities, checkId) {
  var s = severities && severities[checkId];
  return s || DEFAULT_SEVERITIES[checkId] || "error";
}

/* Extract the header block. Pure: content in, structure out — the result
   carries header text with delimiters and stars stripped, the first
   significant line, and the two booleans. */
function extractHeader(content, allowedPrefixes) {
  var prefixes = Array.isArray(allowedPrefixes) ? allowedPrefixes : DEFAULT_PREFIXES;
  var lines = content.split("\n");
  var idx = 0;
  var shebangSeen = false;
  while (idx < lines.length && idx < 30) {
    var probe = lines[idx].trim();
    if (probe === "") {
      idx++;
    } else if (!shebangSeen && probe.indexOf("#!") === 0) {
      shebangSeen = true;
      idx++;
    } else if (prefixes.indexOf(probe) !== -1) {
      idx++;
    } else {
      break;
    }
  }
  if (idx >= lines.length || idx >= 30) {
    return { header: null, firstLine: "", hasBlockComment: false, hasLineComment: false };
  }
  var firstLine = lines[idx].trim();
  var hasBlockComment = firstLine.indexOf("/*") === 0;
  var hasLineComment = firstLine.indexOf("//") === 0;
  if (!hasBlockComment) {
    return {
      header: null,
      firstLine: firstLine,
      hasBlockComment: false,
      hasLineComment: hasLineComment
    };
  }
  var blockLines = [];
  for (var j = idx; j < lines.length && j < idx + 50; j++) {
    blockLines.push(lines[j]);
    if (lines[j].indexOf("*/") !== -1) {
      break;
    }
  }
  var rawBlock = blockLines.join("\n");
  var header = rawBlock.replace(/^\/\*/, "").replace(/\*\/\s*$/, "").trim();
  header = header.split("\n").map(function (l) {
    return l.replace(/^\s*\*/, "").trim();
  }).filter(function (l) {
    return l.length > 0;
  }).join("\n");
  return { header: header, firstLine: firstLine, hasBlockComment: true, hasLineComment: false };
}

/* One file's content → findings. Pure: {file, content, allowedPrefixes,
   forbiddenMarkers, minContentLen, severities} in, findings out. The
   file value is the scan-relative forward-slash path; the caller
   computes it. All header findings sit on line 1 with the basename as
   the symbol. */
function analyzeContent(opts) {
  var rel = opts.file;
  var findings = [];
  var result = extractHeader(opts.content, opts.allowedPrefixes);
  var base = rel.slice(rel.lastIndexOf("/") + 1);
  var stem = base.replace(/\.(js|mjs|cjs)$/, "");
  var backRel = rel.replace(/\//g, "\\");
  var tail2 = rel.split("/").slice(-2).join("/");
  var markers = Array.isArray(opts.forbiddenMarkers) ? opts.forbiddenMarkers : DEFAULT_MARKERS;
  var minLen = typeof opts.minContentLen === "number" ? opts.minContentLen : DEFAULT_MIN_CONTENT;

  if (!result.hasBlockComment) {
    var id = result.hasLineComment ? "HL2" : "HL3";
    var why = result.hasLineComment
      ? "first significant line is a // line comment — expected a block comment header"
      : "file has no block comment header — expected a path and a purpose line";
    findings.push({
      type: "header-lint", checkId: id, severity: severityFor(opts.severities, id),
      file: rel, line: 1, symbol: base, evidence: why, verdict: "style-violation"
    });
    return findings;
  }

  var header = result.header || "";
  var issues = [];

  /* HL4: the acceptance list — relPath, backslash variant, basename with
     extension, or bare stem. */
  if (header.indexOf(rel) === -1 && header.indexOf(backRel) === -1 &&
      header.indexOf(base) === -1 && header.indexOf(stem) === -1) {
    issues.push({
      checkId: "HL4",
      evidence: "header does not mention the file path or basename (expected: " + rel + ")"
    });
  }

  /* HL5: at least one line with minLen chars that is not path furniture. */
  var hasDescription = false;
  var headerLines = header.split("\n");
  for (var h = 0; h < headerLines.length; h++) {
    var line = headerLines[h].trim();
    if (line.length === 0) continue;
    if (line.indexOf(rel) !== -1 || line.indexOf(backRel) !== -1) continue;
    if (line === base || line === stem || line === tail2) continue;
    /* A PURE divider line (dashes only, no trailing space) is furniture
       too — the dashed-with-content rule below requires whitespace after
       the dash run and would otherwise count a closing ruler as the
       purpose description. */
    if (/^[─━]+$/.test(line)) continue;
    if (/^[─━]+\s/.test(line) && /[─━]+$/.test(line)) continue;
    if (line.length >= minLen) {
      hasDescription = true;
      break;
    }
  }
  if (!hasDescription) {
    issues.push({
      checkId: "HL5",
      evidence: "header has no purpose description (at least " + minLen +
        " chars beyond the path)"
    });
  }

  /* HL6: one finding per configured marker present in the header. */
  for (var m = 0; m < markers.length; m++) {
    if (markers[m] && header.indexOf(markers[m]) !== -1) {
      issues.push({
        checkId: "HL6",
        evidence: "header contains '" + markers[m] + "' marker"
      });
    }
  }

  for (var k = 0; k < issues.length; k++) {
    findings.push({
      type: "header-lint", checkId: issues[k].checkId,
      severity: severityFor(opts.severities, issues[k].checkId),
      file: rel, line: 1, symbol: base,
      evidence: issues[k].evidence, verdict: "style-violation"
    });
  }
  return findings;
}

/* Full scan: {files, findings}. Read failures surface as HL1 findings —
   an unreadable file must never read as clean (the READ-finding policy
   every gate shares). */
function scanFiles(opts) {
  var matcher = fsx.makeMatcher(opts.include, opts.exclude);
  var found = fsx.walkFiles(opts.root, { include: opts.include, exclude: opts.exclude }).filter(matcher);
  var findings = [];
  found.forEach(function (rel) {
    var abs = path.join(opts.root, rel);
    var src;
    try {
      src = fs.readFileSync(abs, "utf8");
    } catch (e) {
      /* no-silent-catch: unreadable files surface as the HL1 finding */
      findings.push({
        type: "header-lint", checkId: "HL1", severity: severityFor(opts.severities, "HL1"),
        file: rel, line: 0,
        evidence: "file unreadable (" + e.message + ")", verdict: "unreadable"
      });
      return;
    }
    var more = analyzeContent({
      file: path.relative(opts.root, abs).split(path.sep).join("/"),
      content: src,
      allowedPrefixes: opts.allowedPrefixes,
      forbiddenMarkers: opts.forbiddenMarkers,
      minContentLen: opts.minContentLen,
      severities: opts.severities
    });
    findings = findings.concat(more);
  });
  return { files: found.length, findings: findings };
}

module.exports = {
  scanFiles: scanFiles,
  analyzeContent: analyzeContent
};
