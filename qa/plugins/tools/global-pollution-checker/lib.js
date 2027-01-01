"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/global-pollution-checker/lib.js — no unintended globals.

   Built on the lint-gate scope analyzer
   (one scope engine, every consumer): instead of regexing assignment
   operators, the AST is parsed once and every assignment/update target is
   resolved against the real scope chain.

   Checks (severities as data):
     GP1 UNDECLARED_ASSIGNMENT (warn) — a bare assignment or update to an
          identifier no scope declares and no allowlist names (implicit
          global creation: `foo = 1` without var/let/const/param);
          also an explicit global-member write (window.X / globalThis.X /
          global.X) whose property is not in the writable list — writing
          window.X IS creating a global, so it is held to the same bar.
     GP2 SHADOW_GLOBAL_API     (info) — a local declaration reusing a
          well-known global API name (config list) — a footgun, not an
          error.

   Suppression: "global-ok: GP1" / "global-ok: GP2" on the finding's line
   or the line above (the shared window grammar).
   ───────────────────────────────────────────────────────────────────────────── */

var fs = require("fs");
var path = require("path");
var fsx = require("../../../core/services.js");
var syntaxLib = require("../syntax-gate/lib.js");
var lintLib = require("../lint-gate/lib.js");

var GLOBAL_OBJECT_NAMES = ["window", "globalThis", "global"];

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

function suppressed(lines, line, checkId) {
  var probe = new RegExp("global-ok:\\s*" + checkId + "(?![\\w-])");
  /* The shared window: the line ABOVE the finding and the finding's own
     line — the same [above, here] grammar every sibling checker uses
     (the finding line is the assignment's line, not the line after it). */
  var guardText = (lines[line - 2] || "") + " " + (lines[line - 1] || "");
  return probe.test(guardText);
}

/* opts: {file, content, globals, writableGlobals, globalApis} — globals is
   the lint-style allowlist map (name -> true), globalApis an array. */
function analyzeContent(opts) {
  var content = opts.content;
  var findings = [];
  var ast;
  try {
    ast = syntaxLib.parseContent(content);
  } catch (e) {
    /* Unparseable files are syntax-gate's finding. */
    return findings;
  }
  lintLib.annotateParents(ast);
  var root = lintLib.newScope("module", null);
  lintLib.buildScopes(ast, root);
  var loc = makeLoc(content);
  var lines = content.split("\n");

  function isAllowed(name) {
    return !!opts.globals[name] || GLOBAL_OBJECT_NAMES.indexOf(name) !== -1;
  }

  function report(checkId, severity, node, symbol, evidence) {
    var line = loc(node.start);
    if (suppressed(lines, line, checkId)) return;
    findings.push({
      type: "global-pollution", checkId: checkId, severity: severity,
      file: opts.file, line: line, symbol: symbol,
      evidence: evidence, verdict: "potential-global-pollution"
    });
  }

  lintLib.walkAst(ast, function (n) {
    /* GP1: bare assignment / update to an undeclared identifier. The
       lookup starts at the assignment's OWN enclosing scope (a binding
       in an outer function satisfies a nested write — scopeFor, never a
       flat module-root lookup). */
    if (n.type === "AssignmentExpression" && n.left.type === "Identifier" && !n.left.isBinding) {
      var b = lintLib.lookup(lintLib.scopeFor(n.left, root), n.left.name);
      if (!b && !isAllowed(n.left.name)) {
        report("GP1", "warn", n.left, n.left.name,
          '"' + n.left.name + '" is assigned but never declared (implicit global)');
      }
    }
    if (n.type === "UpdateExpression" && n.argument.type === "Identifier" && !n.argument.isBinding) {
      var b2 = lintLib.lookup(lintLib.scopeFor(n.argument, root), n.argument.name);
      if (!b2 && !isAllowed(n.argument.name)) {
        report("GP1", "warn", n.argument, n.argument.name,
          '"' + n.argument.name + '" is updated but never declared (implicit global)');
      }
    }
    /* GP1: explicit global-member writes (window.X = ..., globalThis.X = ...). */
    if (n.type === "AssignmentExpression" && n.left.type === "MemberExpression" &&
        !n.left.computed && n.left.object.type === "Identifier" &&
        GLOBAL_OBJECT_NAMES.indexOf(n.left.object.name) !== -1 &&
        n.left.property.type === "Identifier") {
      var prop = n.left.property.name;
      if ((opts.writableGlobals || []).indexOf(prop) === -1) {
        report("GP1", "warn", n.left, n.left.object.name + "." + prop,
          n.left.object.name + "." + prop + " = ... creates a global not in writableGlobals");
      }
    }
    /* GP2: a declaration shadowing a well-known global API name. */
    if (n.type === "Identifier" && n.isBinding && (opts.globalApis || []).indexOf(n.name) !== -1) {
      report("GP2", "info", n, n.name,
        'local "' + n.name + '" shadows a well-known global API name');
    }
  });

  return findings;
}

/* Full scan: {files, findings}. */
function scanFiles(opts) {
  var matcher = fsx.makeMatcher(opts.include, opts.exclude);
  var files = fsx.walkFiles(opts.root, { include: opts.include, exclude: opts.exclude }).filter(matcher);
  var findings = [];
  var globals = {};
  (opts.globals || []).forEach(function (g) { globals[g] = true; });
  files.forEach(function (rel) {
    var abs = path.join(opts.root, rel);
    var content;
    try {
      content = fs.readFileSync(abs, "utf8");
    } catch (e) {
      findings.push({
        type: "global-pollution", checkId: "READ", severity: "error", file: rel, line: 0,
        evidence: "file could not be read (" + e.message + ")", verdict: "unreadable"
      });
      return;
    }
    findings = findings.concat(analyzeContent({
      file: rel, content: content,
      globals: globals,
      writableGlobals: opts.writableGlobals || [],
      globalApis: opts.globalApis || []
    }));
  });
  return { files: files.length, findings: findings };
}

module.exports = {
  analyzeContent: analyzeContent,
  scanFiles: scanFiles
};
