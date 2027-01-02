"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/test-runner/lib.js — external test-suite execution.

   Runs the ADOPTING PROJECT's test entrypoints (config-driven suites),
   each in its own bounded subprocess: explicit timeout, captured output
   tails, normalized outcomes (pass / fail / timeout / error). Exit-code
   semantics: exit 0 is the only green; anything else — including spawn
   failure and timeout — is red and classified, never ambiguous.

   This is the layer for PROJECT tests. The harness's OWN tests are test
   plugins (kind "test") — same contract, managed sequencing.
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var fs = require("fs");
var crypto = require("crypto");
var fsx = require("../../../core/services.js");

function tail(text, maxLines) {
  if (typeof text !== "string") return "";
  var lines = text.split("\n");
  if (lines.length <= maxLines) return text;
  return "… " + lines.slice(lines.length - maxLines).join("\n");
}

function buildCommandArgs(suite, entry, engine) {
  var prefix = Array.isArray(suite.prefixArgs) ? suite.prefixArgs.slice() : [];
  if (suite.direct === true) return prefix.concat(suite.args || []);
  var engineName = path.basename(String(engine)).toLowerCase().replace(/\.exe$/, "");
  var bunRuntime = engineName === "bun" ||
    (engine === process.execPath && !!(process.versions && process.versions.bun));
  if (bunRuntime && suite.bunTest !== false && prefix.indexOf("test") === -1) {
    prefix.unshift("test");
  }
  return prefix.concat([entry], suite.args || []);
}

/* cmd.exe argument quoting for the shim spawn path: an argument carrying
   whitespace or a quote is wrapped in double quotes (embedded quotes
   doubled — cmd's own escape); bare arguments pass through untouched. */
function cmdQuoteArg(a) {
  var s = String(a);
  return (/\s|"/).test(s) ? '"' + s.replace(/"/g, '""') + '"' : s;
}

/* Windows engine resolution. CreateProcessW only appends ".exe" to a bare
   name — "npm" never reaches the npm.cmd shim — and Node refuses to spawn
   a .bat/.cmd directly without a shell (CVE-2024-27980). POSIX keeps the
   engine untouched: execvp already searches PATH and shims are shebang
   scripts. The shim branch routes through comspec with argv form
   ["/d", "/s", "/c", "<cmdline>"] plus windowsVerbatimArguments — the
   same shape Node's own shell mode builds, but with per-argument quoting
   done HERE so arguments cannot word-split, and without opting into a
   command shell (PP2 stays green; win32-gated by construction). Known
   limitation, same as any shell route: a timed-out shim spawn kills
   cmd.exe, not the shim's node grandchild. Returns {file, cmdMode}; when
   cmdMode the caller must build the cmdline from file + its args and
   spawn comspec. An unresolvable engine is returned as-is so spawnSync
   reports its clean ENOENT error. */
function resolveEngineSpawn(engine) {
  var e = String(engine || "");
  if (process.platform !== "win32") return { file: e, cmdMode: false };
  if (path.isAbsolute(e) && fsx.isFile(e)) return { file: e, cmdMode: false };
  if (!path.isAbsolute(e)) {
    var dirs = [process.cwd()].concat(
      String(process.env.PATH || process.env.Path || "").split(";")).filter(Boolean);
    var names = [e, e + ".exe", e + ".cmd", e + ".bat"];
    for (var i = 0; i < dirs.length; i++) {
      for (var j = 0; j < names.length; j++) {
        var cand = path.join(dirs[i], names[j]);
        if (fsx.isFile(cand)) {
          if (/\.(?:cmd|bat)$/i.test(cand)) return { file: cand, cmdMode: true };
          return { file: cand, cmdMode: false };
        }
      }
    }
  }
  return { file: e, cmdMode: false };
}

function runSuite(opts) {
  var suite = opts.suite;
  var t0 = Date.now();
  var entry = path.resolve(opts.projectRoot, suite.entry);
  if (!fsx.isFile(entry)) {
    return { name: suite.name, status: "error", summary: "entry missing: " + suite.entry, durationMs: 0 };
  }
  var engine = suite.direct === true ? entry : (suite.engine || opts.engine || process.execPath);
  var timeoutMs = suite.timeoutMs || 60000;
  var er = resolveEngineSpawn(engine);
  var args = buildCommandArgs(suite, entry, engine);
  var r;
  var captureOutput = opts.captureOutput === true;
  function withCapturedStdout(result, processResult) {
    var stdout = typeof processResult.stdout === "string" ? processResult.stdout : "";
    var stderr = typeof processResult.stderr === "string" ? processResult.stderr : "";
    if (captureOutput) result.capturedStdout = stdout;
    if (stdout) result.stdoutHead = stdout.split(/\r?\n/).slice(0, 8).join("\n");
    if (stderr) result.stderrHead = stderr.split(/\r?\n/).slice(0, 8).join("\n");
    return result;
  }
  try {
    if (er.cmdMode) {
      /* Shim spawn (npm.cmd and friends): comspec /d /s /c with the full
         command line pre-quoted by cmdQuoteArg. windowsVerbatimArguments
         keeps the string byte-faithful (libuv's own escaping would turn
         embedded quotes into \" — cmd.exe cannot parse that). */
      var cmdline = [er.file].concat(args).map(cmdQuoteArg).join(" ");
      r = require("child_process").spawnSync(
        process.env.comspec || "cmd.exe",
        ["/d", "/s", "/c", '"' + cmdline + '"'], {
          cwd: opts.projectRoot,
          timeout: timeoutMs,
          encoding: "utf8",
          maxBuffer: 8 * 1024 * 1024,
          env: process.env,
          windowsVerbatimArguments: true,
          windowsHide: true
        });
    } else {
      r = require("child_process").spawnSync(er.file, args, {
        cwd: opts.projectRoot,
        timeout: timeoutMs,
        encoding: "utf8",
        maxBuffer: 8 * 1024 * 1024,
        env: process.env
      });
    }
  } catch (e) {
    return { name: suite.name, status: "error", summary: "spawn failed: " + e.message, durationMs: Date.now() - t0 };
  }
  var durationMs = Date.now() - t0;
  /* Timeout classification FIRST: spawnSync reports a timeout as an error
     object (ETIMEDOUT) after killing the child, so the generic error branch
     must never swallow it into "error". */
  var timedOut = (r.error && r.error.code === "ETIMEDOUT") ||
    r.signal === "SIGTERM" || r.signal === "SIGKILL";
  if (timedOut) {
    return withCapturedStdout({
      name: suite.name, status: "timeout",
      summary: "exceeded " + timeoutMs + "ms",
      durationMs: durationMs,
      stdoutTail: tail(r.stdout, 20), stderrTail: tail(r.stderr, 20)
    }, r);
  }
  if (r.error) {
    if (r.error.code === "ENOENT") {
      return withCapturedStdout({
        name: suite.name, status: "error",
        summary: "engine not found: " + engine,
        durationMs: durationMs
      }, r);
    }
    return withCapturedStdout({
      name: suite.name, status: "error",
      summary: r.error.message, durationMs: durationMs
    }, r);
  }
  if (r.status === 0) {
    return withCapturedStdout({
      name: suite.name, status: "pass",
      summary: "exit 0 in " + durationMs + "ms",
      durationMs: durationMs,
      stdoutTail: tail(r.stdout, 5), stderrTail: tail(r.stderr, 5)
    }, r);
  }
  return withCapturedStdout({
    name: suite.name, status: "fail",
    summary: "exit " + r.status + (r.signal ? " (signal " + r.signal + ")" : "") + " in " + durationMs + "ms",
    durationMs: durationMs,
    stdoutTail: tail(r.stdout, 20), stderrTail: tail(r.stderr, 20)
  }, r);
}

function runSuites(opts) {
  var results = [];
  (opts.suites || []).forEach(function (suite) {
    results.push(runSuite({
      suite: suite,
      projectRoot: opts.projectRoot,
      engine: opts.engine,
      captureOutput: opts.captureOutput === true || !!suite.outputFile
    }));
  });
  var counts = { pass: 0, fail: 0, timeout: 0, error: 0 };
  results.forEach(function (r) {
    if (counts[r.status] !== undefined) counts[r.status]++;
  });
  return { results: results, counts: counts };
}

// ── Sharded mode (v2) — greedy-LPT, chunk boxes, incremental cache ───────────
//
// Sharding semantics for projects with large suite counts:
//   - greedy LPT by FILE SIZE: the heaviest files are placed first, each
//     into the currently-lightest shard (ties to the lowest index). The
//     cost proxy is file size — deterministic per tree content, so shard
//     membership (and therefore cache keys, which hash the file list)
//     stays stable on an untouched tree. Measured-duration membership was
//     rejected for exactly this churn: per-run timing wobble
//     would reshuffle cache-green chunks;
//   - chunk boxes: every shard gets a cumulative time budget (default
//     900 s); a file that would start past the
//     box is classified as a box timeout — never a silent skip;
//   - incremental all-pass cache: keyed by shard membership hash, stamped
//     by a generation = content fingerprint over the whole suite file
//     set. Only all-pass shards are ever cached (failures and crashes
//     always re-run); ANY content change in ANY suite file resets the
//     generation — the conservative direction, never a stale hit.

/* ceil(n / maxFilesPerShard), capped at maxShards, minimum 1. */
function shardCountFor(n, opts) {
  var per = opts && opts.maxFilesPerShard;
  var max = opts && opts.maxShards;
  var perShard = typeof per === "number" && per > 0 ? per : 40;
  var maxShards = typeof max === "number" && max > 0 ? max : 8;
  var count = Math.ceil(n / perShard);
  if (count < 1) count = 1;
  if (count > maxShards) count = maxShards;
  return count;
}

/* Greedy LPT placement: the heaviest file goes first (bytes desc, tie
   rel asc), each into the currently-lightest shard, ties to the lowest
   index — no single shard serializes two long poles while another is
   light. */
function lptPlace(entries, shardCount) {
  var sorted = entries.slice().sort(function (a, b) {
    if (a.bytes !== b.bytes) return b.bytes - a.bytes;
    return a.rel < b.rel ? -1 : (a.rel > b.rel ? 1 : 0);
  });
  var shards = [];
  for (var s = 0; s < shardCount; s++) shards.push({ files: [], total: 0 });
  for (var i = 0; i < sorted.length; i++) {
    var e = sorted[i];
    /* Currently-lightest shard; ties to the LOWEST index. */
    var pick = 0;
    for (var j = 1; j < shardCount; j++) {
      if (shards[j].total < shards[pick].total) pick = j;
    }
    shards[pick].files.push(e);
    shards[pick].total += e.bytes;
  }
  return shards;
}

/* Shard membership key: the shard's index + its sorted member rels. */
function chunkKey(shardIndex, rels) {
  var h = crypto.createHash("sha256");
  h.update("shard-" + shardIndex + "\n");
  h.update(rels.slice().sort().join("\n"));
  return h.digest("hex");
}

/* Generation: content fingerprint over the whole suite file set —
   sorted (rel, sha256(content)) lines. Any change anywhere resets. */
function generationFor(root, files) {
  var h = crypto.createHash("sha256");
  var rels = files.slice().sort();
  for (var i = 0; i < rels.length; i++) {
    var abs = path.join(root, rels[i]);
    h.update(rels[i] + "\n" + fsx.sha256File(abs) + "\n");
  }
  return h.digest("hex");
}

/* Cache: {generation, entries: {key: {status:"pass", at, durationMs,
   suites:[{name,status,durationMs,cached:true}]}}}. */
function loadShardCache(cacheFile, gen) {
  var res = fsx.readJsonTolerant(cacheFile);
  if (!res.ok || !res.value || res.value.generation !== gen) {
    return { generation: gen, entries: {} };
  }
  return { generation: gen, entries: res.value.entries || {} };
}

function saveShardCache(cacheFile, cache) {
  try {
    fsx.writeJsonAtomic(cacheFile, { generation: cache.generation, entries: cache.entries });
  } catch (e) {
    /* no-silent-catch: the cache is an optimization — a failed save
       degrades to uncached runs, never to a wrong verdict */
  }
}

/* A cached entry is reusable only when the key still matches, the run
   was all-pass, and the timestamp is within ttl. */
function entryIsReusable(entry, key, nowMs, ttlMs) {
  if (!entry || typeof entry !== "object") return false;
  if (entry.key !== key) return false;
  if (entry.status !== "pass") return false;
  if (!Array.isArray(entry.suites) || entry.suites.length === 0) return false;
  var at = Date.parse(entry.at);
  if (!isFinite(at) || nowMs - at < 0 || nowMs - at >= (ttlMs || 86400000)) return false;
  return true;
}

/* The sharded driver. opts:
   {root, files (rels), engine, perFileTimeoutMs, chunkBudgetMs, shardCount,
    maxFilesPerShard, maxShards, cacheFile, nowMs}
   Returns {results, counts, shards, fromCache}. */
function runShardedSuites(opts) {
  var files = opts.files;
  var shardCount = opts.shardCount || shardCountFor(files.length, {
    maxFilesPerShard: opts.maxFilesPerShard,
    maxShards: opts.maxShards
  });

  var sized = [];
  var statOk = true;
  for (var i = 0; i < files.length; i++) {
    var abs = path.join(opts.root, files[i]);
    var st = null;
    try {
      st = fs.statSync(abs);
    } catch (e) {
      st = null; /* no-silent-catch: a failed stat degrades to LPT skip */
    }
    if (!st) {
      statOk = false;
      break;
    }
    sized.push({ rel: files[i], file: abs, bytes: st.size });
  }
  var shards;
  if (!statOk) {
    /* Deterministic fallback: contiguous alphabetical slices. */
    shards = [];
    for (var s = 0; s < shardCount; s++) shards.push({ files: [], total: 0 });
    var sorted = files.slice().sort();
    for (var k = 0; k < sorted.length; k++) {
      shards[k % shardCount].files.push({ rel: sorted[k], file: path.join(opts.root, sorted[k]), bytes: 0 });
    }
  } else {
    shards = lptPlace(sized, shardCount);
  }

  var cache = opts.cacheFile ? loadShardCache(opts.cacheFile, generationFor(opts.root, files)) : null;
  var nowMs = opts.nowMs || Date.now();
  var results = [];
  var counts = { pass: 0, fail: 0, timeout: 0, error: 0 };
  var shardInfo = [];
  var fromCache = 0;

  for (var si = 0; si < shards.length; si++) {
    var shard = shards[si];
    if (!shard.files.length) continue;
    var rels = shard.files.map(function (f) { return f.rel; });
    var key = chunkKey(si, rels);
    var entry = cache ? cache.entries[key] : null;
    if (entry && entryIsReusable(entry, key, nowMs, opts.cacheTtlMs)) {
      entry.suites.forEach(function (rec) {
        results.push({
          name: rec.name, status: rec.status, summary: rec.summary || "cached all-pass",
          durationMs: 0, cached: true
        });
        if (counts[rec.status] !== undefined) counts[rec.status]++;
      });
      fromCache += entry.suites.length;
      shardInfo.push({ index: si, files: rels.length, fromCache: true, key: key });
      continue;
    }

    var boxLeft = opts.chunkBudgetMs || 900000;
    var shardResults = [];
    var shardAllPass = true;
    for (var fi = 0; fi < shard.files.length; fi++) {
      var f = shard.files[fi];
      if (boxLeft <= 0) {
        shardResults.push({
          name: f.rel, status: "error",
          summary: "shard box exhausted (" + (opts.chunkBudgetMs || 900000) + "ms) before this file started",
          durationMs: 0
        });
        shardAllPass = false;
        continue;
      }
      var t0 = Date.now();
      var r = runSuite({
        suite: { name: f.rel, entry: f.rel, timeoutMs: opts.perFileTimeoutMs || 60000 },
        projectRoot: opts.root,
        engine: opts.engine
      });
      r.durationMs = Date.now() - t0;
      boxLeft -= r.durationMs;
      shardResults.push(r);
      if (r.status !== "pass") shardAllPass = false;
    }
    shardResults.forEach(function (r) {
      results.push(r);
      if (counts[r.status] !== undefined) counts[r.status]++;
    });
    shardInfo.push({ index: si, files: rels.length, fromCache: false, key: key });
    if (cache && shardAllPass && shardResults.length) {
      cache.entries[key] = {
        key: key, status: "pass", at: new Date(nowMs).toISOString(),
        durationMs: (opts.chunkBudgetMs || 900000) - boxLeft,
        suites: shardResults.map(function (r) {
          return { name: r.name, status: r.status, summary: r.summary };
        })
      };
    }
  }

  if (cache) saveShardCache(opts.cacheFile, cache);
  return { results: results, counts: counts, shards: shardInfo, fromCache: fromCache };
}

module.exports = {
  runSuite: runSuite,
  buildCommandArgs: buildCommandArgs,
  resolveEngineSpawn: resolveEngineSpawn,
  cmdQuoteArg: cmdQuoteArg,
  runSuites: runSuites,
  shardCountFor: shardCountFor,
  lptPlace: lptPlace,
  chunkKey: chunkKey,
  generationFor: generationFor,
  entryIsReusable: entryIsReusable,
  runShardedSuites: runShardedSuites
};
