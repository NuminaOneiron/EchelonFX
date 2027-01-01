"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/fuzz-runner/lib.js — seeded fuzz helpers + campaigns.

   Zero-dependency: the seeded RNG is a hand-rolled xoroshiro128+ (no
   npm package, same seed → same stream, every run, every
   platform). The canonical home of the seed surface for the whole
   harness: makeRng / deriveSubseed / isValidSeed.

   runCampaign drives a fuzz/property test: opGen(rng) → apply(op) →
   invariant(); every violation records {iteration, phase, op, error,
   seed} so a failure reproduces by hand with --seed N.

   The built-in campaigns fuzz the harness's OWN pure belts (the glob
   matcher, the config sortKeys/deepMerge) — the harness tests itself.
   ───────────────────────────────────────────────────────────────────────────── */

var fs = require("fs");
var path = require("path");
var fsx = require("../../../core/services.js");
var configLib = require("../../../core/config.js");

var DEFAULT_SEED = 0x2b1a3c4d;
var MAX_PER_RUN_SEED = 999999;

// ── Seeded RNG (xoroshiro128+, uint32 arithmetic only) ───────────────────────

function rotl(x, k) {
  return ((x << k) | (x >>> (32 - k))) >>> 0;
}

/* splitmix32-style seeding so nearby seeds diverge immediately. The input
   is normalizeSeed output — always a uint32 (an absent or malformed seed
   becomes DEFAULT_SEED before this runs) — so an explicit 0 stays a real
   seed with its OWN stream, never an alias of anything (the all-zero-state
   guard below perturbs to 1, keeping zero distinct from the degenerate
   state). */
function seedWords(seed) {
  var z = seed >>> 0;
  var s0 = z;
  z = (z + 0x9e3779b9) >>> 0;
  var t = z;
  t = Math.imul(t ^ (t >>> 16), 0x21f0aaad) >>> 0;
  t = Math.imul(t ^ (t >>> 15), 0x735a2d97) >>> 0;
  var s1 = (t ^ (t >>> 15)) >>> 0;
  if (s0 === 0 && s1 === 0) s1 = 1;
  return [s0, s1];
}

/* Returns {next() → [0,1), int(lo,hi) inclusive, pick(arr), bool(), seed}. */
function makeRng(seed) {
  var coerced = normalizeSeed(seed);
  var w = seedWords(coerced);
  var s0 = w[0];
  var s1 = w[1];
  function nextWord() {
    var sum = (s0 + s1) >>> 0; /* xoroshiro+ output word */
    s1 = (s1 ^ s0) >>> 0;
    s0 = rotl(s0, 55) ^ s1 ^ ((s1 << 14) >>> 0);
    s1 = rotl(s1, 36);
    return sum;
  }
  function next() {
    return nextWord() / 0x100000000; /* [0, 1) — divide by 2^32, never 0xffffffff */
  }
  function int(lo, hi) {
    return lo + Math.floor(next() * (hi - lo + 1));
  }
  function pick(arr) {
    return arr[Math.floor(next() * arr.length)];
  }
  function bool() {
    return next() < 0.5;
  }
  return { next: next, int: int, pick: pick, bool: bool, seed: coerced };
}

/* Only an explicit numeric seed is meaningful; absent/malformed inputs
   use the deterministic default. An explicit 0 is preserved. */
function normalizeSeed(seed) {
  if (seed === null || seed === false || seed === "") return DEFAULT_SEED;
  var n = Number(seed);
  return isFinite(n) ? n >>> 0 : DEFAULT_SEED;
}

/* Derive one deterministic per-shard seed from a master seed. Mixing is
   order-independent: (shard 2, index 5) never depends on derivation
   order. */
function deriveSubseed(base, shard, index) {
  var mixed = ((base >>> 0) ^ (Math.imul(shard >>> 0, 0x9e3779b1) >>> 0) ^
    (Math.imul(index >>> 0, 0x85ebca6b) >>> 0)) >>> 0;
  return makeRng(mixed).int(0, MAX_PER_RUN_SEED);
}

/* Strict --seed contract: a non-negative DECIMAL integer string. */
function isValidSeed(raw) {
  if (typeof raw !== "string" || !/^\d+$/.test(raw)) return false;
  var n = Number(raw);
  return isSafeInteger(n) && n >= 0;
}

function isSafeInteger(n) {
  return typeof n === "number" && isFinite(n) && Math.floor(n) === n &&
    Math.abs(n) <= 9007199254740991;
}

// ── The campaign driver (in-process, synchronous) ────────────────────────────

/* opts: {seed, iterations, opGen(rng, i), apply(op), invariant?(op)}.
   Returns {violations, iterations, seed}. All throws are collected as
   violations carrying the phase, the op (JSON-safe), and the seed. */
function runCampaign(opts) {
  if (!opts || typeof opts.opGen !== "function" || typeof opts.apply !== "function") {
    throw new Error("runCampaign: opGen and apply are required functions");
  }
  var iterations = opts.iterations || 100;
  var rng = makeRng(opts.seed);
  var violations = [];
  for (var i = 0; i < iterations; i++) {
    var op = null;
    try {
      op = opts.opGen(rng, i);
      opts.apply(op);
    } catch (e) {
      violations.push({ iteration: i, phase: "apply", op: safeJson(op),
        error: (e && e.message) || String(e), seed: rng.seed });
      continue;
    }
    if (opts.invariant) {
      try {
        opts.invariant(op);
      } catch (e2) {
        violations.push({ iteration: i, phase: "invariant", op: safeJson(op),
          error: (e2 && e2.message) || String(e2), seed: rng.seed });
      }
    }
  }
  return { violations: violations, iterations: iterations, seed: rng.seed };
}

function safeJson(value) {
  try {
    return JSON.stringify(value, function (_k, v) {
      if (typeof v === "function") return "[function]";
      return v;
    });
  } catch (e) {
    return "<unserializable: " + (e && e.message) + ">";
  }
}

// ── Built-in campaigns over the harness's own pure belts ─────────────────────

var SEGMENT_ATOMS = ["a", "b", "src", "lib", "x.js", "y.json", "*.js", "*", "**"];

/* A generated path/pattern pair campaign for the glob matcher:
   determinism (same inputs, same verdict), include-empty matches
   everything, and the subset property (a path matching "a/**" must match
   "**"). */
function globMatcherCampaign(iterations, seed) {
  return runCampaign({
    seed: seed,
    iterations: iterations,
    opGen: function (rng) {
      var segs = [];
      var n = rng.int(1, 5);
      for (var i = 0; i < n; i++) segs.push(rng.pick(SEGMENT_ATOMS));
      var pattern = segs.join("/");
      var m = rng.int(1, 4);
      var pathSegs = [];
      for (var j = 0; j < m; j++) pathSegs.push(rng.pick(SEGMENT_ATOMS));
      return { pattern: pattern, candidate: pathSegs.join("/") };
    },
    apply: function (op) {
      op.match = fsx.makeMatcher([op.pattern], [])(op.candidate);
      op.matchAgain = fsx.makeMatcher([op.pattern], [])(op.candidate);
    },
    invariant: function (op) {
      if (op.match !== op.matchAgain) {
        throw new Error("nondeterministic match: " + op.pattern + " vs " + op.candidate);
      }
      if (fsx.makeMatcher([], [])(op.candidate) !== true) {
        throw new Error("empty include list must match everything");
      }
      if (fsx.makeMatcher(["a/**"], [])(op.candidate) &&
          !fsx.makeMatcher(["**"], [])(op.candidate)) {
        throw new Error("subset property violated: " + op.candidate);
      }
      if (op.match && fsx.makeMatcher([op.pattern, "zzz-never"], [])(op.candidate) !== true) {
        throw new Error("any-include semantics violated");
      }
    }
  });
}

/* sortKeys idempotence + deepMerge identity on random nested structures. */
function configBeltCampaign(iterations, seed) {
  function genValue(rng, depth) {
    if (depth < 0) {
      /* force an object root */
      var rootObj = {};
      var rootKeys = ["k1", "k2", "k3"].slice(0, rng.int(1, 3));
      rootKeys.forEach(function (k) { rootObj[k] = genValue(rng, 0); });
      return rootObj;
    }
    var kind = rng.int(0, depth >= 3 ? 2 : 4);
    if (kind === 0) return rng.int(0, 100);
    if (kind === 1) return rng.pick(["s", "t", "u", "v"]);
    if (kind === 2) return rng.bool() ? null : rng.bool();
    if (kind === 3) {
      var arr = [];
      var n = rng.int(0, 3);
      for (var i = 0; i < n; i++) arr.push(genValue(rng, depth + 1));
      return arr;
    }
    var obj = {};
    var keys = ["k1", "k2", "k3", "k4"].slice(0, rng.int(1, 4));
    keys.forEach(function (k) { obj[k] = genValue(rng, depth + 1); });
    return obj;
  }
  return runCampaign({
    seed: seed,
    iterations: iterations,
    opGen: function (rng) {
      /* Object roots only: deepMerge/sortKeys are config-TREE operations
         (a scalar root is outside their domain by contract). */
      return { value: genValue(rng, -1) };
    },
    apply: function (op) {
      op.sorted = configLib.sortKeys(op.value);
      op.sortedTwice = configLib.sortKeys(op.sorted);
      op.merged = configLib.deepMerge(op.sorted, {});
    },
    invariant: function (op) {
      if (JSON.stringify(op.sorted) !== JSON.stringify(op.sortedTwice)) {
        throw new Error("sortKeys is not idempotent");
      }
      if (JSON.stringify(op.sorted) !== JSON.stringify(op.merged)) {
        throw new Error("deepMerge with {} is not the identity");
      }
    }
  });
}

/* Sandbox round-trip: seeded generation of small VALID programs, executed
   under node in the slot; every run must exit 0. */
function sandboxProgramCampaign(opts) {
  var rng = makeRng(opts.seed);
  var results = [];
  for (var i = 0; i < opts.count; i++) {
    var lines = ["\"use strict\";"];
    var decls = rng.int(1, 4);
    for (var d = 0; d < decls; d++) {
      lines.push("var v" + d + " = " + rng.int(1, 999) + ";");
    }
    var ops = rng.int(1, 3);
    for (var o = 0; o < ops; o++) {
      lines.push("v" + rng.int(0, decls - 1) + " += " + rng.int(1, 50) + ";");
    }
    lines.push("if (v0 < 0) { throw new Error(\"impossible\"); }");
    lines.push("process.exit(0);");
    var program = lines.join("\n") + "\n";
    var file = path.join(opts.dir, "prog-" + i + ".js");
    fsx.ensureDir(opts.dir);
    fs.writeFileSync(file, program);
    var child = require("child_process").spawnSync(process.execPath, [file], {
      timeout: 10000
    });
    results.push({
      program: program,
      status: child.status,
      error: child.status === 0 ? null : String(child.stderr || "nonzero exit")
    });
  }
  return { results: results, seed: rng.seed, count: opts.count };
}

module.exports = {
  makeRng: makeRng,
  deriveSubseed: deriveSubseed,
  isValidSeed: isValidSeed,
  runCampaign: runCampaign,
  globMatcherCampaign: globMatcherCampaign,
  configBeltCampaign: configBeltCampaign,
  sandboxProgramCampaign: sandboxProgramCampaign,
  DEFAULT_SEED: DEFAULT_SEED,
  MAX_PER_RUN_SEED: MAX_PER_RUN_SEED
};
