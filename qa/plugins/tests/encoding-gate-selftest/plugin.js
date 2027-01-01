"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/encoding-gate-selftest/plugin.js — encoding gate, pinned.

   Twelve load-bearing fixtures, inline: every check has a file that
   makes it fire, and every clean shape (4-byte emoji, empty file,
   plain UTF-8) stays clean. Severity is data: the shipped table
   defaults E3/E4 to warn.
   ───────────────────────────────────────────────────────────────────────────── */

var path = require("path");
var tassert = require("../_helpers/tassert.js");
var slotctx = require("../_helpers/slotctx.js");

module.exports = {
  name: "encoding-gate-selftest",
  kind: "test",
  version: "1.0.0",
  description: "Encoding-gate invariants: E1-E4 and E6 detection, byte-precise fixtures, severity data",
  requires: ["encoding-gate", "sandbox"],
  provides: [],

  init: function () { return {}; },

  run: function (ctx) {
    var t = tassert.start();
    var lib = ctx.services["encoding-gate"];
    var slot = slotctx.openSlot(ctx, "encoding-gate-selftest");

    var proj = path.join(slot, "proj");
    var B = Buffer;
    slotctx.writeFixtures(proj, {
      "clean.js": B.from("var x = \"hello world\";\n", "utf8"),
      "empty.js": B.alloc(0),
      "emoji.js": B.from("// valid 4-byte U+1F600: \uD83D\uDE00\n", "utf8"),
      "crlf.js": B.from("var a = 1;\r\nvar b = 2;\r\n", "binary"),
      "lonely-cr.js": B.from("var x = 1;\rvar y = 2;\r", "binary"),
      "bom-utf8.js": B.concat([B.from([0xef, 0xbb, 0xbf]), B.from("var c = 3;\n", "utf8")]),
      "bom-utf16le.js": B.from("ff fe 2f 2f 20 74 65 73 74".split(" ").map(function (h) { return parseInt(h, 16); })),
      "bom-utf16be.js": B.from("fe ff 2f 2f 20 74 65 73 74".split(" ").map(function (h) { return parseInt(h, 16); })),
      "invalid-lone-cont.js": B.from([0x22, 0x80, 0x22, 0x0a]),
      "invalid-overlong.js": B.from([0x2f, 0x2f, 0x20, 0xc0, 0x80, 0x0a]),
      "invalid-surrogate.js": B.from([0x2f, 0x2f, 0x20, 0xed, 0xa0, 0x80, 0x0a]),
      "invalid-truncated.js": B.from([0x2f, 0x2f, 0x20, 0xc2]),
      "cjk-han.js": B.from("// " + String.fromCharCode(0x8fd9, 0x91cc, 0x662f) + "\n", "utf8"),
      "fullwidth.js": B.from("// " + String.fromCharCode(0xff01) + String.fromCharCode(0xff1a) + "\n", "utf8")
    });

    var clean = lib.analyzeFile(path.join(proj, "clean.js"), "clean.js",
      { E1: "error", E2: "error", E3: "warn", E4: "warn", E6: "error" });
    t.eq(clean.length, 0, "plain UTF-8 + LF stays clean");

    var emoji = lib.analyzeFile(path.join(proj, "emoji.js"), "emoji.js",
      { E1: "error", E2: "error", E3: "warn", E4: "warn", E6: "error" });
    t.eq(emoji.length, 0, "valid 4-byte emoji stays clean");

    var empty = lib.analyzeFile(path.join(proj, "empty.js"), "empty.js",
      { E1: "error", E2: "error", E3: "warn", E4: "warn", E6: "error" });
    t.eq(empty.length, 0, "empty file stays clean");

    var crlf = lib.analyzeFile(path.join(proj, "crlf.js"), "crlf.js",
      { E1: "error", E2: "error", E3: "warn", E4: "warn", E6: "error" });
    t.eq(crlf.length, 1, "CRLF file produces exactly one finding");
    t.eq(crlf[0].checkId, "E3", "CRLF line endings fire E3");
    t.eq(crlf[0].severity, "warn", "the CRLF finding is warn by default (E3)");

    var lone = lib.analyzeFile(path.join(proj, "lonely-cr.js"), "lonely-cr.js",
      { E1: "error", E2: "error", E3: "warn", E4: "warn", E6: "error" });
    t.ok(lone.some(function (f) { return f.checkId === "E4"; }), "a lone CR fires E4");

    var bomU8 = lib.analyzeFile(path.join(proj, "bom-utf8.js"), "bom-utf8.js",
      { E1: "error", E2: "error", E3: "warn", E4: "warn", E6: "error" });
    t.ok(bomU8.some(function (f) { return f.checkId === "E7"; }), "a UTF-8 BOM fires E7 (tolerated, warn)");
    t.ok(!bomU8.some(function (f) { return f.checkId === "E2"; }), "a UTF-8 BOM never fires E2 (E2 is UTF-16 only)");
    t.eq(bomU8.filter(function (f) { return f.checkId === "E7"; })[0].severity, "warn",
      "the UTF-8 BOM finding is warn by default (E7)");

    var bomLe = lib.analyzeFile(path.join(proj, "bom-utf16le.js"), "bom-utf16le.js",
      { E1: "error", E2: "error", E3: "warn", E4: "warn", E6: "error" });
    t.ok(bomLe.some(function (f) { return f.checkId === "E2"; }), "a UTF-16LE BOM fires E2");
    t.ok(bomLe.some(function (f) { return f.checkId === "E1"; }), "UTF-16LE bytes are also invalid UTF-8 (E1)");

    [["invalid-lone-cont.js", "lone continuation byte"],
     ["invalid-overlong.js", "overlong encoding"],
     ["invalid-surrogate.js", "surrogate half"],
     ["invalid-truncated.js", "truncated sequence"]].forEach(function (pair) {
      var r = lib.analyzeFile(path.join(proj, pair[0]), pair[0],
        { E1: "error", E2: "error", E3: "warn", E4: "warn", E6: "error" });
      t.ok(r.some(function (f) { return f.checkId === "E1"; }), pair[1] + " fires E1");
    });

    var cjkOff = lib.analyzeFile(path.join(proj, "cjk-han.js"), "cjk-han.js",
      { E1: "error", E2: "error", E3: "warn", E4: "warn", E6: "off" });
    t.eq(cjkOff.length, 0, "CJK content stays clean with E6 off — CJK policy is opt-in governance");

    var cjkOn = lib.analyzeFile(path.join(proj, "cjk-han.js"), "cjk-han.js",
      { E1: "error", E2: "error", E3: "warn", E4: "warn", E6: "error" });
    t.ok(cjkOn.some(function (f) { return f.checkId === "E6" && f.line === 1; }),
      "the CJK line fires E6 when enabled");

    var fw = lib.analyzeFile(path.join(proj, "fullwidth.js"), "fullwidth.js",
      { E1: "error", E2: "error", E3: "warn", E4: "warn", E6: "error" });
    t.ok(fw.some(function (f) { return f.checkId === "E6"; }),
      "fullwidth punctuation fires E6 even without Han ideographs");

    /* E8/E9: structured-format syntax checks. The .fixture extension is the
       sniffed probe convention — content decides (first byte), so a
       quarantined JSON or XML payload is validated even without a data
       extension, and a prose fixture is never misparsed. */
    slotctx.writeFixtures(proj, {
      "good.json": B.from("{\"a\": [1, 2, 3]}\n", "utf8"),
      "good.jsonl": B.from("{\"a\": 1}\n\n{\"b\": 2}\n", "utf8"),
      "good.xml": B.from("<?xml version=\"1.0\"?>\n<!-- note -->\n<r a=\"1\"><b/><c>text &amp; more</c></r>\n", "utf8"),
      "bad.json": B.from("{\"broken\":\n", "utf8"),
      "bad.jsonl": B.from("{\"a\": 1}\nnot-json\n", "utf8"),
      "bad.xml": B.from("<root><item></root>\n", "utf8"),
      "probe.json.fixture": B.from("{\"probe\": true}\n", "utf8"),
      "probe.xml.fixture": B.from("<probe><a/></probe>\n", "utf8"),
      "probe.prose.fixture": B.from("plain prose payload\n", "utf8"),
      "deep.xml": B.from("<r>".repeat(300) + "</r>".repeat(300), "utf8")
    });
    var SV = { E1: "error", E2: "error", E3: "warn", E4: "warn", E6: "off" };
    var ST = { json: [".json"], jsonl: [".jsonl"], xml: [".xml"], sniff: [".fixture"] };

    t.eq(lib.analyzeFile(path.join(proj, "good.json"), "good.json", SV, ST).length, 0,
      "valid JSON stays clean under E8");
    t.eq(lib.analyzeFile(path.join(proj, "good.jsonl"), "good.jsonl", SV, ST).length, 0,
      "valid JSONL (blank lines skipped) stays clean under E8");
    t.eq(lib.analyzeFile(path.join(proj, "good.xml"), "good.xml", SV, ST).length, 0,
      "well-formed XML stays clean under E9");
    var badJson = lib.analyzeFile(path.join(proj, "bad.json"), "bad.json", SV, ST);
    t.ok(badJson.some(function (f) { return f.checkId === "E8" && f.severity === "error"; }),
      "malformed JSON fires E8 at error severity");
    var badJsonl = lib.analyzeFile(path.join(proj, "bad.jsonl"), "bad.jsonl", SV, ST);
    t.ok(badJsonl.some(function (f) { return f.checkId === "E8" && f.line === 2; }),
      "a bad JSONL line is reported at its own line");
    var badXml = lib.analyzeFile(path.join(proj, "bad.xml"), "bad.xml", SV, ST);
    t.ok(badXml.some(function (f) { return f.checkId === "E9" && f.severity === "error"; }),
      "mismatched XML end tags fire E9 at error severity");
    var probeJson = lib.analyzeFile(path.join(proj, "probe.json.fixture"), "probe.json.fixture", SV, ST);
    t.eq(probeJson.length, 0, "a sniffed JSON probe payload parses clean");
    var probeXml = lib.analyzeFile(path.join(proj, "probe.xml.fixture"), "probe.xml.fixture", SV, ST);
    t.eq(probeXml.length, 0, "a sniffed XML probe payload parses clean");
    t.eq(lib.analyzeFile(path.join(proj, "probe.prose.fixture"), "probe.prose.fixture", SV, ST).length, 0,
      "a prose probe payload is never misparsed");
    t.ok(lib.analyzeFile(path.join(proj, "deep.xml"), "deep.xml", SV, ST).some(function (f) {
      return f.checkId === "E9";
    }), "XML nesting past the depth cap fires E9 (bounded, no unbounded recursion)");

    return t.result();
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
