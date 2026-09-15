/* Cmd+K / Ctrl+K search across the whole onboarding set.
 * The index is a sibling classic script (onboarding-search.js) that sets window.OB_SEARCH —
 * the only form that loads from a file:// page. When it is absent (a page mailed alone, or
 * jsdom, which fetches no subresources) the dialog degrades to this page's own headings.
 * Nothing here runs a dialog method at load time: jsdom has no showModal. */
(function () {
  "use strict";

  var CUR = (location.pathname.split("/").pop() || "onboarding.html");
  var dlg = null, input = null, out = null, results = [], active = 0, lastFocus = null;

  function localIndex() {
    var recs = [], heads = document.querySelectorAll(".doc-section h2, .doc-section h3");
    for (var i = 0; i < heads.length; i++) {
      var h = heads[i], txt = "", n = h.nextElementSibling;
      while (n && !/^H[23]$/.test(n.tagName)) { txt += " " + n.textContent; n = n.nextElementSibling; }
      recs.push([0, h.id || "", h.textContent.replace(/\s+/g, " ").trim(), txt.replace(/\s+/g, " ").trim().slice(0, 600)]);
    }
    return { v: 0, pages: [[CUR, "This page"]], recs: recs };
  }

  function index() {
    var g = window.OB_SEARCH;
    return (g && g.recs && g.recs.length) ? g : localIndex();
  }

  function score(rec, phrase, tokens, curIdx) {
    var head = rec[2].toLowerCase(), text = rec[3].toLowerCase(), hay = head + " " + text, s = 0;
    for (var i = 0; i < tokens.length; i++) if (hay.indexOf(tokens[i]) === -1) return 0;
    if (head.indexOf(phrase) !== -1) s += 6;
    if (text.indexOf(phrase) !== -1) s += 2;
    for (var j = 0; j < tokens.length; j++) {
      if (head.indexOf(tokens[j]) !== -1) s += 4;
      if (text.indexOf(tokens[j]) !== -1) s += 1;
    }
    if (rec[0] === curIdx) s += 1;
    return s;
  }

  function esc(s) { return String(s).replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;"); }

  function mark(s, tokens) {
    var html = esc(s);
    for (var i = 0; i < tokens.length; i++) {
      if (!tokens[i]) continue;
      var re = new RegExp("(" + tokens[i].replace(/[.*+?^${}()|[\]\\]/g, "\\$&") + ")", "ig");
      html = html.replace(re, "$1");
    }
    return html.replace(//g, "<mark>").replace(//g, "</" + "mark>");
  }

  function snippet(text, phrase) {
    var at = text.toLowerCase().indexOf(phrase);
    if (at < 0) return text.slice(0, 140);
    var from = Math.max(0, at - 50);
    return (from ? "… " : "") + text.slice(from, from + 140);
  }

  function render(q) {
    var data = index();
    var curIdx = -1;
    for (var i = 0; i < data.pages.length; i++) if (data.pages[i][0] === CUR) curIdx = i;
    var phrase = q.trim().toLowerCase();
    var tokens = phrase ? phrase.split(/\s+/) : [];
    results = [];

    if (!phrase) {
      out.innerHTML = '<li class="ob-grp">Pages</li>' + data.pages.map(function (p, i) {
        results.push({ page: p[0], anchor: "", heading: p[1] });
        return '<li><div class="ob-hit" role="option" id="ob-o' + (results.length - 1) + '" data-i="' +
          (results.length - 1) + '"><b>' + esc(p[1]) + "</b></div></li>";
      }).join("");
      setActive(0);
      return;
    }

    var scored = [];
    for (var r = 0; r < data.recs.length; r++) {
      var s = score(data.recs[r], phrase, tokens, curIdx);
      if (s > 0) scored.push([s, data.recs[r]]);
    }
    scored.sort(function (a, b) { return b[0] - a[0]; });
    scored = scored.slice(0, 20);

    if (!scored.length) {
      out.innerHTML = '<li class="ob-empty">No results for “' + esc(q) + "”.</li>";
      if (!window.OB_SEARCH) {
        out.innerHTML += '<li class="ob-empty">Search index not loaded — keep the pages in one folder. ' +
          "Only this page's headings are searchable.</li>";
      }
      return;
    }

    var html = "", lastPage = null;
    for (var k = 0; k < scored.length; k++) {
      var rec = scored[k][1];
      var pg = data.pages[rec[0]] || [CUR, "This page"];
      if (pg[1] !== lastPage) { html += '<li class="ob-grp">' + esc(pg[1]) + "</li>"; lastPage = pg[1]; }
      results.push({ page: pg[0], anchor: rec[1], heading: rec[2] });
      html += '<li><div class="ob-hit" role="option" id="ob-o' + (results.length - 1) + '" data-i="' +
        (results.length - 1) + '"><b>' + mark(rec[2], tokens) + "</b><span>" +
        mark(snippet(rec[3], phrase), tokens) + "</span></div></li>";
    }
    out.innerHTML = html;
    setActive(0);
  }

  function setActive(i) {
    var nodes = out.querySelectorAll(".ob-hit");
    if (!nodes.length) return;
    active = (i + nodes.length) % nodes.length;
    for (var j = 0; j < nodes.length; j++) nodes[j].classList.toggle("is-on", j === active);
    var el = nodes[active];
    if (el) {
      input.setAttribute("aria-activedescendant", el.id);
      if (el.scrollIntoView) el.scrollIntoView({ block: "nearest" });
    }
  }

  function go(i) {
    var hit = results[i];
    if (!hit) return;
    close();
    if (hit.page !== CUR) {
      location.href = hit.page + (hit.anchor ? "#" + hit.anchor : "");
      return;
    }
    if (!hit.anchor) return;
    var el = document.getElementById(hit.anchor);
    location.hash = hit.anchor;
    if (el) {
      if (el.scrollIntoView) el.scrollIntoView({ block: "start", behavior: "smooth" });
      el.classList.add("wid-flash");
      setTimeout(function () { el.classList.remove("wid-flash"); }, 1200);
    }
  }

  function build() {
    if (dlg) return;
    dlg = document.createElement("dialog");
    dlg.className = "ob-dlg";
    dlg.setAttribute("aria-label", "Search the onboarding set");
    dlg.innerHTML =
      '<input class="ob-dlg-in" type="search" role="combobox" aria-expanded="true" aria-controls="ob-out" ' +
      'autocomplete="off" placeholder="Search the onboarding set…" />' +
      '<div class="ob-dlg-hint"><span>↑↓ to move</span><span>↵ to open</span><span>esc to close</span></div>' +
      '<ul class="ob-dlg-out" id="ob-out" role="listbox"></ul>';
    document.body.appendChild(dlg);
    input = dlg.querySelector(".ob-dlg-in");
    out = dlg.querySelector(".ob-dlg-out");

    input.addEventListener("input", function () { render(input.value); });
    input.addEventListener("keydown", function (e) {
      if (e.key === "ArrowDown") { e.preventDefault(); setActive(active + 1); }
      else if (e.key === "ArrowUp") { e.preventDefault(); setActive(active - 1); }
      else if (e.key === "Enter") { e.preventDefault(); go(active); }
    });
    out.addEventListener("click", function (e) {
      var hit = e.target.closest ? e.target.closest(".ob-hit") : null;
      if (hit) go(+hit.getAttribute("data-i"));
    });
    dlg.addEventListener("click", function (e) { if (e.target === dlg) close(); });
    dlg.addEventListener("close", function () { if (lastFocus && lastFocus.focus) lastFocus.focus(); });
  }

  function open() {
    build();
    lastFocus = document.activeElement;
    if (typeof dlg.showModal === "function") { if (!dlg.open) dlg.showModal(); }
    else dlg.setAttribute("open", "");
    input.value = "";
    render("");
    if (input.focus) input.focus();
  }

  function close() {
    if (!dlg) return;
    if (typeof dlg.close === "function" && dlg.open) dlg.close();
    else dlg.removeAttribute("open");
  }

  function isOpen() { return !!(dlg && dlg.open); }

  document.addEventListener("keydown", function (e) {
    if ((e.metaKey || e.ctrlKey) && (e.key === "k" || e.key === "K")) {
      e.preventDefault();
      isOpen() ? close() : open();
    }
  });

  var trigger = document.querySelector("[data-ob-search]");
  if (trigger) trigger.addEventListener("click", open);

  window.OB_openSearch = open;
})();
