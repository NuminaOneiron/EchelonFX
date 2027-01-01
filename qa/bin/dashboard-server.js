#!/usr/bin/env node
"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/bin/dashboard-server.js — the dashboard surface, standalone.

   Serves: run report browsing, a live log tail, method-strict routing
   (405 + Allow), a TTL-cached plugin inventory with a throttled ?fresh=1
   rescan, and a POST /api/run that spawns one managed verify at a time.
   This server knows only the harness — it lists whatever plugins the
   discovery roots contain and serves the sequence the harness itself
   plans. The frontend is served from the sibling content files
   dashboard.js (the app) and sequence.js (the execution-order view).

   Zero dependencies — Node's http module only. The run child is spawned
   with an explicit argv (process.execPath + the verify bin) — no shell,
   identical on Linux and Windows.

   Usage:  node qa/bin/dashboard-server.js [--host H] [--port P]
                                          [--quiet] [--json] [--version] [--help]
   Defaults: host 127.0.0.1, port 4747. Writes a pid/port marker into the
   harness state location while serving (atomic), removes it on shutdown.
   SSE connections are capped (busy refusals are loud 503s).
   ───────────────────────────────────────────────────────────────────────────── */

var http = require("http");
var fs = require("fs");
var path = require("path");
var childProcess = require("child_process");
var fsx = require("../core/services.js");
var configLib = require("../core/config.js");
var harnessLib = require("../core/harness.js");
var cliLib = require("../core/cli.js");
var lib = require("./dashboard-lib.js");

var SPECS = {
  host: "value", port: "value", "token-file": "value",
  quiet: "flag", json: "flag", version: "flag", help: "flag"
};

var HELP = [
  "qa/bin/dashboard-server.js — serve the harness dashboard.",
  "",
  "Usage:",
  "  node qa/bin/dashboard-server.js [--host H] [--port P] [--token-file PATH] [--quiet] [--json] [--version] [--help]",
  "",
  "--json prints the startup banner as one JSON object instead of text.",
  "--token-file PATH turns on token auth: POST /api/run then requires an",
  "  x-qa-token header equal to the trimmed file contents (the file is read",
  "  once at startup). GET endpoints stay open — they are read-only. Falls",
  "  back to the QA_DASHBOARD_TOKEN environment variable when no file is given.",
  "A non-loopback --host (0.0.0.0, a LAN IP, ::) requires token auth: the",
  "  server refuses to start (exit 2) without --token-file / $QA_DASHBOARD_TOKEN.",
  "",
  "Endpoints:",
  "  GET /                the dashboard (tools · tests · sequence · runs · log)",
  "  GET /dashboard.js    the dashboard client app",
  "  GET /sequence.js     the execution-order renderer",
  "  GET /api/health      liveness + counts",
  "  GET /api/plugins     auto-listed tools+tests (TTL cache; ?fresh=1 rescan)",
  "  GET /api/sequence    the harness's planned execution order",
  "  GET /api/runs        the run report list (newest first, capped 50)",
  "  GET /api/runs/<file> one report (traversal-guarded)",
  "  POST /api/run        start one managed verify run ({label?, only?}) — 409 while one runs",
  "                      only: plugin-name array (capped 20; requirements come along);",
  "                      content-type must be application/json (415 otherwise);",
  "                      a Host header outside the bound host:port is refused (403) —",
  "                      DNS-rebinding guard",
  "  GET /api/events      SSE: hello, log tail, run-start, run-finish",
  "",
  "Exit codes: 0 clean shutdown · 1 bind failure · 2 usage error"
].join("\n");

/* The HTML shell: tabs + panes; all behavior lives in the served assets. */
var PAGE = [
  "<!DOCTYPE html>",
  "<html lang=\"en\">",
  "<head>",
  "<meta charset=\"utf-8\">",
  "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">",
  "<title>qa harness — dashboard</title>",
  "<style>",
  "body{font-family:monospace;margin:0;background:#111;color:#ddd;font-size:13px}",
  "header{padding:10px 16px;border-bottom:1px solid #333;background:#161616}",
  "h1{font-size:14px;margin:0;font-weight:normal}",
  "nav{display:flex;gap:2px;padding:8px 16px 0;background:#161616;flex-wrap:wrap}",
  "nav button{font-family:inherit;font-size:12px;background:#1d1d1d;color:#999;",
  "  border:1px solid #333;border-bottom:none;padding:6px 14px;cursor:pointer}",
  "nav button.active{color:#9fd;background:#111;border-color:#444}",
  "main{padding:12px 16px}",
  "section{display:none}",
  "section.active{display:block}",
  "h2{font-size:12px;color:#9cd;margin:0 0 8px}",
  "table{border-collapse:collapse;width:100%;font-size:12px}",
  "th,td{text-align:left;padding:4px 10px 4px 0;border-bottom:1px dotted #262626;",
  "  vertical-align:top}",
  "th{color:#888;font-weight:normal}",
  "td.num,th.num{text-align:right}",
  ".on{color:#8c8}.off{color:#c66}.warn{color:#cc6}",
  "pre{font-size:11px;line-height:1.45;white-space:pre-wrap;word-break:break-all;",
  "  background:#161616;border:1px solid #2a2a2a;padding:8px;max-height:70vh;",
  "  overflow:auto;margin:0}",
  "#log{color:#8c8}",
  ".muted{color:#777}",
  "button.act{font-family:inherit;font-size:12px;background:#1d3a2d;color:#9fd;",
  "  border:1px solid #396;padding:5px 12px;cursor:pointer}",
  "button.act:disabled{opacity:.5;cursor:default}",
  "ul{list-style:none;margin:0;padding:0;font-size:12px}",
  "li{padding:3px 0;cursor:pointer;border-bottom:1px dotted #262626}",
  "li:hover{color:#fff}",
  "li.active{color:#9fd}",
  ".cols{display:flex;flex-wrap:wrap;gap:1px;background:#333}",
  ".cols>div{flex:1 1 320px;background:#111;padding:10px;min-height:160px}",
  "@media (max-width:720px){main{padding:8px}th,td{padding:3px 6px 3px 0}}",
  "</style>",
  "</head>",
  "<body>",
  "<header><h1>qa harness — dashboard <span class=\"muted\" id=\"health\"></span> ",
  "<button class=\"act\" id=\"runBtn\" style=\"float:right\">run verify</button></h1></header>",
  "<nav>",
  "<button data-tab=\"sequence\" class=\"active\">sequence</button>",
  "<button data-tab=\"tools\">tools</button>",
  "<button data-tab=\"tests\">tests</button>",
  "<button data-tab=\"runs\">runs</button>",
  "<button data-tab=\"log\">log</button>",
  "</nav>",
  "<main>",
  "<section id=\"tab-sequence\" class=\"active\"><h2>execution order — managed by harness.js</h2>",
  "<div id=\"sequence\"></div></section>",
  "<section id=\"tab-tools\"><h2>tools — auto-listed from the plugins folder</h2>",
  "<div id=\"tools\"></div></section>",
  "<section id=\"tab-tests\"><h2>tests — auto-listed from the plugins folder</h2>",
  "<div id=\"tests\"></div></section>",
  "<section id=\"tab-runs\"><div class=\"cols\">",
  "<div><h2>runs</h2><ul id=\"runs\"></ul></div>",
  "<div><h2>report</h2><pre id=\"report\">select a run</pre></div>",
  "</div></section>",
  "<section id=\"tab-log\"><h2>live log (SSE, newest run)</h2><pre id=\"log\">connecting…</pre></section>",
  "</main>",
  "<script src=\"/sequence.js\"></script>",
  "<script src=\"/dashboard.js\"></script>",
  "</body>",
  "</html>"
].join("\n");

function main() {
  var parsed = fsx.parseArgs(process.argv.slice(2), SPECS);
  if (parsed.errors.length) {
    parsed.errors.forEach(function (e) { process.stderr.write("qa dashboard: " + e + "\n"); });
    process.stderr.write("Run with --help.\n");
    process.exit(2);
  }
  if (parsed.flags.help) {
    process.stdout.write(HELP + "\n");
    process.exit(0);
  }
  if (parsed.flags.version) {
    process.stdout.write("universal-qa-harness " +
      cliLib.harnessVersion(path.resolve(__dirname, "..")) + "\n");
    process.exit(0);
  }

  var qaRoot = path.resolve(__dirname, "..");
  var master = fsx.readJsonTolerant(path.join(qaRoot, "qa.json"));
  if (!master.ok) {
    process.stderr.write("qa dashboard: qa.json unreadable: " + master.error + "\n");
    process.exit(1);
  }
  /* Same config contract as the harness and the daemon: unknown keys
     anywhere refuse (exit 2) — before any location resolution can trip. */
  /* Root anchoring layer 2 honored here too: qa.json harness.projectRoot
     wins over the climb, so the dashboard's $PROJECT always matches the
     harness's (relative paths resolve against qa/'s parent). */
  var rawHarness = (master.value || {}).harness || {};
  var cfgRoot = typeof rawHarness.projectRoot === "string" && rawHarness.projectRoot.trim()
    ? rawHarness.projectRoot.trim() : null;
  var macros = { $QA: qaRoot, $PROJECT: cfgRoot
    ? path.resolve(path.dirname(qaRoot), cfgRoot)
    : harnessLib.detectProjectRoot(qaRoot).dir };
  var vMaster = configLib.validateMaster(configLib.expandMacros(master.value || {}, macros));
  if (!vMaster.ok) {
    vMaster.errors.forEach(function (e) { process.stderr.write("qa dashboard: " + e + "\n"); });
    process.exit(2);
  }
  /* One location resolution, shared with the harness and the daemon. */
  var locations = configLib.resolveLocationsMap(
    (master.value || {}).locations || {},
    macros,
    qaRoot
  );
  var reportsDir = path.join(locations.state, "reports");
  var logsDir = locations.logs;
  fsx.ensureDir(reportsDir);

  /* Token auth (optional): --token-file PATH wins over $QA_DASHBOARD_TOKEN.
     The token guards the only mutating endpoint (POST /api/run); GETs stay
     open — they are read-only. 401 with a non-echoing error message. */
  var authToken = null;
  var tokenSrc = parsed.values["token-file"] || null;
  if (tokenSrc) {
    try {
      var t = fs.readFileSync(tokenSrc, "utf8").trim();
      if (!t) {
        process.stderr.write("qa dashboard: --token-file is empty: " + tokenSrc + "\n");
        process.exit(2);
      }
      authToken = t;
    } catch (eTok) {
      process.stderr.write("qa dashboard: --token-file unreadable: " + eTok.message + "\n");
      process.exit(2);
    }
  } else if (typeof process.env.QA_DASHBOARD_TOKEN === "string" && process.env.QA_DASHBOARD_TOKEN.trim()) {
    authToken = process.env.QA_DASHBOARD_TOKEN.trim();
  }

  var host = parsed.values.host || "127.0.0.1";
  var port = parseInt(parsed.values.port || "4747", 10);
  if (!isFinite(port) || port < 1 || port > 65535) {
    process.stderr.write("qa dashboard: invalid port " + JSON.stringify(parsed.values.port) + "\n");
    process.exit(2);
  }
  /* Non-loopback binds refuse without token auth (exit 2): GET endpoints
     are read-only but still project data — a LAN-wide bind must not start
     wide open. --token-file / $QA_DASHBOARD_TOKEN unlocks it. */
  var bindRefusal = lib.bindRefusal(host, authToken !== null);
  if (bindRefusal !== null) {
    process.stderr.write("qa dashboard: " + bindRefusal + "\n");
    process.exit(2);
  }
  var startedAtMs = Date.now();

  /* Inventory cache: one prepare() pass feeds /api/plugins AND
     /api/sequence; the TTL (30s) bounds staleness for polls and ?fresh=1
     forces a rescan (throttled to one per 5s — a looped fresh cannot peg
     the event loop with back-to-back synchronous scans). */
  var INVENTORY_TTL_MS = 30000;
  var FRESH_MIN_INTERVAL_MS = 5000;
  var inventory = null;
  var inventoryAt = 0;
  var lastFreshScanAt = 0;
  function currentInventory(force) {
    if (force && Date.now() - lastFreshScanAt > FRESH_MIN_INTERVAL_MS) {
      lastFreshScanAt = Date.now();
      inventory = null;
      inventoryAt = 0;
    }
    if (!inventory || Date.now() - inventoryAt > INVENTORY_TTL_MS) {
      inventory = lib.buildInventory(qaRoot);
      inventoryAt = Date.now();
    }
    return inventory;
  }

  /* Static client assets: served from this bin directory, cached by
     mtime (a deploy changes the mtime; an edit shows on next request). */
  var assetCache = {};
  function readAsset(name) {
    var file = path.join(__dirname, name);
    var st = fs.statSync(file);
    var c = assetCache[name];
    if (c && c.mtimeMs === st.mtimeMs) return c;
    c = { mtimeMs: st.mtimeMs, bytes: fs.readFileSync(file) };
    assetCache[name] = c;
    return c;
  }

  var sseClients = [];
  var MAX_SSE = 16;
  var POLL_MS = 500;
  var KEEPALIVE_MS = 15000;

  function broadcast(event, data) {
    var frame = lib.sseFrame(event, data);
    sseClients.slice().forEach(function (c) {
      c.res.write(frame);
    });
  }

  /* The one managed run this dashboard may spawn. The harness's own run
     lock remains the authority — a daemon holding it surfaces honestly
     as a failed run-finish, never as a silent nothing. */
  var activeRun = null;
  var RUN_OUTPUT_CAP = 65536;
  function startRun(label, only) {
    if (activeRun) {
      return { ok: false, skipped: true,
        error: "a dashboard-triggered run is already active (started " + activeRun.startedAt + ")" };
    }
    var args = [path.join(qaRoot, "bin", "verify.js"), "--quiet"];
    if (label) args.push("--label", String(label).slice(0, 60));
    if (Array.isArray(only) && only.length) {
      args.push("--only", only.slice(0, 20).map(function (n) { return String(n); }).join(","));
    }
    var child = childProcess.spawn(process.execPath, args, {
      stdio: ["ignore", "pipe", "pipe"],
      windowsHide: true
    });
    var output = "";
    function pump(d) {
      output += d.toString("utf8");
      if (output.length > RUN_OUTPUT_CAP) output = output.slice(-RUN_OUTPUT_CAP);
    }
    child.stdout.on("data", pump);
    child.stderr.on("data", pump);
    activeRun = {
      child: child,
      startedAt: new Date().toISOString(),
      label: label || null,
      only: only || null
    };
    broadcast("run-start", { startedAt: activeRun.startedAt, label: activeRun.label });
    child.on("error", function (e) {
      broadcast("run-finish", { startedAt: activeRun.startedAt, exitCode: 1, error: e.message });
      activeRun = null;
    });
    child.on("close", function (code) {
      broadcast("run-finish", {
        startedAt: activeRun ? activeRun.startedAt : null,
        exitCode: code === null ? 1 : code,
        outputTail: output.slice(-2000)
      });
      activeRun = null;
    });
    return { ok: true, startedAt: activeRun.startedAt };
  }

  var server = http.createServer(function (req, res) {
    /* DNS-rebinding guard first: a Host header outside the bound host:port
       (or its loopback aliases) never reaches routing. The vocabulary is
       fixed once the actual port is known (listen callback below). */
    if (!allowedHosts || !lib.hostAllowed(req.headers.host, allowedHosts)) {
      res.writeHead(403, { "content-type": "application/json" });
      res.end(JSON.stringify({ error: "host header refused (dns-rebinding guard)" }));
      return;
    }
    var u;
    try {
      u = new URL(req.url, "http://localhost");
    } catch (e) {
      res.writeHead(400, { "content-type": "application/json" });
      res.end(JSON.stringify({ error: "bad url" }));
      return;
    }
    var route = lib.routeFor(req.method, u.pathname);
    if (route.error) {
      var headers = { "content-type": "application/json" };
      if (route.allow) headers.allow = route.allow.join(", ");
      res.writeHead(route.code || 404, headers);
      res.end(JSON.stringify({ error: route.error, allow: route.allow || undefined }));
      return;
    }
    if (route.handler === "page") {
      res.writeHead(200, { "content-type": "text/html; charset=utf-8" });
      res.end(PAGE);
      return;
    }
    if (route.handler === "asset") {
      try {
        var asset = readAsset(route.asset);
        res.writeHead(200, {
          "content-type": "application/javascript; charset=utf-8",
          "cache-control": "no-store"
        });
        res.end(asset.bytes);
      } catch (e) {
        res.writeHead(500, { "content-type": "application/json" });
        res.end(JSON.stringify({ error: "asset unreadable: " + e.message }));
      }
      return;
    }
    if (route.handler === "health") {
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({
        ok: true,
        uptimeMs: Date.now() - startedAtMs,
        runs: lib.listReports(reportsDir, 1000).length,
        sseClients: sseClients.length,
        runActive: !!activeRun,
        inventoryOk: currentInventory(false).ok
      }));
      return;
    }
    if (route.handler === "plugins" || route.handler === "sequence") {
      var inv = currentInventory(u.searchParams.get("fresh") === "1");
      if (!inv.ok) {
        res.writeHead(503, { "content-type": "application/json" });
        res.end(JSON.stringify({ error: "harness refused to prepare", errors: inv.errors }));
        return;
      }
      res.writeHead(200, { "content-type": "application/json" });
      if (route.handler === "plugins") {
        res.end(JSON.stringify({ tools: inv.tools, tests: inv.tests, cachedAt: new Date(inventoryAt).toISOString() }));
      } else {
        res.end(JSON.stringify({ sequence: inv.sequence, skipped: inv.skipped }));
      }
      return;
    }
    if (route.handler === "runs") {
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify(lib.listReports(reportsDir, 50)));
      return;
    }
    if (route.handler === "report") {
      var r = lib.readReportSafely(reportsDir, route.name);
      if (r.error) {
        res.writeHead(404, { "content-type": "application/json" });
        res.end(JSON.stringify({ error: r.error }));
        return;
      }
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify(r.report));
      return;
    }
    if (route.handler === "run") {
      /* Token auth first (constant-shape comparison, no early exit on the
         first differing byte — timing leaks are out of scope for a local
         gate but cheap to avoid), then JSON-only: a non-JSON content type
         is 415 before any byte is read. */
      if (authToken !== null && !lib.tokenAuthorized(authToken, req.headers["x-qa-token"])) {
        res.writeHead(401, { "content-type": "application/json" });
        res.end(JSON.stringify({ ok: false, error: "token auth is on — send a matching x-qa-token header" }));
        return;
      }
      if (!lib.isJsonContentType(req.headers["content-type"])) {
        res.writeHead(415, { "content-type": "application/json" });
        res.end(JSON.stringify({ ok: false, error: "POST /api/run requires content-type: application/json" }));
        return;
      }
      lib.readJsonBody(req, function (err, body) {
        try {
          if (err) {
            res.writeHead(err.message.indexOf("exceeds") !== -1 ? 413 : 400, { "content-type": "application/json" });
            res.end(JSON.stringify({ ok: false, error: err.message }));
            return;
          }
          var v = lib.validateRunBody(body);
          if (!v.ok) {
            res.writeHead(400, { "content-type": "application/json" });
            res.end(JSON.stringify({ ok: false, error: v.error }));
            return;
          }
          var label = v.label || ("dashboard-" + fsx.nowStamp());
          var result = startRun(label, v.only);
          res.writeHead(result.ok ? 200 : (result.skipped ? 409 : 400), { "content-type": "application/json" });
          res.end(JSON.stringify(result));
        } catch (e) {
          /* no-silent-catch: a handler throw is a loud 500, never a torn
             response or a dead server (no uncaughtException handler here). */
          if (!res.headersSent) {
            res.writeHead(500, { "content-type": "application/json" });
          }
          res.end(JSON.stringify({ ok: false, error: "run handler failed: " + e.message }));
        }
      });
      return;
    }
    if (route.handler === "events") {
      if (sseClients.length >= MAX_SSE) {
        res.writeHead(503, { "content-type": "application/json" });
        res.end(JSON.stringify({ error: "sse client cap reached (" + MAX_SSE + ")" }));
        return;
      }
      res.writeHead(200, {
        "content-type": "text/event-stream",
        "cache-control": "no-cache",
        connection: "keep-alive"
      });
      res.write(lib.sseFrame("hello", { ok: true, at: new Date().toISOString() }));
      var tail = lib.newTailState(logsDir);
      var client = { res: res, tail: tail };
      sseClients.push(client);
      if (activeRun) {
        res.write(lib.sseFrame("run-start", { startedAt: activeRun.startedAt, label: activeRun.label }));
      }
      req.on("close", function () {
        var i = sseClients.indexOf(client);
        if (i !== -1) sseClients.splice(i, 1);
      });
      return;
    }
    res.writeHead(500, { "content-type": "application/json" });
    res.end(JSON.stringify({ error: "unrouted" }));
  });

  /* The shared tail pump + keep-alive. */
  setInterval(function () {
    sseClients.forEach(function (c) {
      var chunk = lib.advanceTail(c.tail, logsDir);
      if (chunk) c.res.write(lib.sseFrame("log", { text: chunk.chunk }));
    });
  }, POLL_MS);
  setInterval(function () {
    sseClients.forEach(function (c) {
      c.res.write(lib.sseComment("keep-alive " + new Date().toISOString()));
    });
  }, KEEPALIVE_MS);

  var stateFile = path.join(locations.state, "dashboard-server.json");
  server.on("error", function (e) {
    process.stderr.write("qa dashboard: " + e.message + "\n");
    process.exit(1);
  });
  var allowedHosts = null;
  server.listen(port, host, function () {
    var actual = server.address();
    allowedHosts = lib.allowedHostsFor(host, actual.port);
    fsx.writeJsonAtomic(stateFile, {
      pid: process.pid,
      port: actual.port,
      host: host,
      startedAt: new Date().toISOString()
    });
    if (parsed.flags.json) {
      process.stdout.write(JSON.stringify({
        serving: true, url: "http://" + host + ":" + actual.port, pid: process.pid
      }) + "\n");
    } else if (!parsed.flags.quiet) {
      process.stdout.write("qa dashboard: serving at http://" + host + ":" + actual.port +
        " (pid " + process.pid + ")\n");
      process.stdout.write("  GET / (dashboard) · /api/plugins · /api/sequence · /api/runs" +
        " · POST /api/run" + (authToken !== null ? " (x-qa-token required)" : "") +
        " · /api/events (SSE)\n");
    }
  });

  function shutdown() {
    try {
      fs.rmSync(stateFile, { force: true });
    } catch (e) {
      /* no-silent-catch: best-effort marker removal */
    }
    if (activeRun) activeRun.child.kill("SIGTERM");
    sseClients.forEach(function (c) { c.res.end(); });
    server.close(function () {
      process.exit(0);
    });
    setTimeout(function () { process.exit(0); }, 1500).unref();
  }
  process.on("SIGINT", shutdown);
  process.on("SIGTERM", shutdown);
}

main();
