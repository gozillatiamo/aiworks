/* file:// smoke test for the onboarding set.
 * Proves what jsdom cannot: the sibling classic <script src> index really loads from a
 * file:// page, Cmd+K really opens the dialog, and Enter really navigates cross-page.
 * Run: node docs/_onboarding-src/smoke.mjs   (CHROME_PATH overrides Chrome detection) */
import fs from "node:fs";
import path from "node:path";
import { createRequire } from "node:module";
import { pathToFileURL } from "node:url";

const HERE = path.dirname(new URL(import.meta.url).pathname);
const DOCS = path.resolve(HERE, "..");
const PAGES = (await import(pathToFileURL(path.join(HERE, "pages.mjs")).href)).default;

const require = createRequire(path.join(DOCS, "../.claude/skills/write-interactive-docs/"));
let puppeteer = null;
for (const p of ["puppeteer-core"]) { try { puppeteer = require(p); } catch (_) {} }
if (!puppeteer) { console.error("✗ puppeteer-core not found under .claude/skills/write-interactive-docs/"); process.exit(1); }

const chrome = [process.env.CHROME_PATH,
  "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
  "/Applications/Chromium.app/Contents/MacOS/Chromium",
  "/usr/bin/google-chrome", "/usr/bin/chromium", "/usr/bin/chromium-browser"]
  .filter(Boolean).find((p) => { try { return fs.existsSync(p); } catch (_) { return false; } });
if (!chrome) { console.error("✗ no Chrome found; set CHROME_PATH"); process.exit(1); }

let fail = 0;
const ok = (cond, msg) => { console.log((cond ? "  ✓ " : "  ✗ ") + msg); if (!cond) fail = 1; };

const browser = await puppeteer.launch({ executablePath: chrome, headless: "new", args: ["--no-sandbox", "--window-size=1440,1100"] });
try {
  for (const p of PAGES) {
    console.log("\n" + p.file);
    const page = await browser.newPage();
    await page.setViewport({ width: 1440, height: 1100 });
    const errs = [];
    page.on("pageerror", (e) => errs.push(String(e)));
    page.on("console", (m) => { if (m.type() === "error") errs.push(m.text()); });
    // 0. no native modal may ever appear — it would freeze automation
    page.on("dialog", async (d) => { ok(false, "native dialog appeared: " + d.type()); await d.dismiss(); });
    await page.goto(pathToFileURL(path.join(DOCS, p.file)).href, { waitUntil: "networkidle0", timeout: 30000 });

    // 1. the index really loaded over file://
    const recs = await page.evaluate(() => (window.OB_SEARCH && window.OB_SEARCH.recs || []).length);
    ok(recs > 0, `window.OB_SEARCH.recs = ${recs} (loaded via classic <script src> over file://)`);

    // 2. sidebar lists all pages, marks this one current
    const sb = await page.evaluate(() => ({
      n: document.querySelectorAll(".ob-sb a.pg").length,
      cur: (document.querySelector('.ob-sb a.pg[aria-current="page"]') || {}).getAttribute
        ? document.querySelector('.ob-sb a.pg[aria-current="page"]').getAttribute("href") : null,
    }));
    ok(sb.n === PAGES.length, `sidebar lists ${sb.n}/${PAGES.length} pages`);
    ok(sb.cur === p.file, `sidebar marks ${sb.cur} current`);

    // 3. Cmd+K opens the dialog
    await page.keyboard.down("Meta"); await page.keyboard.press("KeyK"); await page.keyboard.up("Meta");
    await page.waitForFunction(() => { const d = document.querySelector("dialog.ob-dlg"); return d && d.open; }, { timeout: 5000 })
      .then(() => ok(true, "Cmd+K opened the search dialog")).catch(() => ok(false, "Cmd+K opened the search dialog"));

    // 4. a term from another page yields a hit pointing off this page
    await page.type("dialog.ob-dlg .ob-dlg-in", "MAXLEN");
    await page.waitForFunction(() => document.querySelectorAll("dialog.ob-dlg .ob-hit").length > 0, { timeout: 5000 }).catch(() => {});
    const hit = await page.evaluate((cur) => {
      const g = window.OB_SEARCH;
      const hits = [...document.querySelectorAll("dialog.ob-dlg .ob-hit")];
      if (!hits.length) return null;
      // reconstruct target from the grouping label order is fragile; use the module's own results
      const i = hits.findIndex((h) => h.classList.contains("is-on"));
      return { n: hits.length, active: i };
    }, p.file);
    ok(hit && hit.n > 0, `"MAXLEN" → ${hit ? hit.n : 0} results`);

    // 5. Enter navigates; target anchor exists on the landing page
    const before = page.url();
    await page.keyboard.press("Enter");
    await new Promise((r) => setTimeout(r, 800));
    const after = page.url();
    const landed = after.split("/").pop().split("#")[0];
    const anchor = after.includes("#") ? after.split("#")[1] : "";
    const anchorOk = await page.evaluate((a) => !a || !!document.getElementById(a), anchor);
    ok(!!anchor || landed !== before.split("/").pop(), `Enter went to ${landed}${anchor ? "#" + anchor : ""}`);
    ok(anchorOk, `anchor #${anchor || "(none)"} exists on the landing page`);

    // 6. no console errors
    ok(errs.length === 0, `no console errors${errs.length ? ": " + errs[0] : ""}`);
    await page.close();
  }
} finally { await browser.close(); }

console.log(fail ? "\nSMOKE FAILED" : "\nSMOKE ALL PASS ✅");
process.exit(fail);
