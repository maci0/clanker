// Vanilla, no bundler. Execution-graph layout via d3-dag Sugiyama.
// Imported lazily by features/runs.js, the only caller. Imports only loadD3.
import { loadD3 } from "../core/vendor.js";
import { fmtInt, fmtBytes, fmtUnit, fmtMs, fmtPct, searchFold, plural } from "../core/utils.js";

/* The run graph's shapes, as Tailwind utilities over the cabinet tokens
   (ui/app/tailwind.src.css). An element is addressed by a data attribute rather
   than by a class: the class says how it looks, the attribute says what it is,
   so a restyle cannot break a selector. */
var STOP_CLASS = "absolute rounded-plate border border-dashed border-danger px-3 py-2 font-mono text-sm text-danger";
var NODE_CLASS = "group absolute min-h-[auto] cursor-pointer rounded-plate border border-border bg-surface px-3 py-2 text-left font-mono text-sm font-normal text-inherit shadow-[var(--lift-low)] hover:border-accent focus-visible:outline-2 focus-visible:outline-accent focus-visible:outline-offset-2 data-[kind=llm]:border-accent data-[kind=tool]:border-ok data-[kind=final]:border-fg data-[kind=final]:bg-surface-2 data-[kind=final]:font-bold data-[ok=false]:border-2 data-[ok=false]:border-danger data-[selected=true]:outline-2 data-[selected=true]:outline-accent data-[selected=true]:outline-offset-1 data-[match=true]:outline-2 data-[match=true]:outline-warn data-[match=true]:outline-offset-2 data-[jump=true]:shadow-[var(--ring),var(--lift-low)] data-[highlight=true]:z-1 data-[highlight=true]:border-accent! data-[highlight=true]:shadow-[var(--ring)] data-[slowest=true]:border-warn";
var KIND_CLASS = "mb-px flex items-center gap-1 font-sans text-sm text-fg-muted group-data-[kind=llm]:text-accent-text group-data-[kind=tool]:text-ok group-data-[ok=false]:text-danger";
var LABEL_CLASS = "block overflow-hidden text-ellipsis whitespace-nowrap pr-6 text-fg group-data-[jump=true]:after:font-bold group-data-[jump=true]:after:text-accent-text group-data-[jump=true]:after:content-['_↗']";
var DURATION_CLASS = "absolute right-1.5 top-1 rounded-capsule border border-rule bg-surface-2 px-1.5 font-mono text-2xs font-semibold leading-snug text-fg-muted data-[slowest=true]:border-warn data-[slowest=true]:bg-[color-mix(in_srgb,var(--warn)_12%,var(--surface-2))] data-[slowest=true]:text-warn-text";
var METRICS_CLASS = "mt-px block font-mono text-sm tabular-nums text-fg-muted";
var BAR_CLASS = "mt-1 block h-[3px] overflow-hidden rounded-plate-sm bg-rule";
var BAR_FILL_CLASS = "block h-full bg-accent group-data-[kind=tool]:bg-ok-fill";
var ITER_TAG_CLASS = "absolute flex h-[1.4rem] w-[1.4rem] items-center justify-center rounded-full border border-dashed border-rule font-mono text-sm text-fg-muted";
var EDGES_CLASS = "pointer-events-none absolute left-0 top-0";
var EDGE_CLASS = "fill-none stroke-border stroke-[1.5] forced-colors:stroke-[CanvasText] data-[highlight=true]:stroke-2 data-[highlight=true]:stroke-accent data-[highlight=true]:[stroke-opacity:1]";


export function metricsFor(n) {
  if (n.kind === "llm") return fmtInt(n.prompt_tokens) + "/" + fmtInt(n.completion_tokens) + " tok \u00b7 " + fmtMs(n.duration_ms);
  if (n.kind === "tool") return fmtBytes(n.result_bytes) + " \u00b7 " + fmtMs(n.duration_ms);
  // A check node's metric is its verdict, which is the same mark the CLI
  // renderer writes (`tools/zig/graph.zig`); a decision node carries the
  // answer the human gave, not a byte count.
  if (n.kind === "check") return n.ok ? "pass" : "FAIL";
  if (n.kind === "decision") return "answered by hand";
  return "answer " + fmtUnit(n.result_bytes, "byte");
}

export function buildStages(nodes) {
  var stages = [];
  var final = null;
  nodes.forEach(function (n) {
    if (n.kind === "llm") stages.push({ iteration: n.iteration, llm: n, tools: [] });
    // A verdict and an answered ask are steps of the iteration that produced
    // them, exactly as the tool call beside them is; dropping them because
    // they are neither `tool` nor `final` hid a failed gate from the run graph
    // while the CLI renderer printed it.
    else if ((n.kind === "tool" || n.kind === "check" || n.kind === "decision") && stages.length) stages[stages.length - 1].tools.push(n);
    else if (n.kind === "final") final = n;
  });
  return { stages, final };
}

/* Where a run spent its time: the total of every step's own duration, and the
   one step that took the most of it.

   The total is a sum of the recorded steps, not the run's wall clock. Tools in
   the same iteration run in parallel, so the sum can exceed the wall clock, and
   the number worth acting on is a step's share of the work rather than of the
   elapsed time. `slowest` is null for a run whose steps are all untimed. */
export function graphTotals(built) {
  var total = 0;
  var slowest = null;
  var slowestKind = "";
  var timed = 0;
  var consider = function (node, kind) {
    var ms = node && node.duration_ms;
    if (typeof ms !== "number" || !(ms > 0)) return;
    total += ms;
    timed += 1;
    if (!slowest || ms > slowest.duration_ms) { slowest = node; slowestKind = kind; }
  };
  built.stages.forEach(function (stage) {
    consider(stage.llm, "model call");
    stage.tools.forEach(function (t) { consider(t, "tool"); });
  });
  if (built.final) consider(built.final, "final answer");
  return { total, slowest, slowestKind, timed };
}

/* A step is worth pointing at only when there is another one to compare it
   with, and when it actually dominates: on two evenly matched steps "slowest"
   is noise rather than a finding. */
export function slowestWorthNaming(totals) {
  if (!totals.slowest || totals.timed < 2) return null;
  if (totals.slowest.duration_ms / totals.total < 0.4) return null;
  return totals.slowest;
}

export function graphSummaryText(built) {
  var parts = ["Execution graph:"];
  // The list holds the iteration's tool calls and, beside them, the verdict a
  // check tool returned and an answered ask, so each step names its own kind
  // rather than being counted as a tool call.
  function stepName(t) {
    var kind = t.kind === "check" ? "check" : t.kind === "decision" ? "question" : "tool";
    return kind + " " + (t.label || "");
  }
  built.stages.forEach(function (stage) {
    var seg = "iteration " + stage.iteration + " called the model";
    var tools = stage.tools;
    if (tools.length) {
      seg += ", then ran " + plural(tools.length, { one: "tool", other: "tools" }) +
        (tools.length > 1 ? " in parallel" : "") +
        " (" + tools.map(stepName).join(", ") + ")";
    }
    parts.push(seg + ".");
  });
  parts.push(built.final ? "The run ended with a final answer." : "The run ended without a final answer.");
  var totals = graphTotals(built);
  var worth = slowestWorthNaming(totals);
  if (worth) {
    parts.push("The slowest step was the " + totals.slowestKind + " " + (worth.label || worth.detail || "") +
      " at " + fmtMs(worth.duration_ms) + ", " + fmtPct(worth.duration_ms / totals.total * 100, 0) +
      " of the " + fmtMs(totals.total) + " the steps took together.");
  } else if (totals.total) {
    parts.push("The steps took " + fmtMs(totals.total) + " together, none of them dominating.");
  }
  return parts.join(" ");
}

/* Every entry carries the iteration it belongs to, not only the llm node that
   opened it: a tool call happens *within* an iteration, and the answer closes
   the last one. The graph writes this onto each node as `data-iter`, which the
   iteration scrubber and the breadcrumb chips both read — with it missing on
   tools, `String(undefined)` reached the attribute and the scrubber skipped
   every tool call it was asked to dim. */
export function toDagInput(built) {
  var data = [];
  var parents = [];
  var lastIteration = null;
  built.stages.forEach(function (stage) {
    var llmId = "n" + data.length;
    lastIteration = stage.iteration;
    data.push({ id: llmId, parentIds: parents, kind: "llm", node: stage.llm, iteration: stage.iteration });
    if (stage.tools.length) {
      parents = stage.tools.map(function (tn) {
        var tid = "n" + data.length;
        // The step's own kind, like `stage.llm`'s: a verdict or an answered
        // ask is not a tool call, and stamping "tool" on it is what the
        // `kind` filter and the node's own styling key off.
        data.push({ id: tid, parentIds: [llmId], kind: tn.kind || "tool", node: tn, iteration: stage.iteration });
        return tid;
      });
    } else {
      parents = [llmId];
    }
  });
  if (data.length) {
    data.push(built.final
      ? { id: "n" + data.length, parentIds: parents, kind: "final", node: built.final, iteration: lastIteration }
      : { id: "n" + data.length, parentIds: parents, kind: "incomplete", node: null, iteration: lastIteration });
  }
  return data;
}

function buildIncompleteNode(nodeW) {
  var stop = document.createElement("div");
  stop.className = STOP_CLASS;
  stop.dataset.runNode = "";
  stop.style.width = nodeW + "px";
  stop.textContent = "did not finish";
  var why = document.createElement("span");
  why.className = "sr-only";
  why.textContent = ": the run ended without a final answer, most likely hitting the iteration limit or the token budget.";
  stop.appendChild(why);
  return stop;
}

/* `opts.slowest` is the node graphTotals picked out, when it is worth naming.
   The mark is not a colour: the duration badge says "slowest" in words next to
   the number, and the button's own accessible name says it too. */
export function buildNodeBox(d, slowest, nodeW, opts) {
  var kind = d.kind, node = d.node;
  var isSlowest = !!(opts && opts.slowest && opts.slowest === node);
  var box = document.createElement("button");
  box.type = "button";
  box.className = NODE_CLASS;
  box.dataset.runNode = "";
  box.dataset.kind = kind;
  if (node.ok === false) box.dataset.ok = "false";
  if (/\[subagent run:\s*sub-\d+\]/.test(node.output || node.detail || "")) box.dataset.jump = "true";
  box.style.width = nodeW + "px";
  var kindEl = document.createElement("span");
  kindEl.className = KIND_CLASS;
  kindEl.textContent = kind;
  box.appendChild(kindEl);
  var label = document.createElement("span");
  label.className = LABEL_CLASS;
  // Trello/Slack-style: surface file refs + parent→child link inline on the card
  var jumpRe = /\[subagent run:\s*(sub-\d+)\]/;
  var jm = (node.output || node.detail || "").match(jumpRe);
  if (jm) {
    label.textContent = (node.label || node.detail || kind) + "  ↗ " + jm[1].slice(0, 10);
    label.title = (node.label || "") + (node.detail ? " · " + node.detail : "") + " (has sub-run " + jm[1] + ", open from detail)";
  } else {
    label.textContent = node.label || node.detail || kind;
    label.title = label.textContent;
  }
  // Kimi/Codex: if tool output names a source file, hint it under the metrics line
  var fileHint = null;
  var fm = (node.detail || node.label || "").match(/([a-zA-Z0-9_\-]+\.(?:zig|ts|js|py|rs|go|md))/);
  if (!fm && node.output) fm = node.output.slice(0, 600).match(/([a-zA-Z0-9_\-]+\.(?:zig|ts|js|py|rs|go|md))/);
  if (fm) fileHint = fm[1];
  box.appendChild(label);
  // Show truncated duration on the card itself as a small badge
  if (node.duration_ms) {
    var dur = document.createElement("span");
    dur.className = DURATION_CLASS;
    dur.textContent = fmtMs(node.duration_ms);
    if (isSlowest) dur.dataset.slowest = "true";
    dur.setAttribute("aria-hidden", "true");
    box.appendChild(dur);
  }
  if (isSlowest) box.dataset.slowest = "true";
  var metrics = document.createElement("span");
  metrics.className = METRICS_CLASS;
  metrics.textContent = metricsFor(node) + (fileHint ? " · " + fileHint : "") + (isSlowest ? " · slowest step" : "");
  box.appendChild(metrics);
  if (kind !== "final") {
    var bar = document.createElement("span");
    bar.className = BAR_CLASS;
    var barFill = document.createElement("span");
    barFill.className = BAR_FILL_CLASS;
    // `slowest` is the node object, so dividing by it divided by
    // "[object Object]" and every bar got `width: NaN%`, which the browser
    // drops: the bar never rendered at all. Divide by its duration, and when
    // no step is worth naming there is no scale to share, so the fill keeps
    // its minimum width rather than asking for a division by nothing.
    var scale = slowest ? slowest.duration_ms : 0;
    barFill.style.width = (scale > 0 ? Math.max(2, Math.round((node.duration_ms || 0) / scale * 100)) : 2) + "%";
    bar.appendChild(barFill);
    box.appendChild(bar);
  }
  box.setAttribute("data-label", node.label || node.detail || kind);
  box.setAttribute("aria-label", (node.ok === false ? "failed " : "") + kind + " " + (node.label || "") + ", " + metricsFor(node) +
    (isSlowest ? ", the slowest step of this run" : "") + ". Activate to read its recorded output.");
  return box;
}

export function layoutGraph(canvas, built, slowest, opts) {
  opts = opts || {};
  var onSelect = opts.onSelect || function () {};
  var statusEl = opts.statusEl || null;
  var minimap = opts.minimap || null;
  var searchQuery = searchFold((opts.searchQuery || "").trim());
  var kindFilter = searchFold((opts.kindFilter || "").trim());
  var nodeW = 152, hGap = 32, vGap = 48, pad = 14;
  var tagPad = 42;
  var containerW = canvas.clientWidth || (canvas.parentElement && canvas.parentElement.clientWidth) || 320;
  // Re-layouts (search/filter redraws) must not stack on the previous render:
  // drop prior nodes, iter tags, edges and error text; leave the minimap alone.
  canvas.querySelectorAll("[data-run-node], [data-iter-tag], [data-edges], .run-empty").forEach(function (el) { el.remove(); });
  var data = toDagInput(built);
  if (!data.length) return Promise.resolve();
  // One node per run gets called out as the bottleneck; graphTotals decides
  // whether there is one worth pointing at.
  var slowestNode = slowestWorthNaming(graphTotals(built));
  data.forEach(function (d) {
    d.el = d.kind === "incomplete" ? buildIncompleteNode(nodeW) : buildNodeBox(d, slowest, nodeW, { slowest: slowestNode });
    d.el.style.visibility = "hidden";
    canvas.appendChild(d.el);
  });
  // One layout flush, then only reads. Interleaving offsetHeight with
  // appendChild would reflow once per node on a large run.
  void canvas.offsetHeight;
  var nodeH = 0;
  for (var i = 0; i < data.length; i++) {
    data[i].h = data[i].el.offsetHeight;
    if (data[i].h > nodeH) nodeH = data[i].h;
  }
  return loadD3().then(function () {
    if (!canvas.isConnected) return;
    var dag;
    try { dag = window.d3.dagStratify()(data); } catch (e) {
      canvas.textContent = "";
      var errEl = document.createElement("p");
      errEl.className = "run-empty";
      errEl.appendChild(document.createTextNode("Could not lay out this run\u2019s graph: " + e.message + " "));
      // The caller owns the retry (re-running layoutGraph with the same
      // built graph), so the button lives here and the wiring rides opts.
      if (typeof opts.onRetry === "function") {
        var retry = document.createElement("button");
        retry.type = "button";
        retry.className = "secondary";
        retry.textContent = "Try again";
        retry.addEventListener("click", function () { opts.onRetry(); });
        errEl.appendChild(retry);
      }
      canvas.appendChild(errEl);
      if (statusEl) statusEl.textContent = errEl.textContent;
      return;
    }
    window.d3.sugiyama().nodeSize([nodeW + hGap, nodeH + vGap])(dag);
    var xs = [], ys = [];
    for (var dn0 of dag.idescendants()) { xs.push(dn0.x); ys.push(dn0.y); }
    var minX = Math.min.apply(null, xs), maxX = Math.max.apply(null, xs);
    var minY = Math.min.apply(null, ys), maxY = Math.max.apply(null, ys);
    var graphW = maxX - minX + nodeW;
    var graphH = maxY - minY + nodeH;
    var offsetX = pad + tagPad + nodeW / 2 - minX;
    var offsetY = pad + nodeH / 2 - minY;
    var totalW = Math.max(containerW, graphW + pad * 2 + tagPad);
    var totalH = graphH + pad * 2;
    canvas.style.height = totalH + "px";
    canvas.style.minHeight = totalH + "px";
    var svgNS = "http://www.w3.org/2000/svg";
    var svg = document.createElementNS(svgNS, "svg");
    svg.setAttribute("class", EDGES_CLASS);
    svg.dataset.edges = "";
    svg.setAttribute("width", totalW);
    svg.setAttribute("height", totalH);
    svg.setAttribute("aria-hidden", "true");
    var activeQuery = searchQuery || "";
    var hasKind = !!kindFilter;
    if (activeQuery || hasKind) {
      data.forEach(function(d){
        var hay = searchFold(((d.node && d.node.label) || "") + " " + ((d.node && d.node.detail) || "") + " " + d.kind);
        var hitsText = !activeQuery || hay.indexOf(activeQuery) !== -1;
        var hitsKind = !hasKind || d.kind === kindFilter || (kindFilter === "failed" && d.node && d.node.ok === false);
        d._matches = hitsText && hitsKind;
        if (d._matches) { d.el.setAttribute("data-match", "true"); d.el.style.opacity = ""; }
        else { d.el.removeAttribute("data-match"); d.el.style.opacity = "0.28"; }
      });
      svg.style.opacity = "0.35";
      if (statusEl) {
        var n = data.filter(function(x){ return x._matches; }).length;
        statusEl.textContent = fmtInt(n) + " of " + plural(data.length, { one: "node", other: "nodes" }) + " match" + (n ? "" : "; try Clear");
      }
    } else {
      data.forEach(function(d){ d.el.removeAttribute("data-match"); d.el.style.opacity = ""; });
      svg.style.opacity = "";
      if (statusEl) statusEl.textContent = "";
    }
    var defs = document.createElementNS(svgNS, "defs");
    var marker = document.createElementNS(svgNS, "marker");
    marker.setAttribute("id", "run-arrow");
    marker.setAttribute("viewBox", "0 0 8 8");
    marker.setAttribute("refX", "7"); marker.setAttribute("refY", "4");
    marker.setAttribute("markerWidth", "6"); marker.setAttribute("markerHeight", "6");
    marker.setAttribute("orient", "auto-start-reverse");
    var arrowPath = document.createElementNS(svgNS, "path");
    arrowPath.setAttribute("d", "M0,0 L8,4 L0,8 z");
    arrowPath.setAttribute("fill", "var(--border)");
    marker.appendChild(arrowPath); defs.appendChild(marker); svg.appendChild(defs);
    // The drawn edges, in dag.ilinks() order, kept as a list rather than looked
    // up again later: the arrowhead marker inside <defs> is also a <path> under
    // this svg, so "svg path" answers with one extra element in front of the
    // real edges and shifts every index by one.
    var edgePaths = [];
    for (var link of dag.ilinks()) {
      var pts = link.points.map(function (p) { return [p.x + offsetX, p.y + offsetY]; });
      pts[0][1] = link.source.y + offsetY + link.source.data.h / 2;
      pts[pts.length - 1][1] = link.target.y + offsetY - link.target.data.h / 2 - 3;
      var d = "M" + pts[0][0] + "," + pts[0][1];
      for (var pi = 1; pi < pts.length; pi++) d += " L" + pts[pi][0] + "," + pts[pi][1];
      var path = document.createElementNS(svgNS, "path");
      path.setAttribute("class", EDGE_CLASS);
      path.setAttribute("d", d);
      path.setAttribute("marker-end", "url(#run-arrow)");
      path.setAttribute("data-edge", String(edgePaths.length));
      svg.appendChild(path);
      edgePaths.push(path);
    }
    canvas.insertBefore(svg, canvas.firstChild);
    for (var dn of dag.idescendants()) {
      var cx = dn.x + offsetX, cy = dn.y + offsetY;
      var kind = dn.data.kind, box2 = dn.data.el;
      box2.style.left = (cx - nodeW / 2) + "px";
      box2.style.top = (cy - dn.data.h / 2) + "px";
      box2.style.visibility = "";
      if (kind === "incomplete") continue;
      if (kind === "llm") {
        var tag = document.createElement("span");
        tag.className = ITER_TAG_CLASS;
        tag.dataset.iterTag = "";
        tag.textContent = dn.data.iteration;
        tag.style.left = (cx - nodeW / 2 - 20) + "px";
        tag.style.top = (cy - 11) + "px";
        tag.setAttribute("aria-hidden", "true");
        canvas.appendChild(tag);
      }
      (function (k, n, b, iter) {
        function highlightPath(active){
          var id = b.dataset.graphId || "";
          canvas.querySelectorAll("[data-run-node][data-highlight]").forEach(function(x){ x.removeAttribute("data-highlight"); });
          canvas.querySelectorAll("[data-edges] path[data-highlight]").forEach(function(x){ x.removeAttribute("data-highlight"); });
          if (!active || !id) return;
          try{
            var me = null;
            for (var ff of dag.idescendants()) if (ff.data.id === id) { me = ff; break; }
            if (!me) return;
            var upSeen = {}, downSeen = {};
            function markUp(dn2){ if (upSeen[dn2.data.id]) return; upSeen[dn2.data.id]=true; var el2 = dn2.data.el; if(el2) el2.setAttribute("data-highlight","true"); for (var p of dn2.iparents()) markUp(p); }
            function markDown(dn2){ if (downSeen[dn2.data.id]) return; downSeen[dn2.data.id]=true; var el2b = dn2.data.el; if(el2b) el2b.setAttribute("data-highlight","true"); for (var ch of dn2.ichildren()) markDown(ch); }
            markUp(me); markDown(me);
            var idx=0;
            for (var lk of dag.ilinks()) {
              var pth = edgePaths[idx++];
              if (!pth) continue;
              var sH = lk.source.data.el && lk.source.data.el.hasAttribute("data-highlight");
              var tH = lk.target.data.el && lk.target.data.el.hasAttribute("data-highlight");
              if (sH && tH) pth.setAttribute("data-highlight","true");
            }
          }catch(_e){}
        }
        b.dataset.graphId = dn.data.id;
        b.setAttribute("data-iter", String(iter));
        b.addEventListener("mouseenter", function(){ highlightPath(true); });
        b.addEventListener("mouseleave", function(){ highlightPath(false); });
        b.addEventListener("focus", function(){ highlightPath(true); });
        b.addEventListener("blur", function(){ highlightPath(false); });
        b.addEventListener("click", function () {
          canvas.querySelectorAll("[data-run-node][data-selected]").forEach(function (x) { x.removeAttribute("data-selected"); });
          b.setAttribute("data-selected", "true");
          onSelect(k, n);
          highlightPath(true);
          // keep URL in sync so Copy link after a click pins this node
          try {
            var cur = location.hash || "";
            var base = cur.split("?")[0];
            if (base.indexOf("#runs/") === 0) {
              var lbl = b.getAttribute("data-label") || "";
              var nextHash = base + (lbl ? "?node=" + encodeURIComponent(lbl) : "");
              if (location.hash !== nextHash) history.replaceState(null, "", nextHash);
            }
          } catch(_) {}
          try{
            document.querySelectorAll("[data-crumb]").forEach(function(ch){
              if (ch.textContent.trim() === "iter " + iter) ch.setAttribute("aria-current","true"); else ch.removeAttribute("aria-current");
            });
          }catch(_){}
        });
      })(kind, dn.data.node, box2, dn.data.iteration);
    }
  }).catch(function (err) {
    var errEl2 = document.createElement("p");
    errEl2.className = "run-empty";
    errEl2.appendChild(document.createTextNode("Could not load the graph layout library: " + err.message + " "));
    if (typeof opts.onRetry === "function") {
      var retry2 = document.createElement("button");
      retry2.type = "button";
      retry2.className = "secondary";
      retry2.textContent = "Try again";
      retry2.addEventListener("click", function () { opts.onRetry(); });
      errEl2.appendChild(retry2);
    }
    canvas.appendChild(errEl2);
    if (statusEl) statusEl.textContent = errEl2.textContent;
  });
}



