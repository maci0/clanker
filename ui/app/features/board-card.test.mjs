/*
 * A board card is a `<button>`. Its hover actions — Open card, Move to next
 * column — used to be appended *into* that button, and so did a quick-edit
 * pencil that duplicated the first of them.
 *
 * Two things were wrong with that:
 *
 *   * A button's children are presentational in ARIA, so the accessibility
 *     tree flattened both controls away and there was no way to reach them at
 *     all; nesting interactive content inside a button is also invalid HTML.
 *     axe reported it as `nested-interactive`, logged as a handoff item in the
 *     2026-08-12 sweep in docs/reviews/webui.md and still listed under
 *     "Left / next".
 *   * `.card-quick-edit-btn` (28px at `top:4px right:4px`) sat entirely inside
 *     `.card-quick-actions` (58×30 at `top:2px right:2px`), at the same
 *     `z-index`, later in DOM order — so the actions bar painted over it and
 *     the pencil could never be clicked. It ran the same code as the bar's own
 *     Open card button, so nothing was lost by deleting it.
 *
 * The actions are now a sibling of the card button inside the card's own
 * `<li>`, which is the positioning context.
 */

import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import vm from "node:vm";

const here = dirname(fileURLToPath(import.meta.url));
const js = readFileSync(join(here, "board.js"), "utf8");
const css = readFileSync(join(here, "..", "tailwind.src.css"), "utf8");

function elem(tag) {
  const e = {
    tagName: (tag || "").toUpperCase(),
    className: "",
    title: "",
    childNodes: [],
    attrs: {},
    listeners: {},
    appendChild(c) { this.childNodes.push(c); return c; },
    setAttribute(k, v) { this.attrs[k] = String(v); },
    getAttribute(k) { return Object.prototype.hasOwnProperty.call(this.attrs, k) ? this.attrs[k] : null; },
    addEventListener(t, f) { this.listeners[t] = f; },
  };
  return e;
}

/*
 * `cardQuickActions` is a top-level function in board.js, which imports the
 * whole /webui module graph; the same lift-and-run harness `arena.test.mjs`
 * uses for `ensure3d` runs it verbatim over stubs.
 */
function harness() {
  /*
   * From the shared class lists down: the two functions below name them, and a
   * class list that lives above its users is outside a slice that starts at the
   * first function.
   */
  const from = js.indexOf("var CARD_MEMBERS_CLASS = ");
  assert.ok(from >= 0, "the card's class lists are at the top of their block");
  const to = js.indexOf("\nfunction showDropIndicator(", from);
  assert.ok(to > from, "cardQuickActions still precedes showDropIndicator");

  const ctx = {
    document: { createElement: elem },
    icon: (name) => { const i = elem("svg"); i.attrs["data-icon"] = name; return i; },
    openCardId: null,
    renders: 0,
    posts: [],
    board: { columns: [{ id: "todo", title: "To do" }, { id: "doing", title: "Doing" }] },
    renderBoard() { ctx.renders += 1; },
    postBoard(body, note) { ctx.posts.push({ body, note }); },
  };
  vm.createContext(ctx);
  vm.runInContext(js.slice(from, to), ctx);
  return ctx;
}

void test("both card actions are real buttons with their own accessible name", () => {
  const ctx = harness();
  const qa = ctx.cardQuickActions({ id: "c1", title: "Ship the gate", column: "todo" });
  assert.equal(qa.tagName, "SPAN");
  assert.match(qa.className, /group-hover:flex/u, "the overlay reveals itself on the hover of the item that holds it");
  assert.equal(qa.childNodes.length, 2);
  for (const b of qa.childNodes) {
    assert.equal(b.tagName, "BUTTON");
    assert.equal(b.type, "button");
    /*
     * The plugin/page rule: every control carries an accessible name, and a
     * board full of cards needs the name to say *which* card.
     */
    assert.ok(b.getAttribute("aria-label"), "action has an aria-label");
    assert.match(b.getAttribute("aria-label"), /Ship the gate/u);
  }
});

void test("Open card opens that card; Move to next column posts the move", () => {
  const ctx = harness();
  const qa = ctx.cardQuickActions({ id: "c1", title: "Ship the gate", column: "todo" });
  const stop = { preventDefault() {}, stopPropagation() {} };

  qa.childNodes[0].listeners.click(stop);
  assert.equal(ctx.openCardId, "c1");
  assert.equal(ctx.renders, 1);

  qa.childNodes[1].listeners.click(stop);
  /*
   * The vm's objects carry the vm's Object.prototype, so compare by value.
   */
  assert.equal(
    JSON.stringify(ctx.posts),
    JSON.stringify([{ body: { op: "move", id: "c1", column: "doing" }, note: "Moved to Doing." }])
  );
});

void test("the last column has nowhere to move to, and says so by doing nothing", () => {
  const ctx = harness();
  const qa = ctx.cardQuickActions({ id: "c2", title: "Done thing", column: "doing" });
  qa.childNodes[1].listeners.click({ preventDefault() {}, stopPropagation() {} });
  assert.equal(ctx.posts.length, 0);
});

void test("the actions are a sibling of the card button, not a child of it", () => {
  /*
   * The card's <li> carries them, so the accessibility tree sees two ordinary
   * buttons instead of presentational children of a button.
   */
  assert.match(js, /T\.li\(\{ class: CARD_ITEM_CLASS \}, cardNode\(c\), cardMemberControl\(c\), cardQuickActions\(c\)\)/u);
  const cardNodeSrc = js.slice(js.indexOf("function cardNode(c) {"), js.indexOf("function memberInitials(name) {"));
  assert.ok(!/card-quick-actions/u.test(cardNodeSrc), "cardNode must not build the actions overlay itself");
  assert.ok(!/card-quick-edit-btn/u.test(js), "the occluded duplicate pencil is gone from board.js");
});

/*
 * ---------- the reassign control ----------
 * A richer stub than the one above: these functions remove nodes, search their
 * own subtree, and register a document-level dismiss listener.
 */
function node(tag) {
  const e = {
    tagName: (tag || "").toUpperCase(),
    className: "",
    title: "",
    type: "",
    parentNode: null,
    childNodes: [],
    attrs: {},
    listeners: {},
    classList: { add(c) { e.className = (e.className ? e.className + " " : "") + c; } },
    appendChild(c) { c.parentNode = e; e.childNodes.push(c); return c; },
    remove() {
      if (!e.parentNode) return;
      const at = e.parentNode.childNodes.indexOf(e);
      if (at >= 0) e.parentNode.childNodes.splice(at, 1);
      e.parentNode = null;
    },
    setAttribute(k, v) { e.attrs[k] = String(v); },
    getAttribute(k) { return Object.prototype.hasOwnProperty.call(e.attrs, k) ? e.attrs[k] : null; },
    addEventListener(t, f) { e.listeners[t] = f; },
    contains(n) { for (let p = n; p; p = p.parentNode) if (p === e) return true; return false; },
    querySelector(sel) {
      const want = sel.replace(".", "");
      for (const c of e.childNodes) {
        if ((c.className || "").split(" ").includes(want)) return c;
        const deep = c.querySelector && c.querySelector(sel);
        if (deep) return deep;
      }
      return null;
    },
    querySelectorAll() { return []; },
  };
  let text = "";
  Object.defineProperty(e, "textContent", {
    get() { return text || e.childNodes.map((c) => c.textContent || "").join(""); },
    set(v) { text = String(v == null ? "" : v); e.childNodes = []; },
  });
  return e;
}

/*
 * The real `memberPicker` and `dismissOnOutside` run too: a picker item's click
 * bubbling into the avatar's own listener is the bug, so a stubbed picker would
 * prove nothing.
 */
function memberHarness() {
  /*
   * From the popup class lists: they sit above menuPopup, and a slice that
   * started at the function would leave them undefined in the VM.
   */
  const menus = js.slice(
    js.indexOf("var POPUP_CLASS = "),
    js.indexOf("function cardNode(c) {")
  );
  const from = js.indexOf("function memberInitials(name) {");
  assert.ok(from >= 0, "memberInitials/cardMemberControl are top-level in board.js");
  /*
   * Through the class lists and the quick actions: the members' class lists sit
   * with them, and a slice stopping at the hover-actions comment would cut the
   * constants the functions below name.
   */
  const to = js.indexOf("\nfunction showDropIndicator(", from);
  assert.ok(to > from, "cardMemberControl still precedes the drop indicator");

  const root = node("body");
  const ctx = {
    document: {
      createElement: node,
      createTextNode: (t) => { const n = node("#text"); n.textContent = t; return n; },
      querySelector: (sel) => root.querySelector(sel),
      addEventListener(t, f) { ctx.docListeners[t] = f; },
      removeEventListener(t) { delete ctx.docListeners[t]; },
    },
    docListeners: {},
    setTimeout: (f) => { ctx.timers.push(f); },
    timers: [],
    root,
    icon: (name) => { const i = node("svg"); i.attrs["data-icon"] = name; return i; },
    posts: [],
    postBoard(body, note) { ctx.posts.push({ body, note }); },
    _getKnownPeers: () => ["ada", "grace"],
  };
  vm.createContext(ctx);
  vm.runInContext(menus + "\n" + js.slice(from, to), ctx);
  ctx.mount = function (card) {
    const wrap = ctx.cardMemberControl(card);
    if (wrap) root.appendChild(wrap);
    return wrap;
  };
  return ctx;
}

void test("the reassign control is a real button outside the card button", () => {
  const ctx = memberHarness();
  const wrap = ctx.mount({ id: "c1", title: "Ship the gate", assignee: "ada" });
  assert.equal(wrap.tagName, "SPAN");
  assert.match(wrap.className, /absolute bottom-\[/u, "the overlay is positioned against the item that holds it");
  const btn = wrap.childNodes[0];
  assert.equal(btn.tagName, "BUTTON");
  assert.equal(btn.type, "button");
  assert.equal(btn.textContent, "AD");
  assert.equal(btn.getAttribute("role"), null, "a <button> needs no role=button");
  assert.match(btn.getAttribute("aria-label"), /Reassign ada/u);
  assert.match(btn.getAttribute("aria-label"), /Ship the gate/u);
  assert.equal(btn.getAttribute("aria-haspopup"), "menu");
  assert.equal(btn.getAttribute("aria-expanded"), "false");
  /*
   * An em dash is a comment character here, not a UI one.
   */
  assert.ok(!/—/u.test(btn.title), "no em dash in a title a person reads");
  assert.equal(ctx.cardMemberControl({ id: "c2", title: "Nobody's" }), null);
});

void test("the picker and its members are reachable, and the avatar in the card is not", () => {
  const ctx = memberHarness();
  const btn = ctx.mount({ id: "c1", title: "Ship the gate", assignee: "ada" }).childNodes[0];
  btn.listeners.click({ stopPropagation() {} });

  /*
   * The popup is a sibling of the button under the overlay span -- never a
   * descendant of it, and never of the card button, whose children ARIA treats
   * as presentational.
   */
  const popup = ctx.root.querySelector(".member-picker-popup");
  assert.ok(popup, "the picker opened");
  assert.match(popup.parentNode.className, /CARD_MEMBERS_OVERLAY|bottom-\[/u, "the popup is a sibling of the button under the overlay");
  assert.ok(!btn.contains(popup), "the picker is not inside the button");
  assert.equal(btn.getAttribute("aria-expanded"), "true");
  /*
   * Remove member, then one item per known peer, all of them <button>.
   */
  assert.equal(popup.childNodes.filter((n) => n.tagName === "BUTTON").length, 3);

  /*
   * And the avatar left in the card carries no role and no tab stop.
   */
  const cardSrc = js.slice(js.indexOf("function cardNode(c) {"), js.indexOf("function memberInitials(name) {"));
  const slot = cardSrc.slice(cardSrc.indexOf("membersWrap"));
  assert.ok(!/role", "button"/u.test(slot), "the in-card avatar must not be a control");
  assert.ok(!/tabIndex/u.test(slot), "nor a tab stop");
  assert.match(slot, /aria-hidden", "true"/u, "it is scenery, so it says so");
  assert.ok(!/memberPicker\(/u.test(cardSrc), "cardNode must not append the picker into the card button");
});

void test("picking a member closes the picker instead of reopening it", () => {
  const ctx = memberHarness();
  const btn = ctx.mount({ id: "c1", title: "Ship the gate", assignee: "ada" }).childNodes[0];
  btn.listeners.click({ stopPropagation() {} });
  const popup = ctx.root.querySelector(".member-picker-popup");

  /*
   * "grace": the Remove member row, then the two peers.
   */
  const grace = popup.childNodes.filter((n) => n.tagName === "BUTTON")[2];
  assert.match(grace.textContent, /grace/u);
  grace.listeners.click({});

  assert.equal(
    ctx.root.querySelector(".member-picker-popup"), null,
    "the pick used to bubble into the avatar's own click listener, which reopened it"
  );
  assert.equal(btn.getAttribute("aria-expanded"), "false", "aria-expanded must not latch on true");
  assert.equal(
    JSON.stringify(ctx.posts),
    JSON.stringify([{ body: { op: "update", id: "c1", assignee: "grace" }, note: "Assigned to grace." }])
  );
});

void test("the button toggles its own picker and closes another card's", () => {
  const ctx = memberHarness();
  const a = ctx.mount({ id: "c1", title: "A", assignee: "ada" }).childNodes[0];
  const b = ctx.mount({ id: "c2", title: "B", assignee: "grace" }).childNodes[0];

  a.listeners.click({ stopPropagation() {} });
  a.listeners.click({ stopPropagation() {} });
  assert.equal(ctx.root.querySelector(".member-picker-popup"), null, "a second click closes it");
  assert.equal(a.getAttribute("aria-expanded"), "false");

  a.listeners.click({ stopPropagation() {} });
  b.listeners.click({ stopPropagation() {} });
  assert.equal(a.getAttribute("aria-expanded"), "false", "opening B must not leave A claiming to be open");
  assert.equal(b.getAttribute("aria-expanded"), "true");
});

void test("app.css paints the reassign button where the card's own avatar sits", () => {
  /*
   * The card is `overflow: hidden` and is the popup's containing block, so a
   * picker opened from inside it was clipped to the card. The overlay is
   * positioned against the list item, which clips nothing.
   */
  assert.match(js, /CARD_MEMBER_SLOT_CLASS = CARD_MEMBER_CLASS \+ " invisible"/u);
  assert.match(js, /CARD_MEMBERS_OVERLAY_CLASS = "absolute bottom-\[/u);
  assert.match(js, /CARD_MEMBERS_OVERLAY_CLASS = "absolute bottom-\[calc\(0\.5rem\+1px\)\]/u);
  /*
   * The card body's padding and the card's own clipping are utilities on the
   * markup now; the offset above still has to agree with that padding.
   */
  assert.match(js, /var CARD_BODY_CLASS = "[^"]*px-3 pb-2 pt-2/u, "that offset is the card body's own padding");
  assert.match(js, /var CARD_CLASS = "[^"]*overflow-hidden/u);
});

void test("app.css positions the actions against the list item that holds them", () => {
  /*
   * The list item is the positioning context: `relative` is a utility on it,
   * and the hover rule that reveals the actions is still the sheet's until the
   * actions themselves move over.
   */
  assert.match(js, /var CARD_ITEM_CLASS = "relative"/u);
  assert.match(js, /CARD_QUICK_CLASS = "[^"]*group-hover:flex group-focus-within:flex/u);
  /*
   * A `.card ... .card-quick-actions` descendant rule would mean they had been
   * put back inside the button.
   */
  assert.ok(!/\.card:hover \.card-quick-actions/u.test(css));
  assert.ok(!/card-quick-edit-btn/u.test(css), "the dead pencil's rules are gone too");
});

/*
 * The card-detail header is the only affordance for renaming a card, so a
 * click listener alone left the one rename path in the panel pointer-only. Its
 * two siblings in that header already carry the role and the key handler that
 * make them buttons.
 *
 * cardDetailInner as a whole is too entangled to lift (it builds the whole
 * panel), but this wiring block is self-contained: three statements over
 * `headerTitle`, `c` and the prompt. The harness runs it verbatim in a vm over
 * stubs and presses real keys, so what is asserted is the shipped handler's
 * behaviour rather than its text.
 */
void test("the card-detail header renames from the keyboard, not the pointer alone", () => {
  const marker = "// ---- Inline title editing (click header to rename) ----";
  const from = js.indexOf(marker);
  const to = js.indexOf("  // ---- Save button in main column ----", from);
  assert.ok(from >= 0 && to > from, "the header rename is still one wiring block");

  const box = { prompted: [], posted: [], attrs: {}, prevented: 0 };
  const listeners = { click: null, keydown: null };
  const headerTitle = {
    style: {}, title: "", tabIndex: undefined,
    attrs: box.attrs,
    setAttribute (name, value) { box.attrs[name] = value; },
    addEventListener (name, fn) { listeners[name] = fn; }
  };
  const c = { id: "c1", title: "Old title" };

  /*
   * The prompt answers what was typed, and the post records what the panel
   * would have sent. Both are the shipped callees' contracts, not the ones the
   * header invents.
   */
  const prelude = `
    function uiPrompt(label, initial) {
      box.prompted.push(label);
      return Promise.resolve("New title");
    }
    function postBoard(body) { box.posted.push(body); }
  `;
  const epilogue = `
    globalThis.__attrs = headerTitle;
    globalThis.__click = function () { listeners.click({ target: headerTitle }); };
    globalThis.__key = function (key) {
      var prevented = false;
      listeners.keydown({
        key: key,
        target: headerTitle,
        preventDefault: function () { prevented = true; box.prevented += 1; }
      });
      return prevented;
    };
    globalThis.__tabIndex = function () { return headerTitle.tabIndex; };
  `;

  const context = vm.createContext({ box, headerTitle, c, listeners, Promise, Object });
  vm.runInContext(prelude + js.slice(from, to) + epilogue, context);

  /*
   * The element announces as a button and is in the tab order, so Tab lands on
   * it at all.
   */
  assert.equal(box.attrs.role, "button", "it announces as a button");
  assert.equal(context.__tabIndex(), 0, "and is in the tab order");

  /*
   * Enter opens the prompt. It is async, so the post lands on a microtask.
   */
  const prevented = context.__key("Enter");
  assert.equal(prevented, true, "Enter is claimed from the page's own handler");
  assert.deepEqual(box.prompted, ["Card title"], "Enter opens the rename prompt");

  /*
   * deepStrictEqual would compare the vm realm's Object.prototype here, so
   * the fields are compared directly.
   */
  return Promise.resolve().then(() => {
    assert.equal(box.posted.length, 1, "one rename is posted");
    assert.equal(box.posted[0].op, "update");
    assert.equal(box.posted[0].id, "c1");
    assert.equal(box.posted[0].title, "New title");
    assert.equal(box.prevented, 1);
  });
});

void test("Space opens the same prompt, and Enter inside a child does not", () => {
  const marker = "// ---- Inline title editing (click header to rename) ----";
  const from = js.indexOf(marker);
  const to = js.indexOf("  // ---- Save button in main column ----", from);

  const box = { prompted: [], posted: [], attrs: {}, prevented: 0 };
  const listeners = { click: null, keydown: null };
  const headerTitle = {
    style: {}, title: "", tabIndex: undefined,
    setAttribute (name, value) { box.attrs[name] = value; },
    addEventListener (name, fn) { listeners[name] = fn; }
  };
  const c = { id: "c1", title: "Old title" };
  const prelude = `
    function uiPrompt(label) { box.prompted.push(label); return Promise.resolve("New title"); }
    function postBoard(body) { box.posted.push(body); }
  `;
  const epilogue = `
    globalThis.__key = function (key, target) {
      var prevented = false;
      listeners.keydown({ key: key, target: target || headerTitle, preventDefault: function () { prevented = true; box.prevented += 1; } });
      return prevented;
    };
  `;
  const context = vm.createContext({ box, headerTitle, c, listeners, Promise, Object });
  vm.runInContext(prelude + js.slice(from, to) + epilogue, context);

  assert.equal(context.__key(" "), true, "Space is claimed too");
  assert.deepEqual(box.prompted, ["Card title"]);

  /*
   * A key pressed on a child of the header is not a rename: the guard is the
   * same one the click carries, so a nested control keeps its own keys.
   */
  assert.equal(context.__key("Enter", { tagName: "SPAN" }), false, "not claimed for a child");
  assert.deepEqual(box.prompted, ["Card title"], "and it opened no second prompt");

  /*
   * An unrelated key is left alone.
   */
  assert.equal(context.__key("a"), false);
  assert.deepEqual(box.prompted, ["Card title"]);
});

void test("detail pickers open as menus and focus an item", () => {
  /*
   * memberPicker / priority popups have role=menu and menuitem buttons, an
   * aria-haspopup/expanded trigger, initial focus inside, and focus back to
   * the trigger on Escape or pick, matching the Move menu's contract.
   */
  assert.match(js, /role", "menu"/u);
  assert.match(js, /role", "menuitem"/u);
  assert.match(js, /assignBtn\.setAttribute\("aria-haspopup", "menu"\)/u);
  assert.match(js, /prioBtn\.setAttribute\("aria-haspopup", "menu"\)/u);
  assert.match(js, /popup\.querySelector\('\[role="menuitem"\]'\)/u);
});
