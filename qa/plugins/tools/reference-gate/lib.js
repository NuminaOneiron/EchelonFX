"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/reference-gate/lib.js — reference integrity core.

   Three universal checks:
   R1  dangling relative imports — require("./x") / import from "../y" /
       side-effect import "./z" that do not resolve (Node resolution:
       exact, .js, .json, /index.js);
   R2  stale path mentions — path-like tokens in comments ("qa/bin/init.js")
       that resolve nowhere (against the file's directory and the
       configured roots) — code that describes files that do not exist is
       describing a lie;
   R3+ configurable pattern families — {name, pattern, flags?, severity?,
       message?} applied to comment text; the vocabulary is project
       governance, the mechanism is the harness's (pattern families,
       load-bearing fixtures, per-family suppression).

   Suppression: a comment carrying "ref-ok: <family>" suppresses that
   family's finding on the same comment (matched on a name boundary —
   "ref-ok: path2" never suppresses the family "path"); "ref-ok: path"
   suppresses an R2 path mention (an intentional mention of a path that
   resolves nowhere).

   JS lexing is ONE state machine over line/block comments and
   string/template literals (scanJsMasks: comment bytes masked to spaces
   AND comment text collected in the same walk — one lexer, three
   outputs, never two drifting copies). The views share byte offsets:
     masked   — comments blanked, string contents live (specifiers,
                event names, and require targets are read here);
     code     — comments AND string contents blanked, quotes kept (call
                sites are searched here: a string quoting "require('./x')"
                is fixture data, never a real import);
     comments — [{text, line}] with 1-based start lines.
   Call-site detectors (R1, and the same grammar in stale-reference and
   event-contract) match their call prefix on the code view and read the
   string argument from the masked view at the aligned offset. Regex
   literals are NOT tracked — code under this gate keeps comment-like
   sequences out of regexes (documented limitation).
   ───────────────────────────────────────────────────────────────────────────── */

var fs = require("fs");
var path = require("path");
var fsx = require("../../../core/services.js");

/* One walk over the content: returns { masked, code, comments }.
   masked — comment bytes replaced by spaces (indices and newlines
   preserved) so reference scanning operates on code only, string
   contents live;
   code — comment bytes AND string-contents replaced by spaces (quotes
   kept) so call-site scanning sees real code only — same length, same
   offsets, both views align byte-for-byte (template-literal ${…}
   interpolation bodies count as string content here — they never carry
   a call prefix this belt needs);
   comments — [{text, line}] with 1-based start lines; block-comment
              text keeps its newlines, so a mention's physical line can
              be computed from its offset inside the text.
   Escaped newlines inside strings increment the line counter (a
   continuation is still a line break for everything after it). */
function scanJsMasks(content) {
  var out = content.split("");
  var codeOut = content.split("");
  var comments = [];
  var i = 0;
  var line = 1;
  var mode = "code";
  var buf = "";
  var bufStart = 1;
  while (i < content.length) {
    var c = content[i];
    var n = i + 1 < content.length ? content[i + 1] : "";
    if (mode === "code") {
      if (c === "/" && n === "/") {
        mode = "line"; buf = ""; bufStart = line;
        out[i] = " "; out[i + 1] = " "; codeOut[i] = " "; codeOut[i + 1] = " ";
        i += 2; continue;
      }
      if (c === "/" && n === "*") {
        mode = "block"; buf = "/*"; bufStart = line;
        out[i] = " "; out[i + 1] = " "; codeOut[i] = " "; codeOut[i + 1] = " ";
        i += 2; continue;
      }
      if (c === "'") { mode = "squote"; i++; continue; }
      if (c === '"') { mode = "dquote"; i++; continue; }
      if (c === "`") { mode = "template"; i++; continue; }
      if (c === "\n") line++;
      i++;
      continue;
    }
    if (mode === "line") {
      if (c === "\n") {
        comments.push({ text: buf, line: bufStart });
        mode = "code"; line++;
        i++;
        continue;
      }
      buf += c;
      out[i] = " "; codeOut[i] = " ";
      i++;
      continue;
    }
    if (mode === "block") {
      if (c === "*" && n === "/") {
        buf += "*/";
        comments.push({ text: buf, line: bufStart });
        out[i] = " "; out[i + 1] = " "; codeOut[i] = " "; codeOut[i + 1] = " ";
        mode = "code";
        i += 2;
        continue;
      }
      if (c === "\n") { line++; buf += c; i++; continue; }
      buf += c;
      out[i] = " "; codeOut[i] = " ";
      i++;
      continue;
    }
    /* string / template modes: skip escapes (an escaped newline is still
       a line break), end on the closing quote (a raw newline inside a
       normal string also returns to code mode). Content bytes are
       blanked in the code view; the quote bytes themselves survive. */
    if (c === "\\") {
      if (content[i + 1] === "\n") line++;
      codeOut[i] = " ";
      if (content[i + 1] !== undefined && content[i + 1] !== "\n") codeOut[i + 1] = " ";
      i += 2;
      continue;
    }
    if ((mode === "squote" && (c === "'" || c === "\n")) ||
        (mode === "dquote" && (c === '"' || c === "\n")) ||
        (mode === "template" && c === "`")) {
      mode = "code";
    } else {
      codeOut[i] = " ";
    }
    if (c === "\n") line++;
    i++;
  }
  if (mode === "line") comments.push({ text: buf, line: bufStart });
  return { masked: out.join(""), code: codeOut.join(""), comments: comments };
}

function extractJsComments(content) {
  return scanJsMasks(content).comments;
}

function maskComments(content) {
  return scanJsMasks(content).masked;
}

/* Relative-require call sites. views = { masked, code } from one
   scanJsMasks walk: the CALL PREFIX is matched on the code view (a
   string quoting `require("./x")` is fixture data, never an import —
   selftests may stage fixtures without suppression markers), and the
   SPECIFIER is read from the masked view at the aligned offset (string
   contents survive there). Every relative-specifier shape ES and
   CommonJS actually allow: require("…") / from "…" (space optional —
   minified `from"./x"` is valid) / dynamic import("…") /
   side-effect import "…". A word, "$", or "." character immediately
   before the keyword disqualifies the match: `prequire("./x")` is a
   longer identifier and `obj.from("./x")` is member access — neither
   is an import. */
var REF_CALL_RE = /(^|[^\w$.])(require\s*\(\s*|from\s*|import\s*\(\s*|import\s+)/g;

function findRelativeRefs(views) {
  var refs = [];
  REF_CALL_RE.lastIndex = 0;
  var m;
  while ((m = REF_CALL_RE.exec(views.code)) !== null) {
    var spec = /^\s*(["'])(\.[^"'\n]+)\1/.exec(views.masked.slice(m.index + m[0].length));
    if (spec) {
      /* The keyword starts after the boundary character (the boundary is
         zero-width at string start): that position — not the match start,
         and not the keyword's tail — anchors the finding line and its
         suppression window when the prefix straddles a line break
         (import\n"./x" reports the keyword's line, never the
         specifier's). */
      var keywordAt = m.index + m[1].length;
      refs.push({ ref: spec[2], line: fsx.lineOfIndex(views.masked, keywordAt) });
    }
  }
  return refs;
}

function resolveRef(fromDir, ref) {
  var candidates = [ref, ref + ".js", ref + ".json", path.join(ref, "index.js")];
  for (var i = 0; i < candidates.length; i++) {
    if (fsx.isFile(path.resolve(fromDir, candidates[i]))) return true;
  }
  return false;
}

var PATH_TOKEN_RE = /[A-Za-z0-9_.\-]+\/[A-Za-z0-9_.\-\/]*\.(?:json|html|css|txt|md|js)/g;

/* Path mentions with PHYSICAL lines: a mention deep inside a block
   comment reports the line it sits on, not the comment's first line —
   findings point at the actual token, and marker windows (the mention's
   line or the line above) line up with where a human writes the marker. */
function findPathMentions(comments) {
  var mentions = [];
  comments.forEach(function (c) {
    var m;
    PATH_TOKEN_RE.lastIndex = 0;
    while ((m = PATH_TOKEN_RE.exec(c.text)) !== null) {
      /* URL hosts are not project paths: a scheme-qualified URL such as
         "https://" plus a host and a .js page makes the regex see a
         host-qualified token that could never resolve as a relative
         project path — a guaranteed R2 false positive. A token directly
         preceded by "://" is part of a URL and is skipped. */
      if (c.text.slice(Math.max(0, m.index - 3), m.index) === "://") continue;
      var line = c.line + (c.text.slice(0, m.index).split("\n").length - 1);
      mentions.push({ token: m[0], line: line, comment: c.text });
    }
  });
  return mentions;
}

function tokenResolves(fileDir, roots, token) {
  var bases = [fileDir].concat(roots || []);
  for (var i = 0; i < bases.length; i++) {
    if (fsx.pathExists(path.resolve(bases[i], token))) return true;
  }
  return false;
}

/* Name-boundary suppression: "ref-ok: path" matches the family "path",
   but "ref-ok: path2" does not (family names are word-bounded — a
   prefix collision can never silence a neighbor family). */
function familySuppressed(commentText, familyName) {
  var re = new RegExp("ref-ok:\\s*" + familyName.replace(/[.*+?^${}()|[\]\\]/g, "\\$&") + "(?![\\w-])");
  return re.test(commentText);
}

/* R1 suppression: "ref-ok: import" on the require's line (or the line
   above). Selftest plugins stage fixture trees whose content strings
   quote requires that deliberately do not resolve — the marker is how a
   fixture author writes about requires without tripping the gate (the
   same grammar as the path/family markers). */
function importSuppressed(lines, line) {
  var probe = /ref-ok:\s*import(?![\w-])/;
  var windowText = (lines[line - 2] || "") + " " + (lines[line - 1] || "");
  return probe.test(windowText);
}

/* opts: {root, include, exclude, checkRelativeImports, checkPathMentions,
          mentionRoots, families} — root-relative scanning, returns findings. */
function checkFiles(opts) {
  var matcher = fsx.makeMatcher(opts.include, opts.exclude);
  var files = fsx.walkFiles(opts.root, { include: opts.include, exclude: opts.exclude }).filter(matcher);
  var findings = [];
  var roots = (opts.mentionRoots || []).map(function (r) { return path.resolve(opts.root, r); });
  /* Family regexes compile once per scan, not once per file. */
  var families = (opts.families || []).map(function (family, idx) {
    return {
      index: idx,
      name: family.name,
      severity: family.severity || "error",
      message: family.message || ("family " + family.name + " matched"),
      re: new RegExp(family.pattern, family.flags || "g")
    };
  });

  files.forEach(function (rel) {
    var abs = path.join(opts.root, rel);
    var content;
    try {
      content = fs.readFileSync(abs, "utf8");
    } catch (e) {
      findings.push({
        type: "reference", checkId: "READ", severity: "error", file: rel, line: 0,
        evidence: "file could not be read (" + e.message + ")",
        verdict: "unreadable"
      });
      return;
    }
    var fileDir = path.dirname(abs);
    var scan = scanJsMasks(content);
    var rawLines = content.split("\n");

    if (opts.checkRelativeImports) {
      findRelativeRefs(scan).forEach(function (r) {
        if (!resolveRef(fileDir, r.ref)) {
          if (importSuppressed(rawLines, r.line)) return;
          findings.push({
            type: "reference", checkId: "R1", severity: "error", file: rel, line: r.line,
            evidence: r.ref, verdict: "dangling relative import (no .js/.json/index.js match)"
          });
        }
      });
    }

    if (opts.checkPathMentions) {
      findPathMentions(scan.comments).forEach(function (m) {
        if (familySuppressed(m.comment, "path")) return;
        if (!tokenResolves(fileDir, roots, m.token)) {
          findings.push({
            type: "reference", checkId: "R2", severity: "warn", file: rel, line: m.line,
            evidence: m.token, verdict: "path mentioned in comment does not resolve"
          });
        }
      });
    }

    families.forEach(function (family) {
      scan.comments.forEach(function (c) {
        if (familySuppressed(c.text, family.name)) return;
        family.re.lastIndex = 0;
        var fm = family.re.exec(c.text);
        if (fm) {
          var line = c.line + (c.text.slice(0, fm.index).split("\n").length - 1);
          findings.push({
            type: "reference", checkId: "R" + (3 + family.index), severity: family.severity,
            file: rel, line: line, evidence: c.text.slice(0, 80),
            verdict: family.message
          });
        }
      });
    });
  });

  return { files: files.length, findings: findings };
}

module.exports = {
  scanJsMasks: scanJsMasks,
  findRelativeRefs: findRelativeRefs,
  extractJsComments: extractJsComments,
  maskComments: maskComments,
  checkFiles: checkFiles
};
