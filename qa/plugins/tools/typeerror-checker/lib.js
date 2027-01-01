"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/typeerror-checker/lib.js — TypeError patterns, statically.

   Acorn AST analysis, no execution,
   no mocks — the TypeError classes that only surface on specific code
   paths. Checks (severities are data in config.json):

     T1  VAR_IN_LOOP_ASYNC (error) — var declared inside a loop body and
         referenced inside a .then/.catch/setTimeout/setInterval callback
         in the same body: the binding is shared across iterations, so the
         callback reads the LAST iteration's value (use let)
     T4  AWAIT_IN_NONASYNC (error) — await outside any async function
         (top-level await is exempt ONLY in .mjs files — true ES modules,
         where ES2022 top-level await is legal; in .js/.cjs files it
         throws at runtime under Node CJS, so T4 fires there)
     T5  NULL_DEREF_AFTER_OPTIONAL (warn) — path-sensitive engine: a base
         ?.-accessed earlier in a function, later dereferenced WITHOUT ?.
         on a path where no guard proves it non-null. Recognized guards:
         guard-return/throw, if/else branches, short-circuit chains,
         ternaries, loop conditions, switch cases, chain protection
         (x?.a.b), reassignment reset, coalescing fallback literals; every
         function boundary (nested closures included) gets a FRESH scope —
         the rule can over-warn but never hides a real deref
     T6  PROTOTYPE_ATTRIBUTE_READ (info) — <Ctor>.prototype.<prop> read as
         a VALUE outside the safe-context idiom table (direct invocation,
         .call/.apply/.bind, assignment target, delete operand, the
         typeof === "function" method probe, save-for-later reads): a
         WebIDL attribute read off the prototype invokes its getter with
         the wrong receiver and throws Illegal invocation in browsers

   Why this tool parses by itself instead of using the canonical parse
   from qa/plugins/tools/syntax-gate/lib.js: that parse accepts both
   module and script shapes in one permissive mode and sets no locations,
   while every rule here attributes findings by node.loc (line 0 findings
   are not actionable) and needs its own exact parse policy. So
   parseSource parses in script mode first (classic files plus
   allowReturnOutsideFunction), retries module mode for ESM shapes
   that fail script mode (a parse-fail skip would otherwise read
   identically to a clean file), and returns null ONLY for a genuine
   syntax error (syntax-gate owns that verdict; such files contribute
   nothing here). Boundary: acorn does not strip shebang lines, so #!
   files fail both modes and contribute nothing.

   Suppression (harness convention): a comment carrying type-ok: T1 (or
   T4/T5/T6) on the finding's line or the line above suppresses that
   checkId for that finding.
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var fs = require("fs");
var fsx = require("../../../core/services.js");
var acorn = require("../../../vendor/acorn.js");

/* ── Severities as data ──────────────────────────────────────────────────── */

var CHECK_IDS = ["T1", "T4", "T5", "T6"];
var SEVERITY_WORDS = ["error", "warn", "info"];
var DEFAULT_SEVERITIES = { T1: "error", T4: "error", T5: "warn", T6: "info" };

/* Validate and default the {T1: "error", ...} map. Unknown checkId keys
   and non-error|warn|info values throw loudly — init calls this so a bad
   config fails the plugin at startup, not midway through a scan. */
function normalizeSeverities(raw) {
  var out = {};
  for (var i = 0; i < CHECK_IDS.length; i++) {
    out[CHECK_IDS[i]] = DEFAULT_SEVERITIES[CHECK_IDS[i]];
  }
  if (raw === undefined || raw === null) return out;
  if (typeof raw !== "object" || Array.isArray(raw)) {
    throw new Error("typeerror-checker: severities must be an object " +
      "{T1|T4|T5|T6: error|warn|info}");
  }
  Object.keys(raw).forEach(function (k) {
    if (CHECK_IDS.indexOf(k) === -1) {
      throw new Error("typeerror-checker: unknown severities key " + JSON.stringify(k) +
        " (allowed: " + CHECK_IDS.join(", ") + ")");
    }
    if (SEVERITY_WORDS.indexOf(raw[k]) === -1) {
      throw new Error("typeerror-checker: severity for " + k +
        " must be error|warn|info, got " + JSON.stringify(raw[k]));
    }
    out[k] = raw[k];
  });
  return out;
}

/* ── Parse policy ────────────────────────────────────────────────────────── */

/* parseSource policy — script mode first (classic files plus
   allowReturnOutsideFunction), a module-mode retry for ESM shapes that
   fail script mode, null ONLY for a genuine syntax error. */
function parseSource(code) {
  try {
    return acorn.parse(code, {
      ecmaVersion: 2022,
      sourceType: "script",
      allowReturnOutsideFunction: true,
      locations: true
    });
  } catch (eScript) {
    /* no-silent-catch: a script-mode failure falls through to the module retry */
    try {
      return acorn.parse(code, {
        ecmaVersion: 2022,
        sourceType: "module",
        locations: true
      });
    } catch (eModule) {
      /* no-silent-catch: a genuine syntax error is syntax-gate's verdict */
      return null;
    }
  }
}

/* ── Shared ancestor-tracking walker ────────────────────────────────────── */

/* Depth-first pre-order walk carrying the full parent chain. The T1/T4/T6
   rules all need ancestor context; one walker serves all of them. onNode
   receives the node and its chain INCLUDING the node itself. */
function walkChain(node, ancestors, onNode) {
  if (!node || typeof node !== "object") return;
  var here = ancestors.concat([node]);
  onNode(node, here);
  for (var key in node) {
    if (key === "type" || key === "loc" || key === "start" || key === "end" || key === "range") {
      continue;
    }
    var child = node[key];
    if (Array.isArray(child)) {
      for (var i = 0; i < child.length; i++) {
        if (child[i] && typeof child[i] === "object" && child[i].type) {
          walkChain(child[i], here, onNode);
        }
      }
    } else if (child && typeof child === "object" && child.type) {
      walkChain(child, here, onNode);
    }
  }
}

function lineOf(node) {
  return node && node.loc && node.loc.start ? node.loc.start.line : 0;
}

/* ── T1: var-in-loop + async closure ─────────────────────────────────────── */

/* Innermost-first: does an async function enclose us? (first function on
   the chain decides — T4's context test.) */
function isInAsyncContext(chain) {
  for (var i = chain.length - 1; i >= 0; i--) {
    var node = chain[i];
    var isFn = node.type === "FunctionDeclaration" || node.type === "FunctionExpression" ||
      node.type === "ArrowFunctionExpression";
    if (isFn) return node.async === true;
  }
  return false;
}

/* Top-level test: does the chain reach Program without crossing ANY
   function boundary? (isInAsyncContext answers the nearest function;
   this answers whether one exists at all — the module top-level case.) */
function chainHasFunction(chain) {
  for (var j = chain.length - 2; j >= 0; j--) {
    var kind = chain[j].type;
    if (kind === "FunctionDeclaration" || kind === "FunctionExpression" ||
      kind === "ArrowFunctionExpression") return true;
  }
  return false;
}

/* Is the node inside a .then()/.catch() argument or a setTimeout/setInterval
   callback? Deliberately crosses function boundaries — the callback IS a
   function nested inside the call. */
function isInAsyncCallback(chain) {
  for (var i = chain.length - 1; i >= 0; i--) {
    var node = chain[i];
    if (node.type === "CallExpression" && node.callee && node.callee.type === "MemberExpression") {
      var prop = node.callee.property;
      if (prop && prop.type === "Identifier" && (prop.name === "then" || prop.name === "catch")) {
        return true;
      }
    }
    if (node.type === "CallExpression" && node.callee && node.callee.type === "Identifier" &&
      (node.callee.name === "setTimeout" || node.callee.name === "setInterval")) return true;
  }
  return false;
}

/* Which async-callback shape encloses us: ".then()", ".catch()",
   "setTimeout", "setInterval" — "callback" when no shape matches. */
function asyncCallbackType(chain) {
  for (var i = chain.length - 1; i >= 0; i--) {
    var a = chain[i];
    if (a.type === "CallExpression" && a.callee && a.callee.type === "MemberExpression") {
      var prop = a.callee.property;
      if (prop && prop.type === "Identifier" && (prop.name === "then" || prop.name === "catch")) {
        return "." + prop.name + "()";
      }
    }
    if (a.type === "CallExpression" && a.callee && a.callee.type === "Identifier" &&
      (a.callee.name === "setTimeout" || a.callee.name === "setInterval")) {
      return a.callee.name;
    }
  }
  return "callback";
}

/* Nearest enclosing loop, stopping at function boundaries (a var never
   crosses one). Doubles as the in-loop test: a loop found before any
   function boundary means "inside a loop". */
function enclosingLoop(chain) {
  for (var i = chain.length - 1; i >= 0; i--) {
    var a = chain[i];
    if (a.type === "ForStatement" || a.type === "WhileStatement" ||
      a.type === "DoWhileStatement" || a.type === "ForInStatement" ||
      a.type === "ForOfStatement") {
      return a;
    }
    var isFn = a.type === "FunctionDeclaration" || a.type === "FunctionExpression" ||
      a.type === "ArrowFunctionExpression";
    if (isFn) return null; // a var never crosses a function boundary
  }
  return null;
}

/* Names bound by a declarator id (Identifier or nested pattern). */
function varNamesOf(id) {
  if (id.type === "Identifier") return [id.name];
  if (id.type === "ArrayPattern") {
    var names = [];
    for (var i = 0; i < id.elements.length; i++) {
      if (id.elements[i]) names = names.concat(varNamesOf(id.elements[i]));
    }
    return names;
  }
  if (id.type === "ObjectPattern") {
    var onames = [];
    for (var j = 0; j < id.properties.length; j++) {
      var prop = id.properties[j];
      if (prop.type === "Property" && prop.value) {
        onames = onames.concat(varNamesOf(prop.value));
      } else if (prop.type === "RestElement") {
        onames = onames.concat(varNamesOf(prop.argument));
      }
    }
    return onames;
  }
  return [];
}

/* Walk a subtree for identifiers from `names` that sit inside an async
   callback; onFound(refNode, varName, callbackType) fires per reference. */
function findAsyncRef(node, names, onFound) {
  walkChain(node, [], function (n, chain) {
    if (n.type !== "Identifier" || names.indexOf(n.name) === -1) return;
    if (!isInAsyncCallback(chain)) return;
    onFound(n, n.name, asyncCallbackType(chain));
  });
}

function checkT1(ast, file, severities) {
  var findings = [];

  function report(refNode, varName, callbackType) {
    findings.push({
      type: "typeerror-risk",
      checkId: "T1",
      severity: severities.T1,
      file: file,
      line: lineOf(refNode),
      symbol: varName,
      evidence: "var '" + varName + "' declared with `var` inside a loop is captured by an async " +
        callbackType + " callback — use `let` to give each iteration its own binding " +
        "(avoids the var-in-loop + async-closure bug)",
      verdict: "typeerror-risk"
    });
  }

  function onNode(node, chain) {
    if (node.type !== "VariableDeclaration" || node.kind !== "var") return;
    var loop = enclosingLoop(chain);
    if (!loop) return;
    var names = [];
    for (var d = 0; d < node.declarations.length; d++) {
      names = names.concat(varNamesOf(node.declarations[d].id));
    }
    var body = loop.body;
    if (!body || body.type !== "BlockStatement") return;
    for (var s = 0; s < body.body.length; s++) {
      findAsyncRef(body.body[s], names, report);
    }
  }

  walkChain(ast, [], onNode);
  return findings;
}

/* ── T4: await outside an async function ─────────────────────────────────── */

function checkT4(ast, file, severities) {
  var findings = [];

  function onAwait(node, chain) {
    if (node.type !== "AwaitExpression") return;
    if (isInAsyncContext(chain)) return;
    /* ES2022 top-level await is legal in a TRUE module — and the
       harness's reliable signal for one is the .mjs extension (Node
       treats .mjs as ESM unconditionally). A .js/.cjs file whose
       top-level await only parses via the module retry is a script
       using illegal top-level await: Node CJS throws at runtime, and
       T4 fires (the origin's pinned verdict). */
    if (/\.mjs$/.test(file) && !chainHasFunction(chain)) return;
    findings.push({
      type: "typeerror-risk",
      checkId: "T4",
      severity: severities.T4,
      file: file,
      line: lineOf(node),
      symbol: "await",
      evidence: "await used outside an async function — will throw SyntaxError at runtime",
      verdict: "typeerror-risk"
    });
  }

  walkChain(ast, [], onAwait);
  return findings;
}

/* ── T5: null deref after optional chaining ──────────────────────────────── */

/* Does executing this statement (unconditionally) exit the enclosing
   function or loop iteration? Used for the guard-return idiom: after
   `if (!x) return;` the code below the if only runs when x is truthy. */
function t5Exits(n) {
  if (!n || typeof n !== "object") return false;
  if (n.type === "ReturnStatement" || n.type === "ThrowStatement" ||
    n.type === "BreakStatement" || n.type === "ContinueStatement") {
    return true;
  }
  if (n.type === "BlockStatement") {
    var body = n.body || [];
    for (var i = 0; i < body.length; i++) {
      if (t5Exits(body[i])) return true;
    }
    return false;
  }
  if (n.type === "IfStatement") {
    return t5Exits(n.consequent) && t5Exits(n.alternate);
  }
  if (n.type === "LabeledStatement") return t5Exits(n.body);
  return false;
}

/* Does this member/call chain contain an optional (short-circuit) link?
   Walks the object/callee spine only, not arguments or nested exprs. */
function t5HasOptionalLink(e) {
  while (e && typeof e === "object") {
    if (e.type === "ChainExpression") {
      e = e.expression;
      continue;
    }
    if (e.type === "MemberExpression" || e.type === "CallExpression") {
      if (e.optional) return true;
      e = e.object || e.callee;
      continue;
    }
    break;
  }
  return false;
}

/* Best-effort collection of names declared by a for-in/for-of left side
   (Identifier or any ObjectPattern/ArrayPattern nesting). */
function t5DeclaredNames(pat) {
  var names = [];
  function visit(p) {
    if (!p || typeof p !== "object") return;
    if (p.type === "Identifier") names.push(p.name);
    else if (p.type === "ObjectPattern") {
      (p.properties || []).forEach(function (pr) {
        visit(pr.value || pr.argument);
      });
    } else if (p.type === "ArrayPattern") (p.elements || []).forEach(visit);
    else if (p.type === "AssignmentPattern") visit(p.left);
    else if (p.type === "RestElement") visit(p.argument);
  }
  visit(pat);
  return names;
}

/* Base variable name of an expression: a.b.c → "a", x?.y → "x". */
function getBaseName(node) {
  if (!node) return null;
  if (node.type === "Identifier") return node.name;
  if (node.type === "MemberExpression") return getBaseName(node.object);
  if (node.type === "ChainExpression") return getBaseName(node.expression);
  if (node.type === "CallExpression") return getBaseName(node.callee);
  return null;
}

/* For a test expression, the base names KNOWN non-nullish when the test
   evaluates truthy vs falsy. Conservative: unknown shapes contribute
   nothing. `x?.a` contributes x to the TRUTHY set only; a plain `x.a`
   contributes x to both sets (evaluating it at all proves x non-null). */
function t5Mentions(expr) {
  function empty() {
    return { truthy: {}, falsy: {} };
  }
  function truthyOf(names) {
    var o = empty();
    if (names) for (var k in names) o.truthy[k] = true;
    return o;
  }
  function bothOf(names) {
    var o = empty();
    if (names) {
      for (var k in names) {
        o.truthy[k] = true;
        o.falsy[k] = true;
      }
    }
    return o;
  }
  function mergeInto(a, b) {
    for (var k in b.truthy) a.truthy[k] = true;
    for (var k2 in b.falsy) a.falsy[k2] = true;
    return a;
  }
  function swap(a) {
    var o = empty();
    for (var k in a.truthy) o.falsy[k] = true;
    for (var k2 in a.falsy) o.truthy[k2] = true;
    return o;
  }
  function nameMap(n) {
    var o = {};
    if (n) o[n] = true;
    return o;
  }
  function unionNames(a, b) {
    var o = {};
    for (var k in a) o[k] = true;
    for (var k2 in b) o[k2] = true;
    return o;
  }
  /* Branch-independent knowledge: names in BOTH sets of a result (a plain
     `x.a` operand is evaluated on either branch ⇒ x non-null). */
  function stableOf(r) {
    var o = {};
    for (var k in r.truthy) if (r.falsy[k]) o[k] = true;
    return o;
  }

  function visit(e) {
    if (!e || typeof e !== "object") return empty();
    switch (e.type) {
      case "Identifier":
        // x truthy ⇒ x non-null. (x falsy ⇒ unknown.)
        return truthyOf(nameMap(e.name));
      case "UnaryExpression":
        if (e.operator === "!") return swap(visit(e.argument));
        // typeof x / -x / void x: operand evaluated, branch-independent.
        return bothOf(stableOf(visit(e.argument)));
      case "ChainExpression":
        return visit(e.expression);
      case "MemberExpression": {
        var root = getBaseName(e);
        var nm = nameMap(root);
        if (e.optional || t5HasOptionalLink(e.object)) {
          // x?.a (or x?.a.b): truthy ⇒ base non-null; falsy ⇒ unknown.
          return truthyOf(nm);
        }
        // Plain x.a.b: evaluated on either branch ⇒ base non-null.
        return bothOf(nm);
      }
      case "CallExpression":
      case "NewExpression": {
        // The call executing at all proves the callee chain evaluated
        // without short-circuiting ⇒ its truthy-mentioned bases are
        // non-null on BOTH branches (e.g. `targetMap?.get(id)`).
        var cv = visit(e.callee);
        var res = bothOf(unionNames(stableOf(cv), cv.truthy));
        var args = e.arguments || [];
        for (var i = 0; i < args.length; i++) {
          mergeInto(res, bothOf(stableOf(visit(args[i]))));
        }
        return res;
      }
      case "BinaryExpression": {
        var l = e.left;
        var r = e.right;
        var eq = e.operator === "==" || e.operator === "===";
        var neq = e.operator === "!=" || e.operator === "!==";
        if (eq || neq) {
          // `typeof E === "function"` — the dominant capability-probe
          // idiom. Truthy ⇒ the operand yielded a live value ⇒ its
          // truthy-mentioned bases are non-null. "object" is excluded
          // (typeof null === "object").
          var tSide = null;
          var litSide = null;
          if (l.type === "UnaryExpression" && l.operator === "typeof") {
            tSide = l.argument;
            litSide = r;
          } else if (r.type === "UnaryExpression" && r.operator === "typeof") {
            tSide = r.argument;
            litSide = l;
          }
          if (tSide && litSide && litSide.type === "Literal" &&
            typeof litSide.value === "string" &&
            ["function", "string", "number", "boolean", "bigint", "symbol"].indexOf(
              litSide.value
            ) !== -1) {
            var operandTruthy = visit(tSide).truthy;
            if (eq) return { truthy: operandTruthy, falsy: {} };
            return { truthy: {}, falsy: operandTruthy };
          }
          var typeofArg = null;
          var other = null;
          if (l.type === "UnaryExpression" && l.operator === "typeof") {
            typeofArg = l.argument;
            other = r;
          } else if (r.type === "UnaryExpression" && r.operator === "typeof") {
            typeofArg = r.argument;
            other = l;
          }
          if (typeofArg && other && other.type === "Identifier" && other.name === "undefined") {
            // typeof E === "undefined": truthy ⇒ E undefined (no
            // knowledge); falsy ⇒ E defined. The defined-side knowledge
            // is sound only when E is NOT a bare identifier (typeof null
            // === "object", so a bare x may still be null; a chain or
            // member E being defined proves its base non-null).
            if (typeofArg.type === "Identifier") return empty();
            var defTruthy = visit(typeofArg).truthy;
            if (eq) return { truthy: {}, falsy: defTruthy };
            return { truthy: defTruthy, falsy: {} };
          }
          // E == / != / === / !== null-or-undefined families:
          //  • bare identifier + LOOSE: fully sound (catches both null
          //    and undefined); STRICT leaves x === null possible.
          //  • chain operand (p?.d !== undefined): the branch where E is
          //    a DEFINITE value proves the base non-null.
          var markerIsNull = false;
          var testedE = null;
          if (l.type === "Literal" && l.value === null) {
            markerIsNull = true;
            testedE = r;
          } else if (r.type === "Literal" && r.value === null) {
            markerIsNull = true;
            testedE = l;
          } else if (l.type === "Identifier" && l.name === "undefined") {
            testedE = r;
          } else if (r.type === "Identifier" && r.name === "undefined") {
            testedE = l;
          }
          if (testedE) {
            var looseOp = e.operator === "==" || e.operator === "!=";
            if (testedE.type === "Identifier") {
              if (looseOp) {
                var ik = nameMap(testedE.name);
                if (eq) return { truthy: {}, falsy: ik };
                return { truthy: ik, falsy: {} };
              }
            } else if (testedE.type === "ChainExpression" || t5HasOptionalLink(testedE)) {
              var definiteOnTruthy = markerIsNull && !looseOp; // E === null
              var definiteOnFalsy = !markerIsNull || looseOp; // E !== undefined
              var ck = visit(testedE).truthy;
              if (eq) {
                return {
                  truthy: definiteOnTruthy ? ck : {},
                  falsy: definiteOnFalsy ? ck : {}
                };
              }
              var flipped = {
                truthy: definiteOnFalsy ? ck : {},
                falsy: definiteOnTruthy ? ck : {}
              };
              return flipped;
            }
          }
        }
        // Other comparisons: both operands evaluated (branch-independent).
        return bothOf(unionNames(stableOf(visit(l)), stableOf(visit(r))));
      }
      case "LogicalExpression": {
        var Lr = visit(e.left);
        var Rr = visit(e.right);
        if (e.operator === "&&") {
          // truthy(A && B) ⇒ both evaluated and truthy.
          return { truthy: unionNames(Lr.truthy, Rr.truthy), falsy: {} };
        }
        // || / ??: falsy(A || B) ⇒ both evaluated and falsy.
        return { truthy: {}, falsy: unionNames(Lr.falsy, Rr.falsy) };
      }
      case "ConditionalExpression":
        return bothOf(stableOf(visit(e.test)));
      case "SequenceExpression": {
        var exprs = e.expressions || [];
        return exprs.length ? visit(exprs[exprs.length - 1]) : empty();
      }
      default:
        return empty();
    }
  }

  return visit(expr);
}

function checkT5(ast, file, severities) {
  var findings = [];

  function cloneScope(scope) {
    var c = {};
    for (var k in scope) {
      c[k] = { line: scope[k].line, guarded: scope[k].guarded, derived: scope[k].derived };
    }
    return c;
  }

  function guardAll(scope, names) {
    // Guard the named entries AND — transitively — the bases of any
    // derived locals (`var rec = targetMap?.get(id); if (rec) …` — rec
    // being truthy proves targetMap non-null). Iterative expansion with
    // a seen-set guards against derivation cycles.
    var queue = [];
    for (var nk in names) queue.push(nk);
    var seen = {};
    while (queue.length) {
      var n = queue.shift();
      if (seen[n]) continue;
      seen[n] = true;
      var entry = scope[n];
      if (!entry) continue;
      entry.guarded = true;
      if (entry.derived) {
        var dm = t5Mentions(entry.derived);
        for (var dk in dm.truthy) if (!seen[dk]) queue.push(dk);
      }
    }
  }

  /* Mark the base of an optional link as "may be nullish" (start
     tracking). Only BARE-identifier objects are tracked: for deeper
     objects the nullish candidate is the call result / property value,
     not the root variable — a documented conservative gap. */
  function markOptional(baseNode, scope) {
    if (!baseNode || baseNode.type !== "Identifier") return;
    if (!scope[baseNode.name]) {
      scope[baseNode.name] = { line: lineOf(baseNode), guarded: false };
    }
  }

  /* Report an unguarded non-optional dereference of a tracked base. */
  function checkDeref(node, scope, protectedAccess) {
    // Short-circuit protection: when the object expression contains an
    // optional link (`x?.a.b`), this dereference only evaluates when the
    // chain did NOT short-circuit — the base was non-null.
    if (protectedAccess || t5HasOptionalLink(node.object)) return;
    var name = getBaseName(node.object);
    if (name && scope[name] && !scope[name].guarded) {
      findings.push({
        type: "typeerror-risk",
        checkId: "T5",
        severity: severities.T5,
        file: file,
        line: lineOf(node),
        symbol: name,
        evidence: "variable '" + name + "' was accessed with optional chaining (?.) at line " +
          scope[name].line + " but is dereferenced without a guard here — if the variable was " +
          "nullish at the optional access, this will throw TypeError",
        verdict: "typeerror-risk"
      });
    }
  }

  /* Walk an expression/statement tree with the active scope and a flag
     saying whether the current position is short-circuit-protected. */
  function walk(node, scope, protectedAccess) {
    if (!node || typeof node !== "object") return;
    var i;

    switch (node.type) {
      case "FunctionDeclaration":
      case "FunctionExpression":
      case "ArrowFunctionExpression": {
        // Fresh scope: enclosing guards do not cover a closure that may
        // run later (conservative — can only add findings, never hide).
        var inner = {};
        var params = node.params || [];
        for (i = 0; i < params.length; i++) walk(params[i], inner, false);
        walk(node.body, inner, false);
        return;
      }
      case "MemberExpression": {
        if (node.optional) {
          // x?.a — the base may be nullish; everything downstream is
          // short-circuit-protected.
          markOptional(node.object, scope);
          walk(node.object, scope, false);
        } else {
          checkDeref(node, scope, protectedAccess);
          walk(node.object, scope, protectedAccess);
        }
        return;
      }
      case "CallExpression":
      case "NewExpression": {
        if (node.optional) markOptional(node.callee, scope);
        walk(node.callee, scope, protectedAccess);
        var args = node.arguments || [];
        for (i = 0; i < args.length; i++) walk(args[i], scope, protectedAccess);
        return;
      }
      case "ChainExpression": {
        walk(node.expression, scope, protectedAccess);
        return;
      }
      case "LogicalExpression": {
        walk(node.left, scope, protectedAccess);
        var m = t5Mentions(node.left);
        var rhs = cloneScope(scope);
        if (node.operator === "&&") guardAll(rhs, m.truthy);
        else guardAll(rhs, m.falsy); // || and ??
        walk(node.right, rhs, protectedAccess);
        // Guards learned on the RHS do not persist past the expression
        // (path-merge is intentionally conservative).
        return;
      }
      case "ConditionalExpression": {
        walk(node.test, scope, protectedAccess);
        var cm = t5Mentions(node.test);
        var cs = cloneScope(scope);
        guardAll(cs, cm.truthy);
        walk(node.consequent, cs, protectedAccess);
        var ca = cloneScope(scope);
        guardAll(ca, cm.falsy);
        walk(node.alternate, ca, protectedAccess);
        return;
      }
      case "IfStatement": {
        walk(node.test, scope, false);
        var im = t5Mentions(node.test);
        var cs2 = cloneScope(scope);
        guardAll(cs2, im.truthy);
        walk(node.consequent, cs2, false);
        if (node.alternate) {
          var ca2 = cloneScope(scope);
          guardAll(ca2, im.falsy);
          walk(node.alternate, ca2, false);
        }
        // Guard-return: `if (!x…) return/throw;` — the code AFTER the if
        // only runs when the test was false, i.e. the falsy-mentioned
        // names are non-null there.
        if (t5Exits(node.consequent)) guardAll(scope, im.falsy);
        return;
      }
      case "WhileStatement":
      case "DoWhileStatement": {
        walk(node.test, scope, false);
        var wm = t5Mentions(node.test);
        var ws = cloneScope(scope);
        guardAll(ws, wm.truthy);
        walk(node.body, ws, false);
        return;
      }
      case "ForStatement": {
        if (node.init) walk(node.init, scope, false);
        if (node.test) walk(node.test, scope, false);
        var fm = node.test ? t5Mentions(node.test) : { truthy: {}, falsy: {} };
        var fs = cloneScope(scope);
        guardAll(fs, fm.truthy);
        walk(node.body, fs, false);
        if (node.update) walk(node.update, scope, false);
        return;
      }
      case "ForInStatement":
      case "ForOfStatement": {
        walk(node.right, scope, false);
        var ls = cloneScope(scope);
        t5DeclaredNames(node.left).forEach(function (n) {
          ls[n] = { line: 0, guarded: true };
        });
        walk(node.body, ls, false);
        return;
      }
      case "SwitchStatement": {
        walk(node.discriminant, scope, false);
        var sm = t5Mentions(node.discriminant);
        var cases = node.cases || [];
        for (i = 0; i < cases.length; i++) {
          var c = cases[i];
          if (c.test) walk(c.test, scope, false);
          var sc = cloneScope(scope);
          if (c.test) guardAll(sc, sm.truthy); // matched case ⇒ disc truthy
          var csq = c.consequent || [];
          for (var j = 0; j < csq.length; j++) walk(csq[j], sc, false);
        }
        return;
      }
      case "TryStatement": {
        // Guards established before the try hold in the block; the
        // handler and finalizer may run after a throw from anywhere in
        // the block, so they walk a snapshot of the entry scope.
        var entry = cloneScope(scope);
        walk(node.block, scope, false);
        if (node.handler) walk(node.handler.body, entry, false);
        if (node.finalizer) walk(node.finalizer, entry, false);
        return;
      }
      case "AssignmentExpression": {
        // Reassignment restarts tracking for the assigned base name.
        if (node.left.type === "Identifier") delete scope[node.left.name];
        walk(node.right, scope, false);
        // Coalescing fallback: x = x?.a || {} ⇒ x is non-null afterwards.
        if (node.left.type === "Identifier" && node.right.type === "LogicalExpression" &&
          (node.right.operator === "||" || node.right.operator === "??") &&
          (node.right.right.type === "ObjectExpression" ||
            node.right.right.type === "ArrayExpression" ||
            node.right.right.type === "NewExpression")) {
          scope[node.left.name] = { line: 0, guarded: true };
        } else if (node.left.type === "Identifier" && node.right.type === "ChainExpression") {
          // a = x?.y ⇒ a may be nullish; a's truthiness proves x non-null.
          scope[node.left.name] = { line: lineOf(node.right), guarded: false, derived: node.right };
        }
        return;
      }
      case "VariableDeclarator": {
        if (node.id && node.id.type === "Identifier") {
          delete scope[node.id.name];
          if (node.init) {
            walk(node.init, scope, false);
            if (node.init.type === "LogicalExpression" &&
              (node.init.operator === "||" || node.init.operator === "??") &&
              (node.init.right.type === "ObjectExpression" ||
                node.init.right.type === "ArrayExpression" ||
                node.init.right.type === "NewExpression")) {
              scope[node.id.name] = { line: 0, guarded: true };
            } else if (node.init.type === "ChainExpression") {
              // var a = x?.y ⇒ a may be nullish; a truthy ⇒ x non-null.
              scope[node.id.name] = {
                line: lineOf(node.init),
                guarded: false,
                derived: node.init
              };
            }
          }
          return;
        }
        if (node.init) walk(node.init, scope, false);
        return;
      }
      default: {
        // Generic recursion for all other statement/expression shapes.
        for (var key in node) {
          if (key === "type" || key === "loc" || key === "start" ||
            key === "end" || key === "range") {
            continue;
          }
          var child = node[key];
          if (Array.isArray(child)) {
            for (var ci = 0; ci < child.length; ci++) {
              if (child[ci] && typeof child[ci] === "object" && child[ci].type) {
                walk(child[ci], scope, protectedAccess);
              }
            }
          } else if (child && typeof child === "object" && child.type) walk(child, scope, protectedAccess);
        }
      }
    }
    return;
  }

  walk(ast, {}, false);
  return findings;
}

/* ── T6: WebIDL accessor read off a prototype ────────────────────────────── */

/* Context guard: is this `<Ctor>.prototype.<prop>` read one of the SAFE
   idioms? Direct invocation, the .call/.apply/.bind idiom, an assignment
   target (write, not read), a delete operand, the method-presence probe
   `typeof X.prototype.f === "function"` (methods are data properties;
   the "function" comparison signals a deliberate method probe), or the
   save-for-later idiom (`var orig = X.prototype.f;` — the properties
   people save off prototypes are overwhelmingly WebIDL OPERATIONS, data
   properties whose read is safe). The chain includes the node itself;
   parent and grandparent are the last two entries. */
function isSafeT6Context(node, chain) {
  var depth = chain.length;
  var parent = depth >= 2 ? chain[depth - 2] : null;
  var grand = depth >= 3 ? chain[depth - 3] : null;
  if (!parent) return false;
  if (parent.type === "CallExpression" && parent.callee === node) return true;
  if (parent.type === "MemberExpression" && parent.object === node && !parent.computed) {
    var pname = parent.property && parent.property.type === "Identifier" ?
      parent.property.name : "";
    if (pname === "call" || pname === "apply" || pname === "bind") return true;
  }
  if (parent.type === "AssignmentExpression" && parent.left === node) return true;
  if ((parent.type === "VariableDeclarator" && parent.init === node) ||
    (parent.type === "AssignmentExpression" && parent.right === node)) {
    return true;
  }
  if (parent.type === "UnaryExpression" && parent.operator === "delete") return true;
  if (parent.type === "UnaryExpression" && parent.operator === "typeof" && grand &&
    grand.type === "BinaryExpression" &&
    (grand.operator === "===" || grand.operator === "==" ||
      grand.operator === "!==" || grand.operator === "!=") &&
    grand.left === parent && grand.right && grand.right.type === "Literal" &&
    grand.right.value === "function") {
    return true;
  }
  return false;
}

function checkT6(ast, file, severities) {
  var findings = [];

  function onMember(node, chain) {
    if (node.type !== "MemberExpression" || node.computed) return;
    var obj = node.object;
    if (!obj || obj.type !== "MemberExpression" || obj.computed) return;
    if (!obj.object || obj.object.type !== "Identifier") return;
    if (!/^[A-Z]/.test(obj.object.name)) return;
    if (!obj.property || obj.property.type !== "Identifier" || obj.property.name !== "prototype") {
      return;
    }
    var prop = node.property && node.property.type === "Identifier" ? node.property.name : null;
    if (!prop || prop === "prototype") return;
    if (isSafeT6Context(node, chain)) return;
    var ctor = obj.object.name;
    findings.push({
      type: "typeerror-risk",
      checkId: "T6",
      severity: severities.T6,
      file: file,
      line: lineOf(node),
      symbol: ctor + ".prototype." + prop,
      evidence: "'" + ctor + ".prototype." + prop + "' is read as a VALUE — if " + prop +
        " is a WebIDL attribute (accessor), this read invokes its getter with the wrong " +
        "receiver (this = the prototype) and throws TypeError: Illegal invocation in real " +
        "browsers (the classic audioWorklet presence-probe pitfall). Prefer the `in` " +
        "operator for presence probes.",
      verdict: "typeerror-risk"
    });
  }

  walkChain(ast, [], onMember);
  return findings;
}

/* ── Scan surface ────────────────────────────────────────────────────────── */

/* "type-ok: T1" (or T4/T5/T6) on the finding's line or the line above
   suppresses that checkId for that finding. */
function typeOk(lines, line, checkId) {
  var probe = new RegExp("type-ok:\\s*" + checkId + "(?![\\w-])");
  var here = lines[line - 1] || "";
  var above = lines[line - 2] || "";
  return probe.test(here + " " + above);
}

function readSource(abs) {
  try {
    return { text: fs.readFileSync(abs, "utf8") };
  } catch (e) {
    /* no-silent-catch: read failures become READ findings, never crashes */
    return { readError: e.code || e.message };
  }
}

/* One file's content → findings. A file that fails both parse modes
   contributes nothing (syntax-gate owns that verdict). */
function analyzeContent(opts) {
  var severities = normalizeSeverities(opts.severities);
  var ast = parseSource(opts.content);
  if (!ast) return [];
  var found = checkT1(ast, opts.file, severities)
    .concat(checkT4(ast, opts.file, severities))
    .concat(checkT5(ast, opts.file, severities))
    .concat(checkT6(ast, opts.file, severities));
  var lines = opts.content.split("\n");
  return found.filter(function (f) {
    return !typeOk(lines, f.line, f.checkId);
  });
}

/* Full scan: {files, findings}. */
function scanFiles(opts) {
  var severities = normalizeSeverities(opts.severities);
  var findings = [];
  var matcher = fsx.makeMatcher(opts.include, opts.exclude);
  var files = fsx.walkFiles(opts.root, { include: opts.include, exclude: opts.exclude })
    .filter(matcher);
  files.forEach(function (rel) {
    var read = readSource(path.join(opts.root, rel));
    if (read.readError !== undefined) {
      findings.push({
        type: "typeerror-risk", checkId: "READ", severity: "error", file: rel, line: 0,
        evidence: "file could not be read (" + read.readError + ")", verdict: "unreadable"
      });
      return;
    }
    var perFile = analyzeContent({ file: rel, content: read.text, severities: severities });
    for (var i = 0; i < perFile.length; i++) findings.push(perFile[i]);
  });
  var out = { files: files.length, findings: findings };
  return out;
}

module.exports = {
  parseSource: parseSource,
  analyzeContent: analyzeContent,
  scanFiles: scanFiles,
  normalizeSeverities: normalizeSeverities
};
