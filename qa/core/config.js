"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/core/config.js — layered JSON configuration.

   Configuration model (two layers, both JSON):
     layer 1  <pluginDir>/config.json   per-plugin shipped defaults
              {enabled?, priority?, requires?, config: {...tool specific}}
     layer 2  qa.json tools.<name> / tests.<name>   project tailoring (wins)

   The master file qa.json additionally owns: harness metadata, the scan
   profile (the project file universe: which files/folders every tool may
   look at — include patterns, plus exclude patterns applied globally), the
   location map (backup/sandbox/snapshot/vc/state/logs paths, each with a
   create flag — every path configurable, $QA/locations/<key> by default),
   plugin discovery roots, the sequencing profile, and report/log retention.

   Scan layering: a plugin config object that carries an "include" or
   "exclude" array (at any depth — scopes, sharding) receives the scan
   treatment: its exclude list is unioned with the global scan excludes
   (plus the harness's resolved runtime locations, which are never project
   content), and its include list defaults to the scan universe when the
   plugin ships only an exclude list.

   Path macros: $QA (the qa/ directory) and $PROJECT (the adopting project
   root — nearest ancestor of qa/ containing package.json) expand inside any
   string value, so a harness copied anywhere relocates by existing.

   Discipline: unknown keys are REJECTED, not
   ignored — a typo can never silently disable a location or a tool.

   Exit policy: invalid configuration aborts the run with exit code 2.
   ───────────────────────────────────────────────────────────────────────────── */

var fs = require("fs");
var path = require("path");

var MASTER_KEYS = ["harness", "scan", "locations", "plugins", "sequence", "report", "logs",
  "tools", "tests", "daemon", "execution"];
var SCAN_KEYS = ["include", "exclude"];
var LOCATION_KEYS = ["backups", "sandbox", "snapshots", "vc", "state", "logs"];
var DAEMON_KEYS = ["intervalMs", "passBudgetMs", "heartbeatMs"];
var HARNESS_KEYS = ["name", "version", "projectRoot"];
var PLUGINS_KEYS = ["discovery", "defaults"];
var SEQUENCE_KEYS = ["kindOrder", "tiebreak"];
var REPORT_KEYS = ["retention"];
var LOGS_SECTION_KEYS = ["retention"];
var PLUGIN_SECTION_KEYS = ["enabled", "priority", "requires", "config", "execution"];
var EXECUTION_KEYS = ["phaseTimeoutMs", "concurrency"];
var EXECUTION_MODES = ["inprocess", "subprocess"];
var CONCURRENCY_MAX = 16;
var MACRO_RE = /\$(QA|PROJECT)/g;

/* The project file universe every tool defaults to, and the default store
   of each runtime location. Both are data: qa.json overrides either. */
var SCAN_DEFAULTS = { include: ["**"], exclude: ["**/node_modules/**", "**/.git/**"] };
var DEFAULT_LOCATIONS = {
  backups: { path: "$QA/locations/backups", create: true },
  sandbox: { path: "$QA/locations/sandbox", create: true },
  snapshots: { path: "$QA/locations/snapshots", create: true },
  vc: { path: "$QA/locations/vc", create: true },
  state: { path: "$QA/locations/state", create: true },
  logs: { path: "$QA/locations/logs", create: true }
};

function isPlainObject(v) {
  return !!v && typeof v === "object" && !Array.isArray(v);
}

/* Read + parse a JSON file with the path in every error message. */
function readJsonFile(file) {
  var text;
  try {
    text = fs.readFileSync(file, "utf8");
  } catch (e) {
    return { ok: false, error: "cannot read " + file + ": " + e.message };
  }
  try {
    return { ok: true, value: JSON.parse(text) };
  } catch (e2) {
    return { ok: false, error: "invalid JSON in " + file + ": " + e2.message };
  }
}

/* Deterministic key order for anything written to disk (stable artifacts). */
function sortKeys(value) {
  if (Array.isArray(value)) return value.map(sortKeys);
  if (isPlainObject(value)) {
    var out = {};
    var keys = Object.keys(value).sort();
    for (var i = 0; i < keys.length; i++) out[keys[i]] = sortKeys(value[keys[i]]);
    return out;
  }
  return value;
}

/* Overlay "over" onto "base": plain objects merge recursively, arrays and
   scalars are replaced. qa.json tailoring overrides shipped defaults.
   Total and predictable (a fuzz-campaign find): a missing over is the
   identity; a non-plain-object on either side resolves to the over value
   — string/array bases never leak index keys into a fake object. */
function deepMerge(base, over) {
  if (over === undefined) return base;
  if (!isPlainObject(over) || !isPlainObject(base)) return over;
  var out = {};
  var k;
  for (k in base) if (Object.prototype.hasOwnProperty.call(base, k)) out[k] = base[k];
  for (k in over) {
    if (!Object.prototype.hasOwnProperty.call(over, k)) continue;
    if (isPlainObject(out[k]) && isPlainObject(over[k])) out[k] = deepMerge(out[k], over[k]);
    else out[k] = over[k];
  }
  return out;
}

/* Expand $QA / $PROJECT macros in every string of a config tree. */
function expandMacros(value, macros) {
  if (typeof value === "string") {
    return value.replace(MACRO_RE, function (m) {
      return macros[m] || m;
    });
  }
  if (Array.isArray(value)) {
    return value.map(function (v) { return expandMacros(v, macros); });
  }
  if (isPlainObject(value)) {
    var out = {};
    var keys = Object.keys(value);
    for (var i = 0; i < keys.length; i++) out[keys[i]] = expandMacros(value[keys[i]], macros);
    return out;
  }
  return value;
}

/* Retention values are positive integers when present — garbage (a string,
   zero, a fraction) would silently disable pruning in report.js and the
   log rotation would grow without bound. Loud refusal, exit 2 posture,
   the config key named. */
function checkRetention(value, key, errors) {
  if (value === undefined) return;
  if (typeof value !== "number" || !isFinite(value) || value < 1 || Math.floor(value) !== value) {
    errors.push(key + " must be a positive integer, got: " + JSON.stringify(value));
  }
}

/* Structural validation of qa.json (after macro expansion). */
function validateMaster(config) {
  var errors = [];
  if (!isPlainObject(config)) return { ok: false, errors: ["qa.json must be a JSON object"] };
  var k;
  for (k in config) {
    if (MASTER_KEYS.indexOf(k) === -1) {
      errors.push('qa.json: unknown top-level key "' + k + '" (allowed: ' + MASTER_KEYS.join(", ") + ")");
    }
  }
  if (config.harness !== undefined) {
    if (!isPlainObject(config.harness)) errors.push("harness must be an object");
    else {
      for (k in config.harness) {
        if (HARNESS_KEYS.indexOf(k) === -1) {
          errors.push('harness: unknown key "' + k + '" (allowed: ' + HARNESS_KEYS.join(", ") + ")");
        } else if (k === "projectRoot" &&
            (typeof config.harness[k] !== "string" || !config.harness[k].trim())) {
          errors.push('harness: projectRoot must be a non-empty string ' +
            '(absolute, or relative to qa/\'s parent)');
        }
      }
    }
  }
  if (config.scan !== undefined) {
    if (!isPlainObject(config.scan)) errors.push("scan must be an object");
    else {
      for (k in config.scan) {
        if (SCAN_KEYS.indexOf(k) === -1) {
          errors.push('scan: unknown key "' + k + '" (allowed: ' + SCAN_KEYS.join(", ") + ")");
        }
      }
      ["include", "exclude"].forEach(function (kk) {
        var v = config.scan[kk];
        if (v === undefined) return;
        if (!Array.isArray(v) || !v.length || v.some(function (x) { return typeof x !== "string" || !x; })) {
          errors.push("scan." + kk + " must be a non-empty array of glob patterns");
        }
      });
    }
  }
  if (config.locations !== undefined) {
    if (!isPlainObject(config.locations)) errors.push("locations must be an object");
    else {
      for (k in config.locations) {
        if (LOCATION_KEYS.indexOf(k) === -1) {
          errors.push('locations: unknown key "' + k + '" (allowed: ' + LOCATION_KEYS.join(", ") + ")");
          continue;
        }
        var loc = config.locations[k];
        if (!isPlainObject(loc) || typeof loc.path !== "string" || !loc.path) {
          errors.push("locations." + k + " must be {path: string, create?: boolean}");
        } else if (loc.create !== undefined && typeof loc.create !== "boolean") {
          errors.push("locations." + k + ".create must be a boolean");
        }
      }
    }
  }
  if (config.plugins !== undefined) {
    if (!isPlainObject(config.plugins)) errors.push("plugins must be an object");
    else {
      for (k in config.plugins) {
        if (PLUGINS_KEYS.indexOf(k) === -1) {
          errors.push('plugins: unknown key "' + k + '" (allowed: ' + PLUGINS_KEYS.join(", ") + ")");
        }
      }
      if (config.plugins.discovery !== undefined) {
        var d = config.plugins.discovery;
        if (!Array.isArray(d) || !d.length || d.some(function (x) { return typeof x !== "string"; })) {
          errors.push("plugins.discovery must be a non-empty array of directory paths");
        }
      }
      if (config.plugins.defaults !== undefined && !isPlainObject(config.plugins.defaults)) {
        errors.push("plugins.defaults must be an object");
      }
    }
  }
  if (config.sequence !== undefined) {
    if (!isPlainObject(config.sequence)) errors.push("sequence must be an object");
    else {
      for (k in config.sequence) {
        if (SEQUENCE_KEYS.indexOf(k) === -1) {
          errors.push('sequence: unknown key "' + k + '" (allowed: ' + SEQUENCE_KEYS.join(", ") + ")");
        }
      }
      if (config.sequence.kindOrder !== undefined) {
        if (!Array.isArray(config.sequence.kindOrder) || !config.sequence.kindOrder.length) {
          errors.push("sequence.kindOrder must be a non-empty array");
        }
      }
    }
  }
  if (config.report !== undefined) {
    if (!isPlainObject(config.report)) errors.push("report must be an object");
    else {
      for (k in config.report) {
        if (REPORT_KEYS.indexOf(k) === -1) {
          errors.push('report: unknown key "' + k + '" (allowed: ' + REPORT_KEYS.join(", ") + ")");
        }
      }
      checkRetention(config.report.retention, "report.retention", errors);
    }
  }
  if (config.logs !== undefined) {
    if (!isPlainObject(config.logs)) errors.push("logs must be an object");
    else {
      for (k in config.logs) {
        if (LOGS_SECTION_KEYS.indexOf(k) === -1) {
          errors.push('logs: unknown key "' + k + '" (allowed: ' + LOGS_SECTION_KEYS.join(", ") + ")");
        }
      }
      checkRetention(config.logs.retention, "logs.retention", errors);
    }
  }
  ["tools", "tests"].forEach(function (section) {
    if (config[section] !== undefined && !isPlainObject(config[section])) {
      errors.push(section + " must be an object keyed by plugin name");
    }
  });
  if (config.daemon !== undefined) {
    if (!isPlainObject(config.daemon)) errors.push("daemon must be an object");
    else {
      for (var dk in config.daemon) {
        if (DAEMON_KEYS.indexOf(dk) === -1) {
          errors.push('daemon: unknown key "' + dk + '" (allowed: ' + DAEMON_KEYS.join(", ") + ")");
        }
      }
      ["intervalMs", "passBudgetMs", "heartbeatMs"].forEach(function (kk) {
        var v = config.daemon[kk];
        if (v !== undefined && (typeof v !== "number" || !isFinite(v) || v < 1000)) {
          errors.push("daemon." + kk + " must be a number >= 1000");
        }
      });
      if (typeof config.daemon.passBudgetMs === "number" && typeof config.daemon.intervalMs === "number" &&
          config.daemon.passBudgetMs >= config.daemon.intervalMs) {
        errors.push("daemon.passBudgetMs must leave a guard margin inside daemon.intervalMs");
      }
    }
  }
  if (config.execution !== undefined) {
    if (!isPlainObject(config.execution)) errors.push("execution must be an object");
    else {
      for (var xk in config.execution) {
        if (EXECUTION_KEYS.indexOf(xk) === -1) {
          errors.push('execution: unknown key "' + xk + '" (allowed: ' + EXECUTION_KEYS.join(", ") + ")");
        }
      }
      var pt = config.execution.phaseTimeoutMs;
      if (pt !== undefined && (typeof pt !== "number" || !isFinite(pt) || pt < 1)) {
        errors.push("execution.phaseTimeoutMs must be a number >= 1");
      }
      var cc = config.execution.concurrency;
      if (cc !== undefined && (typeof cc !== "number" || !isFinite(cc) || Math.floor(cc) !== cc ||
          cc < 1 || cc > CONCURRENCY_MAX)) {
        errors.push("execution.concurrency must be an integer between 1 and " + CONCURRENCY_MAX);
      }
    }
  }
  return { ok: errors.length === 0, errors: errors };
}

/* Validate one per-plugin override section (used for both layers). */
function validatePluginSection(section, where) {
  var errors = [];
  for (var k in section) {
    if (PLUGIN_SECTION_KEYS.indexOf(k) === -1) {
      errors.push(where + ': unknown key "' + k + '" (allowed: ' + PLUGIN_SECTION_KEYS.join(", ") + ")");
    }
  }
  if (section.enabled !== undefined && typeof section.enabled !== "boolean") {
    errors.push(where + ".enabled must be a boolean");
  }
  if (section.priority !== undefined) {
    if (typeof section.priority !== "number" || !isFinite(section.priority)) {
      errors.push(where + ".priority must be a number");
    }
  }
  if (section.requires !== undefined) {
    var badRequires = !Array.isArray(section.requires) || section.requires.some(function (r) {
      return typeof r !== "string" || !r;
    });
    if (badRequires) errors.push(where + ".requires must be an array of plugin names");
  }
  if (section.config !== undefined && !isPlainObject(section.config)) errors.push(where + ".config must be an object");
  if (section.execution !== undefined) {
    if (!isPlainObject(section.execution)) {
      errors.push(where + ".execution must be an object");
    } else {
      for (var ek in section.execution) {
        if (ek !== "mode") {
          errors.push(where + '.execution: unknown key "' + ek + '" (allowed: mode)');
        }
      }
      if (section.execution.mode !== undefined && EXECUTION_MODES.indexOf(section.execution.mode) === -1) {
        errors.push(where + ".execution.mode must be " + EXECUTION_MODES.join("|") +
          ", got: " + JSON.stringify(section.execution.mode));
      }
    }
  }
  return errors;
}

/* Apply the scan profile to a layered config tree: every plain object that
   carries an include or exclude array (at any depth) receives the global
   scan excludes unioned into its own, and inherits the scan universe as its
   include when it shipped none. Objects without file-selection keys are
   untouched — rules, severities, and operators are not file sets. */
function applyScan(value, scan) {
  if (Array.isArray(value)) return value.map(function (v) { return applyScan(v, scan); });
  if (!isPlainObject(value)) return value;
  var out = {};
  var k;
  for (k in value) {
    if (Object.prototype.hasOwnProperty.call(value, k)) out[k] = applyScan(value[k], scan);
  }
  var hasInc = Array.isArray(out.include);
  var hasExc = Array.isArray(out.exclude);
  if (!hasInc && !hasExc) return out;
  if (!hasInc) out.include = scan.include.slice();
  var merged = scan.exclude.slice();
  for (var i = 0; i < (out.exclude || []).length; i++) {
    if (merged.indexOf(out.exclude[i]) === -1) merged.push(out.exclude[i]);
  }
  out.exclude = merged;
  return out;
}

/* Resolve the full location map: user-provided paths (validated by
   validateMaster) merged over the $QA/locations defaults, macros expanded,
   anchored at qaRoot. One resolution, shared by the harness, the daemon,
   and the dashboard. */
function resolveLocationsMap(locationsSection, macros, qaRoot) {
  var map = deepMerge(DEFAULT_LOCATIONS, locationsSection || {});
  var out = {};
  for (var k in map) out[k] = path.resolve(qaRoot, expandMacros(map[k].path, macros || {}));
  return out;
}

/* A tailored qa.json section (tools.<name> / tests.<name>) that names a
   plugin which is not discovered is a loud refusal — a typo'd name must
   never silently tailor nothing. discovered is {tools: {name: true},
   tests: {name: true}} built from the discovery pass. */
function validatePluginSections(master, discovered) {
  var errors = [];
  ["tools", "tests"].forEach(function (section) {
    var sec = master[section];
    if (!sec || !isPlainObject(sec)) return;
    var known = (discovered && discovered[section]) || {};
    Object.keys(sec).sort().forEach(function (name) {
      if (!known[name]) {
        errors.push('qa.json ' + section + '."' + name + '" names no discovered ' +
          (section === "tools" ? "tool" : "test"));
      }
    });
  });
  return errors;
}

/* Layered per-plugin configuration. masterSection is qa.json tools.<name> /
   tests.<name> (may be undefined). macros ({ $QA, $PROJECT }) expand inside
   the plugin-shipped defaults too, so plugin config.json files stay
   relocatable ("config.json" names the per-plugin convention file —
   ref-ok: path). scan ({include, exclude}) is the resolved project scan
   profile — optional; when given it is layered into every file-selection
   object of the final config. Returns {ok, layer} or {ok:false, errors}. */
function loadPluginConfig(pluginDir, kind, masterSection, macros, scan) {
  var name = path.basename(pluginDir);
  var file = path.join(pluginDir, "config.json");
  var res = readJsonFile(file);
  if (!res.ok) return { ok: false, errors: ["plugin " + name + ": " + res.error] };
  var pc = res.value;
  if (!isPlainObject(pc)) return { ok: false, errors: [file + " must be a JSON object"] };
  var errors = validatePluginSection(pc, file);
  var ms = masterSection || {};
  if (!isPlainObject(ms)) {
    return { ok: false, errors: ["qa.json section for " + name + " must be an object"] };
  }
  errors = errors.concat(validatePluginSection(ms, "qa.json " + (kind === "test" ? "tests" : "tools") + "." + name));
  if (errors.length) return { ok: false, errors: errors };
  var enabled = ms.enabled !== undefined ? ms.enabled : (pc.enabled !== undefined ? pc.enabled : true);
  var priority = ms.priority !== undefined ? ms.priority
    : (pc.priority !== undefined ? pc.priority : (kind === "tool" ? 100 : 500));
  var requires = (pc.requires || []).concat(ms.requires || []);
  var config = deepMerge(expandMacros(pc.config || {}, macros || {}), ms.config || {});
  if (scan) config = applyScan(config, scan);
  /* Execution layering follows the same pattern as priority: the master
     section wins per key over the plugin-shipped defaults. Both blocks were
     validated above (unknown keys and invalid modes refuse loudly). */
  var execution = deepMerge(isPlainObject(pc.execution) ? pc.execution : {},
    isPlainObject(ms.execution) ? ms.execution : {});
  return {
    ok: true,
    layer: {
      enabled: enabled, priority: priority, requires: requires,
      config: config, execution: execution, defaultsFile: file
    }
  };
}

module.exports = {
  readJsonFile: readJsonFile,
  isPlainObject: isPlainObject,
  sortKeys: sortKeys,
  deepMerge: deepMerge,
  expandMacros: expandMacros,
  validateMaster: validateMaster,
  validatePluginSections: validatePluginSections,
  loadPluginConfig: loadPluginConfig,
  applyScan: applyScan,
  resolveLocationsMap: resolveLocationsMap,
  SCAN_DEFAULTS: SCAN_DEFAULTS,
  DEFAULT_LOCATIONS: DEFAULT_LOCATIONS,
  /* The key grammar tables schema.js derives the JSON Schema from — the
     same arrays validateMaster enforces, exported so the two surfaces can
     never drift (pinned by report-selftest). Only consumed tables are
     exported; the rest stay module-internal. */
  MASTER_KEYS: MASTER_KEYS,
  HARNESS_KEYS: HARNESS_KEYS,
  LOCATION_KEYS: LOCATION_KEYS,
  PLUGIN_SECTION_KEYS: PLUGIN_SECTION_KEYS,
  EXECUTION_KEYS: EXECUTION_KEYS,
  EXECUTION_MODES: EXECUTION_MODES,
  CONCURRENCY_MAX: CONCURRENCY_MAX
};
