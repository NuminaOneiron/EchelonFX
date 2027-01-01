"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/core/services.js — the shared runtime belt every plugin receives.

   Contains: deterministic filesystem helpers (sorted walks, atomic writes),
   content hashing, a minimal glob matcher, the run logger, the persistent
   state store, the run lock (mkdir() publication of a fully-written
   payload inside the lock directory — a torn lock can never exist), error
   normalization, and strict CLI parsing for the bin entries.

   Cross-platform discipline: path.join everywhere, no shellouts, LF text,
   no ANSI color dependency — identical behavior on Linux and Windows.
   ───────────────────────────────────────────────────────────────────────────── */

var fs = require("fs");
var path = require("path");
var crypto = require("crypto");
var configLib = require("./config.js");

var TMP_COUNTER = 0;

// ── Filesystem primitives ────────────────────────────────────────────────────

function ensureDir(p) {
  fs.mkdirSync(p, { recursive: true });
  return p;
}

function pathExists(p) {
  try { fs.statSync(p); return true; } catch (e) { return false; }
}

function isFile(p) {
  try { return fs.statSync(p).isFile(); } catch (e) { return false; }
}

function isDir(p) {
  try { return fs.statSync(p).isDirectory(); } catch (e) { return false; }
}

/* Recursive remove with bounded retries. The retry exists for the
   observed overlayfs class: rmSync({recursive}) can surface ENOTEMPTY
   while the kernel is still settling unlinks from the same process —
   a second attempt microseconds later succeeds. Observed live as a
   probe-release failure under load; three attempts with short backoff
   covers it without masking a genuinely stuck directory (the caller's
   "survived release" assertion still fires). */
function rmrf(p) {
  if (pathExists(p)) {
    var lastError = null;
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        fs.rmSync(p, { recursive: true, force: true });
      } catch (e) {
        lastError = e;
      }
      if (!pathExists(p)) break;
      /* Brief backoff between attempts — a busy-wait under 10 ms keeps
         this synchronous (the harness's contract) while yielding to the
         kernel's unlink settling. */
      var until = Date.now() + 10;
      while (Date.now() < until) { /* deliberate short spin */ }
    }
    void lastError;
  }
  return !pathExists(p);
}

function tmpPathFor(p) {
  TMP_COUNTER++;
  return p + ".tmp-" + process.pid + "-" + TMP_COUNTER;
}

/* renameSync over an existing target retries with a short backoff. On
   Windows the destination cannot be open elsewhere (no delete-share):
   an indexer, an AV sweep of the just-created tmp, or a dashboard tail
   holding the previous report open surfaces EPERM/EBUSY transiently.
   Same bounded-retry posture as rmrf — 3 attempts, sub-10ms spins, so
   a genuinely held file still fails fast to the caller. */
function renameAtomic(tmp, file) {
  var lastError = null;
  for (var attempt = 0; attempt < 3; attempt++) {
    try {
      fs.renameSync(tmp, file);
      return;
    } catch (e) {
      lastError = e;
    }
    var until = Date.now() + 10;
    while (Date.now() < until) { /* deliberate short spin */ }
  }
  throw lastError;
}

/* Atomic text write: tmp file in the same directory, then rename. Readers
   see either the old content or the new content, never a torn write. */
function writeTextAtomic(file, text) {
  ensureDir(path.dirname(file));
  var tmp = tmpPathFor(file);
  fs.writeFileSync(tmp, text);
  renameAtomic(tmp, file);
  return file;
}

/* Atomic Buffer write — the same tmp+rename guarantee for binary payloads. */
function writeBufferAtomic(file, buf) {
  ensureDir(path.dirname(file));
  var tmp = tmpPathFor(file);
  fs.writeFileSync(tmp, buf);
  renameAtomic(tmp, file);
  return file;
}

/* Atomic JSON write with deterministic key order (stable artifacts). */
function writeJsonAtomic(file, value) {
  return writeTextAtomic(file, JSON.stringify(configLib.sortKeys(value), null, 2) + "\n");
}

/* Per-process file cache for the managed run's hot scanners: plugins run
   in-process sequentially and the gates re-read the same tree — one cached
   read serves every later gate within this process. The cache is
   process-scoped on purpose: every verify/daemon run is a fresh child, so
   entries cannot outlive their run. Keys are (path, size, mtime): a file
   written mid-run (fix mode) changes stat and misses — a cache can never
   serve pre-write bytes for a changed file. Byte-capped: a tree larger
   than the cap simply stops being cached (scans continue, uncached). */
var _fileCache = new Map();
var _fileCacheBytes = 0;
var FILE_CACHE_MAX_BYTES = 64 * 1024 * 1024;

function readFileCached(file) {
  var st = fs.statSync(file);
  var key = file + "\u0000" + st.size + "\u0000" + st.mtimeMs;
  var hit = _fileCache.get(key);
  if (hit !== undefined) return hit;
  var content = fs.readFileSync(file, "utf8");
  if (_fileCacheBytes + Buffer.byteLength(content) <= FILE_CACHE_MAX_BYTES) {
    _fileCache.set(key, content);
    _fileCacheBytes += Buffer.byteLength(content);
  }
  return content;
}

function readJsonTolerant(file) {
  try {
    return { ok: true, value: JSON.parse(fs.readFileSync(file, "utf8")) };
  } catch (e) {
    return { ok: false, error: e.message };
  }
}

function sha256String(s) {
  return crypto.createHash("sha256").update(s, "utf8").digest("hex");
}

function sha1String(s) {
  return crypto.createHash("sha1").update(s, "utf8").digest("hex");
}

function sha256File(file) {
  var h = crypto.createHash("sha256");
  h.update(fs.readFileSync(file));
  return h.digest("hex");
}

function copyFileAtomic(src, dest) {
  ensureDir(path.dirname(dest));
  var tmp = tmpPathFor(dest);
  fs.copyFileSync(src, tmp);
  renameAtomic(tmp, dest);
  return fs.statSync(dest).size;
}

/* Recursive copy, deterministic (readdir sorted). Returns {files, bytes}. */
function copyTree(src, dest) {
  var files = 0;
  var bytes = 0;
  ensureDir(dest);
  var entries = fs.readdirSync(src).sort();
  for (var i = 0; i < entries.length; i++) {
    var s = path.join(src, entries[i]);
    var d = path.join(dest, entries[i]);
    if (isDir(s)) {
      var r = copyTree(s, d);
      files += r.files;
      bytes += r.bytes;
    } else {
      bytes += copyFileAtomic(s, d);
      files++;
    }
  }
  return { files: files, bytes: bytes };
}

/* Sorted recursive walk returning "/"-separated paths relative to root.
   Sorted because every derived artifact must be byte-deterministic.

   Pattern-aware descent (opts: {include, exclude}): a directory is entered
   only if some include pattern can still reach it, and never if an exclude
   pattern's trailing double-star covers it. The file-level matcher stays
   the correctness guarantee — this is purely the difference between
   seconds and minutes on large trees.

   Symlink discipline: entries are classified with lstat, never stat. A
   directory symlink is skipped entirely (not recursed, not listed) — a
   symlinked directory loop would otherwise replicate its content on every
   visit and explode the walk. File symlinks keep the follow behavior
   (listed like any file). */
/* Windows-authored globs arrive with backslash separators ("qa\\spec\\**").
   The subject side of every match is "/"-separated (walkFiles builds rels
   with "/", makeMatcher re-normalizes), so the pattern must land on the
   same currency or the glob silently matches nothing. Normalizing here
   covers patternSegments (descent pruning) and globToRegExp (compilation)
   — both funnel through this one entry point. */
function patternSegments(p) {
  return String(p).replace(/\\/g, "/").replace(/^\.\//, "").split("/");
}

/* Can pattern segments match some path at or below the given directory
   segments? (Double-star spans, a wildcard consumes one segment.) */
function canCover(segs, dSegs) {
  if (dSegs.length === 0) return true;
  if (segs.length === 0) return false;
  var s = segs[0];
  var d = dSegs[0];
  if (s === "**") {
    return canCover(segs.slice(1), dSegs) || canCover(segs, dSegs.slice(1));
  }
  var isLiteral = s.indexOf("*") === -1 && s.indexOf("?") === -1;
  if (isLiteral && s !== d) return false;
  return canCover(segs.slice(1), dSegs.slice(1));
}

function walkFiles(root, opts) {
  var include = (opts && opts.include) || [];
  var exclude = (opts && opts.exclude) || [];
  var incSegs = include.map(patternSegments);
  var pruneRes = [];
  exclude.forEach(function (e) {
    if (/\*\*$/.test(e) && e.indexOf("/") !== -1) {
      var prefix = e.replace(/\/\*\*$/, "");
      pruneRes.push(globToRegExp(prefix));
      if (prefix.indexOf("**/") === 0) pruneRes.push(globToRegExp(prefix.slice(3)));
    }
  });
  var out = [];
  function rec(dir, prefix) {
    if (!isDir(dir)) return;
    var entries = fs.readdirSync(dir).sort();
    for (var i = 0; i < entries.length; i++) {
      var full = path.join(dir, entries[i]);
      var rel = prefix ? prefix + "/" + entries[i] : entries[i];
      var st = null;
      try {
        st = fs.lstatSync(full);
      } catch (eL) {
        continue; /* no-silent-catch: vanished between readdir and lstat */
      }
      if (st.isDirectory()) {
        var pruned = false;
        for (var j = 0; j < pruneRes.length; j++) {
          if (pruneRes[j].test(rel)) { pruned = true; break; }
        }
        if (pruned) continue;
        var warranted = incSegs.length === 0;
        for (var k = 0; k < incSegs.length && !warranted; k++) {
          if (canCover(incSegs[k], rel.split("/"))) warranted = true;
        }
        if (!warranted) continue;
        rec(full, rel);
      } else if (st.isSymbolicLink()) {
        /* A directory symlink is SKIPPED entirely (never recursed, never
           listed): following it makes a symlinked loop replicate its
           content on every visit and explode the walk. File symlinks keep
           the follow behavior (listed like any file). */
        if (isDir(full)) continue;
        out.push(rel);
      } else {
        out.push(rel);
      }
    }
  }
  rec(root, "");
  return out;
}

// ── Manifest-path containment (restore/rollback boundaries) ─────────────────

/* The packager's isSafeEntryName discipline, shared so every consumer of a
   stored manifest (backup restore, patch rollback) enforces the SAME rule:
   a relative path with no ".." segments, no absolute or drive forms, no
   backslashes, no empty segments, no home-relative "~". */
function isSafeRelPath(name) {
  if (!name || typeof name !== "string" || name.length === 0) return false;
  if (name.indexOf("\\") !== -1) return false;
  if (name.charAt(0) === "/" || name.charAt(0) === "~") return false;
  if (/^[a-zA-Z]:/.test(name)) return false;
  var parts = name.split("/");
  for (var i = 0; i < parts.length; i++) {
    if (parts[i] === ".." || parts[i] === "") return false;
  }
  return true;
}

/* Containment check for one manifest entry against its destination root:
   the path must be a safe relative form AND resolve strictly inside the
   root. Returns null when safe, else the reason (the caller throws with
   the entry named). */
function relPathViolation(root, rel) {
  if (!isSafeRelPath(rel)) return "not a safe relative path";
  var resolved = path.resolve(root, rel);
  var base = path.resolve(root);
  /* Windows filesystems are case-insensitive ("C:\Proj" and "c:\proj" are
     one directory, reached through two spellings) — containment must fold
     case there or a legitimate entry refuses. POSIX keeps the exact
     comparison: case is significant there. */
  var fold = process.platform === "win32"
    ? function (x) { return x.toLowerCase(); }
    : function (x) { return x; };
  var r = fold(resolved);
  var b = fold(base);
  if (r !== b && r.indexOf(fold(base + path.sep)) !== 0) {
    return "resolves outside the destination root";
  }
  return null;
}

// ── Glob matching ────────────────────────────────────────────────────────────

/* Minimal glob -> RegExp translation: a double-star segment crosses
   directory separators (so "qa" plus a double-star covers everything
   under qa/, and the same pattern plus a "*.js" tail also matches a
   file sitting directly inside qa/); single-star and "?" do not cross
   separators. Plain segments match exactly. */
function globToRegExp(pattern) {
  var s = String(pattern).replace(/\\/g, "/");
  var out = "^";
  var i = 0;
  while (i < s.length) {
    var c = s[i];
    if (c === "*") {
      if (s[i + 1] === "*") {
        i += 2;
        if (s[i] === "/") { i++; out += "(?:.*/)*"; }
        else out += ".*";
      } else {
        i++;
        out += "[^/]*";
      }
    } else if (c === "?") {
      i++;
      out += "[^/]";
    } else {
      out += c.replace(/[.+^${}()|[\]\\]/g, "\\$&");
      i++;
    }
  }
  return new RegExp(out + "$");
}

/* Match a relative path against include patterns (any) minus exclude
   patterns (any). Empty include list matches everything. */
function makeMatcher(include, exclude) {
  var inc = (include || []).map(globToRegExp);
  var exc = (exclude || []).map(globToRegExp);
  return function (rel) {
    var r = String(rel).replace(/\\/g, "/").replace(/^\.\//, "");
    var hit = inc.length === 0;
    for (var i = 0; i < inc.length && !hit; i++) {
      if (inc[i].test(r)) hit = true;
    }
    for (var j = 0; j < exc.length && hit; j++) {
      if (exc[j].test(r)) hit = false;
    }
    return hit;
  };
}

// ── Run logger ───────────────────────────────────────────────────────────────

/* File logger with namespaced children. Append failures degrade to stderr —
   logging must never kill a run. */
function createRunLogger(logFile) {
  function write(level, src, msg) {
    var line = new Date().toISOString() + " [" + level + "] [" + src + "] " + msg + "\n";
    try {
      fs.appendFileSync(logFile, line);
    } catch (e) {
      /* no-silent-catch: best-effort stderr fallback, run continues */
      process.stderr.write("logger-fallback: " + e.message + "\n");
    }
  }
  return {
    info: function (src, msg) { write("INFO", src, msg); },
    warn: function (src, msg) { write("WARN", src, msg); },
    error: function (src, msg) { write("ERROR", src, msg); },
    child: function (name) {
      return {
        info: function (m) { write("INFO", name, m); },
        warn: function (m) { write("WARN", name, m); },
        error: function (m) { write("ERROR", name, m); }
      };
    },
    file: logFile
  };
}

// ── Persistent state store ───────────────────────────────────────────────────

/* One small JSON document the harness owns: run counter and rotation
   traces. Plugins may store their own namespaced keys in data.plugins. */
function createStateStore(stateDir) {
  var file = path.join(stateDir, "harness-state.json");
  var data = {
    version: 1,
    counters: { runSeq: 0, reportRotated: 0, logRotated: 0 },
    plugins: {}
  };
  var loaded = readJsonTolerant(file);
  if (loaded.ok && configLib.isPlainObject(loaded.value)) {
    /* Corrupt blocks refuse loudly (the callers turn this into exit 2) —
       a silent reset would collide run ids. */
    var lc = loaded.value.counters;
    var lp = loaded.value.plugins;
    var badCounters = lc !== undefined && (!configLib.isPlainObject(lc) ||
      ["runSeq", "reportRotated", "logRotated"].some(function (k) {
        return typeof lc[k] !== "number" || !isFinite(lc[k]);
      }));
    if (badCounters || (lp !== undefined && !configLib.isPlainObject(lp))) {
      throw new Error("harness-state.json corrupt: counters must be " +
        "{runSeq, reportRotated, logRotated: number} and plugins an object (" + file + ")");
    }
    data = configLib.deepMerge(data, loaded.value);
  }
  return {
    data: data,
    file: file,
    save: function () { writeJsonAtomic(file, data); }
  };
}

// ── Run lock ─────────────────────────────────────────────────────────────────

function pidAlive(pid) {
  if (!pid || pid <= 0) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch (e) {
    return e.code === "EPERM";
  }
}

/* The ONE holder verdict, shared by acquireLock (the run lock) and the
   daemon singleton: a LIVE other holder refuses (opts.force overrides —
   an operator who knows better may steal; the stolen flag reports it), a
   DEAD holder is stolen, an unreadable holder younger than 10 s is
   treated as still initializing (live), and anything older is wedged
   garbage. aliveProbe is injectable for tests; dirAgeMs is null whenever
   a readable holder payload exists. */
function holderVerdict(holder, opts, dirAgeMs, aliveProbe) {
  var alive = aliveProbe || pidAlive;
  if (holder && typeof holder.pid === "number") {
    if (holder.pid > 0 && alive(holder.pid) && !(opts && opts.force === true)) {
      return { action: "refuse", holder: holder };
    }
    return { action: "steal", holder: holder };
  }
  if (dirAgeMs !== null && dirAgeMs !== undefined && dirAgeMs < 10000) {
    return { action: "refuse", holder: { note: "initializing" } };
  }
  return { action: "steal", holder: { note: "wedged" } };
}

/* Acquire the run lock. The atomic primitive is mkdir(): exclusive
   directory creation succeeds for exactly one process — the same
   NFS/FUSE-safe pattern used where link() is unavailable (object-storage
   mounts reject hard links). The payload is written inside the lock
   directory.

   Lock policy: a LIVE pid holder ALWAYS refuses (ok:false) regardless of
   age — a long legitimate run must never be hijacked by the stale-age
   heuristic. A DEAD pid holder (pid gone) is stolen as before, and a
   freshly created lock without a payload yet is treated as live (still
   initializing). The explicit override is opts.force === true: an operator
   who knows better may steal a live holder (the stolen flag reports it).
   maxAgeMs is retained in the signature for call-site compatibility; it no
   longer gates refusal. */
function acquireLock(lockPath, payload, maxAgeMs, opts) {
  void maxAgeMs;
  ensureDir(path.dirname(lockPath));
  var payloadFile = path.join(lockPath, "payload.json");
  var firstError = null;
  try {
    fs.mkdirSync(lockPath);
  } catch (e) {
    if (e.code !== "EEXIST") {
      return { ok: false, error: "lock publish failed: " + e.message };
    }
    firstError = e;
  }
  if (!firstError) {
    writeJsonAtomic(payloadFile, payload);
    return { ok: true, token: payload.token, stolen: false };
  }
  /* Someone holds the lock: the shared holder verdict decides. */
  var holder = readJsonTolerant(payloadFile);
  var readable = holder.ok && configLib.isPlainObject(holder.value) &&
    typeof holder.value.pid === "number";
  var dirAge = null;
  if (!readable) {
    try {
      dirAge = Date.now() - fs.statSync(lockPath).mtimeMs;
    } catch (e2) {
      /* no-silent-catch: vanished lock dir means the holder released */
    }
  }
  var verdict = holderVerdict(
    readable ? holder.value : null, opts, dirAge);
  if (verdict.action === "refuse") {
    return { ok: false, holder: verdict.holder, stolen: false };
  }
  /* Stale or wedged: steal. The removal uses the resilient rmrf (bounded
     retries) — a single rmSync can fail transiently on layered filesystems,
     and the follow-up mkdir would then report a false lock contention. */
  rmrf(lockPath);
  try {
    fs.mkdirSync(lockPath);
    writeJsonAtomic(payloadFile, payload);
    return { ok: true, token: payload.token, stolen: true };
  } catch (e4) {
    return { ok: false, error: "lock contention: " + e4.message };
  }
}

/* Token-guarded release: a run only removes its own lock. */
function releaseLock(lockFile, token) {
  var payloadFile = path.join(lockFile, "payload.json");
  var holder = readJsonTolerant(payloadFile);
  if (holder.ok && configLib.isPlainObject(holder.value) && holder.value.token === token) {
    return rmrf(lockFile);
  }
  return false;
}

// ── Config-value validation (shared by every plugin boundary) ───────────────

/* Loud refusal helpers — the config discipline ("a typo can never silently
   disable a tool") applied to config VALUES: assertPositiveInt rejects
   NaN/negative/zero/fractional numbers with the config key in the message;
   assertOneOf rejects values outside the allowed vocabulary. Both return
   the validated value for inline use. */
function assertPositiveInt(value, name) {
  if (typeof value !== "number" || !isFinite(value) || value < 1 || Math.floor(value) !== value) {
    throw new Error(name + " must be a positive integer, got: " + JSON.stringify(value));
  }
  return value;
}

function assertOneOf(value, allowed, name) {
  if (allowed.indexOf(value) === -1) {
    throw new Error(name + " must be one of " + allowed.map(function (a) { return JSON.stringify(a); }).join(" | ") +
      ", got: " + JSON.stringify(value));
  }
  return value;
}

// ── Text helpers ─────────────────────────────────────────────────────────────

/* 1-based line number of a character index (the shared "where is this
   offset" lookup — one implementation, never three drifting copies). */
function lineOfIndex(content, index) {
  var line = 1;
  var upto = Math.min(index, content.length);
  for (var i = 0; i < upto; i++) {
    if (content.charAt(i) === "\n") line++;
  }
  return line;
}

// ── Error normalization ──────────────────────────────────────────────────────

/* One error shape for every failure that reaches a report: the original
   error's code, message, and the FIRST stack frames (enough to locate,
   never flooding). V8 stacks run innermost-first, so the head of the
   stack carries the crash site — slicing from the front keeps the frames
   that point at the throwing line (a tail slice kept the outermost
   harness plumbing and lost the location). */
function normalizeError(err) {
  var e = err || {};
  return {
    code: e.code || "PLUGIN_CRASH",
    name: e.name || "Error",
    message: e.message || String(e),
    stackTail: typeof e.stack === "string" ? e.stack.split("\n").slice(0, 5).join("\n") : null
  };
}

// ── Summary clamp ────────────────────────────────────────────────────────────

/* The central 400-UTF-16-code-unit summary clamp (the contract's limit):
   an over-long summary is capped with an ellipsis suffix instead of
   surfacing as a confusing RESULT_CONTRACT error. Tools' own truncations
   stay in place — this is the safety net at the harness boundary. */
function clampSummary(s) {
  if (typeof s !== "string" || s.length <= 400) return s;
  return s.slice(0, 397) + "…";
}

// ── CLI parsing ──────────────────────────────────────────────────────────────

/* Strict parsing for the bin entries. specs maps flag name -> "flag"|"value".
   Unknown flags are usage errors — the caller exits 2. */
function parseArgs(argv, specs) {
  var flags = {};
  var values = {};
  var errors = [];
  var positional = [];
  var i = 0;
  while (i < argv.length) {
    var a = argv[i];
    if (a === "--") {
      for (var j = i + 1; j < argv.length; j++) positional.push(argv[j]);
      break;
    }
    if (a.indexOf("--") === 0) {
      var name = a.slice(2);
      var spec = specs[name];
      if (spec === undefined) {
        errors.push('unknown flag "--' + name + '"');
        i++;
        continue;
      }
      if (spec === "value") {
        if (i + 1 >= argv.length) {
          errors.push('flag "--' + name + '" needs a value');
          i++;
          continue;
        }
        values[name] = argv[i + 1];
        i += 2;
      } else {
        flags[name] = true;
        i++;
      }
    } else {
      positional.push(a);
      i++;
    }
  }
  return { flags: flags, values: values, errors: errors, positional: positional };
}

// ── Time helpers ─────────────────────────────────────────────────────────────

function nowStamp(d) {
  var t = d || new Date();
  function p2(n) { return (n < 10 ? "0" : "") + n; }
  return t.getUTCFullYear() + p2(t.getUTCMonth() + 1) + p2(t.getUTCDate()) + "-" +
    p2(t.getUTCHours()) + p2(t.getUTCMinutes()) + p2(t.getUTCSeconds());
}

module.exports = {
  ensureDir: ensureDir,
  pathExists: pathExists,
  isFile: isFile,
  isDir: isDir,
  rmrf: rmrf,
  writeTextAtomic: writeTextAtomic,
  writeBufferAtomic: writeBufferAtomic,
  writeJsonAtomic: writeJsonAtomic,
  assertPositiveInt: assertPositiveInt,
  assertOneOf: assertOneOf,
  clampSummary: clampSummary,
  lineOfIndex: lineOfIndex,
  readJsonTolerant: readJsonTolerant,
  sha256String: sha256String,
  sha1String: sha1String,
  sha256File: sha256File,
  copyFileAtomic: copyFileAtomic,
  copyTree: copyTree,
  walkFiles: walkFiles,
  isSafeRelPath: isSafeRelPath,
  relPathViolation: relPathViolation,
  makeMatcher: makeMatcher,
  createRunLogger: createRunLogger,
  createStateStore: createStateStore,
  acquireLock: acquireLock,
  releaseLock: releaseLock,
  holderVerdict: holderVerdict,
  normalizeError: normalizeError,
  readFileCached: readFileCached,
  parseArgs: parseArgs,
  nowStamp: nowStamp
};
