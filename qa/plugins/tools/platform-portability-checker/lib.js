"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/platform-portability-checker/lib.js — the Linux+Windows
   doctrine as a gate.

   Per-line predicates over the scanned
   JS surface for the classes of unix-only assumptions that break on
   Windows. The harness's own portability contract ("path.join everywhere,
   no shellouts, spawns with explicit argv, win32-aware branches") becomes
   enforceable instead of aspirational — the harness now checks itself.

   Rules (all error severity by default; severities as data):
     PP1 RULE-TMPDIR     — a hardcoded "/tmp/…" literal in executable code
                           (os.tmpdir() is the portable spelling), or a
                           /tmp/ path on a child_process exec/spawn line;
     PP2 RULE-SHELL      — child_process shell:true without a same-line
                           win32 guard;
     PP3 RULE-PLATFORM   — process.platform POSIX-only equality without a
                           same-line win32 treatment;
     PP4 RULE-POSIX-CMD  — a child_process call whose command string is a
                           POSIX-only utility (rm/cp/ln/pkill/which/…)
                           without a same-line win32 treatment.

   Comments are skipped (documented rationale never trips its own rule).
   Allowlist: config data — entries are {file, rule, reason} (unknown keys
   refuse loudly). file is a bare relative path (excepts the whole file
   for that rule) or a "path:fragment" string (excepts only findings
   whose raw line contains the fragment; the FIRST ":" splits the two),
   so line churn never rots the allowlist; every entry carries its reason
   (a deliberate exception is documented or it does not exist).
   ───────────────────────────────────────────────────────────────────────────── */

var fs = require("fs");
var path = require("path");
var fsx = require("../../../core/services.js");

var KNOWN_RULES = ["PP1", "PP2", "PP3", "PP4"];

/* True when the line's first non-space characters open a comment. */
function isCommentLine(line) {
  var t = String(line || "").trim();
  return t.indexOf("//") === 0 || t.indexOf("*") === 0 || t.indexOf("/*") === 0;
}

/* PP1: a hardcoded /tmp/ string literal in executable code. Two arms: a
   quote-adjacent path literal, and a /tmp/ path anywhere on a line that
   also carries a child_process call (exec("node /tmp/x.js") — ref-ok:
   path, an illustrative example — has no
   quote-adjacent literal, but the path IS executed). Prose mentions in
   messages are not path USES and stay legal. */
function isTmpdirLiteral(line) {
  if (isCommentLine(line)) return false;
  var l = String(line || "");
  if (/["'`]\/tmp\//.test(l)) return true;
  return /\/tmp\//.test(l) && /\b(?:exec|execSync|spawn|spawnSync)\(/.test(l);
}

/* PP2: child_process shell:true without a same-line win32 guard. */
function isUnguardedShellTrue(line) {
  if (isCommentLine(line)) return false;
  var l = String(line || "");
  if (l.indexOf("shell: true") === -1 && l.indexOf("shell:true") === -1) return false;
  return l.indexOf("win32") === -1;
}

/* PP3: a POSIX-only platform equality without a same-line win32 treatment. */
function isPosixOnlyEquality(line) {
  if (isCommentLine(line)) return false;
  var l = String(line || "");
  if (l.indexOf("process.platform") === -1) return false;
  var posix = l.indexOf('=== "linux"') !== -1 || l.indexOf('=== "darwin"') !== -1;
  if (!posix) return false;
  return l.indexOf("win32") === -1;
}

/* PP4: a child_process call whose command string is a POSIX-only utility —
   matched only in command position (immediately inside the call's first
   string literal). Utilities with no Windows binary or a colliding
   different Windows tool (find). A RegExp .exec() trips this only when
   its SUBJECT literal itself starts with a POSIX utility name — a
   self-describing hazard the author must allowlist with a reason. */
var POSIX_COMMAND_HEAD_RE = new RegExp(
  "\\b(?:exec|execSync|spawn|spawnSync)\\(\\s*(?:\"|\x27|`)" +
    "(?:bash|zsh|sh|killall|kill|pkill|pgrep|nohup|xargs|uname|whereis|" +
    "which|chmod|chown|rmdir|rm|mv|cp|mkdir|ln|touch|sed|awk|grep|find|" +
    "cat|tail|head)\\b");

function isPosixCommandSpawn(line) {
  if (isCommentLine(line)) return false;
  var l = String(line || "");
  if (!POSIX_COMMAND_HEAD_RE.test(l)) return false;
  return l.indexOf("win32") === -1;
}

var CHECKS = [
  { rule: "PP1", test: isTmpdirLiteral,
    label: "hardcoded /tmp/ literal (use os.tmpdir())" },
  { rule: "PP2", test: isUnguardedShellTrue,
    label: "shell:true without a same-line win32 guard" },
  { rule: "PP3", test: isPosixOnlyEquality,
    label: "POSIX-only platform equality without a same-line win32 treatment" },
  { rule: "PP4", test: isPosixCommandSpawn,
    label: "child_process command is a POSIX-only utility without a win32 treatment" }
];

/* Allowlist entries are {file, rule: "*"|PPn, reason}. file is either a
   bare relative path ("src/lib.js" — every finding on that file; the
   examples in this comment are illustrative — ref-ok: path) or a
   "path:fragment" string ("src/lib.js:os.tmpdir()" — only findings whose
   raw line contains the fragment; the FIRST ":" splits the two).
   validateAllowlist enforces a non-empty file, a "*" or PPn rule, a
   non-empty reason, and NO unknown keys (an entry shaped by stale docs
   cannot silently widen an exception): a deliberate exception is
   documented or it does not exist. */
var KNOWN_ALLOWLIST_KEYS = ["file", "rule", "reason"];
function validateAllowlist(raw) {
  var errors = [];
  (Array.isArray(raw) ? raw : []).forEach(function (a, i) {
    var where = "allowlist[" + i + "]";
    if (!a || typeof a !== "object") {
      errors.push(where + " must be an object");
      return;
    }
    Object.keys(a).forEach(function (k) {
      if (KNOWN_ALLOWLIST_KEYS.indexOf(k) === -1) {
        errors.push(where + " has unknown key " + JSON.stringify(k) +
          " (known: " + KNOWN_ALLOWLIST_KEYS.join(", ") + ")");
      }
    });
    if (typeof a.file !== "string" || !a.file) errors.push(where + ".file must be a non-empty path");
    if (a.rule !== "*" && KNOWN_RULES.indexOf(a.rule) === -1) {
      errors.push(where + ".rule must be \"*\" or one of " + KNOWN_RULES.join(", "));
    }
    if (typeof a.reason !== "string" || !a.reason.trim()) {
      errors.push(where + ".reason must be a non-empty string " +
        "(a deliberate exception is documented or it does not exist)");
    }
  });
  return errors;
}

function allowlistEntry(relPath, line, rule, allowlist) {
  for (var i = 0; i < (allowlist || []).length; i++) {
    var a = allowlist[i];
    if (a.rule !== "*" && a.rule !== rule) continue;
    var cutAt = a.file.indexOf(":");
    if (cutAt === -1) {
      if (a.file === relPath) return a;
      continue;
    }
    if (a.file.slice(0, cutAt) === relPath && String(line).indexOf(a.file.slice(cutAt + 1)) !== -1) {
      return a;
    }
  }
  return null;
}

/* One file's lines through the rule table. */
function scanFileLines(relPath, text, allowlist) {
  var findings = [];
  var lines = String(text || "").split("\n");
  for (var i = 0; i < lines.length; i++) {
    for (var c = 0; c < CHECKS.length; c++) {
      if (!CHECKS[c].test(lines[i])) continue;
      if (allowlistEntry(relPath, lines[i], CHECKS[c].rule, allowlist)) continue;
      findings.push({
        type: "platform-portability", checkId: CHECKS[c].rule, severity: "error",
        file: relPath, line: i + 1,
        evidence: String(lines[i]).trim().slice(0, 120),
        verdict: CHECKS[c].label
      });
    }
  }
  return findings;
}

/* Full scan: {files, findings}. */
function scanFiles(opts) {
  if (opts.severities) {
    /* Severities as data: {PP1: "error", ...} validated loudly. */
    Object.keys(opts.severities).forEach(function (k) {
      if (KNOWN_RULES.indexOf(k) === -1) {
        throw new Error("platform-portability-checker: unknown severity key " +
          JSON.stringify(k) + " (allowed: " + KNOWN_RULES.join(", ") + ")");
      }
      if (["error", "warn", "off"].indexOf(opts.severities[k]) === -1) {
        throw new Error("platform-portability-checker: severity for " + k +
          " must be error|warn|off, got " + JSON.stringify(opts.severities[k]));
      }
    });
  }
  var sevs = opts.severities || {};
  var errors = validateAllowlist(opts.allowlist);
  if (errors.length) throw new Error("platform-portability-checker: " + errors.join("; "));
  var matcher = fsx.makeMatcher(opts.include, opts.exclude);
  var files = fsx.walkFiles(opts.root, { include: opts.include, exclude: opts.exclude }).filter(matcher);
  var findings = [];
  files.forEach(function (rel) {
    var abs = path.join(opts.root, rel);
    var content;
    try {
      content = fs.readFileSync(abs, "utf8");
    } catch (e) {
      findings.push({
        type: "platform-portability", checkId: "READ", severity: "error", file: rel, line: 0,
        evidence: "file could not be read (" + e.message + ")", verdict: "unreadable"
      });
      return;
    }
    scanFileLines(rel, content, opts.allowlist).forEach(function (f) {
      if (sevs[f.checkId] !== "off") {
        if (sevs[f.checkId]) f.severity = sevs[f.checkId];
        findings.push(f);
      }
    });
  });
  return { files: files.length, findings: findings };
}

module.exports = {
  isCommentLine: isCommentLine,
  isTmpdirLiteral: isTmpdirLiteral,
  isUnguardedShellTrue: isUnguardedShellTrue,
  isPosixOnlyEquality: isPosixOnlyEquality,
  isPosixCommandSpawn: isPosixCommandSpawn,
  allowlistEntry: allowlistEntry,
  scanFileLines: scanFileLines,
  scanFiles: scanFiles
};
