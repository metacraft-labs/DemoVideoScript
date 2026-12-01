// tests/web_page_test.mjs <notes_web.js> [--held <ms>] — the conformance
// application's web page, run in node over a minimal DOM: the page's own
// script, its own listeners, real timers. No browser: what is checked is what
// the page does with the events it is given, not how a browser delivers them.
//
//   - #app publishes `data-pending-input` from the start (a binding's `idle`
//     reads it; a page without it would make that wait a no-op);
//   - a double-click on a note opens the Rename dialog;
//   - with --held <ms> (a build with -d:notesTestHooks -d:notesHandleDelayMs=<ms>,
//     handling one event every <ms>, as a loaded host can): the count is above
//     0 while input is held and 0 once it is handled, and a double-click whose
//     clicks happened 40 ms apart still opens the dialog although the page
//     handles them <ms> apart. That last check is the one the page failed when
//     it timed a double-click by when it handled the clicks (2026-12-01).
import { readFileSync } from "node:fs";
import vm from "node:vm";

const [js, flag, heldArg] = process.argv.slice(2);
const held = flag === "--held" ? Number(heldArg) : 0;
const fixture = readFileSync(
  new URL("../conformance/fixtures/three-notes.json", import.meta.url),
  "utf8",
);
let failures = 0;
const check = (ok, what) => {
  console.log(`${ok ? "ok  " : "FAIL"} ${what}`);
  if (!ok) failures++;
};

class FakeElement {
  constructor(id) {
    this.id = id;
    this.attrs = {};
    this.listeners = {};
    this.html = "";
  }
  set innerHTML(v) {
    this.html = String(v);
  }
  get innerHTML() {
    return this.html;
  }
  setAttribute(k, v) {
    this.attrs[k] = String(v);
  }
  getAttribute(k) {
    return k in this.attrs ? this.attrs[k] : null;
  }
  hasAttribute(k) {
    return k in this.attrs;
  }
  addEventListener(type, f) {
    (this.listeners[type] ??= []).push(f);
  }
  getBoundingClientRect() {
    return { left: 0, top: 0, width: 10, height: 20 };
  }
  fire(type, init) {
    const e = {
      type,
      preventDefault() {},
      button: 0,
      buttons: 0,
      deltaY: 0,
      key: "",
      shiftKey: false,
      ctrlKey: false,
      altKey: false,
      metaKey: false,
      ...init,
    };
    for (const f of this.listeners[type] ?? []) f(e);
  }
}
const app = new FakeElement("app");
const probe = new FakeElement("probe");
const docListeners = {};
const ctx = {
  window: { location: { search: "?w=60&h=16" }, DVS_FIXTURE: fixture },
  document: {
    getElementById: (id) =>
      id === "app" ? app : id === "probe" ? probe : null,
    addEventListener: (t, f) => {
      (docListeners[t] ??= []).push(f);
    },
  },
  performance,
  setInterval,
  setTimeout,
  clearInterval,
  clearTimeout,
  console,
  URLSearchParams,
};
ctx.window.document = ctx.document;
vm.createContext(ctx);
vm.runInContext(readFileSync(js, "utf8"), ctx);

const text = () =>
  app.html
    .split('<div class="row">')
    .slice(1)
    .map((r) =>
      r
        .split("</div>")[0]
        .replace(/<[^>]*>/g, "")
        .replace(/&nbsp;/g, " ")
        .replace(/&amp;/g, "&"),
    );
const dialogOpen = () =>
  app.html.includes('data-role="dialog" data-key-title="Rename"');
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const until = async (cond, ms) => {
  const end = Date.now() + ms;
  while (Date.now() < end) {
    if (cond()) return true;
    await sleep(10);
  }
  return cond();
};

check(
  app.getAttribute("data-pending-input") === "0",
  "#app publishes data-pending-input, 0 at rest",
);

await until(() => text().some((r) => r.includes("Groceries")), 2000);
const rows = text();
const row = rows.findIndex((r) => r.includes("Groceries"));
const col = rows[row]?.indexOf("Groceries") ?? -1;
check(
  row >= 0 && col >= 0,
  `the note Groceries is drawn (row ${row}, column ${col})`,
);
const at = { clientX: col * 10 + 5, clientY: row * 20 + 10 };

// a double-click whose clicks happened 40 ms apart, by the event's own time
const t = performance.now();
app.fire("mousedown", { ...at, timeStamp: t });
app.fire("mouseup", { ...at, timeStamp: t + 10 });
app.fire("mousedown", { ...at, timeStamp: t + 40 });
app.fire("mouseup", { ...at, timeStamp: t + 50 });
if (held > 0) {
  check(
    Number(app.getAttribute("data-pending-input")) > 0,
    `with input held ${held} ms per event, the page says input is pending`,
  );
  await until(
    () => app.getAttribute("data-pending-input") === "0",
    4 * held + 2000,
  );
  check(
    app.getAttribute("data-pending-input") === "0",
    "and 0 once it has handled all of it",
  );
}
check(
  dialogOpen(),
  held > 0
    ? `a double-click handled ${held} ms per click apart opens the Rename dialog`
    : "a double-click opens the Rename dialog",
);

if (failures > 0) {
  console.log(`web-page: ${failures} check(s) failed`);
  process.exit(1);
}
console.log("web-page: every check holds");
process.exit(0);
