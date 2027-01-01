"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/fuzz-runner-selftest/plugin.js — the seeded surface and
   the campaigns, pinned.

   RNG determinism (same seed → same stream; different seeds diverge;
   seed 0 is its own stream, never an alias of the golden constant), the
   strict --seed contract, order-independent subseed derivation, the
   campaign driver's violation recording, and the sandbox round-trip.
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var tassert = require("../_helpers/tassert.js");
var slotctx = require("../_helpers/slotctx.js");
var lib = require("../../tools/fuzz-runner/lib.js");

module.exports = {
  name: "fuzz-runner-selftest",
  kind: "test",
  version: "1.1.0",
  description: "Fuzz-runner invariants: RNG determinism, seed contract, campaigns, sandbox round-trip",
  requires: ["fuzz-runner", "sandbox"],
  provides: [],

  init: function () { return {}; },

  run: function (ctx) {
    var t = tassert.start();

    /* ── The seeded RNG ─────────────────────────────────────────────────── */
    var a = lib.makeRng(42);
    var b = lib.makeRng(42);
    var streamA = [];
    var streamB = [];
    for (var i = 0; i < 32; i++) {
      streamA.push(a.next());
      streamB.push(b.next());
    }
    t.eq(streamA, streamB, "same seed → identical stream (determinism)");

    var c = lib.makeRng(43);
    var differs = false;
    for (var j = 0; j < 8; j++) {
      if (c.next() !== streamA[j]) differs = true;
    }
    t.ok(differs, "different seeds diverge");

    t.ok(streamA.every(function (v) { return v >= 0 && v < 1; }),
      "next() is always in [0, 1)");
    /* One draw proves nothing: sweep a fixed seed and require BOTH ends of
       the closed interval to actually occur. */
    var sweep = lib.makeRng(1);
    var sweepMin = 5;
    var sweepMax = 0;
    for (var d = 0; d < 200; d++) {
      var draw = sweep.int(0, 5);
      if (draw < sweepMin) sweepMin = draw;
      if (draw > sweepMax) sweepMax = draw;
    }
    t.ok(sweepMin === 0 && sweepMax === 5, "int(lo,hi) is inclusive on both ends");
    var picks = [1, 2, 3];
    t.ok(picks.indexOf(lib.makeRng(9).pick(picks)) !== -1, "pick() only returns members");
    t.eq(typeof lib.makeRng(3).bool(), "boolean", "bool() is a boolean");

    t.eq(lib.makeRng(0).seed, 0, "an explicit 0 seed is preserved");
    t.eq(lib.makeRng(undefined).seed, lib.DEFAULT_SEED, "absent seeds use the default");
    t.eq(lib.makeRng("not-a-number").seed, lib.DEFAULT_SEED,
      "malformed seeds use the default, never NaN");
    /* Seed 0 is a real seed: its stream is its own, never an alias of the
       golden splitmix constant 0x9e3779b9 (2654435769) that stands in for
       absent seeds. */
    var zeroRng = lib.makeRng(0);
    var goldenRng = lib.makeRng(2654435769);
    var zeroDraws = [];
    var goldenDraws = [];
    for (var g = 0; g < 4; g++) {
      zeroDraws.push(zeroRng.int(0, 1000000));
      goldenDraws.push(goldenRng.int(0, 1000000));
    }
    t.ok(JSON.stringify(zeroDraws) !== JSON.stringify(goldenDraws),
      "seed 0 and the golden constant produce different streams (0 is never its alias)");

    /* ── The strict --seed contract ─────────────────────────────────────── */
    t.ok(lib.isValidSeed("0") && lib.isValidSeed("123456"),
      "non-negative decimal integer strings are valid");
    t.ok(!lib.isValidSeed("12abc") && !lib.isValidSeed("0x10") && !lib.isValidSeed("-1") &&
      !lib.isValidSeed("") && !lib.isValidSeed("1.5") && !lib.isValidSeed(42),
      "malformed seed strings (and non-strings) are refused");

    /* ── Order-independent subseed derivation ───────────────────────────── */
    t.eq(lib.deriveSubseed(100, 2, 5), lib.deriveSubseed(100, 2, 5),
      "subseed derivation is deterministic");
    t.ok(lib.deriveSubseed(100, 2, 5) !== lib.deriveSubseed(100, 5, 2),
      "different (shard, index) pairs derive different seeds");
    t.ok(lib.deriveSubseed(100, 1, 0) <= lib.MAX_PER_RUN_SEED,
      "derived seeds stay in the run-safe range");

    /* ── The campaign driver ────────────────────────────────────────────── */
    var clean = lib.runCampaign({
      seed: 7, iterations: 25,
      opGen: function (rng) { return { n: rng.int(0, 100) }; },
      apply: function (op) { op.doubled = op.n * 2; },
      invariant: function (op) {
        if (op.doubled !== op.n * 2) throw new Error("arithmetic broke");
      }
    });
    t.eq(clean.violations.length, 0, "a green campaign reports zero violations");
    t.eq(clean.iterations, 25, "the iteration count is reported");
    t.eq(clean.seed, 7, "the campaign seed is reported");

    var dirty = lib.runCampaign({
      seed: 7, iterations: 25,
      opGen: function (rng) { return { n: rng.int(0, 100) }; },
      apply: function () { throw new Error("boom"); },
      invariant: function () {}
    });
    t.eq(dirty.violations.length, 25, "every failing iteration is recorded");
    t.ok(dirty.violations[0].phase === "apply" && dirty.violations[0].seed === 7,
      "violations carry the phase and the seed (reproducible by hand)");
    t.ok(dirty.violations.every(function (v) { return v.error === "boom"; }),
      "the violation error is the thrown message");

    var repro = lib.runCampaign({
      seed: 7, iterations: 25,
      opGen: function (rng) { return { n: rng.int(0, 100) }; },
      apply: function () { throw new Error("boom"); },
      invariant: function () {}
    });
    t.eq(JSON.stringify(repro.violations), JSON.stringify(dirty.violations),
      "same seed + same ops → identical violation records");

    /* ── The harness's own property campaigns stay green ────────────────── */
    var glob = lib.globMatcherCampaign(150, 1234);
    t.eq(glob.violations.length, 0,
      "the glob matcher survives 150 seeded property iterations");
    var config = lib.configBeltCampaign(150, 5678);
    t.eq(config.violations.length, 0,
      "sortKeys/deepMerge survive 150 seeded property iterations");

    /* ── The sandbox round-trip ─────────────────────────────────────────── */
    var slot = slotctx.openSlot(ctx, "fuzz-runner-selftest");
    var run = lib.sandboxProgramCampaign({
      dir: path.join(slot, "programs"),
      count: 5,
      seed: 99
    });
    t.eq(run.results.length, 5, "every seeded program runs");
    t.ok(run.results.every(function (r) { return r.status === 0; }),
      "valid-by-construction programs all exit 0");

    return t.result();
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
