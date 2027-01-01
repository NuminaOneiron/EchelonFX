"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/core/schema.js — the master-config grammar as JSON Schema.

   One source of truth: config.js owns the key tables validateMaster enforces,
   and this module derives the schema from those SAME exported arrays. A key
   added to the validator but not the schema (or vice versa) is a selftest
   failure, not a silent drift — the schema is generated, never hand-copied.

   Deliberately strict at the key level (additionalProperties: false on every
   object whose keys the validator refuses), deliberately permissive inside
   plugin/tool config blocks (those are plugin-owned grammars with their own
   validators). Draft-07 shape, no external dependencies, printable by
   `qa schema` for editor validation of qa.json.
   ───────────────────────────────────────────────────────────────────────────── */

var configLib = require("./config.js");

function strArray() {
  return { type: "array", items: { type: "string" } };
}

function keySet(names) {
  var props = {};
  names.forEach(function (n) { props[n] = {}; });
  return props;
}

function locationEntry() {
  return {
    type: "object",
    additionalProperties: false,
    properties: { path: { type: "string" }, create: { type: "boolean" } }
  };
}

/* Per-key JSON Schema fragments, keyed by the validator's own tables. A key
   added to config.js without a fragment here throws at schema build — the
   drift is loud, never silent (and report-selftest pins the reverse
   direction: a fragment without a validator key is a test failure). */
var PLUGIN_SECTION_SPECS = {
  enabled: { type: "boolean" },
  priority: { type: "integer" },
  requires: strArray(),
  config: { type: "object" },
  execution: {
    type: "object",
    additionalProperties: false,
    properties: { mode: { type: "string", enum: configLib.EXECUTION_MODES } }
  }
};

/* Derived from the SAME PLUGIN_SECTION_KEYS table validateMaster enforces. */
function pluginSection() {
  var props = {};
  configLib.PLUGIN_SECTION_KEYS.forEach(function (k) {
    if (!PLUGIN_SECTION_SPECS[k]) {
      throw new Error('schema: no JSON Schema fragment for plugin-section key "' + k + '"');
    }
    props[k] = PLUGIN_SECTION_SPECS[k];
  });
  return {
    type: "object",
    additionalProperties: false,
    properties: props
  };
}

var EXECUTION_SPECS = {
  phaseTimeoutMs: { type: "number", minimum: 1 },
  concurrency: { type: "integer", minimum: 1, maximum: configLib.CONCURRENCY_MAX }
};

/* The top-level execution block: per-phase subprocess budget and the
   bounded-parallel run-phase width. Derived from the SAME EXECUTION_KEYS
   table validateMaster enforces. */
function executionSection() {
  var props = {};
  configLib.EXECUTION_KEYS.forEach(function (k) {
    if (!EXECUTION_SPECS[k]) {
      throw new Error('schema: no JSON Schema fragment for execution key "' + k + '"');
    }
    props[k] = EXECUTION_SPECS[k];
  });
  return {
    type: "object",
    additionalProperties: false,
    properties: props
  };
}

function buildMasterSchema() {
  var locProps = keySet(configLib.LOCATION_KEYS);
  configLib.LOCATION_KEYS.forEach(function (k) { locProps[k] = locationEntry(); });

  return {
    $schema: "http://json-schema.org/draft-07/schema#",
    title: "qa.json — universal-qa-harness master configuration",
    type: "object",
    additionalProperties: false,
    properties: {
      harness: {
        type: "object", additionalProperties: false,
        properties: {
          name: { type: "string" },
          version: { type: "string" },
          projectRoot: {
            type: "string",
            description: "pins the adopting project root (root-anchoring layer 2)"
          }
        }
      },
      scan: {
        type: "object", additionalProperties: false,
        properties: { include: strArray(), exclude: strArray() }
      },
      locations: {
        type: "object", additionalProperties: false,
        properties: locProps
      },
      plugins: {
        type: "object", additionalProperties: false,
        properties: {
          discovery: strArray(),
          defaults: { type: "object", additionalProperties: true }
        }
      },
      sequence: {
        type: "object", additionalProperties: false,
        properties: {
          kindOrder: strArray(),
          tiebreak: { type: "string" }
        }
      },
      report: {
        type: "object", additionalProperties: false,
        properties: { retention: { type: "integer", minimum: 1 } }
      },
      logs: {
        type: "object", additionalProperties: false,
        properties: { retention: { type: "integer", minimum: 1 } }
      },
      tools: {
        type: "object", additionalProperties: pluginSection(),
        propertyNames: { type: "string" }
      },
      tests: {
        type: "object", additionalProperties: pluginSection(),
        propertyNames: { type: "string" }
      },
      daemon: {
        type: "object", additionalProperties: false,
        properties: {
          intervalMs: { type: "integer", minimum: 1000 },
          passBudgetMs: { type: "integer", minimum: 1000 },
          heartbeatMs: { type: "integer", minimum: 100 }
        }
      },
      execution: executionSection()
    }
  };
}

/* tools/tests are open key sets (per-plugin sections over plugin names):
   additionalProperties uses pluginSection so every per-plugin block gets the
   same strict key grammar without fixing the plugin-name set. */

module.exports = {
  buildMasterSchema: buildMasterSchema
};
