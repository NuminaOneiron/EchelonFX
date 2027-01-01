"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/lint-gate/lib.js — a zero-dependency AST lint engine.

   ESLint cannot come along: upstream ships no single-file distro (the
   npm tree is hundreds of interdependent files), and this harness
   deploys by copy with zero installs. So the classic rule set is
   re-implemented on the vendored acorn AST. THE RULES ARE DATA: which
   rules run, at what severity, with what options, is configuration; the
   engine is fixed code pinned by the selftest.

   Implemented rules:
     no-debugger      debugger statements
     no-undef          references that resolve in no scope (globals from
                       config; property accesses, keys, and labels never
                       count as references)
     no-unused-vars    declared bindings never referenced (options:
                       argsIgnorePattern, varsIgnorePattern — "^_" style)
     no-redeclare      the same name declared twice in the same scope
     eqeqeq            == / != (option {null: "ignore"} skips == null)
     semi              statements relying on automatic semicolon insertion
                       (acorn's onInsertedSemicolon callback — exact parser
                       knowledge, not a regex guess)
     no-console        console.<method> calls (option allow: method list)
     no-trailing-spaces lines with trailing whitespace

   Scope model: function scopes with var hoisting (ES5 semantics — the
   harness's own code style). let/const are conservatively counted in the
   nearest function scope: a same-function let shadowing another binding
   is still a redeclare finding, never a miss.
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var fsx = require("../../../core/services.js");
var syntaxLib = require("../syntax-gate/lib.js");

// ── Generic AST walker (depth-first, pre-order) ──────────────────────────────

var SKIP_KEYS = { type: 1, start: 1, end: 1, loc: 1, parent: 1, ownScope: 1, ownBinding: 1 };

function walkAst(node, visitor) {
  if (!node || typeof node !== "object") return;
  if (Array.isArray(node)) {
    for (var i = 0; i < node.length; i++) walkAst(node[i], visitor);
    return;
  }
  if (typeof node.type !== "string") return;
  visitor(node);
  for (var k in node) {
    if (SKIP_KEYS[k]) continue;
    if (!Object.prototype.hasOwnProperty.call(node, k)) continue;
    walkAst(node[k], visitor);
  }
}

/* Parent links: acorn gives none; reference detection needs them. */
function annotateParents(ast) {
  walkAst(ast, function (n) {
    for (var k in n) {
      if (SKIP_KEYS[k]) continue;
      if (!Object.prototype.hasOwnProperty.call(n, k)) continue;
      var v = n[k];
      if (v && typeof v === "object" && typeof v.type === "string") v.parent = n;
      else if (Array.isArray(v)) {
        for (var i = 0; i < v.length; i++) {
          if (v[i] && typeof v[i] === "object" && typeof v[i].type === "string") v[i].parent = n;
        }
      }
    }
  });
}

// ── Scope analysis ───────────────────────────────────────────────────────────

function newScope(type, parent) {
  return { type: type, parent: parent, names: {}, children: [] };
}

/* Declare a name in scope. kind: "var" | "function" | "param" | "class".
   A second declaration of an already-bound name is a REDECLARE: recorded
   on the binding (lastNode carries the newest site for reporting). */
function declare(scope, name, node, kind) {
  var existing = scope.names[name];
  if (existing) {
    existing.redeclared = true;
    existing.lastNode = node;
    return existing;
  }
  var b = { node: node, refs: 0, kind: kind || "var", redeclared: false, lastNode: node };
  scope.names[name] = b;
  return b;
}

/* Bind a declaration pattern (Identifier or nested pattern). Every
   Identifier that lands here is a BINDING SITE — marked on the node so
   the reference pass never counts a destructured binding ({a}, {a: b},
   [x], ...p, a = 1) as a use of itself. */
function bindPattern(scope, p, kind) {
  if (!p || typeof p !== "object") return;
  if (p.type === "Identifier") {
    p.isBinding = true;
    declare(scope, p.name, p, kind);
    return;
  }
  if (p.type === "AssignmentPattern") { bindPattern(scope, p.left, kind); return; }
  if (p.type === "RestElement") { bindPattern(scope, p.argument, kind); return; }
  if (p.type === "ObjectPattern") {
    (p.properties || []).forEach(function (pr) {
      if (pr.type === "RestElement") { bindPattern(scope, pr.argument, kind); return; }
      /* Shorthand {a}: acorn materializes key and value as DISTINCT node
         objects at the same span — both are binding positions. The key
         twin must be marked too, or the reference pass counts it as a
         use and the destructured binding can never be "unused". (In an
         object EXPRESSION shorthand is a real reference; in a PATTERN,
         which is the only place this code runs, it is a binding.) */
      if (pr.shorthand && pr.key && pr.key.type === "Identifier" && !pr.computed) {
        pr.key.isBinding = true;
      }
      bindPattern(scope, pr.value, kind);
    });
    return;
  }
  if (p.type === "ArrayPattern") {
    (p.elements || []).forEach(function (el) { bindPattern(scope, el, kind); });
  }
}

function isFunctionNode(n) {
  return n.type === "FunctionDeclaration" || n.type === "FunctionExpression" ||
    n.type === "ArrowFunctionExpression";
}

/* Recursive scope builder. Natural recursion means function bodies push a
   scope on entry and restore the caller's scope on exit — no timing
   hazards. Every function/catch/Program node gets ownScope attached;
   every binding Identifier is marked isBinding (bindPattern) so the
   reference pass never mistakes a declaration for a use. */
function buildScopes(ast, root) {
  function visit(node, scope) {
    if (!node || typeof node !== "object") return;
    if (Array.isArray(node)) {
      for (var i = 0; i < node.length; i++) visit(node[i], scope);
      return;
    }
    if (typeof node.type !== "string") return;

    if (node.type === "Program") {
      node.ownScope = root;
      (node.body || []).forEach(function (st) { visit(st, root); });
      return;
    }
    if (isFunctionNode(node) || node.type === "CatchClause") {
      var fnScope = newScope(node.type === "CatchClause" ? "catch" : "function", scope);
      scope.children.push(fnScope);
      node.ownScope = fnScope;
      if (node.id && node.type === "FunctionDeclaration") {
        /* Hoisted: a declaration's name binds in the ENCLOSING scope. */
        declare(scope, node.id.name, node.id, "function");
      } else if (node.id) {
        /* A function expression's name binds in its own scope. */
        declare(fnScope, node.id.name, node.id, "function-name");
      }
      if (node.type === "CatchClause") {
        if (node.param) bindPattern(fnScope, node.param, "catch-param");
        visit(node.body, fnScope);
        return;
      }
      (node.params || []).forEach(function (p) { bindPattern(fnScope, p, "param"); });
      visit(node.body, fnScope);
      return;
    }
    if (node.type === "VariableDeclaration") {
      (node.declarations || []).forEach(function (d) {
        var kind = node.kind === "let" || node.kind === "const" ? "let" : "var";
        bindPattern(scope, d.id, kind);
        if (d.init) visit(d.init, scope);
      });
      return;
    }
    if (node.type === "VariableDeclarator") return; /* unreachable via arrays */
    if (node.type === "ClassDeclaration" && node.id) {
      declare(scope, node.id.name, node.id, "class");
      if (node.body) visit(node.body, scope);
      return;
    }
    if (node.type === "ImportDeclaration") {
      (node.specifiers || []).forEach(function (s) {
        if (s.local) declare(scope, s.local.name, s.local, "import");
      });
      return;
    }
    if (node.type === "ExportNamedDeclaration" || node.type === "ExportDefaultDeclaration") {
      /* export {a as b}: the local a is a REFERENCE, not a declaration —
         credited once by the reference pass (this walk never counts it,
         so `export {a}` no longer double-credits the binding). export
         default <expr>: plain expression visit. */
      if (node.declaration) visit(node.declaration, scope);
      return;
    }
    if (node.type === "BlockStatement") {
      /* Blocks are transparent (var hoisting). let/const inside count in
         the nearest function scope — the conservative direction. */
      (node.body || []).forEach(function (st) { visit(st, scope); });
      return;
    }
    if (node.type === "IfStatement") {
      visit(node.test, scope);
      visit(node.consequent, scope);
      visit(node.alternate, scope);
      return;
    }
    if (node.type === "ForStatement") {
      /* The classic for loop: init is the declaration slot (`for (var i
         = 0; ...)` — acorn names it init; left/right belong to for-in/of). */
      if (node.init) visit(node.init, scope);
      if (node.test) visit(node.test, scope);
      if (node.update) visit(node.update, scope);
      if (node.body) visit(node.body, scope);
      return;
    }
    if (node.type === "ForInStatement" || node.type === "ForOfStatement") {
      if (node.left && node.left.type === "VariableDeclaration") visit(node.left, scope);
      else if (node.left && node.left.type === "Identifier") {
        /* for (k in x) without var: a use/assignment of an EXISTING
           binding when one is in scope (counted as a reference — it must
           never redeclare), and a loop-created binding when none is. */
        var existing = lookup(scope, node.left.name);
        if (existing) existing.refs++;
        else declare(scope, node.left.name, node.left, "var");
      } else if (node.left) bindPattern(scope, node.left, "var");
      if (node.right) visit(node.right, scope);
      if (node.body) visit(node.body, scope);
      return;
    }
    if (node.type === "LabeledStatement") {
      visit(node.body, scope);
      return;
    }
    if (node.type === "TryStatement") {
      visit(node.block, scope);
      if (node.handler) visit(node.handler, scope);
      if (node.finalizer) visit(node.finalizer, scope);
      return;
    }
    if (node.type === "SwitchStatement") {
      visit(node.discriminant, scope);
      (node.cases || []).forEach(function (c) {
        if (c.test) visit(c.test, scope);
        (c.consequent || []).forEach(function (st) { visit(st, scope); });
      });
      return;
    }
    /* Default: visit all child properties in the generic walker so nothing
       is missed; expressions need no scope events. */
    for (var k in node) {
      if (SKIP_KEYS[k]) continue;
      if (!Object.prototype.hasOwnProperty.call(node, k)) continue;
      visit(node[k], scope);
    }
  }

  /* FunctionDeclaration bodies must run in the function's OWN scope, but
     the scope is created when the visitor reaches the node — declare the
     name first, create the scope, then descend. Handled by the dedicated
     branch above; this call starts the walk. */
  visit(ast, root);
  return root;
}

function lookup(scope, name) {
  var s = scope;
  while (s) {
    if (s.names[name]) return s.names[name];
    s = s.parent;
  }
  return null;
}

/* Scope-owner resolution for a reference node: nearest enclosing
   function/catch/Program (blocks are transparent). */
function scopeFor(node, root) {
  var n = node.parent;
  while (n) {
    if (n.ownScope) return n.ownScope;
    if (n.type === "Program") return root;
    n = n.parent;
  }
  return root;
}

/* Is this Identifier a real reference (not a declaration position, property
   access, key, label, or destructuring binding site)? Declarations must
   not count as uses — otherwise nothing could ever be "unused". A
   shorthand object EXPRESSION ({a}) materializes key and value as distinct
   Identifier twins at one span: the key sits in key position (never a
   reference — the bindPattern twin-marking covers the pattern side), only
   the value is, so one occurrence yields exactly one no-undef finding. */
function isReference(node) {
  var p = node.parent;
  if (!p) return false;
  if (node.isBinding) return false;
  if (p.type === "MemberExpression" && p.property === node && !p.computed) return false;
  if (p.type === "Property" && p.key === node && !p.computed) return false;
  if ((p.type === "MethodDefinition" || p.type === "PropertyDefinition") && p.key === node && !p.computed) return false;
  if (p.type === "LabeledStatement" && p.label === node) return false;
  if ((p.type === "BreakStatement" || p.type === "ContinueStatement") && p.label === node) return false;
  if (p.type === "ImportSpecifier" || p.type === "ImportDefaultSpecifier" ||
      p.type === "ImportNamespaceSpecifier") return false;
  if (p.type === "ExportSpecifier") {
    /* The exported name is never a reference. The local name is a
       reference ONLY for a local re-export (`export {a}` credits the
       binding) — in an export-FROM clause (`export {a} from "./x"`,
       including `export {default as v} from …`) the "local" side names
       the REMOTE module's export, so it must resolve nowhere here. */
    if (p.exported === node) return false;
    var decl = p.parent;
    if (decl && decl.type === "ExportNamedDeclaration" && decl.source) return false;
    return true;
  }
  /* Declaration positions. */
  if (p.type === "VariableDeclarator" && p.id === node) return false;
  if (p.type === "CatchClause" && p.param === node) return false;
  if ((p.type === "FunctionDeclaration" || p.type === "FunctionExpression" ||
       p.type === "ClassDeclaration") && p.id === node) return false;
  if ((p.type === "FunctionDeclaration" || p.type === "FunctionExpression" ||
       p.type === "ArrowFunctionExpression") && p.params && p.params.indexOf(node) !== -1) return false;
  return true;
}

// ── Lint one file ────────────────────────────────────────────────────────────

function toRe(pattern) {
  if (!pattern) return null;
  try {
    return new RegExp(pattern);
  } catch (e) {
    /* Loud refusal — a malformed ignore pattern must never silently
       disable the rule it configures (the normalizeRules discipline). */
    throw new Error("lint-gate: invalid ignore pattern " + JSON.stringify(pattern) + ": " + e.message);
  }
}

function lintContent(opts) {
  var content = opts.content;
  var rules = opts.rules || {};
  var globals = opts.globals || {};
  var file = opts.file || "<text>";
  var findings = [];

  var insertedSemicolons = [];
  var ast;
  try {
    ast = syntaxLib.parseContent(content, function (end) { insertedSemicolons.push(end); });
  } catch (e) {
    findings.push({
      type: "lint", checkId: "PARSE", severity: "error", file: file, line: 0,
      evidence: String(e.message), verdict: "does not parse under the lint engine"
    });
    return findings;
  }

  annotateParents(ast);
  var root = newScope("module", null);
  buildScopes(ast, root);

  /* Line lookup: offsets of every "\n", computed once per file; a
     finding's line is the count of newlines before it (binary search —
     never a rescan of the file per finding). */
  var lineOffsets = [];
  for (var ci = 0; ci < content.length; ci++) {
    if (content.charAt(ci) === "\n") lineOffsets.push(ci);
  }
  function locLine(pos) {
    var lo = 0;
    var hi = lineOffsets.length;
    while (lo < hi) {
      var mid = (lo + hi) >> 1;
      if (lineOffsets[mid] < pos) lo = mid + 1;
      else hi = mid;
    }
    return lo + 1;
  }

  function push(ruleId, line, evidence) {
    var entry = rules[ruleId];
    if (!entry) return;
    findings.push({
      type: "lint",
      checkId: ruleId,
      severity: entry.severity,
      file: file,
      line: line,
      evidence: evidence,
      verdict: ruleId
    });
  }

  /* Node-level rules: no-debugger, eqeqeq, no-console. */
  walkAst(ast, function (n) {
    if (rules["no-debugger"] && n.type === "DebuggerStatement") {
      push("no-debugger", locLine(n.start), "debugger statement");
    }
    if (rules.eqeqeq && n.type === "BinaryExpression" &&
        (n.operator === "==" || n.operator === "!=")) {
      var o = rules.eqeqeq.options || {};
      if (o.null === "ignore") {
        var isNull = function (x) { return x && x.type === "Literal" && x.value === null; };
        if (isNull(n.left) || isNull(n.right)) return;
      }
      push("eqeqeq", locLine(n.start),
        "use " + (n.operator === "==" ? "===" : "!==") + " instead of " + n.operator);
    }
    if (rules["no-console"] && n.type === "CallExpression" && n.callee &&
        n.callee.type === "MemberExpression" && !n.callee.computed &&
        n.callee.object.type === "Identifier" && n.callee.object.name === "console") {
      var method = n.callee.property ? n.callee.property.name : "";
      var allow = (rules["no-console"].options && rules["no-console"].options.allow) || [];
      if (allow.indexOf(method) === -1) {
        push("no-console", locLine(n.start), "console." + method +
          " is not in the allow list (" + (allow.join(", ") || "none") + ")");
      }
    }
  });

  /* semi: every ASI insertion the parser made is a missing semicolon. */
  if (rules.semi) {
    insertedSemicolons.forEach(function (pos) {
      push("semi", locLine(pos), "missing semicolon (automatic insertion relied upon)");
    });
  }

  /* Reference pass: no-undef + ref counting for no-unused-vars. */
  walkAst(ast, function (n) {
    if (n.type !== "Identifier") return;
    if (!isReference(n)) return;
    var scope = scopeFor(n, root);
    var b = lookup(scope, n.name);
    if (b) {
      b.refs++;
      return;
    }
    if (globals[n.name]) return;
    if (rules["no-undef"]) {
      push("no-undef", locLine(n.start), '"' + n.name + '" is not defined');
    }
  });

  /* no-unused-vars: declared, zero references, not ignore-patterned. */
  if (rules["no-unused-vars"]) {
    var o = rules["no-unused-vars"].options || {};
    var argsPat = toRe(o.argsIgnorePattern);
    var varsPat = toRe(o.varsIgnorePattern);
    var all = [];
    collectAllScopes(root, all);
    all.forEach(function (s) {
      Object.keys(s.names).sort().forEach(function (name) {
        var b = s.names[name];
        if (b.refs > 0) return;
        /* Catch params are never reported (ESLint's caughtErrors default:
           "none"), and function-expression names exist for recursion —
           both are exempt by design, not oversight. */
        if (b.kind === "catch-param" || b.kind === "function-name") return;
        if (b.kind === "param" && argsPat && argsPat.test(name)) return;
        if (b.kind !== "param" && varsPat && varsPat.test(name)) return;
        push("no-unused-vars", locLine(b.node ? b.node.start : 0),
          '"' + name + '" is declared but never referenced');
      });
    });
  }

  /* no-redeclare: bindings flagged during the scope build. Report at the
     NEWEST site (lastNode) — the second declaration is the mistake. */
  if (rules["no-redeclare"]) {
    var all2 = [];
    collectAllScopes(root, all2);
    all2.forEach(function (s) {
      Object.keys(s.names).sort().forEach(function (name) {
        var b = s.names[name];
        if (!b.redeclared) return;
        push("no-redeclare", locLine(b.lastNode ? b.lastNode.start : b.node.start),
          '"' + name + '" is declared more than once in the same scope');
      });
    });
  }

  /* no-trailing-spaces: raw line scan (a CRLF file's trailing \r is
     line ending, not content — stripped before the test so trailing
     whitespace is still reported on Windows checkouts). */
  if (rules["no-trailing-spaces"]) {
    var lines = content.split("\n");
    for (var li = 0; li < lines.length; li++) {
      if (/[ \t]+$/.test(lines[li].replace(/\r$/, ""))) {
        push("no-trailing-spaces", li + 1, "trailing whitespace");
      }
    }
  }

  return findings;
}

function collectAllScopes(scope, out) {
  out.push(scope);
  (scope.children || []).forEach(function (c) { collectAllScopes(c, out); });
}

// ── Config normalization ─────────────────────────────────────────────────────

/* Rules arrive as data: {"no-debugger": "error", eqeqeq: ["warn", {...}]}.
   Normalize to {id: {severity, options}}; "off" removes the rule.
   Unknown rule ids and unknown severities throw — loud refusal, never a
   silent skip and never a silently downgraded finding. */
var KNOWN_RULES = [
  "no-debugger", "no-undef", "no-unused-vars", "no-redeclare", "eqeqeq",
  "semi", "no-console", "no-trailing-spaces"
];
var KNOWN_SEVERITIES = ["error", "warn", "info", "off"];

function normalizeRules(raw) {
  var out = {};
  var src = raw || {};
  Object.keys(src).forEach(function (id) {
    if (KNOWN_RULES.indexOf(id) === -1) {
      throw new Error("lint-gate: unknown rule " + JSON.stringify(id) +
        " (implemented: " + KNOWN_RULES.join(", ") + ")");
    }
    var v = src[id];
    var severity = "error";
    var options = {};
    if (typeof v === "string") severity = v;
    else if (Array.isArray(v)) {
      severity = v[0];
      if (v.length > 1 && v[1] && typeof v[1] === "object") options = v[1];
    } else if (v && typeof v === "object") {
      severity = v.severity || "error";
      options = v.options || {};
    }
    if (severity === "off") return;
    if (KNOWN_SEVERITIES.indexOf(severity) === -1) {
      throw new Error("lint-gate: rule " + JSON.stringify(id) + " has unknown severity " +
        JSON.stringify(severity) + " (allowed: " + KNOWN_SEVERITIES.join(", ") + ")");
    }
    out[id] = { severity: severity, options: options };
  });
  return out;
}

/* Globals arrive as data: an array of names or a {name: "readonly"} map. */
function normalizeGlobals(raw) {
  var out = {};
  if (Array.isArray(raw)) {
    raw.forEach(function (g) { out[g] = "readonly"; });
  } else if (raw && typeof raw === "object") {
    Object.keys(raw).forEach(function (g) { out[g] = raw[g]; });
  }
  return out;
}

/* Full scan of a matched file set. */
function scanFiles(opts) {
  var matcher = fsx.makeMatcher(opts.include, opts.exclude);
  var files = fsx.walkFiles(opts.root, { include: opts.include, exclude: opts.exclude }).filter(matcher);
  var findings = [];
  files.forEach(function (rel) {
    var abs = path.join(opts.root, rel);
    var content;
    try {
      content = fsx.readFileCached(abs);
    } catch (e) {
      findings.push({
        type: "lint", checkId: "READ", severity: "error", file: rel, line: 0,
        evidence: "unreadable (" + e.message + ")", verdict: "unreadable"
      });
      return;
    }
    var fileFindings = lintContent({
      content: content,
      rules: opts.rules,
      globals: opts.globals,
      file: rel
    });
    /* A push loop, never findings.concat per file: concat allocates a new
       array per file, which is quadratic in the finding count on large
       trees with many hits. */
    for (var i = 0; i < fileFindings.length; i++) findings.push(fileFindings[i]);
  });
  return { files: files.length, findings: findings };
}

module.exports = {
  walkAst: walkAst,
  annotateParents: annotateParents,
  newScope: newScope,
  buildScopes: buildScopes,
  lookup: lookup,
  scopeFor: scopeFor,
  lintContent: lintContent,
  normalizeRules: normalizeRules,
  normalizeGlobals: normalizeGlobals,
  scanFiles: scanFiles
};
