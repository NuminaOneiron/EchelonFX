"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/api-surface-checker/lib.js — export surface + baseline.

   The export-extraction belt of the harness (dead-code and
   stale-reference consume the same function): one AST-based extractor for
   every CommonJS and ESM export shape a real project uses —
     module.exports = { ... } literal keys (+ Object.assign(module.exports,…))
     exports.name = …
     module.exports = require("…").x re-export (the whole surface of the
       target is NOT claimed — no names at all, honestly counted)
     ESM: export { a, b as c } / export const/let/var/function/class /
       export default

   Baseline discipline (the snapshot manifest grammar): the surface of
   every scanned file is captured as one deterministic JSON document
   (sorted files, sorted names) and compared against the stored baseline:
     AS1 SURFACE_REMOVED (error) — an exported name the baseline recorded
          is gone (a breaking change: a consumer somewhere may import it);
     AS2 SURFACE_ADDED   (warn)  — a new exported name not in the baseline
          (surface grows — accept it by re-baselining).

   The baseline lives in the harness state location (runtime data, never
   project content) and is (re)written only in update mode or seeded on a
   first run — a fresh deployment converges instead of failing.
   ───────────────────────────────────────────────────────────────────────────── */

var fs = require("fs");
var path = require("path");
var fsx = require("../../../core/services.js");
var syntaxLib = require("../syntax-gate/lib.js");
var lintLib = require("../lint-gate/lib.js");

/* Object.assign's first argument is the surface target when it names the
   CommonJS export object: the Identifier `exports` or the MemberExpression
   `module.exports` (an Identifier literally named "module.exports" is not
   a shape JavaScript parses — the comparison could never fire). */
function isExportsReceiver(node) {
  if (!node) return false;
  if (node.type === "Identifier" && node.name === "exports") return true;
  return node.type === "MemberExpression" && !node.computed &&
    node.object.type === "Identifier" && node.object.name === "module" &&
    node.property.type === "Identifier" && node.property.name === "exports";
}

/* Extract the exported surface of one file's content: a sorted name array
   (plus "__default" for an ESM default export). Unparseable content
   returns {names: [], parseError} — the caller decides how to report. */
function exportNames(content) {
  var ast;
  try {
    ast = syntaxLib.parseContent(content);
  } catch (e) {
    return { names: [], parseError: e.message };
  }
  var names = {};
  lintLib.walkAst(ast, function (n) {
    if (n.type === "AssignmentExpression" && n.left.type === "MemberExpression" &&
        !n.left.computed && n.left.object.type === "Identifier") {
      var obj = n.left.object.name;
      var prop = n.left.property;
      if (obj === "exports" && prop.type === "Identifier") {
        names[prop.name] = true;
      } else if (obj === "module" && prop.name === "exports" &&
          n.right && n.right.type === "ObjectExpression") {
        (n.right.properties || []).forEach(function (p) {
          if (p.type !== "Property") return;
          if (p.key.type === "Identifier") names[p.key.name] = true;
          else if (p.key.type === "Literal" && typeof p.key.value === "string") {
            names[p.key.value] = true;
          }
        });
      }
    }
    if (n.type === "CallExpression" && n.callee &&
        n.callee.type === "MemberExpression" && !n.callee.computed &&
        n.callee.object.type === "Identifier" && n.callee.object.name === "Object" &&
        n.callee.property.name === "assign" && n.arguments &&
        isExportsReceiver(n.arguments[0])) {
      for (var i = 1; i < n.arguments.length; i++) {
        var arg = n.arguments[i];
        if (arg && arg.type === "ObjectExpression") {
          (arg.properties || []).forEach(function (p) {
            if (p.type !== "Property") return;
            if (p.key.type === "Identifier") names[p.key.name] = true;
            else if (p.key.type === "Literal" && typeof p.key.value === "string") {
              names[p.key.value] = true; /* quoted keys, the module.exports arm */
            }
          });
        }
      }
    }
    if (n.type === "ExportNamedDeclaration") {
      (n.declaration ? [n.declaration] : []).forEach(function (d) {
        collectDeclarationNames(d, names);
      });
      (n.specifiers || []).forEach(function (s) {
        if (s.exported && s.exported.name) names[s.exported.name] = true;
      });
    }
    if (n.type === "ExportDefaultDeclaration") {
      names.__default = true;
    }
  });
  return { names: Object.keys(names).sort(), parseError: null };
}

function collectDeclarationNames(d, names) {
  if (!d) return;
  if (d.type === "VariableDeclaration") {
    (d.declarations || []).forEach(function (dd) { collectPatternNames(dd.id, names); });
  } else if ((d.type === "FunctionDeclaration" || d.type === "ClassDeclaration") && d.id) {
    names[d.id.name] = true;
  }
}

function collectPatternNames(p, names) {
  if (!p || typeof p !== "object") return;
  if (p.type === "Identifier") { names[p.name] = true; return; }
  if (p.type === "ObjectPattern") {
    (p.properties || []).forEach(function (pr) { collectPatternNames(pr.value, names); });
  } else if (p.type === "ArrayPattern") {
    (p.elements || []).forEach(function (el) { collectPatternNames(el, names); });
  }
}

/* The deterministic baseline document: {file: [names]} sorted, or {error}. */
function buildSurface(root, opts) {
  var matcher = fsx.makeMatcher(opts.include, opts.exclude);
  var files = fsx.walkFiles(root, { include: opts.include, exclude: opts.exclude }).filter(matcher);
  var surface = {};
  var unparseable = [];
  files.forEach(function (rel) {
    var content;
    try {
      content = fs.readFileSync(path.join(root, rel), "utf8");
    } catch (e) {
      unparseable.push(rel + " (unreadable: " + e.message + ")");
      return;
    }
    var ex = exportNames(content);
    if (ex.parseError) {
      unparseable.push(rel);
      return;
    }
    if (ex.names.length) surface[rel.split(path.sep).join("/")] = ex.names;
  });
  return { surface: surface, unparseable: unparseable.sort(), files: files.length };
}

/* Compare current surface against a baseline document. Returns findings:
   AS1 removed (error), AS2 added (warn). */
function diffSurface(surface, baseline) {
  var findings = [];
  var base = baseline || {};
  Object.keys(base).sort().forEach(function (file) {
    var current = surface[file];
    if (!current) {
      findings.push({
        type: "api-surface", checkId: "AS1", severity: "error", file: file, line: 0,
        evidence: "file gone from the scan universe with a recorded surface (" +
          base[file].length + " export(s))",
        verdict: "surface removed — breaking change for consumers"
      });
      return;
    }
    base[file].forEach(function (name) {
      if (current.indexOf(name) === -1) {
        findings.push({
          type: "api-surface", checkId: "AS1", severity: "error", file: file, line: 0,
          evidence: '"' + name + '" exported in the baseline, gone now',
          verdict: "surface removed — breaking change for consumers"
        });
      }
    });
  });
  Object.keys(surface).sort().forEach(function (file) {
    var prev = base[file];
    if (!prev) {
      findings.push({
        type: "api-surface", checkId: "AS2", severity: "warn", file: file, line: 0,
        evidence: "new file on the surface (" + surface[file].length + " export(s))",
        verdict: "surface added — re-baseline to accept"
      });
      return;
    }
    surface[file].forEach(function (name) {
      if (prev.indexOf(name) === -1) {
        findings.push({
          type: "api-surface", checkId: "AS2", severity: "warn", file: file, line: 0,
          evidence: '"' + name + '" is a new export',
          verdict: "surface added — re-baseline to accept"
        });
      }
    });
  });
  return findings;
}

module.exports = {
  exportNames: exportNames,
  buildSurface: buildSurface,
  diffSurface: diffSurface
};
