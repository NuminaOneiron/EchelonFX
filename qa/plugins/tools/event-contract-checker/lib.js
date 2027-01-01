"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tools/event-contract-checker/lib.js — event drift detection.

   The event API shapes are
   CONFIG DATA (regex families for emit and subscribe call sites — the
   project's vocabulary), event names are the first string-literal argument
   on those call sites (two-view masking: call sites are matched on
   comment-and-string-masked code, so neither comments nor quoted fixture
   code can fabricate an event), and an optional contract file (JSON
   {"events": [...]}) declares the canonical universe.

   Checks:
     EC1 DEAD_CONTRACT_ENTRY (error) — a contract event with zero emits and
          zero subscribes anywhere (dead weight, safe to delete);
     EC2 DEAD_EMIT     (warn) — an event emitted but never subscribed (the
          emit fires into the void);
     EC3 DEAD_LISTENER (warn) — an event subscribed but never emitted (the
          listener will never fire);
     EC4 PAYLOAD_CONTRACT (error) — an event PAYLOAD file (JSON / JSONL,
          matched by payloadGlobs) that violates the JSON-Schema payload
          contract (payloadContractFile) or does not parse. The validator
          covers the deterministic schema subset: type, const, enum,
          required, properties, additionalProperties:false, items,
          minLength/maxLength, minimum/maximum, and format "date-time".

   Platform events (data, error, end, close, …) are exempt from EC2/EC3 —
   they are emitted by the runtime, not by project code (config list).
   Suppression: "event-ok: <name>" on the call line.
   ───────────────────────────────────────────────────────────────────────────── */

var fs = require("fs");
var path = require("path");
var fsx = require("../../../core/services.js");
var refLib = require("../reference-gate/lib.js");

function toRe(pattern, where) {
  try {
    return new RegExp(pattern, "g");
  } catch (e) {
    throw new Error("event-contract-checker: invalid " + where + " pattern " +
      JSON.stringify(pattern) + ": " + e.message);
  }
}

function normalizePatterns(raw, where) {
  var out = [];
  (Array.isArray(raw) ? raw : []).forEach(function (p) {
    if (typeof p !== "string" || !p) {
      throw new Error("event-contract-checker: " + where +
        " entries must be non-empty regex strings");
    }
    out.push(toRe(p, where));
  });
  return out;
}

/* Call sites of one API family: returns [{name, line}] — the first
   string-literal argument on each matching call. views = { masked, code }
   from one scanJsMasks walk: the CALL is matched on the code view
   (comments never emit events, and a string literal quoting
   `bus.emit('x')` is fixture data, never a call — selftests may stage
   event fixtures without suppression markers); the event NAME is read
   from the masked view at the aligned offset (string contents survive
   there). */
function findEventCalls(views, familyRegexes) {
  var out = [];
  familyRegexes.forEach(function (re) {
    re.lastIndex = 0;
    var m;
    while ((m = re.exec(views.code)) !== null) {
      var nameMatch = /^\s*(["'])([^"'\n]+)\1/.exec(views.masked.slice(m.index + m[0].length));
      if (nameMatch) {
        out.push({
          name: nameMatch[2],
          line: fsx.lineOfIndex(views.masked, m.index)
        });
      }
    }
  });
  return out;
}

/* opts: {root, include, exclude, contractFile, emitPatterns,
   subscribePatterns, platformEvents, payloadContractFile, payloadGlobs} —
   patterns are regex STRINGS, globs are glob STRINGS.
   Returns {files, payloadFiles, events: {name: {emits, subscribes}}, findings}. */
function scanFiles(opts) {
  var emitRes = normalizePatterns(opts.emitPatterns, "emitPatterns");
  var subRes = normalizePatterns(opts.subscribePatterns, "subscribePatterns");
  var platform = opts.platformEvents || [];
  var matcher = fsx.makeMatcher(opts.include, opts.exclude);
  var files = fsx.walkFiles(opts.root, { include: opts.include, exclude: opts.exclude }).filter(matcher);
  var events = {};
  var findings = [];

  function note(name, kind) {
    if (!events[name]) events[name] = { emits: 0, subscribes: 0 };
    events[name][kind]++;
  }

  files.forEach(function (rel) {
    var abs = path.join(opts.root, rel);
    var content;
    try {
      content = fs.readFileSync(abs, "utf8");
    } catch (e) {
      findings.push({
        type: "event-contract", checkId: "READ", severity: "error", file: rel, line: 0,
        evidence: "file could not be read (" + e.message + ")", verdict: "unreadable"
      });
      return;
    }
    var views = refLib.scanJsMasks(content);
    var lines = content.split("\n");
    findEventCalls(views, emitRes).forEach(function (hit) {
      if (!eventOk(lines, hit.line, hit.name)) note(hit.name, "emits");
    });
    findEventCalls(views, subRes).forEach(function (hit) {
      if (!eventOk(lines, hit.line, hit.name)) note(hit.name, "subscribes");
    });
  });

  /* EC2/EC3 over the observed universe. */
  Object.keys(events).sort().forEach(function (name) {
    var ev = events[name];
    if (platform.indexOf(name) !== -1) return;
    if (ev.emits > 0 && ev.subscribes === 0) {
      findings.push({
        type: "event-contract", checkId: "EC2", severity: "warn", file: "<events>", line: 0,
        evidence: '"' + name + '" emitted ' + ev.emits + " time(s), never subscribed",
        verdict: "dead emit — fires into the void"
      });
    } else if (ev.subscribes > 0 && ev.emits === 0) {
      findings.push({
        type: "event-contract", checkId: "EC3", severity: "warn", file: "<events>", line: 0,
        evidence: '"' + name + '" subscribed ' + ev.subscribes + " time(s), never emitted",
        verdict: "dead listener — will never fire"
      });
    }
  });

  /* EC1 over the contract universe. */
  if (opts.contractFile) {
    var contractPath = path.resolve(opts.root, opts.contractFile);
    var res = fsx.readJsonTolerant(contractPath);
    if (!res.ok) {
      findings.push({
        type: "event-contract", checkId: "READ", severity: "error", file: opts.contractFile,
        line: 0, evidence: "contract file unreadable: " + res.error,
        verdict: "the contract is the source of truth — an unreadable contract is a red"
      });
    } else {
      var declared = Array.isArray(res.value) ? res.value : (res.value.events || []);
      if (!Array.isArray(declared) || declared.some(function (n) { return typeof n !== "string"; })) {
        findings.push({
          type: "event-contract", checkId: "READ", severity: "error", file: opts.contractFile,
          line: 0, evidence: "contract must be {\"events\": [names]} or a bare name array",
          verdict: "malformed contract"
        });
      } else {
        declared.sort().forEach(function (name) {
          var ev = events[name];
          if (!ev || (ev.emits === 0 && ev.subscribes === 0)) {
            findings.push({
              type: "event-contract", checkId: "EC1", severity: "error",
              file: opts.contractFile, line: 0,
              evidence: 'contract event "' + name + '" has zero emits and zero subscribes',
              verdict: "dead contract entry — safe to delete"
            });
          }
        });
      }
    }
  }

  /* EC4 over the payload files vs the JSON-Schema payload contract. */
  var payloadSchema = loadPayloadContract(opts.root, opts.payloadContractFile, findings);
  var payloadFiles = scanPayloadFiles(opts, payloadSchema, findings);

  return { files: files.length, payloadFiles: payloadFiles, events: events, findings: findings };
}

/* "event-ok: <name>" on the call's line (or the line above). */
function eventOk(lines, line, name) {
  var probe = new RegExp("event-ok:\\s*" + name.replace(/[.*+?^${}()|[\]\\]/g, "\\$&") + "(?![\\w-])");
  var windowText = (lines[line - 2] || "") + " " + (lines[line - 1] || "");
  return probe.test(windowText);
}

// ── EC4: payload files vs the JSON-Schema contract ─────────────────────────

function jsonTypeOf(v) {
  if (v === null) return "null";
  if (Array.isArray(v)) return "array";
  if (typeof v === "number") return "number";
  if (typeof v === "boolean") return "boolean";
  if (typeof v === "string") return "string";
  return "object";
}

function deepEq(a, b) {
  if (a === b) return true;
  if (typeof a !== typeof b) return false;
  if (a === null || b === null || typeof a !== "object") return false;
  if (Array.isArray(a) !== Array.isArray(b)) return false;
  if (Array.isArray(a)) {
    if (a.length !== b.length) return false;
    for (var i = 0; i < a.length; i++) if (!deepEq(a[i], b[i])) return false;
    return true;
  }
  var ka = Object.keys(a).sort();
  var kb = Object.keys(b).sort();
  if (ka.length !== kb.length) return false;
  for (var j = 0; j < ka.length; j++) {
    if (ka[j] !== kb[j]) return false;
    if (!deepEq(a[ka[j]], b[kb[j]])) return false;
  }
  return true;
}

var DATE_TIME_RE = /^\d{4}-\d{2}-\d{2}[Tt]\d{2}:\d{2}:\d{2}(\.\d+)?([Zz]|[+-]\d{2}:\d{2})$/;

/* Deterministic JSON-Schema subset: type, const, enum, required,
   properties, additionalProperties:false, items, minLength/maxLength,
   minimum/maximum, format "date-time". Unknown keywords are ignored
   (forward compatibility). Violations are bounded per payload. */
function validateAgainstSchema(schema, value, at, violations, cap) {
  if (violations.length >= cap) return;
  if (schema === true || schema === undefined || schema === null) return;
  if (schema === false) {
    violations.push(at + ": nothing is valid here (schema false)");
    return;
  }
  if (typeof schema !== "object") return;
  if (schema.type !== undefined) {
    var wanted = Array.isArray(schema.type) ? schema.type : [schema.type];
    var got = jsonTypeOf(value);
    if (wanted.indexOf(got) === -1 &&
        !(wanted.indexOf("integer") !== -1 && got === "number" && Number.isInteger(value))) {
      violations.push(at + ": expected type " + wanted.join("|") + ", got " + got);
      return;
    }
  }
  if (schema.const !== undefined && !deepEq(schema.const, value)) {
    violations.push(at + ": must be " + JSON.stringify(schema.const) + ", got " +
      JSON.stringify(value));
  }
  if (Array.isArray(schema.enum) && !schema.enum.some(function (v) { return deepEq(v, value); })) {
    violations.push(at + ": must be one of the enumerated values");
  }
  var t = jsonTypeOf(value);
  if (t === "string") {
    if (typeof schema.minLength === "number" && value.length < schema.minLength) {
      violations.push(at + ": length " + value.length + " < minLength " + schema.minLength);
    }
    if (typeof schema.maxLength === "number" && value.length > schema.maxLength) {
      violations.push(at + ": length " + value.length + " > maxLength " + schema.maxLength);
    }
    if (schema.format === "date-time" && !DATE_TIME_RE.test(value)) {
      violations.push(at + ": " + JSON.stringify(value) + " is not an RFC3339 date-time");
    }
  } else if (t === "number") {
    if (typeof schema.minimum === "number" && value < schema.minimum) {
      violations.push(at + ": " + value + " < minimum " + schema.minimum);
    }
    if (typeof schema.maximum === "number" && value > schema.maximum) {
      violations.push(at + ": " + value + " > maximum " + schema.maximum);
    }
  } else if (t === "object") {
    (Array.isArray(schema.required) ? schema.required : []).forEach(function (req) {
      if (!Object.prototype.hasOwnProperty.call(value, req)) {
        violations.push(at + ": missing required property \"" + req + "\"");
      }
    });
    var props = (schema.properties && typeof schema.properties === "object") ? schema.properties : {};
    if (schema.additionalProperties === false) {
      Object.keys(value).sort().forEach(function (k) {
        if (!Object.prototype.hasOwnProperty.call(props, k)) {
          violations.push(at + "." + k + ": not allowed (additionalProperties is false)");
        }
      });
    }
    Object.keys(props).sort().forEach(function (k) {
      if (Object.prototype.hasOwnProperty.call(value, k)) {
        validateAgainstSchema(props[k], value[k], at + "." + k, violations, cap);
      }
    });
  } else if (t === "array") {
    if (schema.items !== undefined) {
      value.forEach(function (item, idx) {
        validateAgainstSchema(schema.items, item, at + "[" + idx + "]", violations, cap);
      });
    }
  }
}

/* Load the payload contract (a JSON Schema object). Missing file → null
   (payload checks stay off — the default contract path may legitimately
   not exist in an adopting project). Unreadable or non-schema → READ
   finding (the contract is the source of truth). */
function loadPayloadContract(root, contractFile, findings) {
  if (!contractFile) return null;
  var contractPath = path.resolve(root, contractFile);
  if (!fs.existsSync(contractPath)) return null;
  var res = fsx.readJsonTolerant(contractPath);
  if (!res.ok || res.value === null || typeof res.value !== "object" || Array.isArray(res.value)) {
    findings.push({
      type: "event-contract", checkId: "READ", severity: "error", file: contractFile,
      line: 0,
      evidence: res.ok
        ? "payload contract must be a JSON Schema object"
        : "payload contract file unreadable: " + res.error,
      verdict: "the payload contract is the source of truth — an unreadable contract is a red"
    });
    return null;
  }
  return res.value;
}

/* Validate the payload files matched by payloadGlobs. The contract file
   itself is never a payload (it is the source of truth, not a sample).
   A file parses as one JSON value (.json — arrays validate element-wise)
   or one JSON value per non-blank line (.jsonl). Violations are EC4
   errors. */
function scanPayloadFiles(opts, schema, findings) {
  if (!schema) return 0;
  var contractRel = opts.payloadContractFile
    ? path.relative(opts.root, path.resolve(opts.root, opts.payloadContractFile)).replace(/\\/g, "/")
    : null;
  var payloadMatcher = fsx.makeMatcher(opts.payloadGlobs, opts.exclude);
  var payloadFiles = fsx.walkFiles(opts.root, { include: opts.payloadGlobs, exclude: opts.exclude })
    .filter(payloadMatcher)
    .filter(function (rel) { return contractRel === null || rel !== contractRel; });
  var VIOLATION_CAP = 20;
  payloadFiles.forEach(function (rel) {
    var abs = path.join(opts.root, rel);
    var content;
    try {
      content = fs.readFileSync(abs, "utf8");
    } catch (e) {
      findings.push({
        type: "event-contract", checkId: "READ", severity: "error", file: rel, line: 0,
        evidence: "payload file could not be read (" + e.message + ")", verdict: "unreadable"
      });
      return;
    }
    var isJsonl = path.extname(rel).toLowerCase() === ".jsonl";
    var units = isJsonl
      ? content.split("\n").map(function (l, idx) { return { text: l.replace(/\r$/, ""), line: idx + 1 }; })
          .filter(function (u) { return u.text.trim().length > 0; })
      : [{ text: content, line: 1 }];
    if (!isJsonl && content.trim().length === 0) return;
    units.forEach(function (unit) {
      var value;
      try {
        value = JSON.parse(unit.text);
      } catch (e) {
        findings.push({
          type: "event-contract", checkId: "EC4", severity: "error", file: rel, line: unit.line,
          evidence: "payload does not parse: " + e.message,
          verdict: "payload violates the event contract"
        });
        return;
      }
      var list = Array.isArray(value) ? value : [value];
      list.forEach(function (payload, idx) {
        var violations = [];
        validateAgainstSchema(schema, payload, "payload" + (list.length > 1 ? "[" + idx + "]" : ""),
          violations, VIOLATION_CAP);
        if (violations.length) {
          findings.push({
            type: "event-contract", checkId: "EC4", severity: "error", file: rel, line: unit.line,
            evidence: violations.slice(0, 3).join("; ") +
              (violations.length > 3 ? "; +" + (violations.length - 3) + " more" : ""),
            verdict: "payload violates the event contract"
          });
        }
      });
    });
  });
  return payloadFiles.length;
}

module.exports = {
  scanFiles: scanFiles
};
