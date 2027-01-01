"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/core/plugin-host.js — the subprocess plugin host.

   Mirrors the C# harness's SpawnPhase contract (csharp-qa-harness
   qa/bin/verify.cs): a plugin phase runs in a fresh `node` child whose
   stdout carries exactly ONE JSON envelope, so a crashing or output-hijacking
   plugin can never corrupt the run's stream.

   Host mode (one phase in one child):
     node qa/core/plugin-host.js <pluginModuleAbsPath> <phase> <ctxJsonPath>
   <phase> is one of init|run|verify|finalize|commit|cleanup. The host
   requires the plugin module, rebuilds a reduced ctx from the ctx JSON file
   (harness metadata, merged plugin config, absolute paths, plugin name/kind),
   calls p.mod[phase](ctx), and prints:

     {ok: true,  result: <hook return or null>, logs: [{level, msg}...]}
     {ok: false, error: {code, name, message},  logs: [{level, msg}...]}

   Exit code 0 on success, 1 on a failing hook or unreadable input, 2 on
   host usage errors. Over-long result summaries are clamped centrally with
   the same fsx.clampSummary the harness applies to in-process results.

   stdout discipline: ctx.logger calls are buffered into the envelope (never
   printed raw), and while a hook runs every process.stdout.write (console.log
   included) is diverted to stderr — stdout carries the envelope and nothing
   else. Raw fd-1 writes (fs.writeSync(1, ...)) cannot be intercepted;
   parseEnvelope refuses any non-envelope stdout loudly, so the harness can
   never mistake polluted output for a result.

   The reduced ctx carries NO runtime objects: services, results, state and
   fsx are process-local, non-serializable, and deliberately absent —
   subprocess-mode plugins must not use runtime.services (they require core
   modules directly instead).

   Pool mode (bounded parallel run phase):
     node qa/core/plugin-host.js --pool <manifestJsonPath>
   The manifest is {concurrency, timeoutMs, resultsFile, jobs: [{name,
   pluginModule, phase, ctxFile}]}. The runner spawns the jobs with
   child_process.spawn under a hand-rolled pool of at most `concurrency` live
   children, enforces per-job timeoutMs and per-stream capture caps, and
   writes one results document ({ok, jobs: {name: outcome}}) atomically to
   resultsFile. The main thread reaches this mode through spawnPool() — one
   synchronous spawn — and applies the outcomes in plan order (harness.js),
   so the report stays deterministic regardless of completion order.
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var cp = require("child_process");
var fsx = require("./services.js");

var PHASES = ["init", "run", "verify", "finalize", "commit", "cleanup"];
var DEFAULT_PHASE_TIMEOUT_MS = 300000;
var POOL_CONCURRENCY_MAX = 16;
/* Per-stream capture cap for child output — the C# SpawnPhase has the same
   guard; a plugin flooding its stdout can never exhaust the runner. */
var STREAM_CAP_BYTES = 16 * 1024 * 1024;

function isPlain(v) {
  return !!v && typeof v === "object" && !Array.isArray(v);
}

function timeoutOrDefault(timeoutMs) {
  if (typeof timeoutMs === "number" && isFinite(timeoutMs) && timeoutMs >= 1) return timeoutMs;
  return DEFAULT_PHASE_TIMEOUT_MS;
}

/* One normalized process-level failure — the same shape the harness's
   normalizeError produces, with the C# ProcessFailure naming. */
function crashOutcome(message, ms) {
  return {
    ok: false,
    value: null,
    error: { code: "PLUGIN_CRASH", name: "ProcessFailure", message: message, stackTail: null },
    logs: [],
    ms: typeof ms === "number" && ms >= 0 ? ms : 0
  };
}

/* stderr lines are buffered into the outcome as WARN logs (prepended, like
   the C# SpawnPhase) instead of being logged inline — pool callers may hold
   outcomes long before the main thread flushes them, and only the main
   thread may touch the run logger. */
function attachStderr(outcome, stderrText) {
  var logs = (stderrText || "").split("\n").filter(function (l) { return l.trim().length > 0; })
    .map(function (l) { return { level: "warn", msg: "stderr: " + l.trim() }; });
  outcome.logs = logs.concat(outcome.logs || []);
  return outcome;
}

/* The buffered logger the host hands to the plugin: same info/warn/error
   surface as the run logger's namespaced children, but entries are collected
   for the envelope instead of written anywhere. */
function makeLogBuffer() {
  var entries = [];
  function push(level) {
    return function (msg) {
      entries.push({ level: level, msg: msg === undefined || msg === null ? "" : String(msg) });
    };
  }
  return {
    entries: entries,
    logger: { info: push("info"), warn: push("warn"), error: push("error") }
  };
}

/* Rebuild the reduced plugin ctx from the ctx JSON file the harness wrote.
   Everything here is plain JSON — the runtime belt (services, results,
   state, fsx, the real logger) stays in the harness process by design. */
function buildCtx(file) {
  var h = isPlain(file.harness) ? file.harness : {};
  var paths = isPlain(file.paths) ? file.paths : {};
  return {
    harness: {
      name: typeof h.name === "string" ? h.name : null,
      version: typeof h.version === "string" ? h.version : null,
      runId: typeof h.runId === "string" ? h.runId : null,
      qaRoot: typeof h.qaRoot === "string" ? h.qaRoot : (typeof paths.qaRoot === "string" ? paths.qaRoot : null),
      projectRoot: typeof h.projectRoot === "string" ? h.projectRoot
        : (typeof paths.projectRoot === "string" ? paths.projectRoot : null),
      startedAt: typeof h.startedAt === "string" ? h.startedAt : null,
      fixMode: h.fixMode === true,
      aggregate: h.aggregate === undefined ? null : h.aggregate
    },
    plugin: isPlain(file.plugin) ? file.plugin : { name: null, kind: null },
    config: isPlain(file.config) ? file.config : {},
    paths: paths
  };
}

function emitEnvelope(envelope) {
  process.stdout.write(JSON.stringify(envelope) + "\n");
}

/* Host mode entry. Returns the process exit code. */
function runHost(args) {
  var pluginModule = args[0];
  var phase = args[1];
  var ctxFile = args[2];
  if (!pluginModule || !ctxFile || PHASES.indexOf(phase) === -1) {
    emitEnvelope({
      ok: false,
      error: { code: "HOST_USAGE", name: "UsageError",
        message: "usage: plugin-host.js <pluginModuleAbsPath> <phase:" + PHASES.join("|") + "> <ctxJsonPath>" },
      logs: []
    });
    return 2;
  }
  var loaded = fsx.readJsonTolerant(ctxFile);
  if (!loaded.ok) {
    emitEnvelope({
      ok: false,
      error: { code: "PLUGIN_CRASH", name: "ProcessFailure", message: "cannot read ctx file: " + loaded.error },
      logs: []
    });
    return 1;
  }
  var mod;
  try {
    mod = require(path.resolve(pluginModule));
  } catch (e) {
    var norm = fsx.normalizeError(e);
    emitEnvelope({
      ok: false,
      error: { code: norm.code, name: norm.name, message: "plugin module failed to load: " + norm.message },
      logs: []
    });
    return 1;
  }
  if (!isPlain(mod) || typeof mod[phase] !== "function") {
    emitEnvelope({
      ok: false,
      error: { code: "HOST_USAGE", name: "ContractError", message: "plugin has no " + phase + "() hook" },
      logs: []
    });
    return 1;
  }
  var buf = makeLogBuffer();
  var ctx = buildCtx(loaded.value);
  ctx.logger = buf.logger;
  ctx.now = function () { return new Date().toISOString(); };
  var value = null;
  var failure = null;
  var serialized = false;
  /* stdout discipline: while the hook runs, anything reaching
     process.stdout.write (console.log included) is diverted to stderr —
     stdout carries the envelope and nothing else. Raw fd-1 writes are NOT
     interceptable; parseEnvelope refuses them on the harness side. */
  var realWrite = process.stdout.write;
  /* Positional passthrough (chunk, encoding, cb) — `arguments` would trip the
     lint-gate's no-undef, and Node normalizes a callback in the encoding slot
     anyway, so this covers every write(ch[, enc][, cb]) shape. */
  process.stdout.write = function (chunk, encoding, cb) {
    return process.stderr.write(chunk, encoding, cb);
  };
  try {
    value = mod[phase](ctx);
    if (value && typeof value.summary === "string" && value.summary.length > 400) {
      value.summary = fsx.clampSummary(value.summary);
    }
  } catch (e) {
    var norm2 = fsx.normalizeError(e);
    failure = { code: norm2.code, name: norm2.name, message: norm2.message };
  } finally {
    process.stdout.write = realWrite;
  }
  var envelope = failure
    ? { ok: false, error: failure, logs: buf.entries }
    : { ok: true, result: value === undefined ? null : value, logs: buf.entries };
  var text;
  try {
    text = JSON.stringify(envelope);
    serialized = true;
  } catch (e2) {
    var norm3 = fsx.normalizeError(e2);
    text = JSON.stringify({
      ok: false,
      error: { code: norm3.code, name: norm3.name,
        message: "plugin result is not JSON-serializable: " + norm3.message },
      logs: buf.entries
    });
  }
  process.stdout.write(text + "\n");
  return failure || !serialized ? 1 : 0;
}

/* The strict envelope parser — the harness-side half of the stdout
   discipline. Anything that is not exactly one well-formed envelope object
   is refused with a normalized PLUGIN_CRASH that quotes the offending tail. */
function refuseEnvelope(message, evidence) {
  var tail = String(evidence === undefined || evidence === null ? "" : evidence).trim();
  if (tail.length > 200) tail = "\u2026" + tail.slice(-200);
  return {
    ok: false,
    error: { code: "PLUGIN_CRASH", name: "EnvelopeError",
      message: message + (tail ? " (output tail: " + JSON.stringify(tail) + ")" : "") }
  };
}

function parseEnvelope(text) {
  var raw = text === undefined || text === null ? "" : String(text);
  var t = raw.trim();
  if (!t) return refuseEnvelope("phase process produced no envelope (empty stdout)", raw);
  var parsed;
  try {
    parsed = JSON.parse(t);
  } catch (e) {
    return refuseEnvelope("phase process produced no valid envelope (" + e.message + ")", t);
  }
  if (!isPlain(parsed)) return refuseEnvelope("phase stdout is a JSON value but not an envelope object", t);
  if (typeof parsed.ok !== "boolean") return refuseEnvelope("envelope carries no boolean ok flag", t);
  if (parsed.logs !== undefined && !Array.isArray(parsed.logs)) {
    return refuseEnvelope("envelope logs must be an array", t);
  }
  if (parsed.ok === false && !isPlain(parsed.error)) {
    return refuseEnvelope("failing envelope carries no error object", t);
  }
  if (parsed.ok === true && parsed.result !== undefined && parsed.result !== null && !isPlain(parsed.result)) {
    return refuseEnvelope("successful envelope result must be an object or null", t);
  }
  return { ok: true, envelope: parsed };
}

/* Adopt one host envelope into the normalized outcome shape the harness
   consumes ({ok, value|error, logs, ms}). */
function adoptEnvelope(parsed, ms, exitCode) {
  var env = parsed.envelope;
  if (env.ok === false) {
    var err = isPlain(env.error) ? env.error : {};
    return {
      ok: false,
      value: null,
      error: {
        code: err.code || "PLUGIN_CRASH",
        name: err.name || "Error",
        message: err.message || String(err),
        stackTail: null
      },
      logs: Array.isArray(env.logs) ? env.logs : [],
      ms: ms
    };
  }
  if (exitCode !== undefined && exitCode !== 0) {
    /* A host that reports success but exits nonzero is inconsistent —
       refuse it the same way the C# runtime refuses a lying exit code. */
    return crashOutcome("phase process reported success but exited with code " + exitCode, ms);
  }
  return {
    ok: true,
    value: env.result === undefined ? null : env.result,
    error: null,
    logs: Array.isArray(env.logs) ? env.logs : [],
    ms: ms
  };
}

/* Harness-side single-phase spawn: one plugin-host child, synchronous
   (spawnSync), bounded by timeoutMs. Never throws — every failure mode
   (spawn error, timeout, output cap, malformed stdout, hook failure) comes
   back as a normalized PLUGIN_CRASH outcome. */
function spawnPhase(opts) {
  var timeoutMs = timeoutOrDefault(opts.timeoutMs);
  var t0 = Date.now();
  var res = cp.spawnSync(process.execPath,
    [__filename, opts.pluginModule, opts.phase, opts.ctxFile], {
      cwd: opts.cwd || undefined,
      timeout: timeoutMs,
      killSignal: "SIGTERM",
      maxBuffer: STREAM_CAP_BYTES,
      encoding: "utf8",
      windowsHide: true
    });
  var ms = Date.now() - t0;
  if (res.error && res.error.code === "ETIMEDOUT") {
    return crashOutcome("phase timed out after " + timeoutMs + " ms", ms);
  }
  if (res.error) {
    var detail = res.error.code ? res.error.code + " " : "";
    return crashOutcome("could not start phase process: " + detail + res.error.message, ms);
  }
  if (res.signal && res.status === null) {
    return crashOutcome("phase timed out after " + timeoutMs + " ms", ms);
  }
  var parsed = parseEnvelope(res.stdout);
  if (!parsed.ok) {
    return attachStderr({ ok: false, value: null, error: parsed.error, logs: [], ms: ms }, res.stderr);
  }
  return attachStderr(adoptEnvelope(parsed, ms, res.status), res.stderr);
}

/* Harness-side pool entry: write the manifest, run the pool runner through
   ONE synchronous spawn, read the results document, and normalize every
   requested job into an outcome (missing/crashed jobs become PLUGIN_CRASH
   outcomes — never undefined). The caller applies outcomes in plan order. */
function spawnPool(opts) {
  var jobs = Array.isArray(opts.jobs) ? opts.jobs : [];
  var outcomes = {};
  if (!jobs.length) return { ok: true, jobs: outcomes, ms: 0 };
  var concurrency = Math.max(1, Math.min(POOL_CONCURRENCY_MAX,
    typeof opts.concurrency === "number" && isFinite(opts.concurrency) ? Math.floor(opts.concurrency) : 1));
  var timeoutMs = timeoutOrDefault(opts.timeoutMs);
  jobs.forEach(function (j) { outcomes[j.name] = null; });
  fsx.writeJsonAtomic(opts.manifestFile, {
    concurrency: concurrency,
    timeoutMs: timeoutMs,
    resultsFile: opts.resultsFile,
    jobs: jobs.map(function (j) {
      return { name: j.name, pluginModule: j.pluginModule, phase: j.phase, ctxFile: j.ctxFile };
    })
  });
  /* Overall cap: every job serialized at the full budget plus slack. The
     pool runner itself enforces the per-job timeout; this only bounds a
     wedged runner. */
  var overallMs = timeoutMs * jobs.length + 60000;
  var t0 = Date.now();
  var res = cp.spawnSync(process.execPath, [__filename, "--pool", opts.manifestFile], {
    cwd: opts.cwd || undefined,
    timeout: overallMs,
    killSignal: "SIGTERM",
    maxBuffer: STREAM_CAP_BYTES,
    encoding: "utf8",
    windowsHide: true
  });
  var ms = Date.now() - t0;
  if (res.error || (res.signal && res.status === null)) {
    var msg = res.error && res.error.code === "ETIMEDOUT"
      ? "pool runner timed out after " + overallMs + " ms"
      : res.error
        ? "could not start pool runner: " + (res.error.code ? res.error.code + " " : "") + res.error.message
        : "pool runner was killed (" + res.signal + ")";
    jobs.forEach(function (j) {
      if (!outcomes[j.name]) outcomes[j.name] = crashOutcome(msg + " (no per-job outcome recorded)", ms);
    });
    return { ok: false, jobs: outcomes, ms: ms };
  }
  var loaded = fsx.readJsonTolerant(opts.resultsFile);
  if (loaded.ok && isPlain(loaded.value) && isPlain(loaded.value.jobs)) {
    Object.keys(loaded.value.jobs).forEach(function (name) {
      if (outcomes[name] !== null || !isPlain(loaded.value.jobs[name])) return;
      var o = loaded.value.jobs[name];
      if (o.ok === true) {
        outcomes[name] = {
          ok: true,
          value: o.value === undefined ? null : o.value,
          error: null,
          logs: Array.isArray(o.logs) ? o.logs : [],
          ms: typeof o.ms === "number" && isFinite(o.ms) && o.ms >= 0 ? o.ms : 0
        };
      } else {
        var err = isPlain(o.error) ? o.error : {};
        outcomes[name] = {
          ok: false,
          value: null,
          error: {
            code: err.code || "PLUGIN_CRASH",
            name: err.name || "Error",
            message: err.message || "pool job failed without an error object",
            stackTail: null
          },
          logs: Array.isArray(o.logs) ? o.logs : [],
          ms: typeof o.ms === "number" && isFinite(o.ms) && o.ms >= 0 ? o.ms : 0
        };
      }
    });
  }
  jobs.forEach(function (j) {
    if (!outcomes[j.name]) {
      var tail = (res.stderr || "").trim();
      if (tail.length > 200) tail = "\u2026" + tail.slice(-200);
      outcomes[j.name] = crashOutcome("pool runner produced no outcome for this job" +
        (tail ? " (runner stderr: " + tail + ")" : ""), ms);
    }
  });
  return { ok: true, jobs: outcomes, ms: ms };
}

// ── Pool mode runner (its own process, a real event loop) ────────────────────

function runPoolRunner(manifestPath) {
  var loaded = fsx.readJsonTolerant(manifestPath);
  if (!loaded.ok || !isPlain(loaded.value)) {
    process.stderr.write("plugin-host pool: cannot read manifest " + manifestPath +
      (loaded.ok ? " (not an object)" : ": " + loaded.error) + "\n");
    process.exit(2);
    return;
  }
  var manifest = loaded.value;
  var jobs = Array.isArray(manifest.jobs) ? manifest.jobs.filter(isPlain) : [];
  var concurrency = Math.max(1, Math.min(POOL_CONCURRENCY_MAX,
    typeof manifest.concurrency === "number" && isFinite(manifest.concurrency) ? Math.floor(manifest.concurrency) : 1));
  var timeoutMs = timeoutOrDefault(manifest.timeoutMs);
  var results = {};
  var nextIndex = 0;
  var activeCount = 0;
  var finished = false;

  function finish() {
    if (finished) return;
    finished = true;
    try {
      fsx.writeJsonAtomic(manifest.resultsFile, { ok: true, jobs: results });
    } catch (e) {
      process.stderr.write("plugin-host pool: results write failed: " + e.message + "\n");
      process.exit(1);
      return;
    }
    process.exit(0);
  }

  function settle(name, outcome) {
    results[name] = outcome;
    activeCount--;
    launchNext();
    if (activeCount === 0 && nextIndex >= jobs.length) finish();
  }

  function launchNext() {
    while (activeCount < concurrency && nextIndex < jobs.length) {
      launchJob(jobs[nextIndex]);
      nextIndex++;
    }
  }

  function launchJob(job) {
    activeCount++;
    var name = typeof job.name === "string" ? job.name : "job-" + nextIndex;
    var outChunks = [];
    var errChunks = [];
    var outRef = { bytes: 0 };
    var errRef = { bytes: 0 };
    var overflow = false;
    var timedOut = false;
    var settled = false;
    var t0 = Date.now();
    var child;
    function capOn(chunk, chunks, counterRef) {
      if (overflow) return;
      if (counterRef.bytes + chunk.length > STREAM_CAP_BYTES) {
        overflow = true;
        try { child.kill("SIGTERM"); } catch (eKill) { /* no-silent-catch: exit race */ }
        return;
      }
      counterRef.bytes += chunk.length;
      chunks.push(chunk);
    }
    try {
      child = cp.spawn(process.execPath, [__filename, job.pluginModule, job.phase, job.ctxFile],
        { stdio: ["ignore", "pipe", "pipe"], windowsHide: true });
    } catch (eSpawn) {
      settle(name, crashOutcome("could not start phase process: " + eSpawn.message, 0));
      return;
    }
    var timer = setTimeout(function () {
      timedOut = true;
      try { child.kill("SIGTERM"); } catch (eKill2) { /* no-silent-catch: exit race */ }
    }, timeoutMs);
    child.stdout.on("data", function (c) { capOn(c, outChunks, outRef); });
    child.stderr.on("data", function (c) { capOn(c, errChunks, errRef); });
    child.on("error", function (e) {
      clearTimeout(timer);
      if (!settled) {
        settled = true;
        settle(name, crashOutcome("could not start phase process: " + e.message, Date.now() - t0));
      }
    });
    child.on("close", function (code, signal) {
      clearTimeout(timer);
      if (settled) return;
      settled = true;
      var ms = Date.now() - t0;
      if (overflow) {
        settle(name, crashOutcome("phase output exceeded the per-stream capture limit", ms));
        return;
      }
      if (timedOut || signal) {
        settle(name, crashOutcome("phase timed out after " + timeoutMs + " ms", ms));
        return;
      }
      var parsed = parseEnvelope(Buffer.concat(outChunks).toString("utf8"));
      if (!parsed.ok) {
        settle(name, attachStderr({
          ok: false, value: null, error: parsed.error, logs: [], ms: ms
        }, Buffer.concat(errChunks).toString("utf8")));
        return;
      }
      settle(name, attachStderr(adoptEnvelope(parsed, ms, code),
        Buffer.concat(errChunks).toString("utf8")));
    });
  }

  launchNext();
  if (activeCount === 0 && nextIndex >= jobs.length) finish();
}

/* spawnPhase/spawnPool are the harness-facing surface; the rest of this
   module's internals (PHASES, the pool constants, buildCtx, parseEnvelope)
   stay private — exporting them only feeds the dead-code gate. */
module.exports = {
  DEFAULT_PHASE_TIMEOUT_MS: DEFAULT_PHASE_TIMEOUT_MS,
  spawnPhase: spawnPhase,
  spawnPool: spawnPool
};

if (require.main === module) {
  if (process.argv[2] === "--pool") {
    runPoolRunner(process.argv[3]);
  } else {
    process.exit(runHost(process.argv.slice(2)));
  }
}
