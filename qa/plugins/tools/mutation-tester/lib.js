"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/mutation-tester/lib.js — mutation testing, operators as data.

   The operator table is DATA (six kinds and a string-literal fence):
     eq   === -> !==   (BinaryExpression, strict equality only)
     lt   <   -> <=    (numeric-looking contexts only — skipped when either
     gt   >   -> >=     operand is a string literal)
     and  &&  -> ||
     or   ||  -> &&
     not  !x  -> x     (drop the negation)
   Sites are collected from the acorn AST (start/end spans); a mutant is
   the source with one span replaced. The kill-suite contract: the
   project's suite entry runs in a subprocess with the mutant's path in
   an env var (mutantEnv, default QA_MUTANT); the suite exercises the
   mutant and must FAIL (non-zero exit) for the mutant to be KILLED. A
   surviving mutant (suite green) is a finding: tests that cannot tell
   the mutant from the real code.
   ───────────────────────────────────────────────────────────────────────────── */

var fs = require("fs");
var path = require("path");
var fsx = require("../../../core/services.js");
var lintLib = require("../lint-gate/lib.js");
var syntaxLib = require("../syntax-gate/lib.js");
var trLib = require("../test-runner/lib.js");

var DEFAULT_OPERATORS = [
  { kind: "eq", nodeType: "BinaryExpression", operator: "===", from: "===", to: "!==", guard: null },
  { kind: "lt", nodeType: "BinaryExpression", operator: "<", from: "<", to: "<=", guard: "no-string-literal-operands" },
  { kind: "gt", nodeType: "BinaryExpression", operator: ">", from: ">", to: ">=", guard: "no-string-literal-operands" },
  { kind: "and", nodeType: "LogicalExpression", operator: "&&", from: "&&", to: "||", guard: null },
  { kind: "or", nodeType: "LogicalExpression", operator: "||", from: "||", to: "&&", guard: null },
  { kind: "not", nodeType: "UnaryExpression", operator: "!", from: "!", to: "", guard: null }
];

function isStringLiteral(operand) {
  return operand && operand.type === "Literal" && typeof operand.value === "string";
}

/* Classify one AST node against the operator table. */
function classifyNode(node, operators) {
  for (var i = 0; i < operators.length; i++) {
    var op = operators[i];
    if (node.type !== op.nodeType || node.operator !== op.operator) continue;
    if (op.guard === "no-string-literal-operands" &&
        (isStringLiteral(node.left) || isStringLiteral(node.right))) continue;
    return { kind: op.kind, from: op.from, to: op.to };
  }
  return null;
}

/* The operator's own token span inside the node: for binary/logical
   operators the token sits between the operands' ends; for "!" it is
   the first character of the expression. A mutant replaces ONLY the
   operator — the operand expressions are the semantics under test and
   must survive into the mutant verbatim. */
function operatorSpan(content, node) {
  if (node.type === "UnaryExpression") {
    if (content.charAt(node.start) !== "!") return null;
    return { start: node.start, end: node.start + 1 };
  }
  var from = node.left ? node.left.end : node.start;
  var to = node.right ? node.right.start : node.end;
  var idx = content.indexOf(node.operator, from);
  if (idx === -1 || idx + node.operator.length > to) return null;
  return { start: idx, end: idx + node.operator.length };
}

/* Collect mutation sites over one file's content. The AST walker is the
   lint engine's canonical implementation (one walker, two consumers); the
   parse itself is the syntax gate's canonical parseContent (shebang
   stripped — a #! file must not crash the campaign). */
function collectSites(content, operators) {
  var ast = syntaxLib.parseContent(content);
  var sites = [];
  lintLib.walkAst(ast, function (n) {
    var m = classifyNode(n, operators);
    if (!m) return;
    var span = operatorSpan(content, n);
    if (!span) return;
    sites.push({ kind: m.kind, start: span.start, end: span.end, from: m.from, to: m.to });
  });
  return sites;
}

/* The mutant source: one span replaced. */
function generateMutant(content, site) {
  return content.slice(0, site.start) + site.to + content.slice(site.end);
}

/* Impure: one kill attempt. The suite must exit non-zero for a KILL. */
function runKill(opts) {
  /* opts: {suite:{entry,args,timeoutMs,engine}, projectRoot, mutantPath, mutantEnv} */
  var entry = path.resolve(opts.projectRoot, opts.suite.entry);
  if (!fsx.isFile(entry)) {
    return { status: "error", summary: "kill-suite entry missing: " + opts.suite.entry };
  }
  var env = {};
  for (var k in process.env) {
    if (Object.prototype.hasOwnProperty.call(process.env, k)) env[k] = process.env[k];
  }
  env[opts.mutantEnv || "QA_MUTANT"] = opts.mutantPath;
  var r;
  try {
    var engine = opts.suite.engine || process.execPath;
    var er = trLib.resolveEngineSpawn(engine);
    var args = [entry].concat(opts.suite.args || []);
    if (er.cmdMode) {
      /* Windows .cmd/.bat shim — same comspec route as test-runner.runSuite. */
      var cmdline = [er.file].concat(args).map(trLib.cmdQuoteArg).join(" ");
      r = require("child_process").spawnSync(
        process.env.comspec || "cmd.exe",
        ["/d", "/s", "/c", '"' + cmdline + '"'], {
          cwd: opts.projectRoot,
          timeout: opts.suite.timeoutMs || 60000,
          encoding: "utf8",
          maxBuffer: 8 * 1024 * 1024,
          env: env,
          windowsVerbatimArguments: true,
          windowsHide: true
        });
    } else {
      r = require("child_process").spawnSync(er.file, args, {
        cwd: opts.projectRoot,
        timeout: opts.suite.timeoutMs || 60000,
        encoding: "utf8",
        maxBuffer: 8 * 1024 * 1024,
        env: env
      });
    }
  } catch (e) {
    return { status: "error", summary: "spawn failed: " + e.message };
  }
  if (r.error && r.error.code === "ETIMEDOUT") return { status: "error", summary: "kill-suite timed out" };
  if (r.error) return { status: "error", summary: r.error.message };
  if (r.status === 0) return { status: "survived", summary: "kill-suite exited 0 on the mutant" };
  return { status: "killed", summary: "exit " + r.status };
}

/* Impure campaign. opts:
   {root, files (rels), operators, maxMutants, sandboxDir,
    suite, mutantEnv}
   Returns {attempts, killed, survivors:[{file,line,kind}], errored}. */
function runCampaign(opts) {
  var operators = opts.operators || DEFAULT_OPERATORS;
  var attempts = 0;
  var killed = 0;
  var errored = 0;
  var survivors = [];
  fsx.ensureDir(opts.sandboxDir);
  var capped = false;
  (opts.files || []).forEach(function (rel) {
    if (capped) return; /* maxMutants reached — no further file is read or parsed */
    var abs = path.join(opts.root, rel);
    var content = fs.readFileSync(abs, "utf8");
    var sites = collectSites(content, operators);
    sites.forEach(function (site) {
      if (opts.maxMutants && attempts >= opts.maxMutants) return;
      attempts++;
      var mutantRel = "mutant-" + attempts + ".js";
      var mutantPath = path.join(opts.sandboxDir, mutantRel);
      fsx.writeTextAtomic(mutantPath, generateMutant(content, site));
      var verdict = runKill({
        suite: opts.suite,
        projectRoot: opts.root,
        mutantPath: mutantPath,
        mutantEnv: opts.mutantEnv
      });
      if (verdict.status === "killed") killed++;
      else if (verdict.status === "error") errored++;
      else survivors.push({
        file: rel, line: fsx.lineOfIndex(content, site.start), kind: site.kind,
        evidence: "mutant " + site.kind + " (" + site.from + " -> " + (site.to || "(dropped)") +
          ") survived the kill-suite: " + verdict.summary
      });
    });
    if (opts.maxMutants && attempts >= opts.maxMutants) capped = true;
  });
  return { attempts: attempts, killed: killed, errored: errored, survivors: survivors };
}

module.exports = {
  DEFAULT_OPERATORS: DEFAULT_OPERATORS,
  collectSites: collectSites,
  generateMutant: generateMutant,
  runCampaign: runCampaign
};
