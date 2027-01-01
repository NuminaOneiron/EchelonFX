"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/log-checker/lib.js — the runtime log analysis passes.

   This lib analyzes log FILES —
   structured lines like "2026-10-07T23:25:02.487Z [ERROR] [reference-gate]
   run() returned a malformed result: ..." — so the harness's own run logs
   are real input. Every pattern family is config data (regex strings
   compiled once per scan, loud throw on invalid patterns).

   Checks (severities as data):
     LC1 ERROR             (error) — LEVEL-AWARE: a line whose level was
                                     parsed fires only when that level is in
                                     errorLevels; an unleveled line fires
                                     when any errorPattern matches its text.
                                     A structured INFO line may contain the
                                     word "error" in its counts — its parsed
                                     level is INFO, so it never fires.
     LC2 SILENT_FAILURE    (info)  — debug-mentioning failure regexes
     LC3 REPEATED_WARNING  (info)  — the same normalized warning more than
                                     repeatThreshold times within
                                     repeatWindowMs (timestamps required),
                                     reported once per message
     LC4 INCONSISTENT_STATE(error) — adjacent state events within
                                     stateWindowMs that conflict: up-group
                                     enabled|started|attached|connected|resumed
                                     vs down-group
                                     disabled|stopped|detached|disconnected|paused
     LC5 STACK_TRACE       (info)  — runs of >=3 "    at " lines, grouped
                                     and attributed to their start line

   parseLogLine: both timestamp forms, both level forms, warning→warn,
   the module regex, file:line extraction, message cleanup — with two
   deliberate refinements: level is null when no form matched (the
   level-aware LC1 must be able to tell a parsed level from a defaulted
   one), and the module regex drops a redundant repeated group (same
   language and matches, actually linear — see its comment).
   ───────────────────────────────────────────────────────────────────────────── */

/* LC4 conflict vocabulary: up-group vs down-group. Word-boundary anchored
   so "connected" never matches inside "disconnected". */
var STATE_UP_RE = /\b(?:enabled|started|attached|connected|resumed)\b/i;
var STATE_DOWN_RE = /\b(?:disabled|stopped|detached|disconnected|paused)\b/i;

var EVIDENCE_MAX = 200;

/* Compile one pattern-string family. A pattern that does not compile is a
   configuration defect, not a skip: loud throw naming the family. */
function compileList(raw, where) {
  var list = [];
  (Array.isArray(raw) ? raw : []).forEach(function (p) {
    if (typeof p !== "string" || !p) {
      throw new Error("log-checker: " + where + " entries must be non-empty regex strings");
    }
    try {
      list.push(new RegExp(p, "i"));
    } catch (e) {
      throw new Error("log-checker: invalid " + where + " pattern " +
        JSON.stringify(p) + ": " + e.message);
    }
  });
  return list;
}

/* Window/config numbers: absent or malformed falls back to the shipped
   default (init validates them loudly at the plugin boundary). */
function positiveIntOr(value, fallback) {
  return typeof value === "number" && isFinite(value) && value >= 1 &&
    Math.floor(value) === value ? value : fallback;
}

/* Compile the pattern families + windows from plugin config. Every family
   compiles case-insensitive; statePatterns entries are {re, state} pairs
   where re must compile. */
function compileConfig(cfg) {
  var c = cfg || {};
  var levels = [];
  (Array.isArray(c.errorLevels) ? c.errorLevels : ["error"]).forEach(function (l) {
    if (typeof l !== "string" || !l.trim()) {
      throw new Error("log-checker: errorLevels entries must be non-empty strings");
    }
    levels.push(l.toLowerCase());
  });
  var states = [];
  (Array.isArray(c.statePatterns) ? c.statePatterns : []).forEach(function (sp) {
    if (!sp || typeof sp.re !== "string" || !sp.re) {
      throw new Error("log-checker: statePatterns entries must carry a non-empty re string");
    }
    try {
      states.push({
        re: new RegExp(sp.re, "i"),
        state: typeof sp.state === "string" ? sp.state : ""
      });
    } catch (e) {
      throw new Error("log-checker: invalid statePatterns re " +
        JSON.stringify(sp.re) + ": " + e.message);
    }
  });
  return {
    errorLevels: levels,
    errorPatterns: compileList(c.errorPatterns, "errorPatterns"),
    silentFailurePatterns: compileList(c.silentFailurePatterns, "silentFailurePatterns"),
    warningPatterns: compileList(c.warningPatterns, "warningPatterns"),
    statePatterns: states,
    repeatWindowMs: positiveIntOr(c.repeatWindowMs, 1000),
    repeatThreshold: positiveIntOr(c.repeatThreshold, 5),
    stateWindowMs: positiveIntOr(c.stateWindowMs, 100)
  };
}

/* Parse a single log line into a structured entry:
   {raw, lineNum, timestamp, timeOfDay, level, module, message, file,
   fileLine}. The timestamp, level, and file:line fields are null (module
   "", timeOfDay false) when no form matched — the analysis passes decide
   what that means. timeOfDay marks the HH:MM:SS.mmm form: its anchor is
   one calendar day, so a log spanning midnight yields later lines with
   earlier anchors — consumers apply the wrap repair before differencing
   (analyzeEntries does). */
function parseLogLine(raw, lineNum) {
  var entry = {
    raw: raw,
    lineNum: lineNum,
    timestamp: null,
    timeOfDay: false,
    level: null,
    module: "",
    message: raw,
    file: null,
    fileLine: null
  };

  /* Timestamps: [HH:MM:SS.mmm] or bare HH:MM:SS.mmm, else ISO
     2024-01-15T12:34:56.789Z. The time-of-day form is tried first, so an
     ISO stamp contributes its clock portion (differences stay right). */
  var tsMatch =
    raw.match(/\[?(\d{1,2}:\d{2}:\d{2}(?:\.\d+)?)\]?/) ||
    raw.match(/(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z?)/);
  if (tsMatch) {
    var ts = tsMatch[1];
    if (ts.indexOf("T") !== -1) {
      entry.timestamp = Date.parse(ts);
    } else {
      /* HH:MM:SS.mmm — anchored to today's date for time-windowing. */
      var parts = ts.split(/[:.]/);
      var d = new Date();
      d.setHours(parseInt(parts[0], 10) || 0);
      d.setMinutes(parseInt(parts[1], 10) || 0);
      d.setSeconds(parseInt(parts[2], 10) || 0);
      d.setMilliseconds(parseInt(parts[3], 10) || 0);
      entry.timestamp = d.getTime();
      entry.timeOfDay = true;
    }
  }

  /* Level: [error] bracket form or a leading "error" word; "warning"
     normalizes to "warn". */
  var levelMatch =
    raw.match(/\[(error|warn|warning|info|debug|trace)\]/i) ||
    raw.match(/^\s*(error|warn|warning|info|debug|trace)\b/i);
  if (levelMatch) {
    var lvl = levelMatch[1].toLowerCase();
    entry.level = lvl === "warning" ? "warn" : lvl;
  }

  /* Module: a hyphen-separated kebab name followed by ": ". The first
     class omits the hyphen — both classes matching hyphens would cause
     2^N backtracking on inputs like "a-a-a-…-a" with no trailing ": " —
     but the repeated group keeps a second ambiguity: each iteration's
     trailing class also matches hyphens, so the same run can be split
     into iterations in exponentially many ways (measured: the
     per-segment cost still doubles). The group's first iteration alone
     can already consume everything later iterations would, so the
     repetition is dropped — same language, same matches, linear time. */
  var moduleMatch = raw.match(/\b([a-z][a-z0-9]+-[a-z][a-z0-9-]*):\s/);
  if (moduleMatch) {
    entry.module = moduleMatch[1];
  }

  /* file:line — common in stack-trace lines. */
  var fileLineMatch = raw.match(/([a-zA-Z0-9_./-]+\.(?:js|ts)):(\d+)/);
  if (fileLineMatch) {
    entry.file = fileLineMatch[1];
    entry.fileLine = parseInt(fileLineMatch[2], 10);
  }

  /* Message cleanup: drop the timestamp and level prefixes. */
  entry.message = raw.replace(tsMatch ? tsMatch[0] : "", "").trim();
  if (levelMatch) entry.message = entry.message.replace(levelMatch[0], "").trim();

  return entry;
}

function capEvidence(text) {
  text = String(text);
  return text.length > EVIDENCE_MAX ? text.substring(0, EVIDENCE_MAX) : text;
}

function pushFinding(findings, file, checkId, severity, line, evidence, verdict) {
  findings.push({
    type: "log-analysis",
    checkId: checkId,
    severity: severity,
    file: file,
    line: line,
    symbol: "",
    evidence: capEvidence(evidence),
    verdict: verdict
  });
}

/* Run the five analysis passes over parsed entries. Returns {findings,
   stats} with stats = {lines, errors, silentFailures, repeatedWarnings,
   inconsistentStates, stackTraces}. */
function analyzeEntries(entries, compiled, file) {
  var fileName = file || "";
  var findings = [];
  var stats = {
    lines: entries.length,
    errors: 0,
    silentFailures: 0,
    repeatedWarnings: 0,
    inconsistentStates: 0,
    stackTraces: 0
  };

  /* Midnight-wrap repair (time-of-day stamps only): a clock stamp behind
     the newest anchor seen so far belongs to the NEXT day — add 86400000
     per wrap (repeated while still behind, for multi-day spans). ISO
     stamps and untimestamped lines never shift; the repaired deltas feed
     LC3/LC4 deterministically the same way any day. */
  var anchorHigh = null;
  for (var mono = 0; mono < entries.length; mono++) {
    var em = entries[mono];
    if (em.timestamp === null) continue;
    if (em.timeOfDay && anchorHigh !== null) {
      while (em.timestamp < anchorHigh) em.timestamp += 86400000;
    }
    if (anchorHigh === null || em.timestamp > anchorHigh) anchorHigh = em.timestamp;
  }

  /* LC1 ERROR — level-aware. A parsed level decides alone (the structured
     contract: trust the tag); an unleveled line falls back to the pattern
     family. The debug+catch skip is subsumed: a parsed debug level is
     never in errorLevels, and unleveled lines have no level to skip on. */
  for (var i = 0; i < entries.length; i++) {
    var e1 = entries[i];
    var fire = false;
    if (e1.level) {
      fire = compiled.errorLevels.indexOf(e1.level) !== -1;
    } else {
      for (var p = 0; p < compiled.errorPatterns.length && !fire; p++) {
        fire = compiled.errorPatterns[p].test(e1.raw);
      }
    }
    if (!fire) continue;
    stats.errors++;
    pushFinding(findings, fileName, "LC1", "error", e1.lineNum,
      e1.raw.trim().substring(0, EVIDENCE_MAX), "error");
  }

  /* LC2 SILENT_FAILURE — the regexes carry the debug mention themselves,
     tested against the raw line. */
  for (var s = 0; s < entries.length; s++) {
    var e2 = entries[s];
    for (var q = 0; q < compiled.silentFailurePatterns.length; q++) {
      if (compiled.silentFailurePatterns[q].test(e2.raw)) {
        stats.silentFailures++;
        pushFinding(findings, fileName, "LC2", "info", e2.lineNum,
          "debug-level log mentions failure/error — potential silent suppression: " +
          e2.raw.trim().substring(0, 150), "violation");
        break;
      }
    }
  }

  /* LC3 REPEATED_WARNING — same normalized warning (digits→N, whitespace
     collapsed, capped at 100 chars) more than repeatThreshold times within
     repeatWindowMs; timestamps required; reported once per message. */
  var warningTimestamps = {};
  for (var w = 0; w < entries.length; w++) {
    var e3 = entries[w];
    var isWarning = false;
    for (var wp = 0; wp < compiled.warningPatterns.length && !isWarning; wp++) {
      isWarning = compiled.warningPatterns[wp].test(e3.raw);
    }
    if (!isWarning || e3.timestamp === null) continue;
    var normalized = e3.raw.replace(/\d+/g, "N").replace(/\s+/g, " ").trim().substring(0, 100);
    if (!warningTimestamps[normalized]) warningTimestamps[normalized] = [];
    warningTimestamps[normalized].push(e3.timestamp);
  }
  for (var msg in warningTimestamps) {
    if (!warningTimestamps.hasOwnProperty(msg)) continue;
    var timestamps = warningTimestamps[msg];
    for (var t = 0; t < timestamps.length; t++) {
      var count = 0;
      for (var t2 = t; t2 < timestamps.length; t2++) {
        if (timestamps[t2] - timestamps[t] <= compiled.repeatWindowMs) count++;
      }
      if (count > compiled.repeatThreshold) {
        stats.repeatedWarnings++;
        pushFinding(findings, fileName, "LC3", "info", 0,
          count + " occurrences of the same warning within " + compiled.repeatWindowMs +
          'ms: "' + msg + '..."', "violation");
        break; /* only report once per message */
      }
    }
  }

  /* LC4 INCONSISTENT_STATE — adjacent state events within stateWindowMs
     that conflict (up-group vs down-group). */
  var stateEvents = [];
  for (var st = 0; st < entries.length; st++) {
    var e4 = entries[st];
    if (e4.timestamp === null) continue;
    for (var sp = 0; sp < compiled.statePatterns.length; sp++) {
      var m = e4.raw.match(compiled.statePatterns[sp].re);
      if (m) {
        stateEvents.push({ timestamp: e4.timestamp, raw: m[0], lineNum: e4.lineNum });
        break;
      }
    }
  }
  for (var se = 1; se < stateEvents.length; se++) {
    var prev = stateEvents[se - 1];
    var curr = stateEvents[se];
    if (curr.timestamp - prev.timestamp > compiled.stateWindowMs) continue;
    var prevUp = STATE_UP_RE.test(prev.raw);
    var prevDown = STATE_DOWN_RE.test(prev.raw);
    var currUp = STATE_UP_RE.test(curr.raw);
    var currDown = STATE_DOWN_RE.test(curr.raw);
    if ((prevUp && currDown) || (prevDown && currUp)) {
      stats.inconsistentStates++;
      pushFinding(findings, fileName, "LC4", "error", curr.lineNum,
        "rapid state transition within " + compiled.stateWindowMs + 'ms: "' +
        prev.raw + '" → "' + curr.raw + '"', "violation");
    }
  }

  /* LC5 STACK_TRACE — runs of >=3 consecutive "    at " lines, grouped
     and attributed to the run's start line (both the mid-log close on the
     first non-stack line and the end-of-log close). */
  var inStack = false;
  var stackStart = 0;
  var stackLines = 0;
  function closeStack() {
    if (inStack && stackLines >= 3) {
      stats.stackTraces++;
      pushFinding(findings, fileName, "LC5", "info", entries[stackStart].lineNum,
        stackLines + "-line stack trace starting at line " + entries[stackStart].lineNum +
        ": " + entries[stackStart].raw.trim().substring(0, 100), "info");
    }
    inStack = false;
  }
  for (var st2 = 0; st2 < entries.length; st2++) {
    var e5 = entries[st2];
    var isStackLine = /^\s+at\s/.test(e5.raw) || /^\s+at\s/.test(e5.message);
    if (isStackLine && !inStack) {
      inStack = true;
      stackStart = st2;
      stackLines = 1;
    } else if (isStackLine && inStack) {
      stackLines++;
    } else if (!isStackLine && inStack) {
      closeStack();
    }
  }
  closeStack();

  return { findings: findings, stats: stats };
}

/* Parse a whole log file's text and analyze it. Exactly one trailing
   segment is dropped: the empty artifact after a final newline, or the
   torn line when the writer had not finished — either way every surviving
   line ended in a newline in the text. */
function analyzeLogText(text, compiled, file) {
  var lines = String(text).split("\n");
  if (lines.length) lines.pop();
  var entries = [];
  for (var i = 0; i < lines.length; i++) {
    entries.push(parseLogLine(lines[i], i + 1));
  }
  return analyzeEntries(entries, compiled, file);
}

module.exports = {
  compileConfig: compileConfig,
  parseLogLine: parseLogLine,
  analyzeEntries: analyzeEntries,
  analyzeLogText: analyzeLogText
};
