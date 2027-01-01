"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/dependency-graph/lib.js — the module graph belt.

   The intra-project require graph (relative requires only — externals
   and builtins have no edges), built from the reference gate's masked
   extraction (one lexer, every consumer). This module owns the graph for
   the whole harness: the dependency-graph tool (cycles + layers), the
   dead-code analyzer (reachability), and the stale-reference checker
   (target resolution) all consume buildModuleGraph.

   Cycle detection: DFS with canonical normalization — every cycle is
   rotated to start at its lexicographically smallest node, so the same
   cycle is never reported twice and the reported path is stable; the
   final cycle list is sorted.

   Layer rules: an ORDERED layer list (config data) where dependencies may
   only point DOWN the stack (layers[0] is the highest level, the last
   entry the foundation). A file in layer i requiring a file in layer
   j < i is an inversion. Files matching no layer are unlayered (exempt).
   ───────────────────────────────────────────────────────────────────────────── */

var fs = require("fs");
var path = require("path");
var fsx = require("../../../core/services.js");
var refLib = require("../reference-gate/lib.js");

/* Resolve a relative require from a file to its project-relative target
   (Node resolution: exact, .js, .json, /index.js). Returns null when the
   target is not a scanned file's resolution. */
function resolveTarget(fromDir, root, ref) {
  var candidates = [ref, ref + ".js", ref + ".json", path.join(ref, "index.js")];
  for (var i = 0; i < candidates.length; i++) {
    var abs = path.resolve(fromDir, candidates[i]);
    if (fsx.isFile(abs)) return path.relative(root, abs).split(path.sep).join("/");
  }
  return null;
}

/* opts: {root, include, exclude} — returns {files, edges: {from: [to]},
   unresolved: [{file, ref, line}], unreadable: [file]}. */
function buildModuleGraph(opts) {
  var matcher = fsx.makeMatcher(opts.include, opts.exclude);
  var files = fsx.walkFiles(opts.root, { include: opts.include, exclude: opts.exclude }).filter(matcher);
  var fileSet = {};
  files.forEach(function (rel) { fileSet[rel.split(path.sep).join("/")] = true; });
  var edges = {};
  var unresolved = [];
  var unreadable = [];
  files.forEach(function (rel) {
    var posixRel = rel.split(path.sep).join("/");
    edges[posixRel] = [];
    var abs = path.join(opts.root, rel);
    var content;
    try {
      content = fs.readFileSync(abs, "utf8");
    } catch (e) {
      unreadable.push(posixRel);
      return;
    }
    var views = refLib.scanJsMasks(content);
    refLib.findRelativeRefs(views).forEach(function (r) {
      var target = resolveTarget(path.dirname(abs), opts.root, r.ref);
      if (target) {
        if (fileSet[target] && edges[posixRel].indexOf(target) === -1) {
          edges[posixRel].push(target);
        }
      } else {
        unresolved.push({ file: posixRel, ref: r.ref, line: r.line });
      }
    });
    edges[posixRel].sort();
  });
  return {
    files: files.length, edges: edges,
    unresolved: unresolved.sort(unresolvedCmp),
    unreadable: unreadable.sort()
  };
}

function unresolvedCmp(a, b) {
  if (a.file !== b.file) return a.file < b.file ? -1 : 1;
  return a.ref < b.ref ? -1 : (a.ref > b.ref ? 1 : 0);
}

/* Iterative Tarjan strongly-connected-components (explicit frame stack —
   no recursion, no depth limit). Returns the CYCLIC node set: every node
   in an SCC of two or more nodes, plus every self-loop node. Every node
   of a cycle is reachable from every other, so cycles live ENTIRELY
   inside this set — enumeration below runs only on the induced subgraph
   and never walks acyclic peripheries (the Johnson insight). */
function cyclicNodeSet(edges) {
  var nodes = Object.keys(edges).sort();
  var index = {}, low = {}, onTarjan = {}, tarjanStack = [];
  var cyclic = {};
  var counter = 0;
  nodes.forEach(function (root) {
    if (index[root] !== undefined) return;
    index[root] = low[root] = counter++;
    tarjanStack.push(root);
    onTarjan[root] = true;
    var frames = [{ node: root, ei: 0 }];
    while (frames.length) {
      var top = frames[frames.length - 1];
      var outs = edges[top.node] || [];
      if (top.ei < outs.length) {
        var next = outs[top.ei++];
        if (index[next] === undefined) {
          index[next] = low[next] = counter++;
          tarjanStack.push(next);
          onTarjan[next] = true;
          frames.push({ node: next, ei: 0 });
        } else if (onTarjan[next] && index[next] < low[top.node]) {
          low[top.node] = index[next];
        }
      } else {
        frames.pop();
        if (frames.length) {
          var parent = frames[frames.length - 1];
          if (low[top.node] < low[parent.node]) low[parent.node] = low[top.node];
        }
        if (low[top.node] === index[top.node]) {
          var scc = [];
          var popped;
          do {
            popped = tarjanStack.pop();
            onTarjan[popped] = false;
            scc.push(popped);
          } while (popped !== top.node);
          if (scc.length >= 2) {
            scc.forEach(function (n) { cyclic[n] = true; });
          } else if ((edges[scc[0]] || []).indexOf(scc[0]) !== -1) {
            cyclic[scc[0]] = true; /* a self-loop is a cycle of one */
          }
        }
      }
    }
  });
  return cyclic;
}

/* Canonical cycles of a graph {from: [to]}. Each cycle is an array of node
   names (no trailing repeat), rotated to its lexicographic start; the
   list is sorted.

   Enumeration is per-start DFS over elementary paths, restricted to the
   cyclic core (see cyclicNodeSet): an acyclic graph — even a huge one —
   is PROVEN clean in linear time and never pays enumeration. The old
   stack-depth cap silently missed any cycle longer than 64 nodes; the
   only bound now is a WORK BUDGET on dfs invocations, and a budget
   overrun refuses LOUDLY (the cyclic core is too dense to enumerate —
   the harness records a plugin error) instead of reporting a false
   "0 cycles". */
var CYCLE_WORK_BUDGET = 250000;
function findCycles(edges) {
  var cycles = [];
  var seenCanonical = {};
  var nodes = Object.keys(edges).sort();
  var cyclic = cyclicNodeSet(edges);
  var starts = nodes.filter(function (n) { return cyclic[n]; });
  if (!starts.length) return cycles;
  var sub = {};
  starts.forEach(function (n) {
    sub[n] = (edges[n] || []).filter(function (t) { return cyclic[t]; });
  });
  var budget = CYCLE_WORK_BUDGET;
  starts.forEach(function (start) {
    var stack = [];
    var onStack = {};
    function dfs(node) {
      if (--budget < 0) {
        throw new Error("dependency-graph: cycle enumeration exceeded its " +
          CYCLE_WORK_BUDGET + "-invocation work budget — the cyclic core (" +
          starts.length + " node(s)) is too dense to enumerate; inspect the " +
          "require web directly");
      }
      stack.push(node);
      onStack[node] = true;
      sub[node].forEach(function (next) {
        if (!onStack[next]) {
          dfs(next);
        } else {
          var from = stack.indexOf(next);
          if (from !== -1) {
            var raw = stack.slice(from);
            var canonical = rotateMin(raw.concat([next]));
            var key = canonical.join("->");
            if (!seenCanonical[key]) {
              seenCanonical[key] = true;
              cycles.push(canonical);
            }
          }
        }
      });
      stack.pop();
      onStack[node] = false;
    }
    dfs(start);
  });
  cycles.sort(function (a, b) { return a.join("->") < b.join("->") ? -1 : 1; });
  return cycles;
}

/* Rotate a cycle path so its lexicographically smallest node comes first
   (the closing repeat is dropped before rotating). */
function rotateMin(cycle) {
  var nodes = cycle.slice(0, cycle.length - 1);
  var minIdx = 0;
  for (var i = 1; i < nodes.length; i++) {
    if (nodes[i] < nodes[minIdx]) minIdx = i;
  }
  return nodes.slice(minIdx).concat(nodes.slice(0, minIdx));
}

/* Transitive closure from a set of root files (dead-code reachability):
   every file reachable from the roots through the edge map. */
function reachableFrom(roots, edges) {
  var seen = {};
  var queue = roots.slice();
  while (queue.length) {
    var node = queue.pop();
    if (seen[node]) continue;
    seen[node] = true;
    (edges[node] || []).forEach(function (next) {
      if (!seen[next]) queue.push(next);
    });
  }
  return seen;
}

/* Layer assignment: layers is an ordered array of {name, include}; the
   FIRST matching layer wins. Returns {file: layerIndex} (missing = -1). */
function assignLayers(files, layers) {
  var matchers = (layers || []).map(function (l) {
    return fsx.makeMatcher(l.include || [], []);
  });
  var out = {};
  files.forEach(function (rel) {
    var posixRel = rel.split(path.sep).join("/");
    out[posixRel] = -1;
    for (var i = 0; i < matchers.length; i++) {
      if (matchers[i](posixRel)) { out[posixRel] = i; break; }
    }
  });
  return out;
}

/* Layer violations: an edge from layer i to layer j with j < i (a
   dependency pointing UP the stack). Returns [{from, to, fromLayer,
   toLayer}]. */
function findLayerViolations(edges, layers) {
  var assigned = assignLayers(Object.keys(edges), layers);
  var violations = [];
  Object.keys(edges).sort().forEach(function (from) {
    (edges[from] || []).forEach(function (to) {
      var fi = assigned[from];
      var ti = assigned[to];
      if (fi === -1 || ti === -1) return;
      if (ti < fi) {
        violations.push({
          from: from, to: to,
          fromLayer: layers[fi].name, toLayer: layers[ti].name
        });
      }
    });
  });
  return violations;
}

module.exports = {
  buildModuleGraph: buildModuleGraph,
  findCycles: findCycles,
  rotateMin: rotateMin,
  reachableFrom: reachableFrom,
  findLayerViolations: findLayerViolations
};
