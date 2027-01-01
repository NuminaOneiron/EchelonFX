"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/event-contract-selftest/plugin.js — event drift, pinned.

   EC1 (dead contract entry) fires on the contract universe; EC2/EC3 fire
   on observed emits/subscribes; platform events are exempt; the API shape
   families are data; the event-ok suppression and the contract-file
   failure classes are pinned on sandbox fixtures.
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var tassert = require("../_helpers/tassert.js");
var slotctx = require("../_helpers/slotctx.js");
var lib = require("../../tools/event-contract-checker/lib.js");

var PATTERNS = {
  emitPatterns: ["\\.emit\\("],
  subscribePatterns: ["\\.on\\(", "\\.once\\("],
  platformEvents: ["data", "error"]
};

module.exports = {
  name: "event-contract-selftest",
  kind: "test",
  version: "1.0.0",
  description: "Event-contract invariants: EC1/EC2/EC3, platform exemption, contract shapes, suppression",
  requires: ["event-contract-checker", "sandbox"],
  provides: [],

  init: function () { return {}; },

  run: function (ctx) {
    var t = tassert.start();
    var slot = slotctx.openSlot(ctx, "event-contract-selftest");
    var proj = path.join(slot, "proj");

    slotctx.writeFixtures(proj, {
      /* ref-ok: import — fixture content, staged into a sandbox slot at run time */
      "balanced.js": [
        "var bus = require('./bus');", // ref-ok: import
        "bus.emit('user:updated', 1);",
        "bus.on('user:updated', function (u) {});",
        "bus.once('sync:done', function () {});",
        "bus.emit('sync:done');"
      ].join("\n"),
      "dead-emit.js": "bus.emit('report:ready', 2);\n",
      "dead-listener.js": "bus.on('audit:appended', function () {});\n",
      "platform.js": "stream.on('data', function (c) {});\nstream.on('error', function (e) {});\n",
      "suppressed.js": "bus.emit('legacy:tick', 3); // event-ok: legacy:tick\n",
      "comment.js": "// bus.emit('mentioned-in-comment')\n",
      "contract.json": JSON.stringify({
        events: ["user:updated", "sync:done", "unused:event"]
      }, null, 2)
    });

    var noContract = lib.scanFiles(Object.assign({ root: proj }, PATTERNS, {
      include: ["**/*.js"], exclude: []
    }));
    var ec2 = noContract.findings.filter(function (f) { return f.checkId === "EC2"; });
    var ec3 = noContract.findings.filter(function (f) { return f.checkId === "EC3"; });
    t.eq(ec2.length, 1, "an emitted-never-subscribed event is EC2");
    t.eq(ec2[0].evidence.indexOf("report:ready") !== -1, true, "the dead-emit evidence names the dead emit (EC2)");
    t.eq(ec3.length, 1, "a subscribed-never-emitted event is EC3");
    t.eq(ec3[0].evidence.indexOf("audit:appended") !== -1, true,
      "the dead-listener evidence names the dead listener (EC3)");
    t.ok(noContract.findings.every(function (f) { return f.severity === "warn"; }),
      "the dead emit and the dead listener carry warn severity (EC2/EC3)");
    t.ok(noContract.findings.every(function (f) { return f.evidence.indexOf("data") === -1; }),
      "platform events are exempt from EC2/EC3");
    t.ok(!noContract.events["mentioned-in-comment"],
      "a comment mention never becomes an observed event");
    t.ok(!noContract.events["legacy:tick"],
      "event-ok suppression removes the call from the universe");

    var withContract = lib.scanFiles(Object.assign({ root: proj }, PATTERNS, {
      include: ["**/*.js"], exclude: [],
      contractFile: "contract.json"
    }));
    var ec1 = withContract.findings.filter(function (f) { return f.checkId === "EC1"; });
    t.eq(ec1.length, 1, "a contract entry nothing uses is EC1");
    t.eq(ec1[0].severity, "error", "the dead-entry finding is error severity (EC1)");
    t.eq(ec1[0].evidence.indexOf("unused:event") !== -1, true, "the dead-entry evidence names the dead entry (EC1)");

    var badContract = lib.scanFiles(Object.assign({ root: proj }, PATTERNS, {
      include: ["**/*.js"], exclude: [],
      contractFile: "nope.json"
    }));
    t.ok(badContract.findings.some(function (f) {
      return f.checkId === "READ" && f.severity === "error";
    }), "an unreadable contract is a loud red, not a skip");

    slotctx.writeFixtures(proj, {
      "bad-shape.json": JSON.stringify({ events: "not-a-list" })
    });
    var malformed = lib.scanFiles(Object.assign({ root: proj }, PATTERNS, {
      include: ["**/*.js"], exclude: [],
      contractFile: "bad-shape.json"
    }));
    t.ok(malformed.findings.some(function (f) {
      return f.checkId === "READ" && f.evidence.indexOf("contract must be") !== -1;
    }), "a malformed contract shape is refused loudly");

    /* Custom API families are data: a project using trigger/listen. */
    var custom = lib.scanFiles({
      root: proj, include: ["**/*.js"], exclude: [],
      emitPatterns: ["\\.trigger\\("],
      subscribePatterns: ["\\.listen\\("],
      platformEvents: []
    });
    t.eq(Object.keys(custom.events).length, 0,
      "a different API vocabulary observes nothing under the default fixtures");
    slotctx.writeFixtures(proj, {
      "custom-api.js": "hub.trigger('custom:x');\nhub.listen('custom:x', function () {});\n"
    });
    var custom2 = lib.scanFiles({
      root: proj, include: ["custom-api.js"], exclude: [],
      emitPatterns: ["\\.trigger\\("],
      subscribePatterns: ["\\.listen\\("],
      platformEvents: []
    });
    t.ok(custom2.events["custom:x"] && custom2.events["custom:x"].emits === 1 &&
      custom2.events["custom:x"].subscribes === 1,
      "custom API families observe their events");

    /* Quoted fixture code never fabricates a call site: an emit inside a
       STRING literal (the way selftests stage event fixtures) is data,
       not a call — the code view never sees it. */
    slotctx.writeFixtures(proj, {
      "quoted.js": "var s = 'bus.emit(\"quoted:x\")';\nmodule.exports = s;\n"
    });
    var withQuoted = lib.scanFiles(Object.assign({ root: proj }, PATTERNS, {
      include: ["quoted.js"], exclude: []
    }));
    t.eq(Object.keys(withQuoted.events).length, 0,
      "an emit quoted inside a string literal is never an observed event");

    /* EC4: payload files vs the JSON-Schema payload contract. The contract
       file itself is never a payload; sample documents (event-*.json) are
       validated; JSONL streams are out of the payload scope by default. */
    slotctx.writeFixtures(proj, {
      "contracts/event-contract.json": JSON.stringify({
        $schema: "https://json-schema.org/draft/2020-12/schema",
        type: "object",
        required: ["id", "type", "occurredAt"],
        properties: {
          id: { type: "string", minLength: 1 },
          type: { type: "string", const: "sample.event" },
          occurredAt: { type: "string", format: "date-time" }
        },
        additionalProperties: false
      }, null, 2) + "\n",
      "contracts/event-samples.json": JSON.stringify([
        { id: "evt-001", type: "sample.event", occurredAt: "2026-01-01T00:00:00Z" }
      ], null, 2) + "\n",
      "fixtures/negative/event-invalid.json": "{\"id\": 7, \"type\": \"unknown\"}\n",
      "fixtures/positive/events.jsonl": "{\"sequence\": 1}\n{\"sequence\": 2}\n"
    });
    var withPayloads = lib.scanFiles(Object.assign({ root: proj }, PATTERNS, {
      include: ["*.js"], exclude: [],
      payloadContractFile: "contracts/event-contract.json",
      payloadGlobs: ["**/event-*.json"]
    }));
    var ec4 = withPayloads.findings.filter(function (f) { return f.checkId === "EC4"; });
    t.eq(ec4.length, 1, "exactly the invalid sample payload fires EC4");
    t.ok(ec4.length && /event-invalid\.json$/.test(ec4[0].file) && ec4[0].severity === "error",
      "the EC4 finding points at the violating payload at error severity");
    t.eq(withPayloads.payloadFiles, 2,
      "the contract file itself is never counted as a payload");

    var payloadOff = lib.scanFiles(Object.assign({ root: proj }, PATTERNS, {
      include: ["*.js"], exclude: []
    }));
    t.eq(payloadOff.findings.filter(function (f) { return f.checkId === "EC4"; }).length, 0,
      "no payloadContractFile configured — payload checks stay off");

    var schemaBad = lib.scanFiles(Object.assign({ root: proj }, PATTERNS, {
      include: ["*.js"], exclude: [],
      payloadContractFile: "contracts/event-samples.json",
      payloadGlobs: ["**/event-*.json"]
    }));
    t.ok(schemaBad.findings.some(function (f) { return f.checkId === "READ" && f.severity === "error"; }),
      "a non-schema payload contract is a loud READ error");

    return t.result();
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
