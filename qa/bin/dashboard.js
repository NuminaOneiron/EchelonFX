"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/bin/dashboard.js — the dashboard client app.

   Tabs: sequence (rendered by sequence.js) · tools · tests · runs · log.
   Data comes from the dashboard server's API: the plugin inventory is
   auto-listed from the harness's own discovery (no hardcoded tool names),
   the sequence is the harness's own plan, runs are the persisted JSON run
   reports, and the log pane is the SSE tail of the newest run log. The
   "run verify" button POSTs /api/run; the run lifecycle arrives as SSE
   events. Vanilla JS, zero dependencies, works in every modern browser.
   ───────────────────────────────────────────────────────────────────────────── */

(function () {
  function el(tag, text, cls) {
    var node = document.createElement(tag);
    if (text !== undefined && text !== null) node.textContent = String(text);
    if (cls) node.className = cls;
    return node;
  }

  function getJson(url) {
    return fetch(url).then(function (r) {
      if (!r.ok) {
        var e = new Error("GET " + url + " -> " + r.status);
        e.status = r.status;
        throw e;
      }
      return r.json();
    });
  }

  /* ── Tabs (hash-addressed, keyboard-free simple state) ─────────────────── */

  var TABS = ["sequence", "tools", "tests", "runs", "log"];

  function activateTab(name) {
    if (TABS.indexOf(name) === -1) name = "sequence";
    Array.prototype.forEach.call(document.querySelectorAll("nav button"), function (b) {
      b.className = b.getAttribute("data-tab") === name ? "active" : "";
    });
    Array.prototype.forEach.call(document.querySelectorAll("main section"), function (s) {
      s.className = s.id === "tab-" + name ? "active" : "";
    });
    if (location.hash !== "#" + name) location.hash = "#" + name;
  }

  Array.prototype.forEach.call(document.querySelectorAll("nav button"), function (b) {
    b.addEventListener("click", function () { activateTab(b.getAttribute("data-tab")); });
  });
  window.addEventListener("hashchange", function () {
    activateTab(location.hash.replace(/^#/, ""));
  });

  /* ── Health line ────────────────────────────────────────────────────────── */

  function refreshHealth() {
    getJson("/api/health").then(function (h) {
      var bits = [
        h.runs + " report(s)",
        "up " + Math.round(h.uptimeMs / 1000) + "s",
        h.sseClients + " sse",
        h.runActive ? "run ACTIVE" : "idle"
      ];
      var node = document.getElementById("health");
      node.textContent = " · " + bits.join(" · ");
      node.className = h.runActive ? "warn" : "muted";
    }).catch(function () { /* next poll retries */ });
  }

  /* ── Sequence tab ───────────────────────────────────────────────────────── */

  function refreshSequence() {
    getJson("/api/sequence").then(function (data) {
      window.qaSequence.render(document.getElementById("sequence"), data);
    }).catch(function (e) {
      document.getElementById("sequence").textContent =
        "sequence unavailable: " + e.message;
    });
  }

  /* ── Tools / tests tabs (auto-listed inventory) ─────────────────────────── */

  function pluginTable(rows) {
    var t = document.createElement("table");
    var tr = document.createElement("tr");
    ["plugin", "version", "priority", "state", "requires", "description"].forEach(function (h) {
      var th = el("th", h);
      if (h === "priority") th.className = "num";
      tr.appendChild(th);
    });
    t.appendChild(tr);
    rows.forEach(function (p) {
      var r = document.createElement("tr");
      r.appendChild(el("td", p.name));
      r.appendChild(el("td", p.version));
      var pri = el("td", String(p.priority), "num");
      r.appendChild(pri);
      var state = el("td", p.active ? "active" : "skip", p.active ? "on" : "off");
      if (!p.active && p.skipReason) state.title = p.skipReason;
      r.appendChild(state);
      r.appendChild(el("td", (p.requires && p.requires.length) ? p.requires.join(", ") : "-"));
      r.appendChild(el("td", p.description));
      t.appendChild(r);
    });
    return t;
  }

  function refreshPlugins() {
    getJson("/api/plugins").then(function (data) {
      var tools = document.getElementById("tools");
      var tests = document.getElementById("tests");
      tools.textContent = "";
      tests.textContent = "";
      tools.appendChild(el("p", data.tools.length + " tool(s) — discovered from the plugins folder", "muted"));
      tools.appendChild(pluginTable(data.tools));
      tests.appendChild(el("p", data.tests.length + " test(s) — discovered from the plugins folder", "muted"));
      tests.appendChild(pluginTable(data.tests));
    }).catch(function (e) {
      document.getElementById("tools").textContent = "inventory unavailable: " + e.message;
    });
  }

  /* ── Runs tab ───────────────────────────────────────────────────────────── */

  var selectedRun = null;

  function refreshRuns() {
    getJson("/api/runs").then(function (list) {
      var runsEl = document.getElementById("runs");
      runsEl.textContent = "";
      if (!list.length) {
        runsEl.appendChild(el("li", "(no run reports yet)"));
        return;
      }
      list.forEach(function (x, i) {
        var li = el("li", x.file + "  " + Math.round(x.bytes / 1024) + " KB");
        if (x.file === selectedRun) li.className = "active";
        li.addEventListener("click", function () {
          selectedRun = x.file;
          Array.prototype.forEach.call(runsEl.children, function (c) { c.className = ""; });
          li.className = "active";
          loadReport(x.file);
        });
        runsEl.appendChild(li);
        if (i === 0 && !selectedRun) {
          selectedRun = x.file;
          li.className = "active";
          loadReport(x.file);
        }
      });
    }).catch(function (e) {
      document.getElementById("runs").textContent = "runs unavailable: " + e.message;
    });
  }

  function loadReport(file) {
    getJson("/api/runs/" + file).then(function (report) {
      document.getElementById("report").textContent = JSON.stringify(report, null, 2);
    }).catch(function (e) {
      document.getElementById("report").textContent = "report unavailable: " + e.message;
    });
  }

  /* ── Log tab (SSE) ──────────────────────────────────────────────────────── */

  var logEl = document.getElementById("log");
  var es = new EventSource("/api/events");
  es.addEventListener("hello", function () {
    logEl.textContent = "";
  });
  es.addEventListener("log", function (ev) {
    var d = JSON.parse(ev.data);
    logEl.textContent += d.text;
    logEl.scrollTop = logEl.scrollHeight;
  });
  es.addEventListener("run-start", function (ev) {
    var d = JSON.parse(ev.data);
    logEl.textContent += "\n— run started " + d.startedAt +
      (d.label ? " (label: " + d.label + ")" : "") + " —\n";
    setRunButton(true);
  });
  es.addEventListener("run-finish", function (ev) {
    var d = JSON.parse(ev.data);
    logEl.textContent += "\n— run finished exit " + d.exitCode + " —\n";
    if (d.outputTail) logEl.textContent += d.outputTail;
    logEl.scrollTop = logEl.scrollHeight;
    setRunButton(false);
    refreshHealth();
    refreshRuns();
  });

  /* ── The run button ─────────────────────────────────────────────────────── */

  var runBtn = document.getElementById("runBtn");
  function setRunButton(active) {
    runBtn.disabled = !!active;
    runBtn.textContent = active ? "run active…" : "run verify";
  }
  runBtn.addEventListener("click", function () {
    fetch("/api/run", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ label: "dashboard" })
    }).then(function (r) { return r.json(); }).then(function (result) {
      if (!result.ok) setRunButton(false);
    }).catch(function () { setRunButton(false); });
  });

  /* ── Boot + polling ─────────────────────────────────────────────────────── */

  activateTab(location.hash.replace(/^#/, "") || "sequence");
  refreshHealth();
  refreshSequence();
  refreshPlugins();
  refreshRuns();
  setInterval(refreshHealth, 5000);
  setInterval(refreshRuns, 10000);
}());
