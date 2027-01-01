"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/dependency-graph-selftest/plugin.js — the graph belt,
   pinned.

   Cycle canonicalization (rotation, dedupe, sort) — including long
   rings, the linear-time acyclic proof, and the dense-core refusal —
   the layer rule (dependencies point down the stack), reachability, and
   the honest unresolved-ref census on sandbox fixtures.
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var tassert = require("../_helpers/tassert.js");
var slotctx = require("../_helpers/slotctx.js");
var lib = require("../../tools/dependency-graph/lib.js");

module.exports = {
  name: "dependency-graph-selftest",
  kind: "test",
  version: "1.1.0",
  description: "Dependency-graph invariants: cycles (canonical, long-ring, dense-core refusal), layers, reachability",
  requires: ["dependency-graph", "sandbox"],
  provides: [],

  init: function () { return {}; },

  run: function (ctx) {
    var t = tassert.start();

    /* ── Cycle canonicalization (pure) ──────────────────────────────────── */
    var cyclic = {
      "a.js": ["b.js"],
      "b.js": ["c.js"],
      "c.js": ["a.js"],
      "d.js": ["a.js"]
    };
    var cycles = lib.findCycles(cyclic);
    t.eq(cycles.length, 1, "the a->b->c cycle is found exactly once");
    t.eq(cycles[0], ["a.js", "b.js", "c.js"],
      "the cycle is rotated to its lexicographic start");

    var selfLoop = { "x.js": ["x.js"] };
    t.eq(lib.findCycles(selfLoop).length, 1, "a self-require is a cycle");
    t.eq(lib.findCycles(selfLoop)[0], ["x.js"], "the self-loop cycle is the node alone");

    t.eq(lib.findCycles({ "a.js": ["b.js"], "b.js": [] }).length, 0,
      "an acyclic graph reports no cycles");

    var twoCycles = {
      "m.js": ["n.js"], "n.js": ["m.js"],
      "p.js": ["q.js"], "q.js": ["p.js"]
    };
    var found = lib.findCycles(twoCycles);
    t.eq(found.length, 2, "two disjoint cycles both surface");
    t.ok(found[0].join("->") < found[1].join("->"), "the cycle list is sorted");

    /* Long cycles are found (a stack-depth cap once silently missed any
       cycle longer than 64 nodes): a 70-node ring surfaces exactly once. */
    var ring = {};
    for (var r = 0; r < 70; r++) { ring["n" + r + ".js"] = ["n" + ((r + 1) % 70) + ".js"]; }
    var ringFound = lib.findCycles(ring);
    t.eq(ringFound.length, 1, "a 70-node require ring is found exactly once");
    t.eq(ringFound[0] && ringFound[0].length, 70, "the ring cycle lists all 70 nodes");

    /* An acyclic graph is PROVEN clean without enumeration — the cyclic
       core is empty, so even a 1500-node require chain never pays the
       per-start path walk. */
    var chain = {};
    for (var c = 0; c < 1499; c++) { chain["c" + c + ".js"] = ["c" + (c + 1) + ".js"]; }
    chain["c1499.js"] = [];
    t.eq(lib.findCycles(chain).length, 0, "a long acyclic chain reports no cycles");

    /* A cyclic core too dense to enumerate refuses LOUDLY — never a
       silent false "0 cycles" (a complete 14-node subgraph). */
    var dense = {};
    for (var a = 0; a < 14; a++) {
      dense["d" + a + ".js"] = [];
      for (var b = 0; b < 14; b++) { if (a !== b) dense["d" + a + ".js"].push("d" + b + ".js"); }
    }
    t.throws(function () { lib.findCycles(dense); },
      "a cyclic core too dense to enumerate refuses loudly");

    t.eq(lib.rotateMin(["c.js", "a.js", "b.js", "c.js"]), ["a.js", "b.js", "c.js"],
      "rotateMin drops the closing repeat and rotates to the smallest node");

    /* ── Graph building + layers + reachability (sandbox fixtures) ──────── */
    var slot = slotctx.openSlot(ctx, "dependency-graph-selftest");
    var proj = path.join(slot, "proj");
    /* ref-ok: import — fixture contents, staged into a sandbox slot at run time */
    slotctx.writeFixtures(proj, {
      "app/main.js": 'var u = require("../util/helpers");\nvar l = require("./leaf");\n', // ref-ok: import
      "app/leaf.js": 'var u = require("../util/helpers");\n', // ref-ok: import
      "util/helpers.js": 'module.exports = { x: 1 };\n',
      "app/dangling.js": 'var nope = require("./does-not-exist");\n' // ref-ok: import
    });
    var graph = lib.buildModuleGraph({ root: proj, include: ["**/*.js"], exclude: [] });
    t.eq(graph.edges["app/main.js"], ["app/leaf.js", "util/helpers.js"],
      "relative requires resolve to project-relative edges, sorted");
    t.eq(graph.unresolved.length, 1, "a dangling require is censused, not an edge");
    t.eq(graph.unresolved[0].ref, "./does-not-exist",
      "the unresolved census names the ref");
    t.eq(lib.findCycles(graph.edges).length, 0, "the fixture graph is acyclic");

    var layers = [
      { name: "app", include: ["app/**"] },
      { name: "util", include: ["util/**"] }
    ];
    t.eq(lib.findLayerViolations(graph.edges, layers).length, 0,
      "app -> util edges point down the stack (legal)");

    var inverted = {
      "util/helpers.js": ["app/main.js"],
      "app/main.js": []
    };
    var violations = lib.findLayerViolations(inverted, layers);
    t.eq(violations.length, 1, "util -> app points up the stack (an inversion)");
    t.eq(violations[0].fromLayer + "->" + violations[0].toLayer, "util->app",
      "the violation names both layers");

    var unlayered = {
      "stray.js": ["app/main.js"],
      "app/main.js": []
    };
    t.eq(lib.findLayerViolations(unlayered, layers).length, 0,
      "unlayered files are exempt from the layer rule");

    var reach = lib.reachableFrom(["app/main.js"], graph.edges);
    t.ok(reach["app/leaf.js"] && reach["util/helpers.js"] && reach["app/main.js"],
      "reachability walks transitively from the roots");
    t.ok(!reach["app/dangling.js"],
      "a file no one requires is not reachable");

    return t.result();
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
