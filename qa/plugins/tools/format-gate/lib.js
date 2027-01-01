"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/format-gate/lib.js — deterministic format gate core.

   Rules (all deterministic, zero dependencies — the harness must run
   anywhere): trailingWhitespace, finalNewline, tabIndentation (policy
   "spaces" | "tabs" | "any"), maxLineLength, doubleBlankLines. Fix mode
   repairs everything except maxLineLength (long lines are reported,
   never rewrapped — reflowing code automatically is how code silently
   changes).

   Line handling: lines are split on "\n" with a trailing "\r" stripped
   per line — the rules see content, not line-ending convention, so a
   CRLF checkout still reports trailing whitespace honestly (the
   line-ending POLICY itself is encoding-gate E3's concern), and
   maxLineLength never counts the phantom "\r". A file ending in "\n"
   has one trailing empty split artifact — blank-line rules ignore it
   (a single blank line at EOF is legal; two real blank lines are not).

   Verdict cache:
   content-addressed, never mtime-based. Key = sha1(file content); cache
   generation = sha1(canonical rules) — ANY rule change invalidates the
   whole cache. Only clean verdicts are cached here (dirty files always
   recompute — findings need line numbers). Writes are atomic; the cache
   is pruned to the visited set on every full scan.
   ───────────────────────────────────────────────────────────────────────────── */

var fs = require("fs");
var path = require("path");
var fsx = require("../../../core/services.js");
var configLib = require("../../../core/config.js");

var DEFAULT_RULES = {
  trailingWhitespace: true,
  finalNewline: true,
  tabIndentation: "spaces",
  indentWidth: 2,
  maxLineLength: 120,
  doubleBlankLines: true
};

function normalizeRules(rules) {
  return configLib.deepMerge(DEFAULT_RULES, rules || {});
}

function isBlank(line) {
  return /^\s*$/.test(line);
}

/* Split content into rule-visible lines: "\n" separated, trailing "\r"
   stripped, and — when the file ends with a newline — the trailing empty
   artifact dropped (it is not a real line; counting it made a single
   legal EOF blank line read as "consecutive blank lines"). */
function ruleLines(content) {
  var lines = content.split("\n").map(function (l) { return l.replace(/\r$/, ""); });
  if (lines.length > 1 && lines[lines.length - 1] === "" &&
      content.charAt(content.length - 1) === "\n") {
    lines.pop();
  }
  return lines;
}

function scanContent(opts) {
  var rules = normalizeRules(opts.rules);
  var content = opts.content;
  var violations = [];
  var lines = ruleLines(content);
  for (var i = 0; i < lines.length; i++) {
    var line = lines[i];
    var ln = i + 1;
    if (rules.trailingWhitespace && /[ \t]+$/.test(line)) {
      violations.push({ rule: "trailingWhitespace", line: ln, evidence: JSON.stringify(line.slice(-16)) });
    }
    if (rules.maxLineLength && line.length > rules.maxLineLength) {
      violations.push({
        rule: "maxLineLength", line: ln,
        evidence: line.length + " > " + rules.maxLineLength + " chars"
      });
    }
    if (rules.tabIndentation === "spaces" && /^\t+\S/.test(line)) {
      violations.push({ rule: "tabIndentation", line: ln, evidence: "tab-indented line (policy: spaces)" });
    } else if (rules.tabIndentation === "tabs" && /^ +\S/.test(line)) {
      violations.push({ rule: "tabIndentation", line: ln, evidence: "space-indented line (policy: tabs)" });
    }
    if (rules.doubleBlankLines && i > 0) {
      if (isBlank(line) && isBlank(lines[i - 1]) && (i < 2 || !isBlank(lines[i - 2]))) {
        violations.push({ rule: "doubleBlankLines", line: ln, evidence: "consecutive blank lines" });
      }
    }
  }
  if (rules.finalNewline && content.length > 0 && content.charAt(content.length - 1) !== "\n") {
    violations.push({ rule: "finalNewline", line: lines.length, evidence: "file does not end with a newline" });
  }
  return violations;
}

/* The file's line-ending convention: CRLF iff any CRLF is present and the
   CRLF count is >= the lone-LF count; everything else (pure LF, lone CR,
   empty) stays LF — the pre-fix behavior for LF files is byte-identical.
   Mirrors the C# harness's DetectEol exactly, so a fix run through either
   runtime re-serializes a CRLF file with the same convention — without
   this, --fix on an autocrlf=true Windows checkout would rewrite every
   line ending CRLF→LF in a file it only meant to de-whitespace. */
function detectEol(content) {
  var crlf = 0, lfOnly = 0;
  for (var i = 0; i < content.length; i++) {
    if (content.charAt(i) !== "\n") continue;
    if (i > 0 && content.charAt(i - 1) === "\r") crlf++;
    else lfOnly++;
  }
  return crlf > 0 && crlf >= lfOnly ? "\r\n" : "\n";
}

/* Apply the fixable rules; returns the new content and a fix count.
   The blank-line collapse runs on rule lines (artifact dropped) and the
   trailing newline is re-appended afterwards — a single EOF blank line
   survives a fix instead of being eaten by the split artifact. The
   trailing newline re-appended is the FILE's own convention (detectEol),
   so a fix never converts a CRLF checkout to LF. */
function fixContent(opts) {
  var rules = normalizeRules(opts.rules);
  var fixes = 0;
  var content = opts.content;
  var eol = detectEol(content);
  var lines = ruleLines(content);
  if (rules.trailingWhitespace) {
    lines = lines.map(function (l) {
      var t = l.replace(/[ \t]+$/, "");
      if (t !== l) fixes++;
      return t;
    });
  }
  if (rules.tabIndentation === "spaces" && rules.indentWidth) {
    lines = lines.map(function (l) {
      /* The fix predicate is the scan predicate verbatim: a line only
         counts as tab-indented when a tab run is IMMEDIATELY followed by
         non-whitespace (/^\t+\S/ — mixed "\t  " indents are neither
         flagged nor rewritten, so the fixer can never touch a file the
         scanner called clean). */
      var m = /^(\t+)(\S.*)$/.exec(l);
      if (!m) return l;
      fixes++;
      var spaces = "";
      for (var k = 0; k < m[1].length * rules.indentWidth; k++) spaces += " ";
      return spaces + m[2];
    });
  } else if (rules.tabIndentation === "tabs" && rules.indentWidth) {
    /* The mirror policy: leading space runs convert to tabs at the same
       indent width (floor — a partial level is not a new level). */
    lines = lines.map(function (l) {
      var m = /^( +)(\S.*)$/.exec(l);
      if (!m) return l;
      fixes++;
      var tabs = "";
      for (var k2 = 0; k2 < Math.floor(m[1].length / rules.indentWidth); k2++) tabs += "\t";
      return tabs + m[2];
    });
  }
  if (rules.doubleBlankLines) {
    var out = [];
    for (var i = 0; i < lines.length; i++) {
      if (isBlank(lines[i]) && out.length && isBlank(out[out.length - 1])) {
        fixes++;
        continue;
      }
      out.push(lines[i]);
    }
    lines = out;
  }
  var fixed = lines.join(eol);
  if (rules.finalNewline && fixed.length > 0) {
    /* The artifact drop means the trailing newline is always re-appended
       here; it counts as a fix only when the original was missing it. */
    if (content.charAt(content.length - 1) !== "\n") fixes++;
    fixed += eol;
  }
  return { content: fixed, fixes: fixes };
}

// ── Content-addressed verdict cache ──────────────────────────────────────────

function generationKey(rules) {
  return fsx.sha1String(JSON.stringify(configLib.sortKeys(normalizeRules(rules))));
}

function loadCache(cacheFile, gen) {
  var res = fsx.readJsonTolerant(cacheFile);
  if (!res.ok || !res.value || res.value.generation !== gen) {
    return { generation: gen, entries: {} };
  }
  return { generation: gen, entries: res.value.entries || {} };
}

function saveCache(cacheFile, cache) {
  try {
    fsx.writeJsonAtomic(cacheFile, { generation: cache.generation, entries: cache.entries });
  } catch (e) {
    /* no-silent-catch: the cache is an optimization — best-effort, a failed
       save degrades to uncached scanning, never to a wrong verdict */
  }
}

/* Full scan of the matched set. mode "check" consults the clean-verdict
   cache; mode "fix" always computes. A file that cannot be read is a READ
   finding — an unreadable file must never read as "clean" (the
   encoding-gate E5 policy). Returns findings in the repo-wide finding
   shape (checkId = the rule name; READ for unreadable files) plus cache
   statistics. */
function scanFiles(opts) {
  var matcher = fsx.makeMatcher(opts.include, opts.exclude);
  var files = fsx.walkFiles(opts.root, { include: opts.include, exclude: opts.exclude }).filter(matcher);
  var gen = generationKey(opts.rules);
  var cache = opts.cacheFile ? loadCache(opts.cacheFile, gen) : null;
  var violations = [];
  var cacheHits = 0;
  var computed = 0;
  var visited = {};

  files.forEach(function (rel) {
    var abs = path.join(opts.root, rel);
    var content;
    try {
      content = fsx.readFileCached(abs);
    } catch (e) {
      violations.push({
        type: "format", checkId: "READ", severity: "error", file: rel, line: 0,
        evidence: "file could not be read (" + e.message + ")", verdict: "unreadable"
      });
      return;
    }
    var key = fsx.sha1String(content);
    visited[key] = true;
    if (cache && opts.mode === "check" && cache.entries[key] === true) {
      cacheHits++;
      return;
    }
    computed++;
    var v = scanContent({ content: content, rules: opts.rules });
    v.forEach(function (x) {
      violations.push({
        type: "format", checkId: x.rule, severity: "error", file: rel,
        line: x.line, evidence: x.evidence, verdict: "format-violation"
      });
    });
    if (cache) {
      if (v.length === 0) cache.entries[key] = true;
      else delete cache.entries[key]; /* dirty verdicts are never cached */
    }
  });

  if (cache) {
    /* Prune to the visited set — full scans own the whole domain. */
    Object.keys(cache.entries).forEach(function (k) {
      if (!visited[k]) delete cache.entries[k];
    });
    saveCache(opts.cacheFile, cache);
  }
  return {
    files: files.length,
    violations: violations,
    cacheHits: cacheHits,
    computed: computed,
    generation: gen
  };
}

/* Scope-cache retention: the verdict cache is hash-named per include/
   exclude scope, so every config change (or a one-off "run --include"
   invocation) mints a new file and orphans the old ones in the state
   directory. Retention keeps the newest `retention` cache files by
   modified time (the live scope is always among them — it was just
   written) and deletes the rest. The family pattern is the plugin's
   cache naming convention (format-cache.<16-hex>.json); unrelated files
   in the directory are never touched. Returns the removed names. */
function sweepScopeCaches(cacheFile, retention) {
  var keep = retention === undefined ? 3 : retention;
  if (!(keep >= 1)) return [];
  var dir = path.dirname(cacheFile);
  var removed = [];
  var family;
  try {
    family = fs.readdirSync(dir).filter(function (n) {
      return /^format-cache\.[0-9a-f]{16}\.json$/.test(n);
    }).map(function (n) {
      var full = path.join(dir, n);
      var st = fs.statSync(full);
      return { name: n, mtimeMs: st.mtimeMs };
    }).sort(function (a, b) {
      if (a.mtimeMs !== b.mtimeMs) return b.mtimeMs - a.mtimeMs;
      return a.name < b.name ? -1 : (a.name > b.name ? 1 : 0);
    });
  } catch (e) {
    /* no-silent-catch: an unreadable state directory is hygiene-only —
       the scan itself already succeeded on its own cache file */
    return [];
  }
  family.slice(keep).forEach(function (stale) {
    try {
      fs.unlinkSync(path.join(dir, stale.name));
      removed.push(stale.name);
    } catch (e) {
      /* no-silent-catch: best-effort eviction — a file that refuses to
         die is retried by the next sweep, never a failed run */
    }
  });
  return removed.sort();
}

/* Fix pass: returns the files that were rewritten (caller guards them with
   the backup service BEFORE calling this). opts.files, when given, is the
   already-known dirty set from the check pass — the fix pass then neither
   re-walks nor re-scans clean files. */
function fixFiles(opts) {
  var files;
  if (opts.files) {
    files = opts.files.slice().sort();
  } else {
    var matcher = fsx.makeMatcher(opts.include, opts.exclude);
    files = fsx.walkFiles(opts.root, { include: opts.include, exclude: opts.exclude }).filter(matcher);
  }
  var fixed = [];
  files.forEach(function (rel) {
    var abs = path.join(opts.root, rel);
    var content;
    try {
      content = fsx.readFileCached(abs);
    } catch (e) {
      return; /* no-silent-catch: unreadable files are the check pass's READ findings */
    }
    if (scanContent({ content: content, rules: opts.rules }).length === 0) return;
    var r = fixContent({ content: content, rules: opts.rules });
    fsx.writeTextAtomic(abs, r.content);
    fixed.push({ file: rel, fixes: r.fixes });
  });
  return fixed;
}

module.exports = {
  normalizeRules: normalizeRules,
  scanContent: scanContent,
  fixContent: fixContent,
  generationKey: generationKey,
  scanFiles: scanFiles,
  fixFiles: fixFiles,
  sweepScopeCaches: sweepScopeCaches
};
