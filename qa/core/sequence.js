"use strict";
/* ─────────────────────────────────────────────────────────────────────────────
   qa/core/sequence.js — precise, deterministic execution sequencing.

   Two concerns live here:

   resolveSkips — a disabled plugin is skipped with a reason, and so is every
   plugin that (transitively) requires it; a requirement naming a plugin that
   does not exist at all is a hard error (broken wiring must refuse to run,
   never limp). Skip reasons chain so the report always explains WHY.

   planOrder — Kahn's algorithm over the requires graph. Among ready plugins
   the pick order is kindOrder rank first (tools before tests by default),
   then priority ascending, then name ascending. Discovery order on disk
   therefore never influences the plan: the same plugin set always plans
   byte-identically, and a dependency cycle is reported as a path, not a set.
   ───────────────────────────────────────────────────────────────────────────── */

/* plugins: [{name, kind, priority, requires, enabled}]. Requires must name
   plugins present in the set (enabled or not). */
function resolveSkips(plugins) {
  var byName = {};
  plugins.forEach(function (p) { byName[p.name] = p; });
  var errors = [];
  plugins.forEach(function (p) {
    (p.requires || []).forEach(function (r) {
      if (!byName[r]) errors.push('plugin "' + p.name + '" requires unknown plugin "' + r + '"');
    });
  });
  if (errors.length) return { ok: false, errors: errors };
  var status = {};
  plugins.forEach(function (p) {
    status[p.name] = p.enabled
      ? { skipped: false, reason: null }
      : { skipped: true, reason: "disabled by configuration" };
  });
  var changed = true;
  while (changed) {
    changed = false;
    plugins.forEach(function (p) {
      if (status[p.name].skipped) return;
      var reqs = p.requires || [];
      for (var i = 0; i < reqs.length; i++) {
        var r = reqs[i];
        if (status[r].skipped) {
          status[p.name] = { skipped: true, reason: 'requirement "' + r + '" unavailable (' + status[r].reason + ")" };
          changed = true;
          break;
        }
      }
    });
  }
  return { ok: true, status: status };
}

/* plugins: [{name, kind, priority, requires}]. kindOrder: e.g. ["tool","test"]. */
function planOrder(plugins, kindOrder) {
  var kinds = kindOrder && kindOrder.length ? kindOrder : ["tool", "test"];
  var byName = {};
  plugins.forEach(function (p) { byName[p.name] = p; });
  var emitted = {};
  var remaining = plugins.map(function (p) { return p.name; });
  var order = [];
  while (remaining.length) {
    var ready = [];
    for (var i = 0; i < remaining.length; i++) {
      var cand = byName[remaining[i]];
      var satisfied = true;
      var reqs = cand.requires || [];
      for (var j = 0; j < reqs.length; j++) {
        if (!emitted[reqs[j]]) { satisfied = false; break; }
      }
      if (satisfied) ready.push(cand);
    }
    if (!ready.length) {
      var cycle = findCycle(remaining, byName);
      return { ok: false, error: "dependency cycle: " + cycle.join(" -> ") };
    }
    ready.sort(function (a, b) { return comparePlugins(a, b, kinds); });
    var pick = ready[0];
    order.push(pick);
    emitted[pick.name] = true;
    remaining = remaining.filter(function (n) { return n !== pick.name; });
  }
  return { ok: true, order: order };
}

/* The canonical plugin pick order as one comparator — the same ordering
   the sequencer uses among ready plugins (kindOrder rank, priority
   ascending, name ascending). Every surface that presents plugins in
   harness order (the CLI list, the dashboard inventory) sorts through
   THIS function, so what a human reads always matches what a run plans. */
function comparePlugins(a, b, kindOrder) {
  var kinds = kindOrder && kindOrder.length ? kindOrder : ["tool", "test"];
  function kindRank(kind) {
    var i = kinds.indexOf(kind);
    return i === -1 ? kinds.length : i;
  }
  var d = kindRank(a.kind) - kindRank(b.kind);
  if (d !== 0) return d;
  d = a.priority - b.priority;
  if (d !== 0) return d;
  return a.name < b.name ? -1 : (a.name > b.name ? 1 : 0);
}

/* Walk requires edges (restricted to "names") until a node repeats. */
function findCycle(names, byName) {
  var seen = {};
  var cur = names[0];
  var trail = [];
  while (cur && !seen[cur]) {
    seen[cur] = true;
    trail.push(cur);
    var nexts = (byName[cur].requires || []).filter(function (r) { return names.indexOf(r) !== -1; });
    cur = nexts.length ? nexts[0] : null;
  }
  if (cur && seen[cur]) {
    return trail.slice(trail.indexOf(cur)).concat([cur]);
  }
  return trail;
}

module.exports = {
  resolveSkips: resolveSkips,
  planOrder: planOrder,
  comparePlugins: comparePlugins
};
