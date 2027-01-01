"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/bin/sequence.js — the execution-order view for the dashboard.

   Renders the pipeline execution order exactly as the harness planned it
   (core/harness.js prepare() — kindOrder, priority, requires — served by
   GET /api/sequence). This file is the representation of that order in
   the dashboard: numbered plan rows with kind badges, priorities, and
   requirement edges, plus the honest skip list with reasons. It never
   computes an order of its own — the harness owns the sequence; the view
   only draws it.
   ───────────────────────────────────────────────────────────────────────────── */

(function () {
  function el(tag, text, cls) {
    var node = document.createElement(tag);
    if (text !== undefined && text !== null) node.textContent = String(text);
    if (cls) node.className = cls;
    return node;
  }

  function table(heads, rows) {
    var t = document.createElement("table");
    var tr = document.createElement("tr");
    heads.forEach(function (h) {
      var th = el("th", h.label);
      if (h.cls) th.className = h.cls;
      tr.appendChild(th);
    });
    t.appendChild(tr);
    rows.forEach(function (cells) {
      var r = document.createElement("tr");
      cells.forEach(function (cell, i) {
        var td = cell && cell.node ? cell.node : el("td", cell);
        if (heads[i] && heads[i].cls) td.className = heads[i].cls;
        r.appendChild(td);
      });
      t.appendChild(r);
    });
    return t;
  }

  /* data: {sequence: [{order, name, kind, priority, requires}], skipped: [...]} */
  function render(container, data) {
    container.textContent = "";
    if (!data || !Array.isArray(data.sequence)) {
      container.appendChild(el("p", "sequence unavailable (harness refused to prepare)", "warn"));
      return;
    }
    var seq = data.sequence;
    if (!seq.length) {
      container.appendChild(el("p", "no active plugins in the plan", "warn"));
      return;
    }
    var heads = [
      { label: "#" }, { label: "plugin" }, { label: "kind" },
      { label: "priority", cls: "num" }, { label: "requires" }
    ];
    var rows = seq.map(function (p) {
      return [
        String(p.order),
        p.name,
        p.kind,
        String(p.priority),
        (p.requires && p.requires.length) ? p.requires.join(", ") : "-"
      ];
    });
    container.appendChild(el("p", seq.length + " active plugin(s) — deterministic order " +
      "(kind, then priority, then name); cycles would refuse to run.", "muted"));
    container.appendChild(table(heads, rows));
    var skipped = (data.skipped || []).slice().sort(function (a, b) {
      return a.name < b.name ? -1 : (a.name > b.name ? 1 : 0);
    });
    if (skipped.length) {
      container.appendChild(el("p", "skipped (" + skipped.length + "):", "warn"));
      container.appendChild(table(
        [{ label: "plugin" }, { label: "kind" }, { label: "reason" }],
        skipped.map(function (s) { return [s.name, s.kind, s.reason]; })
      ));
    }
  }

  window.qaSequence = { render: render };
}());
