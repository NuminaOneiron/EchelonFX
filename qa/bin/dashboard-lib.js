"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/bin/dashboard-lib.js — pure core of the dashboard server.

   The server's decision core: runs, reports, live tail, method-strict
   routing with Allow headers, TTL-cached inventory with a throttled
   ?fresh=1 rescan, the run-body validator, the Host-header (DNS-rebinding)
   allow-list, and the JSON content-type gate. This module owns every
   decision the server makes; the bin file owns only the process plumbing
   (http server, SSE connections, the run child, flags).

   Auto-listing: the plugin inventory and the execution sequence are read
   from the harness itself (core/harness.js prepare()) — the dashboard
   never maintains its own list of tools and tests, so a dropped-in plugin
   appears the moment the harness discovers it. The sequence is the
   harness's own deterministic plan (kindOrder, priority, requires), not a
   copy. One prepare() pass feeds BOTH endpoints (one scan, one cache).
   ───────────────────────────────────────────────────────────────────────────── */

var fs = require("fs");
var path = require("path");
var crypto = require("crypto");
var fsx = require("../core/services.js");
var harnessLib = require("../core/harness.js");
var seqLib = require("../core/sequence.js");

var REPORT_NAME_RE = /^run-\d+\.json$/;
var LOG_NAME_RE = /^run-.*\.log$/;

var MAX_BODY_BYTES = 65536;

// ── Reports ─────────────────────────────────────────────────────────────────

/* Reports list, newest seq first, capped. Stray files are skipped. */
function listReports(reportsDir, cap) {
  if (!fsx.isDir(reportsDir)) return [];
  var out = [];
  fs.readdirSync(reportsDir).forEach(function (n) {
    if (!REPORT_NAME_RE.test(n)) return;
    var full = path.join(reportsDir, n);
    var st = null;
    try {
      st = fs.statSync(full);
    } catch (e) {
      return; /* no-silent-catch: vanished between readdir and stat */
    }
    out.push({
      file: n,
      seq: parseInt(n.slice(4, n.length - 5), 10),
      bytes: st.size,
      mtimeMs: st.mtimeMs
    });
  });
  out.sort(function (a, b) {
    if (a.seq !== b.seq) return b.seq - a.seq;
    return a.file < b.file ? -1 : (a.file > b.file ? 1 : 0);
  });
  return out.slice(0, cap || 50);
}

/* Traversal-guarded report read: a bare report name, and the resolved path
   must stay inside the reports directory (defense in depth — the pattern
   already excludes separators). */
function readReportSafely(reportsDir, name) {
  if (!REPORT_NAME_RE.test(String(name || ""))) {
    return { error: "not a report name" };
  }
  var full = path.resolve(reportsDir, name);
  if (path.dirname(full) !== path.resolve(reportsDir)) {
    return { error: "traversal refused" };
  }
  var res = fsx.readJsonTolerant(full);
  if (!res.ok) return { error: "unreadable: " + res.error };
  return { report: res.value };
}

// ── Plugin inventory + sequence (one prepare() pass, both payloads) ─────────

/* The auto-listed inventory + the harness's own plan. Pure read — the
   server applies its TTL/fresh caching around this. */
function buildInventory(qaRoot) {
  var harness = harnessLib.createHarness({ qaRoot: qaRoot });
  var prep = harness.prepare(null);
  if (!prep.ok) {
    return { ok: false, errors: prep.errors };
  }
  var skippedBy = {};
  prep.skipped.forEach(function (s) { skippedBy[s.name] = s.reason; });
  function row(p) {
    return {
      name: p.name,
      kind: p.kind,
      version: p.mod.version,
      priority: p.priority,
      enabled: p.enabled,
      active: skippedBy[p.name] === undefined,
      skipReason: skippedBy[p.name] || null,
      requires: p.requires,
      provides: p.mod.provides || [],
      description: p.mod.description,
      dir: path.relative(qaRoot, p.dir).split(path.sep).join("/")
    };
  }
  var rows = prep.configured.map(row).sort(function (a, b) {
    /* The configured kindOrder rides through prepare(): a custom kind
       order reorders the plan AND the inventory, never just one. */
    return seqLib.comparePlugins(a, b, prep.kindOrder);
  });
  return {
    ok: true,
    tools: rows.filter(function (r) { return r.kind === "tool"; }),
    tests: rows.filter(function (r) { return r.kind === "test"; }),
    sequence: prep.plan.map(function (p, i) {
      return {
        order: i + 1,
        name: p.name,
        kind: p.kind,
        priority: p.priority,
        requires: p.requires
      };
    }),
    skipped: prep.skipped
  };
}

// ── SSE frames ──────────────────────────────────────────────────────────────

/* One SSE frame. Data is a JSON one-liner (newlines would break the
   frame format). */
function sseFrame(event, data) {
  return "event: " + event + "\ndata: " + JSON.stringify(data) + "\n\n";
}

/* SSE comment frame (keep-alive; never surfaces as an event). */
function sseComment(text) {
  return ": " + String(text).replace(/\n/g, " ") + "\n\n";
}

// ── Routing (method-strict, with the 405 method table) ─────────────────────

/* Every route with its allowed methods. A known path hit with the wrong
   method is a 405 carrying Allow. */
var METHOD_TABLE = {
  "/": ["GET"],
  "/index.html": ["GET"],
  "/dashboard.js": ["GET"],
  "/sequence.js": ["GET"],
  "/api/health": ["GET"],
  "/api/plugins": ["GET"],
  "/api/sequence": ["GET"],
  "/api/runs": ["GET"],
  "/api/events": ["GET"],
  "/api/run": ["POST"]
};

function routeFor(method, pathname) {
  var reportMatch = /^\/api\/runs\/(run-\d+\.json)$/.exec(pathname);
  if (reportMatch) {
    if (method !== "GET") return { error: "method not allowed", code: 405, allow: ["GET"] };
    return { handler: "report", name: reportMatch[1] };
  }
  var allow = METHOD_TABLE[pathname];
  if (allow) {
    if (allow.indexOf(method) === -1) {
      return { error: "method not allowed", code: 405, allow: allow };
    }
    if (pathname === "/" || pathname === "/index.html") return { handler: "page" };
    if (pathname === "/dashboard.js") return { handler: "asset", asset: "dashboard.js" };
    if (pathname === "/sequence.js") return { handler: "asset", asset: "sequence.js" };
    if (pathname === "/api/health") return { handler: "health" };
    if (pathname === "/api/plugins") return { handler: "plugins" };
    if (pathname === "/api/sequence") return { handler: "sequence" };
    if (pathname === "/api/runs") return { handler: "runs" };
    if (pathname === "/api/events") return { handler: "events" };
    if (pathname === "/api/run") return { handler: "run" };
  }
  return { error: "not found", code: 404 };
}

// ── Request guards (POST /api/run + the DNS-rebinding shield) ────────────────

/* POST /api/run body validation: {label?, only?}. only, when present, must
   be an array of strings — a malformed shape is a loud 400, never a
   silently nulled field. Returns {ok, label, only} or {ok:false, error}. */
function validateRunBody(body) {
  if (!body || typeof body !== "object" || Array.isArray(body)) {
    return { ok: false, error: "body must be a JSON object" };
  }
  if (body.only !== undefined) {
    if (!Array.isArray(body.only)) {
      return { ok: false, error: "body.only must be an array of plugin names" };
    }
    for (var i = 0; i < body.only.length; i++) {
      if (typeof body.only[i] !== "string") {
        return { ok: false, error: "body.only must be an array of plugin names" };
      }
    }
  }
  return {
    ok: true,
    label: typeof body.label === "string" ? body.label : null,
    only: body.only === undefined ? null : body.only
  };
}

/* The Host-header vocabulary the server accepts: the exact host:port it
   bound plus the loopback aliases. Anything else is a DNS-rebinding
   attempt (a browser-resolved foreign hostname carrying a hostile Host
   header) and is refused before routing. */
function allowedHostsFor(host, port) {
  var out = {};
  [String(host) + ":" + port, "127.0.0.1:" + port, "localhost:" + port].forEach(function (h) {
    out[h] = true;
  });
  return out;
}

function hostAllowed(hostHeader, allowed) {
  return typeof hostHeader === "string" && allowed[hostHeader] === true;
}

/* The loopback bind family: localhost names, IPv4 127.0.0.0/8, IPv6 ::1.
   The unspecified address :: is deliberately NOT loopback — it binds
   every interface, which is exactly the exposure the token requirement
   exists for. */
function isLoopbackBind(host) {
  var h = String(host || "").toLowerCase().replace(/^\[|\]$/g, "");
  return h === "localhost" || h === "::1" || h.indexOf("127.") === 0;
}

/* Non-loopback binds carry real exposure: every GET endpoint becomes
   reachable from whatever network the host is bound to. Token auth is
   the guard, so it stops being optional the moment the bind leaves the
   loopback family — the server refuses (exit 2) rather than start wide
   open. Returns null when the bind may proceed, else the refusal line. */
function bindRefusal(host, hasToken) {
  if (isLoopbackBind(host) || hasToken) return null;
  return "refusing to bind non-loopback host \"" + String(host) + "\" without token auth — " +
    "pass --token-file PATH or set QA_DASHBOARD_TOKEN";
}

/* POST /api/run is JSON-only: the media type (parameters like charset are
   tolerated) must be application/json, else 415. */
function isJsonContentType(contentType) {
  return String(contentType || "").split(";")[0].trim() === "application/json";
}

/* Token comparison for the optional POST /api/run guard: both sides are
   hashed to fixed-length digests and XOR-folded, so the comparison takes
   the same path shape wherever the first difference is. Not cryptography —
   the threat model is a curious local process, not a timing oracle. */
function tokenAuthorized(expected, provided) {
  if (typeof provided !== "string" || typeof expected !== "string") return false;
  var a = crypto.createHash("sha256").update(expected, "utf8").digest();
  var b = crypto.createHash("sha256").update(provided, "utf8").digest();
  var diff = 0;
  for (var i = 0; i < a.length; i++) diff |= a[i] ^ b[i];
  return diff === 0;
}

// ── Request body reader (capped, JSON-only consumers) ───────────────────────

/* Accumulate a request body with a hard cap: an over-limit request is
   refused with 413 — never buffered — and a torn connection resolves as
   an error, never a silent empty body. */
function readJsonBody(req, cb) {
  var chunks = [];
  var total = 0;
  var done = false;
  req.on("data", function (d) {
    if (done) return;
    total += d.length;
    if (total > MAX_BODY_BYTES) {
      done = true;
      cb(new Error("body exceeds " + MAX_BODY_BYTES + " bytes"));
      req.resume();
      return;
    }
    chunks.push(d);
  });
  req.on("end", function () {
    if (done) return;
    done = true;
    var text = Buffer.concat(chunks).toString("utf8");
    if (!text) return cb(null, {});
    try {
      cb(null, JSON.parse(text));
    } catch (e) {
      cb(new Error("body is not valid JSON: " + e.message));
    }
  });
  req.on("error", function (e) {
    if (done) return;
    done = true;
    cb(e);
  });
}

// ── Live log tail (the newest run log, tail -f semantics) ───────────────────

/* The newest run log: mtime with a name tiebreak. */
function pickLatestLog(logsDir) {
  if (!fsx.isDir(logsDir)) return null;
  var best = null;
  fs.readdirSync(logsDir).forEach(function (n) {
    if (!LOG_NAME_RE.test(n)) return;
    var full = path.join(logsDir, n);
    var st = null;
    try {
      st = fs.statSync(full);
    } catch (e) {
      return; /* no-silent-catch: vanished between readdir and stat */
    }
    if (!best) {
      best = { file: n, full: full, mtimeMs: st.mtimeMs, size: st.size };
      return;
    }
    if (st.mtimeMs > best.mtimeMs ||
        (st.mtimeMs === best.mtimeMs && n > best.file)) {
      best = { file: n, full: full, mtimeMs: st.mtimeMs, size: st.size };
    }
  });
  return best;
}

/* Tail state for one SSE connection: a new connection starts at the LAST
   64 KB of the newest log (a multi-MB run log is not replayed as one
   giant frame); subsequent reads are capped per poll. */
var TAIL_START_BYTES = 65536;
var TAIL_CHUNK_BYTES = 65536;

function newTailState(logsDir) {
  var latest = pickLatestLog(logsDir);
  if (!latest) return { file: null };
  return {
    file: latest.file,
    full: latest.full,
    offset: Math.max(0, latest.size - TAIL_START_BYTES)
  };
}

/* Advance a tail: {chunk} with the new bytes, or null. Switches to a NEWER
   log when one appears (the previous stream ends; the client keeps its
   already-rendered lines). */
function advanceTail(tail, logsDir) {
  var latest = pickLatestLog(logsDir);
  if (!latest) return null;
  if (!tail || tail.file !== latest.file) {
    if (!tail) return null;
    tail.file = latest.file;
    tail.full = latest.full;
    tail.offset = Math.max(0, latest.size - TAIL_START_BYTES);
  }
  var st = null;
  try {
    st = fs.statSync(tail.full);
  } catch (e) {
    return null; /* no-silent-catch: the file vanished; next poll re-picks */
  }
  if (st.size <= tail.offset) return null;
  var fd = null;
  try {
    fd = fs.openSync(tail.full, "r");
    var len = Math.min(st.size - tail.offset, TAIL_CHUNK_BYTES);
    var buf = Buffer.alloc(len);
    fs.readSync(fd, buf, 0, len, tail.offset);
    tail.offset += len;
    return { chunk: buf.toString("utf8") };
  } catch (e2) {
    return null; /* no-silent-catch: torn read; next poll retries */
  } finally {
    if (fd !== null) {
      try {
        fs.closeSync(fd);
      } catch (e3) {
        /* no-silent-catch: fd close is best-effort */
      }
    }
  }
}

module.exports = {
  listReports: listReports,
  readReportSafely: readReportSafely,
  buildInventory: buildInventory,
  sseFrame: sseFrame,
  sseComment: sseComment,
  routeFor: routeFor,
  readJsonBody: readJsonBody,
  validateRunBody: validateRunBody,
  allowedHostsFor: allowedHostsFor,
  hostAllowed: hostAllowed,
  isLoopbackBind: isLoopbackBind,
  bindRefusal: bindRefusal,
  isJsonContentType: isJsonContentType,
  tokenAuthorized: tokenAuthorized,
  pickLatestLog: pickLatestLog,
  newTailState: newTailState,
  advanceTail: advanceTail,
  MAX_BODY_BYTES: MAX_BODY_BYTES
};
