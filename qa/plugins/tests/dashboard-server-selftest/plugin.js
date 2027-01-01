"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/dashboard-server-selftest/plugin.js — the dashboard core,
   pinned.

   The server itself is a bin (a sync-hook harness run never yields to an
   event loop, so it cannot serve from inside verify); this test pins
   every pure decision it serves with: report listing order, the traversal
   guard, SSE frame format, the method-strict routing table (405 + Allow),
   the newest-log pick, the incremental tail (including a mid-stream
   switch to a newer log), the auto-listed plugin inventory + sequence
   snapshot (built from the harness's own prepare()), the capped JSON body
   reader, the POST /api/run body validator (a malformed only is a loud
   400, never silently nulled), the Host-header allow-list (the
   DNS-rebinding guard), and the JSON content-type gate.
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var fsx = require("../../../core/services.js");
var serverLib = require("../../../bin/dashboard-lib.js");
var harnessLib = require("../../../core/harness.js");
var tassert = require("../_helpers/tassert.js");
var slotctx = require("../_helpers/slotctx.js");

module.exports = {
  name: "dashboard-server-selftest",
  kind: "test",
  version: "1.0.0",
  description: "Dashboard-server invariants: inventory, routing, 405s, SSE, tail, body cap, traversal guard",
  requires: ["sandbox"],
  provides: [],

  init: function () { return {}; },

  run: function (ctx) {
    var t = tassert.start();
    var lib = serverLib;
    var slot = slotctx.openSlot(ctx, "dashboard-server-selftest");
    var reportsDir = path.join(slot, "reports");
    var logsDir = path.join(slot, "logs");

    /* ── Reports: listing order, cap, traversal guard ────────────────────── */
    slotctx.writeFixtures(reportsDir, {
      "run-1.json": JSON.stringify({ harness: { runId: "r1" }, seq: 1 }),
      "run-2.json": JSON.stringify({ harness: { runId: "r2" }, seq: 2 }),
      "run-10.json": JSON.stringify({ harness: { runId: "r10" }, seq: 10 }),
      "stray.txt": "not a report",
      "run-x.json": "malformed name"
    });

    var list = lib.listReports(reportsDir, 50);
    t.eq(list.length, 3, "stray and malformed names are skipped");
    t.eq(list.map(function (x) { return x.seq; }), [10, 2, 1],
      "newest seq first (numeric, not lexicographic)");
    t.eq(lib.listReports(reportsDir, 2).length, 2, "the list is capped");

    t.ok(lib.readReportSafely(reportsDir, "run-2.json").report.seq === 2,
      "a valid report reads back");
    t.ok(lib.readReportSafely(reportsDir, "run-999.json").error, "a missing report errors");
    t.ok(lib.readReportSafely(reportsDir, "../reports/run-1.json").error,
      "traversal-shaped names are refused");
    t.ok(lib.readReportSafely(reportsDir, "stray.txt").error, "non-report names are refused");

    /* ── SSE frames ───────────────────────────────────────────────────────── */
    t.ok(lib.tokenAuthorized("s3cret", "s3cret"), "the right token authorizes");
    t.ok(!lib.tokenAuthorized("s3cret", "S3cret"), "a wrong token refuses");
    t.ok(!lib.tokenAuthorized("s3cret", undefined), "a missing token refuses");
    t.ok(!lib.tokenAuthorized("s3cret", null), "a null token refuses");
    t.ok(!lib.tokenAuthorized("s3cret", {}), "a non-string token refuses");

    /* ── Bind policy: non-loopback requires token auth ───────────────────── */
    t.eq(lib.bindRefusal("127.0.0.1", false), null, "loopback IPv4 binds without token");
    t.eq(lib.bindRefusal("127.9.9.9", false), null, "the whole 127.0.0.0/8 is loopback");
    t.eq(lib.bindRefusal("localhost", false), null, "localhost binds without token");
    t.eq(lib.bindRefusal("::1", false), null, "IPv6 ::1 binds without token");
    t.eq(lib.bindRefusal("LocalHost", false), null, "host names compare case-insensitively");
    t.ok(typeof lib.bindRefusal("0.0.0.0", false) === "string" &&
      /token/.test(lib.bindRefusal("0.0.0.0", false)),
      "0.0.0.0 without a token refuses with a --token-file hint");
    t.ok(typeof lib.bindRefusal("192.168.1.10", false) === "string",
      "a LAN IP without a token refuses");
    t.ok(typeof lib.bindRefusal("::", false) === "string",
      "the unspecified address :: is NOT loopback — it refuses without a token");
    t.eq(lib.bindRefusal("0.0.0.0", true), null, "a token unlocks non-loopback binds");
    t.eq(lib.isLoopbackBind("[::1]"), true, "bracketed IPv6 strips before comparison");
    t.eq(lib.sseFrame("log", { text: "hi" }), "event: log\ndata: {\"text\":\"hi\"}\n\n",
      "SSE frames are deterministic JSON one-liners");
    t.eq(lib.sseComment("keep-alive 1"), ": keep-alive 1\n\n", "comments never carry events");

    /* ── Routing: pages, assets, APIs, 405 + Allow, 404 ──────────────────── */
    t.eq(lib.routeFor("GET", "/").handler, "page", "GET / routes to the page");
    t.eq(lib.routeFor("GET", "/dashboard.js").asset, "dashboard.js",
      "the client app is served as an asset");
    t.eq(lib.routeFor("GET", "/sequence.js").asset, "sequence.js",
      "the sequence view is served as an asset");
    t.eq(lib.routeFor("GET", "/api/health").handler, "health", "GET /api/health routes");
    t.eq(lib.routeFor("GET", "/api/plugins").handler, "plugins",
      "GET /api/plugins routes (the auto-listed inventory)");
    t.eq(lib.routeFor("GET", "/api/sequence").handler, "sequence",
      "GET /api/sequence routes (the harness's own plan)");
    t.eq(lib.routeFor("GET", "/api/runs").handler, "runs", "GET /api/runs routes");
    t.eq(lib.routeFor("GET", "/api/runs/run-10.json").name, "run-10.json",
      "report routes carry the name");
    t.eq(lib.routeFor("GET", "/api/nope").code, 404, "unknown paths are 404");
    t.eq(lib.routeFor("POST", "/api/runs").code, 405, "wrong method on a known path is 405");
    t.eq(lib.routeFor("POST", "/api/runs").allow.join(","), "GET",
      "405s carry the Allow header vocabulary");
    t.eq(lib.routeFor("GET", "/api/run").code, 405, "GET on the POST-only run route is 405");
    t.eq(lib.routeFor("POST", "/api/run").handler, "run", "POST /api/run routes");

    /* ── Newest-log pick + incremental tail ───────────────────────────────── */
    fsx.ensureDir(logsDir);
    t.ok(lib.pickLatestLog(logsDir) === null, "no logs yet: null");
    slotctx.writeFixtures(logsDir, { "run-a.log": "first line\n" });
    var tail = lib.newTailState(logsDir);
    t.eq(tail.file, "run-a.log", "the newest log is picked");
    t.ok(lib.advanceTail(tail, logsDir).chunk === "first line\n", "the tail reads from offset 0");
    t.ok(lib.advanceTail(tail, logsDir) === null, "nothing new: null");
    slotctx.writeFixtures(logsDir, { "run-a.log": "first line\nsecond line\n" });
    t.ok(lib.advanceTail(tail, logsDir).chunk === "second line\n",
      "appended bytes are read incrementally");
    slotctx.writeFixtures(logsDir, { "run-b.log": "newer log line\n" });
    t.ok(lib.advanceTail(tail, logsDir).chunk === "newer log line\n",
      "a newer log switches the stream from offset 0");

    /* ── Auto-listed inventory + sequence (the harness's own prepare) ─────── */
    var qaRoot = path.resolve(__dirname, "..", "..", "..");
    var inv = lib.buildInventory(qaRoot);
    t.ok(inv.ok, "the inventory builds from the real harness deployment");
    if (inv.ok) {
      t.ok(inv.tools.length > 0 && inv.tests.length > 0,
        "tools and tests are both auto-listed");
      t.ok(inv.tools.every(function (r) { return r.kind === "tool"; }) &&
        inv.tests.every(function (r) { return r.kind === "test"; }),
        "kind rows are honest");
      t.ok(inv.sequence.length > 0, "the sequence snapshot is non-empty");
      t.eq(inv.sequence.map(function (p) { return p.order; }),
        inv.sequence.map(function (_p, i) { return i + 1; }),
        "sequence orders are 1..n");
      var known = {};
      inv.sequence.forEach(function (p) { known[p.name] = true; });
      /* Both directions, no escape hatch: an active row MUST be in the
         plan, and an inactive row MUST NOT — `!r.active` used to make the
         second half tautological for exactly the rows it claimed to pin. */
      t.ok(inv.tools.concat(inv.tests).every(function (r) {
        return !!known[r.name] === r.active;
      }), "an inactive row never appears in the plan");
      /* The plan is the harness's own: rebuild it independently and compare. */
      var harness = harnessLib.createHarness({ qaRoot: qaRoot });
      var prep = harness.prepare(null);
      t.eq(inv.sequence.map(function (p) { return p.name; }),
        prep.plan.map(function (p) { return p.name; }),
        "the served sequence equals the harness plan (never a copy that drifts)");
    }

    /* ── The capped JSON body reader (fake stream; synchronous emission) ──── */
    function readBodySync(chunks) {
      var out = { err: null, value: null };
      var fake = new (require("events").EventEmitter)();
      fake.resume = function () {};
      lib.readJsonBody(fake, function (err, value) {
        out.err = err ? String(err.message || err) : null;
        out.value = value || null;
      });
      chunks.forEach(function (c) { fake.emit("data", c); });
      fake.emit("end");
      return out;
    }
    var r0 = readBodySync([]);
    t.eq(r0.err, null, "an empty body parses as {}");
    t.eq(r0.value, {}, "an empty body is the empty object");
    var r1 = readBodySync([Buffer.from("{\"label\":"), Buffer.from("\"x\"}")]);
    t.eq(r1.value && r1.value.label, "x", "a chunked JSON body parses");
    var r2 = readBodySync([Buffer.alloc(lib.MAX_BODY_BYTES + 1, 97)]);
    t.ok(r2.err && r2.err.indexOf("exceeds") !== -1, "an over-cap body is refused loudly");
    var r3 = readBodySync([Buffer.from("not json")]);
    t.ok(r3.err && r3.err.indexOf("JSON") !== -1, "a non-JSON body is refused");

    /* ── POST /api/run body validation: a malformed only is a loud 400 ───── */
    var v0 = lib.validateRunBody({ label: "x", only: ["a", "b"] });
    t.ok(v0.ok && v0.label === "x" && v0.only.length === 2,
      "a well-formed run body validates (label + only)");
    var v1 = lib.validateRunBody({});
    t.ok(v1.ok && v1.label === null && v1.only === null,
      "an empty body is a valid no-op run body");
    var v2 = lib.validateRunBody({ only: "a,b" });
    t.ok(!v2.ok && /array/.test(v2.error),
      "a non-array only is refused with the shape named, never silently nulled");
    t.ok(!lib.validateRunBody({ only: ["a", 42] }).ok, "non-string only members are refused");
    t.ok(!lib.validateRunBody(null).ok && !lib.validateRunBody([1]).ok,
      "a non-object body is refused");

    /* ── Host-header allow-list (the DNS-rebinding guard vocabulary) ─────── */
    var hosts = lib.allowedHostsFor("10.0.0.5", 4747);
    t.ok(lib.hostAllowed("10.0.0.5:4747", hosts), "the exact configured host:port is accepted");
    t.ok(lib.hostAllowed("127.0.0.1:4747", hosts) && lib.hostAllowed("localhost:4747", hosts),
      "the loopback aliases are accepted");
    t.ok(!lib.hostAllowed("evil.example:4747", hosts),
      "a foreign Host header (a rebinding attempt) is refused");
    t.ok(!lib.hostAllowed(undefined, hosts) && !lib.hostAllowed("127.0.0.1", hosts),
      "a missing or portless Host header is refused");

    /* ── POST /api/run content-type gate ─────────────────────────────────── */
    t.ok(lib.isJsonContentType("application/json"), "application/json passes");
    t.ok(lib.isJsonContentType("application/json; charset=utf-8"), "media-type parameters are tolerated");
    t.ok(!lib.isJsonContentType("text/plain") && !lib.isJsonContentType(undefined),
      "anything else (or nothing) is a 415");

    return t.result();
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
