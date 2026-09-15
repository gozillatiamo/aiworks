#!/usr/bin/env node
/* Build the OFB onboarding page SET (docs/onboarding*.html + docs/onboarding-search.js)
 * from pages.mjs + parts/*.html + d/*.mmd.
 *
 * Two passes over the manifest:
 *   pass 1 — expand parts and diagrams, assign heading ids, record anchor -> page
 *   pass 2 — sidebar, prev/next, link rewrite, export islands, search records, emit
 *
 * Diagram <pre> text and its export island "source" come from ONE file, so they are
 * byte-identical by construction (the verifier's hardest check).
 * The two engines are read from the skill's assets/ at build time — never hand-copied. */
import fs from "node:fs";
import path from "node:path";
import { createRequire } from "node:module";
import PAGES from "./pages.mjs";

const HERE = path.dirname(new URL(import.meta.url).pathname);
const WS = path.resolve(HERE, "../..");
const require = createRequire(WS + "/.claude/skills/write-interactive-docs/package.json");
const { JSDOM } = require("jsdom");

const OUTDIR = WS + "/docs";
const ASSETS = WS + "/.claude/skills/write-interactive-docs/assets";
const esc = (s) => s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
const escAttr = (s) => esc(s).replace(/"/g, "&quot;");

/* ---------- diagram metadata (source text itself lives in d/*.mmd) ---------- */
const DIAGRAMS = {
  d1: {
    diagramType: "graph",
    title: "System context — who talks to us and how",
    caption: "Tier 4 frontends and third parties all converge on agent-webservice. Click a box for detail.",
    nodes: {
      "front-end (OhanaBet player site) :3002": { label: "front-end", section: "ecosystem", detail: "The flagship OhanaBet player site. Next.js, port 3002." },
      "agent-webservice (Rust / axum) :3000 main, :4000 secondary": { label: "agent-webservice", section: "ecosystem", detail: "The core monolith. Every frontend, every aggregator callback and every internal service reaches it. Rust / axum." },
      "crypto-watcher": { section: "ecosystem", detail: "Polls an EVM chain for ERC20 transfers into a deposit wallet, then confirms the transaction with agent-webservice." },
      "Agency API (mocked locally by mock-agency-api :3001)": { label: "Agency API", section: "qa-track", detail: "An upstream agency system. Locally it is stubbed by mock-agency-api on port 3001." }
    },
    walkthrough: [
      "front-end (OhanaBet player site) :3002",
      "agent-webservice (Rust / axum) :3000 main, :4000 secondary",
      "crypto-watcher",
      "Agency API (mocked locally by mock-agency-api :3001)"
    ]
  },
  d2: {
    diagramType: "graph",
    title: "Container view — the event bus is the backbone",
    caption: "agent-webservice appends to Redis Streams; the subscriber tier consumes them. Nothing calls back the other way."
  },
  d3: { diagramType: "graph", title: "The batch tier — scheduled money jobs", caption: "Five scheduled jobs, each reading Postgres and writing money rows." },
  d4: { diagramType: "sequenceDiagram", title: "A third-party bet, end to end", caption: "The path a single aggregator bet takes from the game provider to a player's wallet and on to commission." },
  d5: { diagramType: "stateDiagram", title: "Commission cutover — shadow, idle, live", caption: "The three states of the commission extraction, and every transition between them." },
  d6: { diagramType: "graph", title: "Data flow and store ownership", caption: "Which component owns which store. Ownership is the rule you must not break." },
  d7: { diagramType: "flowchart", title: "dev-cycle — the phases a ticket walks", caption: "One ticket, one pass, across every repo it touches." },
  d8: { diagramType: "flowchart", title: "The QA artifact chain", caption: "Each QA step writes a file the next step reads. The chain ends on the ticket." }
};

function diagramHtml(key) {
  const meta = DIAGRAMS[key];
  if (!meta) throw new Error("unknown diagram " + key);
  const src = fs.readFileSync(path.join(HERE, "d", key + ".mmd"), "utf8").replace(/\s+$/, "");
  const island = { type: "diagram", diagramType: meta.diagramType, title: meta.title, source: src };
  if (meta.nodes) island.nodes = meta.nodes;
  if (meta.walkthrough) island.walkthrough = meta.walkthrough;
  const json = JSON.stringify(island).replace(/<\//g, "<\\/");
  return `<figure class="diagram" data-block="diagram">
<pre class="mermaid">${esc(src)}</pre>
<figcaption>${meta.caption}</figcaption>
<script type="application/json" class="export-data">${json}</script>
</figure>`;
}

/* ---------- HTML -> Markdown (for auto-generated export islands) ---------- */
function inlineMd(node) {
  let out = "";
  for (const n of node.childNodes) {
    if (n.nodeType === 3) { out += n.textContent.replace(/\s+/g, " "); continue; }
    if (n.nodeType !== 1) continue;
    const tag = n.tagName.toLowerCase();
    const inner = inlineMd(n);
    if (tag === "strong" || tag === "b") out += "**" + inner.trim() + "**";
    else if (tag === "em" || tag === "i") out += "*" + inner.trim() + "*";
    else if (tag === "code" || tag === "kbd") out += "`" + n.textContent + "`";
    else if (tag === "a") out += "[" + inner.trim() + "](" + (n.getAttribute("href") || "") + ")";
    else if (tag === "br") out += " ";
    else out += inner;
  }
  return out;
}
function blockMd(node, depth = 0) {
  const parts = [];
  for (const n of node.children) {
    const tag = n.tagName.toLowerCase();
    if (tag === "script") continue;
    if (/^h[1-6]$/.test(tag)) parts.push("#".repeat(Math.min(6, +tag[1] + depth)) + " " + inlineMd(n).trim());
    else if (tag === "p") parts.push(inlineMd(n).trim());
    else if (tag === "a" && n.querySelector("b")) parts.push("- " + inlineMd(n).trim());
    else if (tag === "ul" || tag === "ol") {
      const items = [...n.children].filter((li) => li.tagName.toLowerCase() === "li");
      parts.push(items.map((li, i) => (tag === "ol" ? `${i + 1}. ` : "- ") + inlineMd(li).trim()).join("\n"));
    } else if (tag === "table") {
      const rows = [...n.querySelectorAll("tr")];
      const md = [];
      rows.forEach((tr, i) => {
        const cells = [...tr.children].map((td) => inlineMd(td).trim().replace(/\|/g, "\\|"));
        md.push("| " + cells.join(" | ") + " |");
        if (i === 0) md.push("|" + cells.map(() => " --- ").join("|") + "|");
      });
      parts.push(md.join("\n"));
    } else if (tag === "pre") parts.push("```\n" + n.textContent.replace(/\s+$/, "") + "\n```");
    else if (tag === "blockquote") parts.push("> " + inlineMd(n).trim());
    else if (tag === "details") {
      const sum = n.querySelector("summary");
      parts.push("**" + (sum ? inlineMd(sum).trim() : "Details") + "**");
      const clone = n.cloneNode(true);
      const s = clone.querySelector("summary"); if (s) s.remove();
      parts.push(blockMd(clone, depth));
    } else if (tag === "figure") { /* diagrams carry their own island */ }
    else parts.push(blockMd(n, depth));
  }
  return parts.filter(Boolean).join("\n\n");
}

/* ---------- shared chrome ---------- */
const style = fs.readFileSync(path.join(HERE, "style.html"), "utf8").replace(/\s*<\/style>\s*$/, "");
const extraCss = fs.readFileSync(path.join(HERE, "extra.css"), "utf8");
const exportEngine = fs.readFileSync(path.join(ASSETS, "export-engine.js"), "utf8");
const diagramEngine = fs.readFileSync(path.join(ASSETS, "diagram-interactions.js"), "utf8");
const searchUi = fs.readFileSync(path.join(HERE, "search.js"), "utf8");
const footHtml = fs.readFileSync(path.join(HERE, "foot.html"), "utf8");

const GEN_BANNER = "<!-- GENERATED — edit docs/_onboarding-src/, then: node docs/_onboarding-src/build.mjs -->";

const head = (title) => `<!doctype html>
<html lang="en" data-theme="dark">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>${escAttr(title)}</title>
  <link rel="preconnect" href="https://fonts.googleapis.com" />
  <link rel="preconnect" href="https://fonts.gstatic.com" crossorigin />
  <link href="https://fonts.googleapis.com/css2?family=Space+Grotesk:wght@500;600;700&family=Inter:wght@400;500;600&family=JetBrains+Mono:wght@400;500&display=swap" rel="stylesheet" />
  <script>
    /* Apply saved / OS-preferred theme before first paint (avoids a flash of the wrong theme). */
    (function () {
      try {
        var saved = localStorage.getItem("aiworks-theme");
        if (saved === "light" || saved === "dark") {
          document.documentElement.setAttribute("data-theme", saved);
        } else if (window.matchMedia && matchMedia("(prefers-color-scheme: light)").matches) {
          document.documentElement.setAttribute("data-theme", "light");
        }
      } catch (e) {}
    })();
  </script>
${style}
${extraCss}
  </style>
</head>

<body>
`;

const tail = () => `
<!-- Mermaid (CDN), themed for the dark palette -->
<script src="https://cdn.jsdelivr.net/npm/mermaid@11/dist/mermaid.min.js"></script>
<script>
  mermaid.initialize({
    startOnLoad:true, theme:"base", securityLevel:"loose",
    themeVariables:{
      fontFamily:"Inter, sans-serif",
      background:"#141926",
      primaryColor:"#1c2334", primaryTextColor:"#e8ecf8", primaryBorderColor:"#7c6cff",
      lineColor:"#95a0bd", secondaryColor:"#22304a", tertiaryColor:"#0d1119",
      clusterBkg:"#11151f", clusterBorder:"#28314c",
      titleColor:"#22d3ee", edgeLabelBackground:"#141926", nodeBorder:"#7c6cff"
    }
  });
</script>

<!-- Tab switching -->
<script>
  document.querySelectorAll(".tabs").forEach((t)=>{
    const btns=t.querySelectorAll(".tabs-nav button");
    const panels=t.querySelectorAll(".tab-panel");
    btns.forEach((b,i)=>b.addEventListener("click",()=>{
      btns.forEach((x,j)=>{x.setAttribute("aria-selected",j===i); panels[j].hidden=j!==i;});
    }));
  });
</script>

<!-- Sidebar: desktop is always open, phone is a native disclosure -->
<script>
  (function(){
    var d=document.querySelector(".ob-sb-m");
    if(!d) return;
    var wide=window.matchMedia("(min-width:901px)");
    function sync(){ if(wide.matches) d.open=true; else d.open=false; }
    sync();
    if(wide.addEventListener) wide.addEventListener("change",sync);
    d.addEventListener("click",function(e){
      if(e.target.closest("a")&&!wide.matches) d.open=false;
    });
  })();
</script>

<!-- Sidebar: mark the heading you are reading -->
<script>
  (function(){
    var links=[].slice.call(document.querySelectorAll(".ob-sb .toc a"));
    if(!links.length||typeof IntersectionObserver!=="function") return;
    var byId={}; links.forEach(function(c){byId[c.getAttribute("href").slice(1)]=c;});
    var io=new IntersectionObserver(function(entries){
      entries.forEach(function(e){
        var c=byId[e.target.id];
        if(c&&e.isIntersecting){links.forEach(function(x){x.classList.remove("is-here");}); c.classList.add("is-here");}
      });
    },{rootMargin:"-45% 0px -50% 0px"});
    Object.keys(byId).forEach(function(id){
      var el=document.getElementById(id); if(el) io.observe(el);
    });
  })();
</script>

<!-- ===== Export engine (inlined from assets/export-engine.js) ===== -->
<script>
${exportEngine}
</script>

<!-- ===== Diagram interactions (inlined from assets/diagram-interactions.js) ===== -->
<script>
${diagramEngine}
</script>

<!-- ===== Cross-page search index (classic script — the only form that loads from file://) ===== -->
<script src="onboarding-search.js"></script>
<script>
${searchUi}
</script>
</body>
</html>
`;

/* ---------- helpers ---------- */
const slug = (s) => s.toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-|-$/g, "").slice(0, 60) || "h";

function sidebarHtml(pageIdx, tocByPage) {
  const items = PAGES.map((p, i) => {
    const cur = i === pageIdx;
    const toc = cur && tocByPage[i].length
      ? `\n<div class="toc">` + tocByPage[i].map((h) =>
          `<a class="lvl${h.level}" href="#${h.id}">${esc(h.text)}</a>`).join("\n") + `</div>`
      : "";
    return `<li><a class="pg" href="${p.file}"${cur ? ' aria-current="page"' : ""}>${esc(p.nav)}</a>${toc}</li>`;
  }).join("\n");
  return `<aside class="ob-sb" aria-label="Contents">
<details class="ob-sb-m">
<summary>☰ Contents</summary>
<div class="ob-sb-body">
<a class="ob-sb-brand" href="onboarding.html"><span class="eb">OFB</span><span class="tt">Developer &amp; QA onboarding</span></a>
<button type="button" class="ob-sb-search" data-ob-search>🔍 Search all pages <kbd>⌘K</kbd></button>
<nav aria-label="Pages"><ul>
${items}
</ul></nav>
<p class="ob-sb-note">Lists here come from <code>workspace.config.yaml</code>, committed on
<code>develop</code>. <a href="onboarding-reference.html#open-gaps">What is still open</a>.</p>
</div>
</details>
</aside>`;
}

function prevNextHtml(i) {
  const prev = PAGES[i - 1], next = PAGES[i + 1];
  if (!prev && !next) return "";
  return `<nav class="ob-pn" aria-label="Page navigation">` +
    (prev ? `<a class="prev" href="${prev.file}"><span>← Previous</span>${esc(prev.nav)}</a>` : "<span></span>") +
    (next ? `<a class="next" href="${next.file}"><span>Next →</span>${esc(next.nav)}</a>` : "<span></span>") +
    `</nav>`;
}

/* ================= PASS 1 — expand, assign ids, map anchors ================= */
const anchorPage = new Map();   // anchor id -> page file
const tocByPage = [];           // [pageIdx] -> [{id,text,level}]
const doms = [];

PAGES.forEach((p, i) => {
  const body = p.parts
    .map((f) => fs.readFileSync(path.join(HERE, "parts", f), "utf8"))
    .join("\n")
    .replace(/\{\{DIAGRAM:(d\d)\}\}/g, (_, k) => diagramHtml(k));

  const hero = p.heading
    ? `<header class="doc-hero">
  <span class="eyebrow">${esc(p.eyebrow || p.nav)}</span>
  <h1>${esc(p.heading)}</h1>
  <p>${esc(p.blurb || "")}</p>
</header>\n`
    : "";

  const html = `<main class="doc-wrap" data-doc
      data-doc-title="${escAttr(p.title)}"
      data-doc-project="One For Bet (OFB) — multi-repo workspace">
${hero}${body}
${prevNextHtml(i)}
${footHtml}</main>
<a class="cheat-fab" href="onboarding-reference.html#cheat-sheet">⚡ Cheat sheet</a>
`;

  const dom = new JSDOM(html);
  const doc = dom.window.document;
  const seen = new Set();
  const toc = [];

  doc.querySelectorAll("[data-section-id]").forEach((s) => {
    const id = s.getAttribute("data-section-id");
    if (id) { anchorPage.set(id, p.file); seen.add(id); }
  });
  doc.querySelectorAll(".doc-section h2, .doc-section h3").forEach((h) => {
    let id = h.getAttribute("id");
    if (!id) {
      const base = slug(h.textContent.replace(/^\s*\d+\s*/, ""));
      id = base; let n = 2;
      while (seen.has(id)) id = base + "-" + n++;
      h.setAttribute("id", id);
    }
    seen.add(id);
    anchorPage.set(id, p.file);
    toc.push({ id, text: h.textContent.replace(/\s+/g, " ").trim().replace(/^(\d[\d.]*)(?=\S)/, "$1 "), level: h.tagName === "H2" ? 2 : 3 });
  });

  tocByPage[i] = toc;
  doms[i] = dom;
});

/* ================= PASS 2 — chrome, rewrites, islands, index, emit ========= */
const idxPages = PAGES.map((p) => [p.file, p.nav]);
const idxRecs = [];
let islands = 0, dangling = [];

PAGES.forEach((p, i) => {
  const dom = doms[i];
  const doc = dom.window.document;
  const main = doc.querySelector("[data-doc]");

  /* the track split is gone — the tracks are pages 05 and 06 now */
  doc.querySelectorAll("[data-track-section]").forEach((el) => el.removeAttribute("data-track-section"));

  /* sidebar, first thing in the body */
  main.insertAdjacentHTML("beforebegin", sidebarHtml(i, tocByPage));

  /* wide tables scroll rather than squeeze */
  main.querySelectorAll("table").forEach((t) => {
    if (t.parentElement && t.parentElement.classList.contains("t-scroll")) return;
    const w = doc.createElement("div");
    w.className = "t-scroll";
    t.parentNode.insertBefore(w, t);
    w.appendChild(t);
  });

  /* rewrite cross-page in-page links; a dangling anchor fails the build */
  main.querySelectorAll('a[href^="#"]').forEach((a) => {
    const id = a.getAttribute("href").slice(1);
    if (!id) return;
    const owner = anchorPage.get(id);
    if (!owner) { dangling.push(p.file + " -> #" + id); return; }
    if (owner !== p.file) a.setAttribute("href", owner + "#" + id);
  });

  /* auto-generate export islands for blocks marked data-auto-island */
  main.querySelectorAll("[data-auto-island]").forEach((el) => {
    const type = el.getAttribute("data-block");
    let island;
    if (type === "tabs") {
      island = {
        type: "tabs",
        tabs: [...el.querySelectorAll(".tab-panel")].map((pl, j) => ({
          label: (el.querySelectorAll(".tabs-nav button")[j] || {}).textContent || "Tab " + (j + 1),
          md: blockMd(pl)
        }))
      };
    } else if (type === "callout") {
      const t = el.querySelector(".callout-title");
      const clone = el.cloneNode(true);
      const ct = clone.querySelector(".callout-title"); if (ct) ct.remove();
      island = {
        type: "callout",
        variant: el.getAttribute("data-variant") || "info",
        md: "**" + (t ? inlineMd(t).trim() : "Note") + "** — " + blockMd(clone).replace(/\n{2,}/g, "\n\n")
      };
    } else if (type === "kpis") {
      island = {
        type: "kpis",
        items: [...el.querySelectorAll(".kpi")].map((k) => ({
          value: (k.querySelector(".v") || {}).textContent || "",
          label: (k.querySelector(".l") || {}).textContent || ""
        }))
      };
    } else if (type === "steps") {
      island = {
        type: "steps",
        steps: [...el.querySelectorAll(".step")].map((s) => ({
          title: (s.querySelector(".step-t") || {}).textContent || "",
          md: blockMd(s)
        }))
      };
    } else { island = { type: type || "prose", md: blockMd(el) }; }
    const sc = doc.createElement("script");
    sc.setAttribute("type", "application/json");
    sc.setAttribute("class", "export-data");
    sc.textContent = JSON.stringify(island);
    el.appendChild(sc);
    el.removeAttribute("data-auto-island");
    islands++;
  });

  /* diagram islands: an off-page node target must become a url — widGo() no-ops on
   * an id that is not in this document (diagram-interactions.js:218) */
  main.querySelectorAll("figure.diagram script.export-data").forEach((sc) => {
    const data = JSON.parse(sc.textContent);
    if (!data.nodes) return;
    let changed = false;
    for (const cfg of Object.values(data.nodes)) {
      if (!cfg.section) continue;
      const owner = anchorPage.get(cfg.section);
      if (!owner) { dangling.push(p.file + " -> node section #" + cfg.section); continue; }
      if (owner !== p.file) { cfg.url = owner + "#" + cfg.section; delete cfg.section; changed = true; }
    }
    /* assertion 4: the rendered text and the island source must be the same string */
    const pre = sc.closest("figure").querySelector("pre.mermaid");
    if (pre.textContent.replace(/\s+$/, "") !== data.source) {
      throw new Error("diagram drift in " + p.file + ": <pre> text differs from island source");
    }
    if (changed) sc.textContent = JSON.stringify(data);
  });

  /* ---- search records ---- */
  const push = (anchor, heading, text) => {
    text = (text || "").replace(/\s+/g, " ").trim().slice(0, 600);
    if (!heading && !text) return;
    idxRecs.push([i, anchor, heading, text]);
  };
  main.querySelectorAll(".doc-section").forEach((sec) => {
    const secId = sec.getAttribute("data-section-id") || "";
    let anchor = secId, heading = "", buf = [];
    const flush = () => { if (heading || buf.length) push(anchor, heading, buf.join(" ")); buf = []; };
    const walk = (node) => {
      for (const el of node.children) {
        const tag = el.tagName.toLowerCase();
        if (tag === "script") continue;
        if (tag === "h2" || tag === "h3") {
          flush();
          anchor = el.getAttribute("id") || secId;
          heading = el.textContent.replace(/\s+/g, " ").trim().replace(/^(\d[\d.]*)(?=\S)/, "$1 ");
        } else if (tag === "table") {
          const h = anchor;
          [...el.querySelectorAll("tbody tr")].forEach((tr) => {
            const cells = [...tr.children].map((td) => td.textContent.replace(/\s+/g, " ").trim());
            push(h, heading, cells.join(" · "));
          });
        } else if (tag === "figure") {
          const isl = el.querySelector("script.export-data");
          const cap = el.querySelector("figcaption");
          let t = cap ? cap.textContent : "";
          if (isl) {
            const d = JSON.parse(isl.textContent);
            t = (d.title || "") + " " + t;
            if (d.nodes) for (const [k, cfg] of Object.entries(d.nodes)) {
              t += " " + (cfg.label || k) + " " + String(cfg.detail || "").slice(0, 200);
            }
          }
          push(anchor, heading, t);
        } else if (tag === "div" || tag === "section" || tag === "details") {
          walk(el);
        } else {
          buf.push(el.textContent);
        }
      }
    };
    walk(sec);
    flush();
  });

  /* ---- emit ---- */
  const bodyHtml = doc.body.innerHTML;
  let html = head(p.title) + "\n" + GEN_BANNER + "\n" + bodyHtml + tail();
  html = html.replace(/<\/body>\s*<\/html>\s*$/, "</body>\n</html>\n");

  /* assertions 1 + 2: two hook-collision literals must never ship */
  if (html.includes("codegraph query -p .")) {
    throw new Error(p.file + ": contains the literal `codegraph query -p .` (the rule is an absolute -p $CLAUDE_PROJECT_DIR/<repo>)");
  }
  if (/scripts\/notify\/send\.sh[^<"\s]*\s+\S/.test(html.replace(/<[^>]+>/g, ""))) {
    throw new Error(p.file + ": contains a literal scripts/notify/send.sh invocation — describe the adapter instead");
  }

  fs.writeFileSync(path.join(OUTDIR, p.file), html);
  console.log("  " + p.file.padEnd(32) + (html.length / 1024).toFixed(1) + " KB");
});

/* assertion 3 */
if (dangling.length) {
  throw new Error("dangling anchor(s):\n  " + dangling.join("\n  "));
}

const idx = "/* GENERATED by docs/_onboarding-src/build.mjs — do not edit. */\n" +
  "window.OB_SEARCH=" + JSON.stringify({ v: 1, pages: idxPages, recs: idxRecs }) + ";\n";
fs.writeFileSync(path.join(OUTDIR, "onboarding-search.js"), idx);

console.log("  onboarding-search.js".padEnd(34) + (idx.length / 1024).toFixed(1) + " KB (" + idxRecs.length + " records)");
console.log("auto-islands generated: " + islands);
if (idx.length > 400 * 1024) console.warn("⚠️  search index over 400 KB — cut per-record text (see plan §6)");
