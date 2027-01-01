"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/core/harness.js — the harness manager.

   Owns the whole managed lifecycle of every tool and test plugin:

     discover -> validate (contract) -> configure (layered JSON) ->
     sequence (deterministic) -> init -> run -> verify -> finalize ->
     commit (green runs only) -> cleanup (reverse) -> report

   Wiring: each plugin receives one ctx object (config, resolved locations,
   namespaced logger, shared services registry, prior results, state store,
   fsx helpers). Plugins never touch process globals for these concerns —
   which is what makes a plugin directory portable across projects.

   Resilience: a plugin phase that throws never aborts the run — the error
   is normalized, recorded, and the aggregate goes red. Contract or config
   violations refuse to start (exit 2). One run at a time (run lock).

   Lifecycle hooks are synchronous (subprocesses use spawnSync with explicit
   timeouts) — determinism over convenience.

   Execution modes: a plugin runs "inprocess" (default — the full wired ctx
   with every runtime belt) or "subprocess" (qa/core/plugin-host.js — every
   phase in a fresh node child bounded by execution.phaseTimeoutMs, one JSON
   envelope on stdout, a reduced serializable ctx; declared via the plugin's
   own config.json or overridden by tools/tests.<name>.execution.mode in
   qa.json). The RUN phase alone fans out: the plan is grouped into dependency
   waves and a wave's subprocess-mode plugins execute concurrently under
   execution.concurrency / --concurrency, with outcomes applied in plan order
   so records, logs and the report stay deterministic. init, verify, finalize,
   commit and cleanup remain strictly sequential for every plugin.
   ───────────────────────────────────────────────────────────────────────────── */

var fs = require("fs");
var path = require("path");
var contract = require("./contract.js");
var configLib = require("./config.js");
var seqLib = require("./sequence.js");
var fsx = require("./services.js");
var reportLib = require("./report.js");
var manifestLib = require("./manifest.js");
var pluginHost = require("./plugin-host.js");

/* The harness identity default; each instance copies it and applies its
   own qa.json harness section (name, version) — instances never share
   mutable identity, so two harnesses in one process keep their own. */
var HARNESS_DEFAULTS = { name: "universal-qa-harness", version: "0.0.0" };

/* The subprocess execution mode tag (the vocabulary lives in config.js's
   EXECUTION_MODES; the validator refuses anything else). */
var EXECUTION_MODE_SUBPROCESS = "subprocess";

/* Resolved run width: --concurrency (layer 1, pre-validated by the CLI)
   beats execution.concurrency (layer 2, validated by config.js) beats the
   default 1. Clamped to [1, CONCURRENCY_MAX] — a wide flag widens, never
   breaks, the pool. */
function resolveConcurrency(master, flagValue) {
  var n = 1;
  if (master && master.execution && master.execution.concurrency !== undefined) {
    n = master.execution.concurrency;
  }
  if (flagValue !== undefined && flagValue !== null) n = flagValue;
  if (typeof n !== "number" || !isFinite(n) || Math.floor(n) !== n || n < 1) n = 1;
  if (n > configLib.CONCURRENCY_MAX) n = configLib.CONCURRENCY_MAX;
  return n;
}

/* Per-phase subprocess budget: execution.phaseTimeoutMs (number >= 1,
   validated by config.js) over the plugin-host default (300000 ms). A
   timeout normalizes to a PLUGIN_CRASH error — the plugin goes red, the
   run continues, exactly like an in-process hook that throws. */
function resolvePhaseTimeoutMs(master) {
  var v = master && master.execution && master.execution.phaseTimeoutMs;
  if (typeof v === "number" && isFinite(v) && v >= 1) return v;
  return pluginHost.DEFAULT_PHASE_TIMEOUT_MS;
}

/* The adopting project root, resolved by climb from qa/'s parent: the
   nearest ancestor holding a .qa-root marker file wins over the nearest
   ancestor holding a package.json (a marker is an explicit anchor; a
   package.json is ecosystem convention). Falls back to qa/'s parent —
   the harness must work even in a bare tree. The mechanism and climb
   depth are reported so the caller can warn when a root was adopted far
   above qa/: a foreign project's package.json silently hijacking the
   scan is a real failure mode (seen in the wild). Layers above this
   climb: --project-root (CLI) and harness.projectRoot (qa.json). */
function detectProjectRoot(qaRoot) {
  var dir = path.dirname(path.resolve(qaRoot));
  for (var depth = 0; depth < 32; depth++) {
    if (fsx.isFile(path.join(dir, ".qa-root"))) return { dir: dir, mechanism: "marker", depth: depth };
    if (fsx.isFile(path.join(dir, "package.json"))) return { dir: dir, mechanism: "package", depth: depth };
    var parent = path.dirname(dir);
    if (parent === dir) break;
    dir = parent;
  }
  return { dir: path.dirname(path.resolve(qaRoot)), mechanism: "fallback", depth: 0 };
}

/* The spec digest: sha256 over the two contract files' text joined with a
   NUL, in canonical order — identical construction on the C# side, so a
   cross-runtime report comparison detects spec drift byte-for-byte.
   Tolerant: unreadable spec files yield undefined (JSON.stringify omits
   the field rather than publish a lie). */
function specDigestOf(qaRoot) {
  try {
    var a = fs.readFileSync(path.join(qaRoot, "spec", "harness-contract.json"), "utf8");
    var b = fs.readFileSync(path.join(qaRoot, "spec", "result.schema.json"), "utf8");
    return fsx.sha256String(a + "\u0000" + b);
  } catch (e) {
    return undefined;
  }
}

function createHarness(options) {
  var opts = options || {};
  var qaRoot = path.resolve(opts.qaRoot);
  /* Root anchoring, first hit wins: CLI --project-root (layer 1), then
     qa.json harness.projectRoot (layer 2, applied in loadMaster), then
     the .qa-root/package.json climb (layer 3), then the bare fallback.
     onNotice (when given) receives at most one operator-facing line —
     the deep-climb warning — so bins can respect --quiet/--json. */
  var explicitRoot = opts.projectRoot && String(opts.projectRoot).trim()
    ? path.resolve(String(opts.projectRoot).trim()) : null;
  var rootInfo = explicitRoot
    ? { dir: explicitRoot, mechanism: "cli", depth: 0 }
    : detectProjectRoot(qaRoot);
  var projectRoot = rootInfo.dir;
  var rootNotice = null;
  function adoptRoot(info) {
    rootInfo = info;
    projectRoot = info.dir;
  }
  var qaJsonPath = path.join(qaRoot, "qa.json");
  /* Per-instance identity, copied from the defaults and refined by the
     master config's harness section on every loadMaster(). */
  var meta = {
    name: HARNESS_DEFAULTS.name,
    version: HARNESS_DEFAULTS.version
  };
  /* Third configuration layer: CLI overrides (the run/info entry points).
     Shape: {pluginName: {enabled?: boolean, config?: object}} — applied
     AFTER the JSON layers (shipped defaults < qa.json tailoring < CLI),
     so an explicit flag always wins. Arrays and scalars replace; plain
     objects merge (the same deepMerge grammar as every other layer). */
  var configOverrides = opts.configOverrides || {};

  function fatal(out, code, errors) {
    if (out.json) {
      process.stdout.write(JSON.stringify({ ok: false, exitCode: code, errors: errors }, null, 2) + "\n");
    } else if (!out.quiet) {
      process.stderr.write("qa harness: REFUSED (exit " + code + ")\n");
      errors.forEach(function (e) { process.stderr.write("  - " + e + "\n"); });
    }
    return { exitCode: code };
  }

  // ── Preparation (shared by init and verify) ─────────────────────────────

  function loadMaster() {
    var res = configLib.readJsonFile(qaJsonPath);
    if (!res.ok) return { ok: false, errors: [res.error] };
    /* Root anchoring layer 2: qa.json harness.projectRoot overrides the
       climb. Relative paths resolve against qa/'s parent; macro expansion
       is deliberately not applied to it ($PROJECT would be circular). */
    if (rootInfo.mechanism !== "cli") {
      var cfgRootVal = res.value && res.value.harness &&
        typeof res.value.harness.projectRoot === "string"
        ? res.value.harness.projectRoot.trim() : "";
      if (cfgRootVal) {
        adoptRoot({ dir: path.resolve(path.dirname(qaRoot), cfgRootVal), mechanism: "config", depth: 0 });
      } else if (rootInfo.mechanism === "package" && rootInfo.depth >= 2) {
        rootNotice = "qa: project root adopted " + rootInfo.depth + " level(s) above qa/ via the package.json climb (" +
          projectRoot + ") — pin it: harness.projectRoot in qa.json, a .qa-root marker at the root, or --project-root";
        if (typeof opts.onNotice === "function") opts.onNotice(rootNotice);
      }
    }
    var macros = { $QA: qaRoot, $PROJECT: projectRoot };
    var expanded = configLib.expandMacros(res.value, macros);
    var v = configLib.validateMaster(expanded);
    if (!v.ok) return { ok: false, errors: v.errors };
    if (expanded.harness) {
      if (typeof expanded.harness.name === "string") meta.name = expanded.harness.name;
      if (typeof expanded.harness.version === "string") meta.version = expanded.harness.version;
    }
    return { ok: true, master: expanded };
  }

  function resolveLocations(master) {
    return configLib.resolveLocationsMap(master.locations, { $QA: qaRoot, $PROJECT: projectRoot }, qaRoot);
  }

  /* The project scan profile: qa.json scan.include/exclude over the
     defaults, plus one exclusion pattern per runtime location that lives
     inside the project tree — runtime state is never project content,
     wherever the location map moved it. Every plugin config object with
     file-selection keys receives this via loadPluginConfig. */
  function computeScan(master, locations) {
    var scan = (master && master.scan) || {};
    var include = Array.isArray(scan.include) && scan.include.length
      ? scan.include.slice() : configLib.SCAN_DEFAULTS.include.slice();
    var exclude = Array.isArray(scan.exclude) && scan.exclude.length
      ? scan.exclude.slice() : configLib.SCAN_DEFAULTS.exclude.slice();
    Object.keys(locations).sort().forEach(function (k) {
      var rel = path.relative(projectRoot, locations[k]).replace(/\\/g, "/");
      if (!rel || rel === ".." || rel.indexOf("../") === 0) return;
      var pat = rel + "/**";
      if (exclude.indexOf(pat) === -1) exclude.push(pat);
    });
    return { include: include, exclude: exclude };
  }

  function discover(master) {
    var roots = (master.plugins && master.plugins.discovery) || ["plugins/tools", "plugins/tests"];
    var found = [];
    var problems = [];
    roots.forEach(function (rel) {
      var dir = path.resolve(qaRoot, rel);
      if (!fsx.isDir(dir)) {
        problems.push("discovery root missing: " + rel);
        return;
      }
      fs.readdirSync(dir).sort().forEach(function (name) {
        if (name.charAt(0) === "_") return; /* _helpers and friends are shared code, not plugins */
        if (/\.json$/.test(name)) return; /* stray files are not plugins */
        var pluginDir = path.join(dir, name);
        if (!fsx.isDir(pluginDir)) return;
        if (!fsx.isFile(path.join(pluginDir, "plugin.js"))) return;
        var mod;
        try {
          mod = require(path.join(pluginDir, "plugin.js"));
        } catch (e) {
          problems.push('plugin "' + name + '" failed to load: ' + e.message);
          return;
        }
        var v = contract.validatePlugin(mod, name);
        if (!v.ok) {
          problems.push('plugin "' + name + '" violates the contract: ' + v.errors.join("; "));
          return;
        }
        found.push({ name: name, dir: pluginDir, mod: mod });
      });
    });
    var seen = {};
    found.forEach(function (p) {
      if (seen[p.name]) problems.push('duplicate plugin name "' + p.name + '" discovered in two discovery roots');
      seen[p.name] = true;
    });
    return { plugins: found, problems: problems };
  }

  function configure(master, discovered, scan) {
    var errors = [];
    /* A tailored section for a plugin that is not discovered is a loud
       refusal (the same "a typo can never silently do nothing" discipline
       as the unknown-key rules in config.js). */
    var discoveredBySection = { tools: {}, tests: {} };
    discovered.forEach(function (d) {
      discoveredBySection[d.mod.kind === "test" ? "tests" : "tools"][d.name] = true;
    });
    errors = errors.concat(configLib.validatePluginSections(master, discoveredBySection));
    var configured = [];
    discovered.forEach(function (d) {
      var sectionKey = d.mod.kind === "test" ? "tests" : "tools";
      var masterSection = (master[sectionKey] || {})[d.name];
      var res = configLib.loadPluginConfig(
        d.dir, d.mod.kind, masterSection, { $QA: qaRoot, $PROJECT: projectRoot }, scan
      );
      if (!res.ok) {
        errors = errors.concat(res.errors);
        return;
      }
      var ov = configOverrides[d.name];
      if (ov && !configLib.isPlainObject(ov)) {
        errors.push("config override for " + d.name + " must be an object");
        return;
      }
      var enabled = res.layer.enabled;
      var config = res.layer.config;
      if (ov) {
        if (ov.enabled !== undefined) {
          if (typeof ov.enabled !== "boolean") {
            errors.push("config override " + d.name + ".enabled must be a boolean");
            return;
          }
          enabled = ov.enabled;
        }
        if (ov.config !== undefined) {
          if (!configLib.isPlainObject(ov.config)) {
            errors.push("config override " + d.name + ".config must be an object");
            return;
          }
          config = configLib.deepMerge(config, ov.config);
        }
      }
      configured.push({
        name: d.name,
        dir: d.dir,
        mod: d.mod,
        kind: d.mod.kind,
        enabled: enabled,
        priority: res.layer.priority,
        requires: (d.mod.requires || []).concat(res.layer.requires),
        provides: d.mod.provides || [],
        executionMode: res.layer.execution && res.layer.execution.mode === EXECUTION_MODE_SUBPROCESS
          ? EXECUTION_MODE_SUBPROCESS : "inprocess",
        config: config
      });
    });
    if (errors.length) return { ok: false, errors: errors };
    configured.forEach(function (p) {
      p.requires = p.requires.filter(function (r, i) {
        return r !== p.name && p.requires.indexOf(r) === i;
      });
    });
    return { ok: true, plugins: configured };
  }

  /* Skip resolution + --only selection + deterministic ordering. */
  function planPipeline(master, configured, only) {
    var skipRes = seqLib.resolveSkips(configured);
    if (!skipRes.ok) return { ok: false, errors: skipRes.errors };
    var active = [];
    var skipped = [];
    configured.forEach(function (p) {
      var st = skipRes.status[p.name];
      if (st.skipped) skipped.push({ name: p.name, kind: p.kind, reason: st.reason });
      else active.push(p);
    });
    if (only && only.length) {
      var byName = {};
      configured.forEach(function (p) { byName[p.name] = p; });
      var unknown = only.filter(function (n) { return !byName[n]; });
      if (unknown.length) {
        var known = configured.map(function (p) { return p.name; }).join(", ");
        return {
          ok: false,
          errors: ['--only names unknown plugins: ' + unknown.join(", ") + " (discovered: " + known + ")"]
        };
      }
      var keep = {};
      function markUpstream(name) {
        if (keep[name]) return;
        keep[name] = true;
        var p = byName[name];
        if (p) (p.requires || []).forEach(markUpstream);
      }
      only.forEach(markUpstream);
      var stillActive = [];
      active.forEach(function (p) {
        if (keep[p.name]) stillActive.push(p);
        else skipped.push({ name: p.name, kind: p.kind, reason: "not selected (--only)" });
      });
      active = stillActive;
    }
    var kindOrder = (master.sequence && master.sequence.kindOrder) || ["tool", "test"];
    var orderRes = seqLib.planOrder(active, kindOrder);
    if (!orderRes.ok) return { ok: false, errors: [orderRes.error] };
    return { ok: true, plan: orderRes.order, skipped: skipped, kindOrder: kindOrder };
  }

  /* All validation and planning, no side effects. */
  function prepare(only) {
    var masterRes = loadMaster();
    if (!masterRes.ok) return { ok: false, errors: masterRes.errors };
    var master = masterRes.master;
    var locations = resolveLocations(master);
    var scan = computeScan(master, locations);
    var disc = discover(master);
    if (disc.problems.length) return { ok: false, errors: disc.problems };
    if (!disc.plugins.length) {
      return { ok: false, errors: ["no plugins discovered — check plugins.discovery in qa.json"] };
    }
    var conf = configure(master, disc.plugins, scan);
    if (!conf.ok) return { ok: false, errors: conf.errors };
    var planRes = planPipeline(master, conf.plugins, only);
    if (!planRes.ok) return { ok: false, errors: planRes.errors };
    return {
      ok: true,
      master: master,
      locations: locations,
      scan: scan,
      projectRoot: projectRoot,
      configured: conf.plugins,
      plan: planRes.plan,
      skipped: planRes.skipped,
      kindOrder: planRes.kindOrder
    };
  }

  function ensureRuntimeDirs(master, locations) {
    var map = configLib.deepMerge(configLib.DEFAULT_LOCATIONS, master.locations || {});
    for (var k in map) {
      if (map[k].create) fsx.ensureDir(locations[k]);
    }
    for (var k2 in map) {
      /* create:false locations stay nonexistent: the keeper write's own
         ensureDir must not conjure them. When the directory already exists
         (operator-managed), the keeper is still written. */
      if (!map[k2].create && !fsx.isDir(locations[k2])) continue;
      var gi = path.join(locations[k2], ".gitignore");
      if (!fsx.pathExists(gi)) fsx.writeTextAtomic(gi, "*\n!.gitignore\n");
    }
    /* The state subdirectories follow the same discipline — a create:false
       state location that does not exist is never conjured here. */
    if (map.state.create || fsx.isDir(locations.state)) {
      fsx.ensureDir(path.join(locations.state, "reports"));
      fsx.ensureDir(path.join(locations.state, "plugins"));
    }
  }

  // ── init entry (autonomous initialization; idempotent) ──────────────────

  function initOnly(o) {
    var out = { json: !!o.json, quiet: !!o.quiet };
    var prep = prepare(null);
    if (!prep.ok) return fatal(out, 2, prep.errors);
    if (o.check) {
      var errs = [];
      for (var k in (prep.master.locations || {})) {
        if (fsx.pathExists(prep.locations[k]) && !fsx.isDir(prep.locations[k])) {
          errs.push("location " + k + " exists but is not a directory: " + prep.locations[k]);
        }
      }
      if (errs.length) return fatal(out, 1, errs);
      reportLib.printPlan(prep.plan, prep.skipped, out);
      if (!out.json && !out.quiet) {
        process.stdout.write("init check: OK (wiring valid, " + prep.plan.length + " plugins planned)\n");
      }
      return { exitCode: 0 };
    }
    ensureRuntimeDirs(prep.master, prep.locations);
    var state;
    try {
      state = fsx.createStateStore(prep.locations.state);
    } catch (eState) {
      return fatal(out, 2, [eState.message]);
    }
    state.save();
    reportLib.printPlan(prep.plan, prep.skipped, out);
    if (!out.json && !out.quiet) {
      process.stdout.write("initialized: " + Object.keys(prep.locations).length +
        " locations ensured under " + path.join(prep.locations.state, "..") + "\n");
      process.stdout.write("next: node qa/bin/verify.js\n");
    }
    return { exitCode: 0 };
  }

  // ── verify entry (the full managed run) ─────────────────────────────────

  function run(o) {
    var out = { json: !!o.json, quiet: !!o.quiet };
    var startedAtMs = Date.now();
    var only = o.only && o.only.length ? o.only : null;

    var prep = prepare(only);
    if (!prep.ok) return fatal(out, 2, prep.errors);
    var master = prep.master;
    var locations = prep.locations;
    var plan = prep.plan;
    var skipped = prep.skipped;
    var phaseTimeoutMs = resolvePhaseTimeoutMs(master);
    var concurrency = resolveConcurrency(master, o.concurrency);

    if (o.planOnly) {
      reportLib.printPlan(plan, skipped, out);
      return { exitCode: 0 };
    }

    ensureRuntimeDirs(master, locations);
    var state;
    try {
      state = fsx.createStateStore(locations.state);
    } catch (eState) {
      return fatal(out, 2, [eState.message]);
    }

    /* The run lock comes FIRST: a refused run must leave the shared state
       untouched (the sequence counter is consumed only once the lock is
       held). The run id is computed prospectively from the next sequence
       number — the bump below happens after acquisition, so the id in the
       lock payload and the id in the report can never disagree. */
    function pad4(n) { var s = String(n); while (s.length < 4) s = "0" + s; return s; }
    var seqNum = state.data.counters.runSeq + 1;
    var runId = fsx.nowStamp() + "-" + pad4(seqNum);
    var token = runId + "-" + String(Date.now()) + "-" + String(process.pid);
    var lockFile = path.join(locations.state, "run.lock");
    var lock = fsx.acquireLock(lockFile, {
      pid: process.pid, token: token, startedAtMs: startedAtMs, runId: runId
    }, 1800000, { force: !!o.force });
    if (!lock.ok) {
      var holderInfo = lock.holder
        ? "pid " + lock.holder.pid + " run " + (lock.holder.runId || "?")
        : (lock.error || "unknown");
      return fatal(out, 1, ["another run holds the lock: " + holderInfo]);
    }
    state.data.counters.runSeq += 1;
    state.save();

    /* Everything from lock acquisition to the report write runs inside one
       try/finally: releaseLock is the LAST statement — after the report
       and state writes — so an unexpected throw can neither skip the
       report nor leak the lock (a leaked lock would block every future
       run until an operator passes --force). */
    var report = null;
    try {
      var logFile = path.join(locations.logs, "run-" + runId + ".log");
      var logger = fsx.createRunLogger(logFile);
      logger.info("harness", "run " + runId + " starting (" + plan.length + " active, " +
        skipped.length + " skipped)" + (lock.stolen ? " [stale lock stolen]" : ""));

      var runtime = {
        runId: runId,
        startedAt: new Date(startedAtMs).toISOString(),
        fixMode: !!o.fix,
        locations: locations,
        services: {},
        results: createResults(),
        state: state,
        logger: logger
      };

      /* Per-plugin records: what the report is built from. */
      var records = {};
      var ctxs = {};
      plan.forEach(function (p) {
        records[p.name] = {
          name: p.name, kind: p.kind, priority: p.priority, requires: p.requires,
          phases: {}, result: null, verifyResult: null, final: null, error: null,
          skipReason: null, broken: false
        };
        ctxs[p.name] = wire(p, runtime);
      });
      skipped.forEach(function (s) {
        records[s.name] = {
          name: s.name, kind: s.kind, priority: null, requires: [],
          phases: {}, result: { status: "skip", summary: s.reason }, verifyResult: null,
          final: "skip", error: null, skipReason: s.reason, broken: false
        };
      });

      /* One guarded hook invocation. Throws become normalized errors.
         An over-long summary is clamped centrally (fsx.clampSummary) — a
         tool that forgot its own truncation degrades to a capped summary,
         never to a confusing RESULT_CONTRACT refusal. Subprocess-mode
         plugins take the plugin-host path instead (see below). */
      function runHook(p, hookName) {
        if (p.executionMode === EXECUTION_MODE_SUBPROCESS) return runHookSubprocess(p, hookName);
        var rec = records[p.name];
        var t0 = Date.now();
        try {
          var value = p.mod[hookName](ctxs[p.name]);
          if (value && typeof value.summary === "string" && value.summary.length > 400) {
            value.summary = fsx.clampSummary(value.summary);
          }
          rec.phases[hookName] = { status: "ok", ms: Date.now() - t0 };
          return { ok: true, value: value };
        } catch (e) {
          var norm = fsx.normalizeError(e);
          rec.phases[hookName] = { status: "error", ms: Date.now() - t0, error: norm };
          rec.error = norm;
          logger.error(p.name, hookName + "() threw: " + norm.message);
          return { ok: false, error: norm };
        }
      }

      /* ── subprocess-mode phase execution (execution.mode "subprocess") ──
         Every phase of a subprocess plugin runs in a fresh plugin-host child
         (spawnSync, bounded by execution.phaseTimeoutMs) over a reduced,
         serializable ctx written to <state>/plugins/<name>/ctx-<phase>.json.
         The ctx file carries NO runtime objects — services, results, state
         and fsx are process-local and a child process could not share them;
         subprocess-mode plugins must not use runtime.services. Buffered
         envelope logs are flushed HERE, on the main thread — pool callbacks
         never touch the run logger (the C# verify.cs discipline). */
      function flushEnvelopeLogs(pluginName, logs) {
        (logs || []).forEach(function (l) {
          var level = l && typeof l.level === "string" ? l.level.toLowerCase() : "info";
          var msg = l && typeof l.msg === "string" ? l.msg : String(l && l.msg);
          if (level === "warn") logger.warn(pluginName, msg);
          else if (level === "error") logger.error(pluginName, msg);
          else logger.info(pluginName, msg);
        });
      }

      function buildCtxFile(p, hookName) {
        var pluginState = path.join(locations.state, "plugins", p.name);
        fsx.ensureDir(pluginState);
        var file = path.join(pluginState, "ctx-" + hookName + ".json");
        fsx.writeJsonAtomic(file, {
          harness: {
            name: meta.name, version: meta.version, runId: runtime.runId,
            qaRoot: qaRoot, projectRoot: projectRoot,
            startedAt: runtime.startedAt, fixMode: runtime.fixMode,
            aggregate: ctxs[p.name].harness.aggregate
          },
          plugin: { name: p.name, kind: p.kind },
          config: p.config,
          paths: {
            qaRoot: qaRoot, projectRoot: projectRoot, locations: locations,
            pluginDir: p.dir, pluginState: pluginState
          }
        });
        return file;
      }

      /* Adopt one subprocess outcome into the record: buffered logs flush
         first (plan order on the main thread), then the phase record — the
         same shape the in-process runHook produces. */
      function adoptSubprocessOutcome(p, hookName, outcome) {
        var rec = records[p.name];
        flushEnvelopeLogs(p.name, outcome.logs);
        if (outcome.ok) {
          var value = outcome.value;
          if (value && typeof value.summary === "string" && value.summary.length > 400) {
            value.summary = fsx.clampSummary(value.summary);
          }
          rec.phases[hookName] = { status: "ok", ms: outcome.ms };
          return { ok: true, value: value };
        }
        rec.phases[hookName] = { status: "error", ms: outcome.ms, error: outcome.error };
        rec.error = outcome.error;
        logger.error(p.name, hookName + "() threw: " + outcome.error.message);
        return { ok: false, error: outcome.error };
      }

      function runHookSubprocess(p, hookName) {
        var outcome = pluginHost.spawnPhase({
          pluginModule: path.join(p.dir, "plugin.js"),
          phase: hookName,
          ctxFile: buildCtxFile(p, hookName),
          timeoutMs: phaseTimeoutMs,
          cwd: projectRoot
        });
        return adoptSubprocessOutcome(p, hookName, outcome);
      }

      /* init — autonomous setup; a plugin whose init fails is marked broken
         and excluded from later phases, but the run continues. */
      plan.forEach(function (p) {
        var r = runHook(p, "init");
        if (!r.ok) {
          records[p.name].broken = true;
          records[p.name].final = "error";
          runtime.results._set(p.name, { status: "error", summary: "init failed: " + r.error.message });
          return;
        }
        if (r.value && r.value.service !== undefined) {
          runtime.services[p.name] = r.value.service;
        }
      });

      /* run — the result contract is enforced; malformed results are errors.
         Bounded parallelism applies to THIS phase only: the plan is grouped
         into dependency waves (buildRunWaves), a wave's in-process plugins
         run sequentially first (they are synchronous), then its
         subprocess-mode plugins execute concurrently through the plugin-host
         pool. Wave outcomes are adopted in PLAN order, so records, the log
         file and the report stay deterministic regardless of completion
         order. With concurrency <= 1 or no subprocess-mode plugin, the
         sequential loop runs exactly as it always has. */
      function applyRunOutcome(p, r) {
        var rec = records[p.name];
        if (!r.ok) {
          rec.final = "error";
          runtime.results._set(p.name, { status: "error", summary: r.error.message });
          return;
        }
        var vr = contract.validateResult(r.value);
        if (!vr.ok) {
          var msg = "run() returned a malformed result: " + vr.errors.join("; ");
          rec.final = "error";
          rec.error = { code: "RESULT_CONTRACT", name: "ContractError", message: msg, stackTail: null };
          runtime.results._set(p.name, { status: "error", summary: msg });
          logger.error(p.name, msg);
          return;
        }
        rec.result = r.value;
        rec.final = r.value.status;
        runtime.results._set(p.name, r.value);
      }

      function runPhaseSequentially() {
        plan.forEach(function (p) {
          var rec = records[p.name];
          if (rec.broken) return;
          var r = runHook(p, "run");
          applyRunOutcome(p, r);
        });
      }

      function runPhaseConcurrently() {
        buildRunWaves(plan).forEach(function (wave) {
          var outcomes = {};
          /* In-process plugins of the wave run first, sequentially, in plan
             order — they are synchronous by contract. */
          wave.forEach(function (p) {
            if (records[p.name].broken || p.executionMode === EXECUTION_MODE_SUBPROCESS) return;
            outcomes[p.name] = runHook(p, "run");
          });
          /* Subprocess-mode plugins of the wave fan out under the pool. */
          var jobs = [];
          wave.forEach(function (p) {
            if (p.executionMode === EXECUTION_MODE_SUBPROCESS && !records[p.name].broken) {
              jobs.push({
                name: p.name,
                pluginModule: path.join(p.dir, "plugin.js"),
                phase: "run",
                ctxFile: buildCtxFile(p, "run")
              });
            }
          });
          if (jobs.length) {
            var poolRes = pluginHost.spawnPool({
              jobs: jobs,
              concurrency: concurrency,
              timeoutMs: phaseTimeoutMs,
              cwd: projectRoot,
              manifestFile: path.join(locations.state, "plugins", "_pool-latest-manifest.json"),
              resultsFile: path.join(locations.state, "plugins", "_pool-latest-results.json")
            });
            Object.keys(poolRes.jobs).forEach(function (name) {
              if (!outcomes[name]) outcomes[name] = poolRes.jobs[name];
            });
          }
          /* Deterministic application: plan order, never completion order. */
          wave.forEach(function (p) {
            if (records[p.name].broken) return;
            var r = outcomes[p.name];
            if (p.executionMode === EXECUTION_MODE_SUBPROCESS) {
              if (!r) {
                r = { ok: false, ms: 0, logs: [], error: { code: "PLUGIN_CRASH", name: "ProcessFailure",
                  message: "no outcome recorded for " + p.name, stackTail: null } };
              }
              r = adoptSubprocessOutcome(p, "run", r);
            }
            applyRunOutcome(p, r);
          });
        });
      }

      var runHasSubprocess = plan.some(function (p) {
        return p.executionMode === EXECUTION_MODE_SUBPROCESS && !records[p.name].broken;
      });
      if (concurrency > 1 && runHasSubprocess) runPhaseConcurrently();
      else runPhaseSequentially();

      /* verify — optional post-run integrity checks; a failed verify fails
         the plugin (a tool whose artifacts do not survive verification is
         red even if its run was green). */
      plan.forEach(function (p) {
        var rec = records[p.name];
        if (rec.broken || rec.final === "error" || !p.mod.verify) return;
        var r = runHook(p, "verify");
        if (!r.ok) {
          rec.final = "error";
          return;
        }
        /* Optional verify hooks may perform an integrity check without
           returning a result; this matches finalize/commit and the C# runtime. */
        if (r.value === undefined || r.value === null) return;
        var vr = contract.validateResult(r.value);
        if (!vr.ok) {
          rec.final = "error";
          rec.error = {
            code: "RESULT_CONTRACT", name: "ContractError",
            message: "verify() returned a malformed result: " + vr.errors.join("; "), stackTail: null
          };
          return;
        }
        rec.verifyResult = r.value;
        if (r.value.status === "fail") rec.final = "fail";
      });

      /* aggregate so far — finalize hooks see it and may act (adopt-on-green). */
      var aggregate = computeAggregate(records);
      plan.forEach(function (p) { ctxs[p.name].harness.aggregate = aggregate; });

      /* finalize — in sequence order; a failing finalize turns the plugin red. */
      plan.forEach(function (p) {
        var rec = records[p.name];
        if (rec.broken || !p.mod.finalize) return;
        var r = runHook(p, "finalize");
        if (!r.ok) {
          rec.final = "error";
          return;
        }
        if (r.value !== undefined && r.value !== null) {
          var vr = contract.validateResult(r.value);
          if (!vr.ok) {
            rec.final = "error";
            rec.error = {
              code: "RESULT_CONTRACT", name: "ContractError",
              message: "finalize() returned a malformed result: " + vr.errors.join("; "), stackTail: null
            };
          } else if (r.value.status === "fail") {
            rec.final = "fail";
          }
        }
      });

      /* Commit is deliberately separate from finalize. A later finalizer can
         still fail, so durable baseline adoption must wait until every
         pre-commit finalizer has completed successfully. */
      var preCommitAggregate = computeAggregate(records);
      plan.forEach(function (p) { ctxs[p.name].harness.aggregate = preCommitAggregate; });
      if (preCommitAggregate === "pass") {
        plan.forEach(function (p) {
          var rec = records[p.name];
          if (rec.broken || !p.mod.commit) return;
          var r = runHook(p, "commit");
          if (!r.ok) {
            rec.final = "error";
            return;
          }
          if (r.value !== undefined && r.value !== null) {
            var vr = contract.validateResult(r.value);
            if (!vr.ok) {
              rec.final = "error";
              rec.error = {
                code: "RESULT_CONTRACT", name: "ContractError",
                message: "commit() returned a malformed result: " + vr.errors.join("; "), stackTail: null
              };
              logger.error(p.name, rec.error.message);
            } else if (r.value.status === "fail") {
              rec.final = "fail";
            }
          }
        });
      }

      /* cleanup — reverse order; best-effort, never changes the verdict. */
      plan.slice().reverse().forEach(function (p) {
        if (!p.mod.cleanup) return;
        if (records[p.name].broken) return;
        runHook(p, "cleanup");
      });

      var finalAggregate = computeAggregate(records);

      var counts = countFinals(records);
      report = {
        harness: {
          name: meta.name,
          version: meta.version,
          runId: runId,
          label: o.label || null,
          partial: !!only,
          concurrency: concurrency,
          startedAt: runtime.startedAt,
          finishedAt: new Date().toISOString(),
          durationMs: Date.now() - startedAtMs,
          specDigest: specDigestOf(qaRoot)
        },
        sequence: plan.map(function (p) { return p.name; }),
        plugins: Object.keys(records).sort().map(function (n) { return reportEntry(records[n]); }),
        aggregate: { status: finalAggregate, counts: counts },
        exitCode: finalAggregate === "pass" ? 0 : 1
      };

      try {
        var reportsDir = path.join(locations.state, "reports");
        var wr = reportLib.writeRunReport(reportsDir, report, master.report && master.report.retention, state);
        report.reportFile = wr.file;
        report.reportPruned = wr.pruned.length;
        state.save();
        reportLib.pruneRunLogs(locations.logs, master.logs && master.logs.retention, state);
        state.save();
        /* Full runs refresh the file manifest `qa changed` diffs against —
           a partial (--only) run judged only a slice of the tree, so its
           snapshot must never become the baseline. Loud, never verdict-
           changing, same policy as the report write itself. */
        if (!only) {
          try {
            manifestLib.writeManifest(locations.state, projectRoot,
              manifestLib.collectManifest(projectRoot, computeScan(master, locations)), runId);
          } catch (me) {
            process.stderr.write("qa harness: manifest write failed: " + me.message + "\n");
          }
        }
      } catch (e) {
        /* no-silent-catch: report failure is loud but does not alter the verdict */
        process.stderr.write("qa harness: report write failed: " + e.message + "\n");
        logger.error("harness", "report write failed: " + e.message);
      }

      logger.info("harness", "run " + runId + " finished: " + finalAggregate + " (" + counts.pass +
        " pass, " + counts.fail + " fail, " + counts.skip + " skip, " + counts.error + " error)");
      reportLib.printSummary(report, out);
    } finally {
      /* Token-guarded and LAST: the report above is already written when
         this runs. A throw from the lifecycle releases the lock here and
         the error propagates — never a held lock without a live run. */
      fsx.releaseLock(lockFile, token);
    }
    return { exitCode: report ? report.exitCode : 1 };
  }

  // ── helpers ──────────────────────────────────────────────────────────────

  function wire(p, runtime) {
    return {
      harness: {
        name: meta.name,
        version: meta.version,
        runId: runtime.runId,
        qaRoot: qaRoot,
        projectRoot: projectRoot,
        startedAt: runtime.startedAt,
        fixMode: runtime.fixMode,
        aggregate: null
      },
      config: p.config,
      paths: {
        qaRoot: qaRoot,
        projectRoot: projectRoot,
        locations: runtime.locations,
        pluginDir: p.dir,
        pluginState: path.join(runtime.locations.state, "plugins", p.name)
      },
      services: runtime.services,
      results: runtime.results,
      state: runtime.state,
      logger: runtime.logger.child(p.name),
      fsx: fsx,
      now: function () { return new Date().toISOString(); }
    };
  }

  function computeAggregate(records) {
    var names = Object.keys(records);
    for (var i = 0; i < names.length; i++) {
      var f = records[names[i]].final;
      if (f === "fail" || f === "error") return "fail";
    }
    return "pass";
  }

  function countFinals(records) {
    var counts = { pass: 0, fail: 0, skip: 0, error: 0 };
    Object.keys(records).forEach(function (n) {
      var f = records[n].final;
      if (counts[f] !== undefined) counts[f]++;
    });
    return counts;
  }

  /* Gate tools may attach a findings array to their result (documented
     shape: {type, checkId, severity, file, line?, symbol?, evidence,
     verdict}); the report carries it through, capped so one chatty scan
     (duplication-gate can report hundreds) cannot bloat the artifact. */
  var FINDINGS_CAP = 500;

  function reportEntry(rec) {
    var entry = {
      name: rec.name,
      kind: rec.kind,
      status: rec.final,
      summary: rec.result ? rec.result.summary : (rec.skipReason || (rec.error ? rec.error.message : null)),
      metrics: (rec.result && rec.result.metrics) ||
        (rec.verifyResult && rec.verifyResult.metrics) || undefined,
      artifacts: (rec.result && rec.result.artifacts) || [],
      verify: rec.verifyResult ? { status: rec.verifyResult.status, summary: rec.verifyResult.summary } : undefined,
      skipReason: rec.skipReason || undefined,
      error: rec.error || undefined,
      phases: rec.phases
    };
    var findings = rec.result && rec.result.findings;
    if (Array.isArray(findings)) {
      if (findings.length > FINDINGS_CAP) {
        entry.findings = findings.slice(0, FINDINGS_CAP);
        entry.findingsTruncated = true;
      } else {
        entry.findings = findings;
      }
    }
    return entry;
  }

  var publicApi = {
    qaRoot: qaRoot,
    prepare: prepare,
    init: initOnly,
    run: run,
    rootNotice: function () { return rootNotice; }
  };
  /* Live root accessor: loadMaster may override the climbed root from
     qa.json, so the exposed string must reflect the post-config value. */
  Object.defineProperty(publicApi, "projectRoot", { get: function () { return projectRoot; } });
  return publicApi;
}

function createResults() {
  var map = {};
  return {
    get: function (name) { return map[name]; },
    names: function () { return Object.keys(map); },
    _set: function (name, value) { map[name] = value; }
  };
}

/* Dependency waves for the bounded-parallel run phase. A wave holds every
   pending plugin whose requires are all satisfied by the names and provided
   capability tags of ALREADY-completed plugins — the plan is topologically
   ordered (planOrder), so within-wave entries are mutually independent and
   may run concurrently. Pure: plan in, waves out; every wave keeps plan
   order. The defensive fallback (an unsatisfied pending entry when nothing
   else qualifies) keeps the loop provably terminating for malformed plans.
   The run phase only uses the waves when concurrency > 1 AND at least one
   non-broken subprocess-mode plugin exists — otherwise execution is the
   untouched sequential path. */
function buildRunWaves(plan) {
  var waves = [];
  var done = {};
  var pending = plan.slice();
  while (pending.length) {
    var wave = [];
    for (var i = 0; i < pending.length; i++) {
      var reqs = pending[i].requires || [];
      var satisfied = true;
      for (var j = 0; j < reqs.length; j++) {
        if (!done[reqs[j]]) { satisfied = false; break; }
      }
      if (satisfied) wave.push(pending[i]);
    }
    if (!wave.length) wave.push(pending[0]);
    wave.forEach(function (p) {
      done[p.name] = true;
      (p.provides || []).forEach(function (cap) { done[cap] = true; });
    });
    waves.push(wave);
    pending = pending.filter(function (x) { return wave.indexOf(x) === -1; });
  }
  return waves;
}

module.exports = {
  createHarness: createHarness,
  detectProjectRoot: detectProjectRoot
};
