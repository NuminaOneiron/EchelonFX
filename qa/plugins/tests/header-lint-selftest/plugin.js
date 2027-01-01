"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/plugins/tests/header-lint-selftest/plugin.js — header-lint, pinned.

   Every check class fires on an inline fixture and every accepted shape
   stays clean: shebang and allowed-prefix skipping, the path acceptance
   list (backslash variant, basename), the description-line rules (a
   basename line carrying more text counts; bare basenames, pure
   full-width rulers, and dashed section dividers never do), JSDoc star
   stripping, and severity data.
   ───────────────────────────────────────────────────────────────────────────── */

var tassert = require("../_helpers/tassert.js");
var lib = require("../../tools/header-lint/lib.js");

var PANEL = "qa/src/widgets/panel.js";

function analyze(content, extra) {
  var call = { file: PANEL, content: content };
  if (extra) {
    Object.keys(extra).forEach(function (k) { call[k] = extra[k]; });
  }
  return lib.analyzeContent(call);
}

module.exports = {
  name: "header-lint-selftest",
  kind: "test",
  version: "1.1.0",
  description: "Header-lint invariants: HL2-HL6 classes, prefix/shebang skips, path acceptance, severity data",
  requires: ["header-lint"],
  provides: [],

  init: function () { return {}; },

  run: function () {
    var t = tassert.start();

    var clean = analyze([
      "/*",
      "qa/src/widgets/panel.js — renders the widget panel.",
      "",
      "Draws the panel chrome and wires the toolbar buttons.",
      "*/",
      "var panel = 1;"
    ].join("\n"));
    t.eq(clean.length, 0, "a header with the path plus a description line is clean");

    var hl2 = analyze("// widget panel implementation\nvar panel = 1;\n");
    t.ok(hl2.length === 1 && hl2[0].checkId === "HL2" && hl2[0].line === 1 &&
      hl2[0].symbol === "panel.js" && hl2[0].type === "header-lint" &&
      hl2[0].verdict === "style-violation",
      "a // first line is HL2 with the standard finding shape");

    var hl3 = analyze("var panel = 1;\nvar other = 2;\n");
    t.ok(hl3.length === 1 && hl3[0].checkId === "HL3",
      "code with no header at all is HL3");

    var hl4 = analyze("/*\nDraws the instrument cluster view.\n*/\nvar panel = 1;\n");
    t.ok(hl4.length === 1 && hl4[0].checkId === "HL4",
      "a header that never mentions the path or basename is HL4");
    t.ok(hl4[0].evidence.indexOf(PANEL) !== -1,
      "the HL4 evidence carries the expected path");

    var terse = analyze("/*\nqa/src/widgets/panel.js\nbrief\n*/\nvar panel = 1;\n");
    t.ok(terse.length === 1 && terse[0].checkId === "HL5",
      "a non-path line shorter than minContentLen leaves no description");

    var pathOnly = analyze("/*\nqa/src/widgets/panel.js\n*/\nvar panel = 1;\n");
    t.eq(pathOnly.length, 1, "a path-only header is still missing a description");

    var todo = analyze(
      "/*\nqa/src/widgets/panel.js — renders the panel.\nTODO: finish the toolbar wiring\n*/\n");
    t.ok(todo.length === 1 && todo[0].checkId === "HL6" &&
      todo[0].evidence.indexOf("TODO") !== -1,
      "a TODO line in the header fires HL6 naming the marker");

    var fixme = analyze(
      "/*\nqa/src/widgets/panel.js — renders the panel.\nFIXME: the resize path drifts\n*/\n");
    t.ok(fixme.length === 1 && fixme[0].evidence.indexOf("FIXME") !== -1,
      "a FIXME line in the header fires HL6 too");

    var shebang = analyze([
      "#!/usr/bin/env node",
      "/*",
      "qa/src/widgets/panel.js — renders the widget panel.",
      "Draws the panel chrome and wires the toolbar buttons.",
      "*/"
    ].join("\n"));
    t.eq(shebang.length, 0, "one leading shebang line is skipped");

    var strict = analyze([
      "\"use strict\";",
      "/*",
      "qa/src/widgets/panel.js — renders the widget panel.",
      "Draws the panel chrome and wires the toolbar buttons.",
      "*/"
    ].join("\n"));
    t.eq(strict.length, 0, "an allowed prefix line is skipped before the header");

    var strictOdd = analyze([
      "\"use strict\";",
      "/*",
      "qa/src/widgets/panel.js — renders the widget panel.",
      "Draws the panel chrome and wires the toolbar buttons.",
      "*/"
    ].join("\n"), { allowedPrefixes: [] });
    t.ok(strictOdd.length === 1 && strictOdd[0].checkId === "HL3",
      "a prefix line outside allowedPrefixes leaves no header");

    var backslash = analyze([
      "/*",
      "qa\\src\\widgets\\panel.js — renders the widget panel.",
      "Draws the panel chrome and wires the toolbar buttons.",
      "*/"
    ].join("\n"));
    t.eq(backslash.length, 0, "the backslash path variant satisfies the path check");

    var basename = analyze(
      "/*\npanel.js\nDraws the panel chrome and wires the toolbar.\n*/\n");
    t.eq(basename.length, 0, "the basename with extension satisfies the path check");

    var divider = analyze("/*\nqa/src/widgets/panel.js\n── Configuration ──\n*/\n");
    t.ok(divider.length === 1 && divider[0].checkId === "HL5",
      "full-width section dividers never count as descriptions");

    /* The PURE divider (dashes only, no trailing space) is furniture too —
       long enough to pass minContentLen, it must still leave HL5 firing
       (the old ruler-with-content rule alone counted it as the purpose). */
    var ruler = analyze("/*\nqa/src/widgets/panel.js\n────────────────────\n*/\n");
    t.ok(ruler.length === 1 && ruler[0].checkId === "HL5",
      "a pure full-width divider (no trailing space) never counts as the description");

    var jsdoc = analyze([
      "/**",
      " * qa/src/widgets/panel.js — renders the widget panel.",
      " * Draws the panel chrome and wires the toolbar buttons.",
      " */"
    ].join("\n"));
    t.eq(jsdoc.length, 0, "a JSDoc-starred header extracts with stars stripped");

    var inline = analyze("/*\npanel.js — renders the panel with a toolbar.\n*/\n");
    t.eq(inline.length, 0, "a basename line carrying more text is a description");

    var downgraded = analyze("/*\nqa/src/widgets/panel.js\n*/\nvar panel = 1;\n",
      { severities: { HL5: "warn" } });
    t.eq(downgraded[0].severity, "warn", "severities are data (HL5 downgraded to warn)");

    return t.result();
  }
};

if (require.main === module) {
  require("../../../core/cli.js").standalone(module.exports, __dirname);
}
