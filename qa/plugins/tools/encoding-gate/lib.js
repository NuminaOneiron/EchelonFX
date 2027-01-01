"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/encoding-gate/lib.js — byte-level encoding gate.

   Checks, all operating on raw bytes (never on a decoded string —
   decoding would already have replaced invalid sequences):
     E1 INVALID_UTF8  error   invalid UTF-8: bad leading byte, bad or
                              truncated continuation, overlong encoding,
                              UTF-16 surrogate halves, code points beyond
                              U+10FFFF (an incremental state machine)
     E2 BOM_DETECTED  error   the file starts with a UTF-16LE/UTF-16BE byte
                              order mark — a BOM that changes the byte width
                              is a convention break, not a style nit
     E3 CRLF          warn    CRLF line endings (per-file line-ending policy)
     E4 LONE_CR       warn    a CR not followed by LF
     E5 READ_ERROR    error   the file could not be read — an unreadable
                              file must never read as "clean" (zero findings
                              would be indistinguishable from a verified
                              clean file)
   Optional (governance vocabulary, OFF by default — adopting projects opt
   in per-project):
     E6 CJK_FULLWIDTH error   CJK/fullwidth code points present.
     E7 UTF8_BOM      warn    the file starts with a UTF-8 BOM (tolerated —
                              downstream tools read it as UTF-8 fine — but
                              reported so the convention break is visible;
                              harden via severity data when a project bans it)
     E8 JSON_MALFORMED error  a .json/.jsonl (or sniffed) payload does not
                              parse — malformed structured data is an error,
                              never a silent pass
     E9 XML_MALFORMED error   an .xml (or sniffed) document is not
                              well-formed.

   Severities: E3/E4/E7 are warnings by default; every severity is data
   (the plugin config), so a project may harden them.
   ───────────────────────────────────────────────────────────────────────────── */

var fs = require("fs");
var path = require("path");
var fsx = require("../../../core/services.js");

// ── E1: incremental UTF-8 validation state machine ──────────────────────────

function validateUtf8(buf) {
  var errors = [];
  var i = 0;
  var len = buf.length;
  while (i < len) {
    var byte = buf[i];
    if (byte < 0x80) {
      i++;
      continue;
    }
    var expectedBytes = 0;
    var minCodePoint = 0;
    if ((byte & 0xe0) === 0xc0) {
      expectedBytes = 2;
      minCodePoint = 0x80;
    } else if ((byte & 0xf0) === 0xe0) {
      expectedBytes = 3;
      minCodePoint = 0x800;
    } else if ((byte & 0xf8) === 0xf0) {
      expectedBytes = 4;
      minCodePoint = 0x10000;
    } else {
      /* invalid leading byte (bare continuation 10xxxxxx or 11111xxx) */
      errors.push({ offset: i, byte: byte });
      i++;
      continue;
    }
    if (i + expectedBytes > len) {
      errors.push({ offset: i, byte: byte }); /* truncated sequence at EOF */
      i++;
      continue;
    }
    var valid = true;
    var codePoint = byte & (0xff >> (expectedBytes + 1));
    for (var j = 1; j < expectedBytes; j++) {
      var cb = buf[i + j];
      if ((cb & 0xc0) !== 0x80) {
        valid = false;
        break;
      }
      codePoint = (codePoint << 6) | (cb & 0x3f);
    }
    if (!valid) {
      errors.push({ offset: i, byte: byte });
      i++;
      continue;
    }
    /* overlong encodings and surrogate halves (CESU-8) are invalid UTF-8 */
    if (codePoint < minCodePoint) {
      errors.push({ offset: i, byte: byte });
      i++;
      continue;
    }
    if (codePoint >= 0xd800 && codePoint <= 0xdfff) {
      errors.push({ offset: i, byte: byte });
      i++;
      continue;
    }
    if (codePoint > 0x10ffff) {
      errors.push({ offset: i, byte: byte });
      i++;
      continue;
    }
    i += expectedBytes;
  }
  return errors;
}

// ── E2/E7: BOM detection ─────────────────────────────────────────────────────

function detectBom(buf) {
  if (buf.length >= 3 && buf[0] === 0xef && buf[1] === 0xbb && buf[2] === 0xbf) return "utf8";
  if (buf.length >= 2 && buf[0] === 0xff && buf[1] === 0xfe) return "utf16le";
  if (buf.length >= 2 && buf[0] === 0xfe && buf[1] === 0xff) return "utf16be";
  return null;
}

// ── E8/E9: structured-format validation (bounded, deterministic) ────────────

/* JSON: whole-file parse; whitespace-only is clean (an empty payload is
   valid data at the byte level this gate owns). Returns null or an error
   {line, evidence}. */
function validateJsonContent(text) {
  if (text.trim().length === 0) return null;
  try {
    JSON.parse(text);
    return null;
  } catch (e) {
    var msg = String(e.message);
    /* V8: "Unexpected token x in JSON at position N" / "... at line L column C"
       (Node 20+ emits both shapes) — derive the line when the message has one. */
    var line = 1;
    var lm = /line (\d+)/.exec(msg);
    if (lm) line = parseInt(lm[1], 10);
    else {
      var pm = /position (\d+)/.exec(msg);
      if (pm) {
        var pos = parseInt(pm[1], 10);
        for (var i = 0; i < pos && i < text.length; i++) if (text.charAt(i) === "\n") line++;
      }
    }
    return { line: line, evidence: "JSON does not parse: " + msg };
  }
}

/* JSONL: every non-blank line is one JSON value. Blank lines are skipped
   (a trailing newline is the normal file terminator, not data). */
function validateJsonlContent(text) {
  var lines = text.split("\n");
  for (var i = 0; i < lines.length; i++) {
    var l = lines[i].replace(/\r$/, "");
    if (l.trim().length === 0) continue;
    try {
      JSON.parse(l);
    } catch (e) {
      return { line: i + 1, evidence: "JSONL line " + (i + 1) + " does not parse: " + e.message };
    }
  }
  return null;
}

/* XML well-formedness: an iterative, bounded tokenizer — elements, self-
   closing tags, attributes, comments, CDATA, processing instructions,
   DOCTYPE (with internal subset), entity references, and a depth cap.
   No DTD validation, no entity resolution — this is a syntax gate, not a
   schema validator. Returns null or an error {line, evidence}. */
function validateXmlContent(text) {
  var MAX_DEPTH = 256;
  var stack = [];
  var line = 1;
  var i = 0;
  var n = text.length;
  function lineAt(offset) {
    var l = 1;
    for (var k = 0; k < offset && k < text.length; k++) if (text.charAt(k) === "\n") l++;
    return l;
  }
  function err(offset, msg) {
    return { line: lineAt(offset), evidence: "XML is not well-formed: " + msg };
  }
  var seenRoot = false;
  var rootClosed = false;
  while (i < n) {
    var c = text.charAt(i);
    if (c === "<") {
      var head4 = text.slice(i, i + 4);
      var head9 = text.slice(i, i + 9);
      var head2 = text.slice(i, i + 2);
      if (head4 === "<!--") {
        var ce = text.indexOf("-->", i + 4);
        if (ce === -1) return err(i, "unterminated comment");
        i = ce + 3;
      } else if (head9 === "<![CDATA[") {
        var de = text.indexOf("]]>", i + 9);
        if (de === -1) return err(i, "unterminated CDATA section");
        i = de + 3;
      } else if (head2 === "<?") {
        var pe = text.indexOf("?>", i + 2);
        if (pe === -1) return err(i, "unterminated processing instruction");
        i = pe + 2;
      } else if (head2 === "<!") {
        /* DOCTYPE (possibly with an internal subset) or an unparsable
           declaration — skip to the matching '>' outside brackets. */
        var depth = 0;
        var j = i + 2;
        for (; j < n; j++) {
          var dc = text.charAt(j);
          if (dc === "[") depth++;
          else if (dc === "]") depth--;
          else if (dc === ">" && depth === 0) break;
        }
        if (j >= n) return err(i, "unterminated declaration");
        i = j + 1;
      } else if (text.charAt(i + 1) === "/") {
        var gt2 = text.indexOf(">", i);
        if (gt2 === -1) return err(i, "unterminated end tag");
        var closeName = text.slice(i + 2, gt2).trim();
        if (closeName.length === 0) return err(i, "empty end tag");
        if (stack.length === 0) return err(i, "end tag </" + closeName + "> with no open element");
        var top = stack[stack.length - 1];
        if (top !== closeName) {
          return err(i, "mismatched end tag: expected </" + top + ">, got </" + closeName + ">");
        }
        stack.pop();
        if (stack.length === 0) rootClosed = true;
        i = gt2 + 1;
      } else {
        var gt = text.indexOf(">", i);
        if (gt === -1) return err(i, "unterminated start tag");
        var inner = text.slice(i + 1, gt);
        var selfClose = /\/\s*$/.test(inner);
        if (selfClose) inner = inner.slice(0, -1);
        var nm = /^[A-Za-z_][A-Za-z0-9._:-]*\s*/.exec(inner);
        if (!nm) return err(i, "malformed start tag");
        var name = nm[0].trim();
        var rest = inner.slice(nm[0].length);
        /* attributes: name = "value" | name = 'value', whitespace separated */
        var pos = 0;
        while (pos < rest.length) {
          while (pos < rest.length && /\s/.test(rest.charAt(pos))) pos++;
          if (pos >= rest.length) break;
          var am = /^[A-Za-z_][A-Za-z0-9._:-]*\s*=\s*("[^"]*"|'[^']*')/.exec(rest.slice(pos));
          if (!am) return err(i, "malformed attribute in <" + name + ">");
          pos += am[0].length;
        }
        if (!selfClose) {
          if (stack.length >= MAX_DEPTH) return err(i, "element nesting exceeds depth cap " + MAX_DEPTH);
          stack.push(name);
          if (stack.length === 1) {
            if (seenRoot) return err(i, "multiple root elements");
            seenRoot = true;
          }
        }
        i = gt + 1;
      }
    } else if (c === "&") {
      /* The slice starts AT the '&', so every alternative consumes it. */
      var ent = /^&[A-Za-z_][A-Za-z0-9._-]*;|^&#x[0-9a-fA-F]+;|^&#[0-9]+;/.exec(text.slice(i, i + 32));
      if (!ent) return err(i, "raw '&' not followed by a well-formed entity reference");
      i += ent[0].length;
    } else {
      if (c === "\n") line++;
      if (stack.length === 0 && !/\s/.test(c) && !rootClosed) {
        /* non-whitespace text outside the root (before it) */
        return err(i, "text outside the document element");
      } else if (stack.length === 0 && !/\s/.test(c) && rootClosed) {
        return err(i, "text after the document element");
      }
      i++;
    }
  }
  if (stack.length > 0) {
    return { line: lineAt(n), evidence: "XML is not well-formed: unclosed element(s): " +
      stack.join(", ") };
  }
  if (!seenRoot) return err(0, "no root element");
  return null;
}

/* Which structured format applies to a file: explicit data extensions, or
   a first-byte sniff for opaque probe extensions (.fixture — the quarantine
   convention: inert payloads whose content may be JSON or XML). */
function structuredFormatFor(rel, buf, structured) {
  var ext = path.extname(rel).toLowerCase();
  if (!structured) return null;
  function has(list) { return (list || []).indexOf(ext) !== -1; }
  if (has(structured.json)) return "json";
  if (has(structured.jsonl)) return "jsonl";
  if (has(structured.xml)) return "xml";
  if (has(structured.sniff)) {
    var s = 0;
    if (buf.length >= 3 && buf[0] === 0xef && buf[1] === 0xbb && buf[2] === 0xbf) s = 3;
    while (s < buf.length && (buf[s] === 0x20 || buf[s] === 0x09 || buf[s] === 0x0a || buf[s] === 0x0d)) s++;
    if (s >= buf.length) return null;
    var b = buf[s];
    if (b === 0x7b || b === 0x5b) return "json";   /* { [ */
    if (b === 0x3c) return "xml";                   /* < */
    return null;
  }
  return null;
}

// ── E3/E4: line-ending byte scan ─────────────────────────────────────────────

function detectLineEndings(buf) {
  var crlf = 0;
  var loneCr = 0;
  for (var i = 0; i < buf.length; i++) {
    if (buf[i] === 0x0d) {
      if (i + 1 < buf.length && buf[i + 1] === 0x0a) {
        crlf++;
        i++;
      } else {
        loneCr++;
      }
    }
  }
  return { crlf: crlf, loneCr: loneCr };
}

// ── E6: CJK/fullwidth code-point scan (opt-in governance) ────────────────────

/* Code-point ranges that indicate CJK text or fullwidth typography.
   Deliberately narrow: legitimate Unicode the harness itself uses
   (box-drawing banners, em-dash, ellipsis) stays clean while any
   Han/Kana/Hangul/Bopomofo or fullwidth punctuation is flagged. Described
   by code point only — never the literal characters, or an enabled gate
   would flag its own source. */

var CJK_RANGES = [
  [0x3000, 0x303f],
  [0x3040, 0x30ff],
  [0x3100, 0x33ff],
  [0x3400, 0x4dbf],
  [0x4e00, 0x9fff],
  [0xac00, 0xd7a3],
  [0xf900, 0xfaff],
  [0xff01, 0xff60],
  [0xffe0, 0xffe6]
];

function isCjkCodePoint(cp) {
  for (var i = 0; i < CJK_RANGES.length; i++) {
    if (cp >= CJK_RANGES[i][0] && cp <= CJK_RANGES[i][1]) return true;
  }
  return false;
}

function detectCjk(text, cap) {
  var hits = [];
  var total = 0;
  var line = 1;
  var limit = cap || 50;
  for (var i = 0; i < text.length; i++) {
    var cp = text.codePointAt(i);
    if (cp > 0xffff) i++; /* surrogate pair: skip the low half */
    if (cp === 0x0a) line++;
    if (isCjkCodePoint(cp)) {
      total++;
      if (hits.length < limit) hits.push({ line: line, codepoint: cp });
    }
  }
  /* total keeps counting past the stored-sample cap — a file with 500
     CJK characters is reported as 500, not as the cap. */
  return { hits: hits, total: total, capped: total > hits.length };
}

// ── Per-file analysis ────────────────────────────────────────────────────────

function offsetToLine(buf, offset) {
  var line = 1;
  for (var i = 0; i < offset && i < buf.length; i++) {
    if (buf[i] === 0x0a) line++;
  }
  return line;
}

/* opts.severities maps check ids (E1..E4, E6..E9) to "error" | "warn" | "off".
   Files are read as Buffers; text (for E6 and the structured checks) is
   decoded AFTER E1 passes — a file that is not valid UTF-8 is reported by
   E1 and never decoded. The UTF-8 validation runs at most ONCE per file
   (E1 and the E6 guard share the result). opts.structured maps data
   extensions to the E8/E9 structured checks (see structuredFormatFor). */
function analyzeFile(abs, rel, severities, structured) {
  /* Built-in defaults merged under the caller's map — direct lib callers
     may pass a partial severity table; every check then runs at its
     documented default instead of an undefined severity. */
  var sev = {
    E1: "error", E2: "error", E3: "warn", E4: "warn",
    E6: "off", E7: "warn", E8: "error", E9: "error"
  };
  if (severities) {
    for (var sk in severities) {
      if (Object.prototype.hasOwnProperty.call(severities, sk) &&
          Object.prototype.hasOwnProperty.call(sev, sk)) sev[sk] = severities[sk];
    }
  }
  severities = sev;
  var findings = [];
  var buf;
  try {
    buf = fs.readFileSync(abs);
  } catch (e) {
    findings.push({
      type: "encoding", checkId: "E5", severity: "error", file: rel, line: 0,
      evidence: "file could not be read (" + e.message + ") — encoding unverifiable",
      verdict: "unreadable"
    });
    return findings;
  }

  var needUtf8 = severities.E1 !== "off" || severities.E6 !== "off";
  var utf8Errors = needUtf8 ? validateUtf8(buf) : [];
  var utf8Clean = utf8Errors.length === 0;

  if (severities.E1 !== "off") {
    if (utf8Errors.length) {
      findings.push({
        type: "encoding", checkId: "E1", severity: severities.E1, file: rel,
        line: offsetToLine(buf, utf8Errors[0].offset),
        evidence: utf8Errors.length + " invalid UTF-8 byte sequence(s); first at offset " +
          utf8Errors[0].offset + " (0x" + utf8Errors[0].byte.toString(16) + ")",
        verdict: "not valid UTF-8"
      });
    }
  }

  if (severities.E2 !== "off" || severities.E7 !== "off") {
    var bom = detectBom(buf);
    if (bom === "utf16le" || bom === "utf16be") {
      if (severities.E2 !== "off") {
        findings.push({
          type: "encoding", checkId: "E2", severity: severities.E2, file: rel, line: 1,
          evidence: "UTF-16 byte order mark present (" + bom + ")",
          verdict: "BOM rejected"
        });
      }
    } else if (bom === "utf8" && severities.E7 !== "off") {
      findings.push({
        type: "encoding", checkId: "E7", severity: severities.E7, file: rel, line: 1,
        evidence: "UTF-8 byte order mark present",
        verdict: "UTF-8 BOM reported (tolerated)"
      });
    }
  }

  var endings = detectLineEndings(buf);
  if (severities.E3 !== "off" && endings.crlf > 0) {
    findings.push({
      type: "encoding", checkId: "E3", severity: severities.E3, file: rel, line: 1,
      evidence: endings.crlf + " CRLF line ending(s)",
      verdict: "LF-only policy"
    });
  }
  if (severities.E4 !== "off" && endings.loneCr > 0) {
    findings.push({
      type: "encoding", checkId: "E4", severity: severities.E4, file: rel, line: 1,
      evidence: endings.loneCr + " lone CR(s) not followed by LF",
      verdict: "lone CR"
    });
  }

  if (severities.E6 !== "off" && utf8Clean) {
    var res6 = detectCjk(buf.toString("utf8"));
    if (res6.total > 0) {
      findings.push({
        type: "encoding", checkId: "E6", severity: severities.E6, file: rel,
        line: res6.hits[0].line,
        evidence: res6.total + " CJK/fullwidth code point(s); first U+" +
          res6.hits[0].codepoint.toString(16).toUpperCase() + " at line " + res6.hits[0].line +
          (res6.capped ? " (first " + res6.hits.length + " sampled)" : ""),
        verdict: "CJK/fullwidth policy"
      });
    }
  }

  /* E8/E9: structured-format syntax checks (only for UTF-8-clean files —
     a file E1 already rejected is reported once, by E1). */
  if (utf8Clean && (severities.E8 !== "off" || severities.E9 !== "off")) {
    var fmt = structuredFormatFor(rel, buf, structured);
    if (fmt === "json" && severities.E8 !== "off") {
      var j = validateJsonContent(buf.toString("utf8"));
      if (j) {
        findings.push({
          type: "encoding", checkId: "E8", severity: severities.E8, file: rel, line: j.line,
          evidence: j.evidence, verdict: "malformed JSON"
        });
      }
    } else if (fmt === "jsonl" && severities.E8 !== "off") {
      var jl = validateJsonlContent(buf.toString("utf8"));
      if (jl) {
        findings.push({
          type: "encoding", checkId: "E8", severity: severities.E8, file: rel, line: jl.line,
          evidence: jl.evidence, verdict: "malformed JSONL"
        });
      }
    } else if (fmt === "xml" && severities.E9 !== "off") {
      var x = validateXmlContent(buf.toString("utf8"));
      if (x) {
        findings.push({
          type: "encoding", checkId: "E9", severity: severities.E9, file: rel, line: x.line,
          evidence: x.evidence, verdict: "malformed XML"
        });
      }
    }
  }
  return findings;
}

function scanFiles(opts) {
  var matcher = fsx.makeMatcher(opts.include, opts.exclude);
  var files = fsx.walkFiles(opts.root, { include: opts.include, exclude: opts.exclude }).filter(matcher);
  var severities = opts.severities;
  var structured = opts.structured;
  var findings = [];
  files.forEach(function (rel) {
    findings = findings.concat(analyzeFile(path.join(opts.root, rel), rel, severities, structured));
  });
  return { files: files.length, findings: findings };
}

module.exports = {
  analyzeFile: analyzeFile,
  scanFiles: scanFiles
};
