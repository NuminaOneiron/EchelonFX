"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/stale-reference-checker/lib.js — references that point
   at things that no longer exist.

   Two universal checks (adjacent to the reference gate — R1 covers
   dangling imports; these cover the classes R1 does not):

     SR1 STALE_PATH_MENTION (warn) — a file-shaped token in a comment
          ("see lib/foo.js" — ref-ok: path, an illustrative example) that
          resolves nowhere (against the file's directory, the configured
          mention roots, and — for bare filenames — the scanned tree's
          basename index, the bare-name rule: "plugin.js" exists
          in every plugin folder, so a convention-name mention is a
          reference to a real file, never a lie). Comments describing
          files that do not exist describe a lie. Findings carry the
          token's PHYSICAL line inside the comment (not the comment's
          first line). Skip rules: URLs, absolute
          paths, product/label prose (an unresolved stem containing
          uppercase — Node.js, Next.js), placeholder stems
          (foo/bar/file/spec/bad/good/path/to), runtime state names and
          generated-artifact paths (the harness's own stores), and
          mid-identifier artifacts ("s.jsChecked" is member access, not
          a file).

     SR2 MISSING_NAMED_IMPORT (error) — a named import the target does not
          export: ESM `import { x } from "./y"` and CommonJS
          `const { x } = require("./y")` where y resolves but x is not on
          y's export surface (the api-surface extractor — one export
          engine, every consumer). Call sites are matched on the code
          view (a string quoting `require("./y")` is fixture data, never
          an import); specifiers are read from the masked view. An
          unparseable target (TypeScript and friends) is an honest census
          skip, never a finding.

   Suppression: SR1 markers ("stale-ok: SR1", "ref-ok: path") are honored
   ANYWHERE in the carrying comment — the reference gate's whole-comment
   grammar, one marker for both gates; a marker can never bleed into a
   neighboring comment (a line window would reach the previous comment's
   tail line). SR2's marker ("stale-ok: SR2") sits on the import's line
   (or the line above) — code lines carry no comment context.
   ───────────────────────────────────────────────────────────────────────────── */

var fs = require("fs");
var path = require("path");
var fsx = require("../../../core/services.js");
var refLib = require("../reference-gate/lib.js");
var surfaceLib = require("../api-surface-checker/lib.js");

/* Ordered alternation, longest-first: "jsonl" before "json" before
   "js" (and ".test.js" before ".js") so an extension is never clipped
   to a shorter tail — "data.jsonl" must match whole, never as
   "data.json" plus a dropped "l" (a leftover word character drops the
   mention as a mid-identifier artifact; both names here are illustrative
   — stale-ok: SR1). */
var CANDIDATE_RE = /[A-Za-z0-9._\-\/]+\.(?:test\.js|jsonl|json|mjs|cjs|js|md|html|css|txt)/g;

var PLACEHOLDER_STEMS = ["foo", "bar", "file", "spec", "bad", "good", "path", "to", "x", "y"];

function isAbsoluteish(token) {
  return token.charAt(0) === "/" || token.indexOf("/home/") === 0 ||
    token.indexOf("/tmp/") === 0 || token.indexOf("/path/to") !== -1 ||
    token.indexOf("~") === 0 || /^[a-zA-Z]:/.test(token);
}

/* Product/label prose: the FINAL stem carries uppercase (Node.js,
   Next.js) while the repo's filenames are lowercase. */
function isProseStem(token) {
  var last = token.split("/").pop().split(".").shift();
  return /[A-Z]/.test(last);
}

function isPlaceholderStem(token) {
  var last = token.split("/").pop().split(".").shift();
  return PLACEHOLDER_STEMS.indexOf(last) !== -1;
}

/* Mid-identifier artifact: the character right after the match is an
   identifier char — "s.jsChecked" is member access, not a file mention. */
function midIdentifier(text, matchEnd) {
  var next = text.charAt(matchEnd);
  return /[\w$]/.test(next);
}

/* A mention directly followed by more path — "a.jsonl/b.js" prose joins
   (ref-ok: path, an illustrative example). Returns [{text, offset}] — each
   part's offset within the comment, so mention lines can be computed
   physically. ES5 has no lookbehind: the slash is found by matching
   ".<ext>/" forward and taking the match's last character. The extension
   alternation mirrors CANDIDATE_RE (longest-first): a ".jsonl/" join that
   only splits as ".js" would leave the fused token unresolvable. */
function splitProseJoins(comment) {
  var parts = [];
  var re = /\.(?:test\.js|jsonl|json|mjs|cjs|js|md|html|css|txt)\//g;
  var last = 0;
  var m;
  while ((m = re.exec(comment)) !== null) {
    var slashAt = m.index + m[0].length - 1;
    parts.push({ text: comment.slice(last, slashAt), offset: last });
    last = slashAt + 1;
  }
  parts.push({ text: comment.slice(last), offset: last });
  return parts;
}

function extractMentions(comment) {
  var out = [];
  splitProseJoins(comment).forEach(function (part) {
    CANDIDATE_RE.lastIndex = 0;
    var m;
    while ((m = CANDIDATE_RE.exec(part.text)) !== null) {
      if (midIdentifier(part.text, m.index + m[0].length)) continue;
      var token = m[0];
      if (!wellFormedStem(token)) continue;
      out.push({ token: token, index: part.offset + m.index });
    }
  });
  return out;
}

/* Malformed stems (".test.js" prose, "-processor.js" glob patterns,
   "non-.js"): the stem — the last path segment minus its extension —
   must start AND end with an alphanumeric or underscore. */
function wellFormedStem(token) {
  var last = token.split("/").pop();
  var stem = last.replace(/\.(?:test\.js|jsonl|json|mjs|cjs|js|md|html|css|txt)$/, "");
  return /^[A-Za-z0-9_]/.test(stem) && /[A-Za-z0-9_]$/.test(stem);
}

/* Does a token resolve from the file's dir or any mention root? */
function tokenResolves(fileDir, roots, token) {
  var bases = [fileDir].concat(roots || []);
  for (var i = 0; i < bases.length; i++) {
    if (fsx.pathExists(path.resolve(bases[i], token))) return true;
  }
  return false;
}

/* Named imports of one content. ESM import {a, b as c} from "./x" and
   CommonJS const {a} = require("./x") / var {a} = require("./x"). The
   IMPORT PREFIX is matched on the code view (quoted fixture code never
   imports); the specifier is read from the masked view at the aligned
   offset — the same two-view grammar as reference-gate R1. Rename forms
   validate the name BEFORE the rename ("b as c" imports the export "b";
   "{ a: b }" reads the property "a") — that first name is the one the
   TARGET must actually export. */
var NAMED_PREFIX_RE = /(?:import\s*\{[^}]*\}\s*from\s*|(?:var|let|const)\s*\{[^}]*\}\s*=\s*require\s*\(\s*)/g;

function findNamedImports(views) {
  var out = [];
  NAMED_PREFIX_RE.lastIndex = 0;
  var m;
  while ((m = NAMED_PREFIX_RE.exec(views.code)) !== null) {
    var spec = /^\s*(["'])(\.[^"'\n]+)\1/.exec(views.masked.slice(m.index + m[0].length));
    if (!spec) continue;
    var namesRaw = m[0].indexOf("import") === 0
      ? m[0].replace(/^import\s*\{/, "").replace(/\}\s*from\s*$/, "")
      : m[0].replace(/^(?:var|let|const)\s*\{/, "").replace(/\}\s*=\s*require[\s\S]*$/, "");
    var names = namesRaw.split(",").map(function (n) { return n.trim(); }).filter(Boolean)
      .map(function (n) {
        /* Keep the FIRST name of a rename: "b as c" (ESM) imports the
           target's export "b" — the local alias c is this file's own
           name; "{ a: b }" (CommonJS) reads the property "a". The local
           alias proves nothing about the target's surface. */
        return n.split(":")[0].split(/\s+as\s+/)[0].trim();
      })
      .filter(function (n) { return /^[A-Za-z_$][\w$]*$/.test(n); });
    if (names.length) {
      out.push({ ref: spec[2], names: names, line: fsx.lineOfIndex(views.masked, m.index) });
    }
  }
  return out;
}

function resolveRefPath(fromDir, root, ref) {
  var candidates = [ref, ref + ".js", ref + ".json", path.join(ref, "index.js")];
  for (var i = 0; i < candidates.length; i++) {
    var abs = path.resolve(fromDir, candidates[i]);
    if (fsx.isFile(abs)) return path.relative(root, abs).split(path.sep).join("/");
  }
  return null;
}

/* opts: {root, include, exclude, mentionRoots, runtimeStateNames,
   generatedRoots} — generatedRoots are absolute dirs whose contents are
   runtime-generated (mentions under them skip). Returns {files, findings,
   census}. */
function scanFiles(opts) {
  var matcher = fsx.makeMatcher(opts.include, opts.exclude);
  var files = fsx.walkFiles(opts.root, { include: opts.include, exclude: opts.exclude }).filter(matcher);
  var findings = [];
  var census = { mentions: 0, skippedProse: 0, skippedGenerated: 0, skippedPlaceholder: 0,
    resolvedBasename: 0, namedImports: 0, unparseableTargets: 0 };
  var roots = (opts.mentionRoots || []).map(function (r) { return path.resolve(opts.root, r); });
  var stateNames = opts.runtimeStateNames || [];

  /* The bare-name index: every basename in the scanned set. A bare
     "plugin.js" or "config.json" mention is a convention-name reference
     to files that exist — resolved, counted in the census, never a
     finding. */
  var basenames = {};
  files.forEach(function (rel) {
    basenames[path.basename(rel.split(path.sep).join("/"))] = true;
  });

  /* Export surface memo (targets parse once, however many importers). */
  var surfaceMemo = {};

  files.forEach(function (rel) {
    var abs = path.join(opts.root, rel);
    var content;
    try {
      content = fs.readFileSync(abs, "utf8");
    } catch (e) {
      findings.push({
        type: "stale-reference", checkId: "READ", severity: "error", file: rel, line: 0,
        evidence: "file could not be read (" + e.message + ")", verdict: "unreadable"
      });
      return;
    }
    var scan = refLib.scanJsMasks(content);
    var fileDir = path.dirname(abs);
    var lines = content.split("\n");

    /* SR1: comment path mentions, classified on the classification ladder. */
    scan.comments.forEach(function (c) {
      extractMentions(c.text).forEach(function (mention) {
        census.mentions++;
        var token = mention.token;
        var physicalLine = c.line + (c.text.slice(0, mention.index).split("\n").length - 1);
        if (isAbsoluteish(token)) return;
        if (tokenResolves(fileDir, roots, token)) return;
        if (token.indexOf("/") === -1 && basenames[token]) {
          census.resolvedBasename++;
          return;
        }
        if (isProseStem(token)) { census.skippedProse++; return; }
        if (isPlaceholderStem(token)) { census.skippedPlaceholder++; return; }
        if (stateNames.indexOf(token.split("/").pop()) !== -1 ||
            /^run-\d+\.json$/.test(token.split("/").pop()) ||
            /^run-.*\.log$/.test(token.split("/").pop())) {
          census.skippedGenerated++;
          return;
        }
        var underGenerated = (opts.generatedRoots || []).some(function (g) {
          return path.resolve(opts.root, token).indexOf(path.resolve(g) + path.sep) === 0;
        });
        if (underGenerated) { census.skippedGenerated++; return; }
        if (staleOk(lines, physicalLine, "SR1", c.text)) return;
        findings.push({
          type: "stale-reference", checkId: "SR1", severity: "warn", file: rel, line: physicalLine,
          evidence: token + " — mentioned in a comment but resolves nowhere",
          verdict: "stale path mention (removed, renamed, or never existed)"
        });
      });
    });

    /* SR2: named imports the target does not export. */
    findNamedImports(scan).forEach(function (imp) {
      census.namedImports++;
      var target = resolveRefPath(fileDir, opts.root, imp.ref);
      if (!target) return; /* dangling import: reference-gate R1's domain */
      var absTarget = path.join(opts.root, target);
      if (!surfaceMemo[target]) {
        var tContent;
        try {
          tContent = fs.readFileSync(absTarget, "utf8");
        } catch (e) {
          surfaceMemo[target] = { names: null };
        }
        if (tContent !== undefined) {
          var ex = surfaceLib.exportNames(tContent);
          surfaceMemo[target] = ex.parseError ? { names: null } : { names: ex.names };
        }
      }
      var surface = surfaceMemo[target];
      if (!surface || !surface.names) { census.unparseableTargets++; return; }
      imp.names.forEach(function (name) {
        if (surface.names.indexOf(name) !== -1) return;
        if (staleOk(lines, imp.line, "SR2")) return;
        findings.push({
          type: "stale-reference", checkId: "SR2", severity: "error", file: rel, line: imp.line,
          evidence: '"' + name + '" imported from ' + imp.ref + " but not exported there",
          verdict: "named import missing from target surface"
        });
      });
    });
  });

  findings.sort(function (a, b) {
    if (a.file !== b.file) return a.file < b.file ? -1 : 1;
    return a.line - b.line;
  });
  return { files: files.length, findings: findings, census: census };
}

/* "stale-ok: SR2" on the import's line (or the line above) — code
   lines carry no comment context. SR1 markers ("stale-ok: SR1",
   "ref-ok: path") are probed against the carrying comment's text ONLY
   (whole-comment, the reference gate's grammar): one marker quiets
   both gates, and a marker at one comment's tail can never silence a
   neighboring comment's mention. */
function staleOk(lines, line, checkId, commentText) {
  if (checkId === "SR1") {
    var commentMarkers = [new RegExp("stale-ok:\\s*SR1(?![\\w-])"), /ref-ok:\s*path(?![\w-])/];
    return commentText !== undefined &&
      commentMarkers.some(function (probe) { return probe.test(commentText); });
  }
  var probe = new RegExp("stale-ok:\\s*" + checkId + "(?![\\w-])");
  var windowText = (lines[line - 2] || "") + " " + (lines[line - 1] || "");
  return probe.test(windowText);
}

module.exports = {
  scanFiles: scanFiles
};
