// Drives the shipped hidden-form and primary-button rules. A PF form class
// on a [hidden] node paints it; a bare button must not be an accent pill.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";
import vm from "node:vm";

const here = dirname(fileURLToPath(import.meta.url));
// These assertions are about shipped behavior; app.css is the cabinet sheet,
// and the chrome vocabulary — the names a plugin also writes by hand — is a
// component block in the Tailwind source.
const css = readFileSync(join(here, "..", "tailwind.src.css"), "utf8");
const chrome = readFileSync(join(here, "..", "tailwind.src.css"), "utf8");
// One sheet: tailwind.src.css compiles to tailwind.css, and its own order is
// the cascade order.
const cascade = chrome;
const html = readFileSync(join(here, "..", "index.html"), "utf8");
// The last place a guard appears is the one the browser applies last.
function lastIndexOfPattern(text, re) {
  let at = -1;
  for (const m of text.matchAll(re)) at = m.index;
  return at;
}

const uiSrc = readFileSync(join(here, "ui.js"), "utf8");

function ruleBody(selector) {
  const needle = selector.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  const re = new RegExp(needle + "\\s*\\{([^}]+)\\}");
  const m = css.match(re);
  assert.ok(m, "missing rule for " + selector);
  return m[1];
}


test("card-form stays in the tree as a hidden compatibility form", function () {
  assert.match(html, /id="card-form"[^>]*\bhidden\b|id="card-form" hidden/);
});

test("author CSS hides a hidden form so PF display cannot leak it", function () {
  const body = ruleBody("form[hidden]");
  assert.match(body, /display:\s*none/);
});

test("the page does not call a removed bridge", function () {
  // Built from pieces so this file itself does not contain the banned spellings.
  const bridge = ["up", "grade", "P", "f"].join("");
  const klass = ["p", "f-", "v", "6-"].join("");
  const { readdirSync } = require("node:fs");
  const roots = [join(here, ".."), join(here, "..", "..", "plugins")];
  const hits = [];
  function walk(dir) {
    for (const e of readdirSync(dir, { withFileTypes: true })) {
      const p = join(dir, e.name);
      if (e.isDirectory()) {
        if (e.name === "vendor" || e.name === "node_modules") continue;
        walk(p);
      } else if (/\.(js|mjs|html|css)$/.test(e.name)) {
        const src = readFileSync(p, "utf8");
        if (src.includes(bridge) || src.includes(klass)) hits.push(p.slice(join(here, "..", "..").length + 1));
      }
    }
  }
  for (const r of roots) walk(r);
  assert.deepEqual(hits, [], "a bridge name or a library class is still in the page");
});

test("rooms log is not a live region; status is", function () {
  assert.match(html, /id="chat-log"[^>]*role="log"/);
  assert.doesNotMatch(html, /id="chat-log"[^>]*aria-live=/);
  assert.match(html, /id="chat-status"[^>]*aria-live="polite"/);
  assert.match(html, /Loading channels/);
});

test("progress log is not a live region; status is", function () {
  assert.match(html, /id="progress-log"[^>]*role="log"/);
  assert.doesNotMatch(html, /id="progress-log"[^>]*aria-live=/);
  assert.match(html, /id="progress-status"[^>]*aria-live="polite"/);
});

test("header model chip is not a live region", function () {
  assert.match(html, /id="header-model"/);
  assert.doesNotMatch(html, /id="header-model"[^>]*aria-live=/);
});

test("run graph measures node heights after one layout flush", function () {
  const graphSrc = readFileSync(join(here, "..", "lib", "graph.js"), "utf8");
  assert.match(graphSrc, /void canvas\.offsetHeight/);
  const writeThenRead = graphSrc.indexOf("canvas.appendChild(d.el)") < graphSrc.indexOf("void canvas.offsetHeight");
  assert.ok(writeThenRead, "append all nodes before reading offsetHeight");
});

test("theme toggle opens a list, not a cycle", function () {
  const themeSrc = readFileSync(join(here, "theme.js"), "utf8");
  assert.match(themeSrc, /export function bindThemeToggle/);
  assert.match(html, /id="theme-toggle"[^>]*aria-haspopup="listbox"/);
  assert.doesNotMatch(themeSrc, /THEMES\.indexOf\(theme\) \+ 1/);
});

test("settings and palette choose a theme instead of cycling", function () {
  assert.match(html, /id="settings-theme-cycle"[^>]*>Choose theme</);
  assert.doesNotMatch(html, />Cycle theme</);
  const pal = readFileSync(join(here, "palette.js"), "utf8");
  assert.match(pal, /label: "Choose theme"/);
  assert.doesNotMatch(pal, /Cycle theme/);
});

test("voice input copy matches click-to-start behavior", function () {
  assert.match(html, /id="voice-btn"[^>]*title="Voice input \(click to start\)"/);
  assert.doesNotMatch(html, /hold or click/);
});

test("phone composer suggestions and attachment remove are 44px", function () {
  assert.match(css, /#view-chat \.suggestion \{ min-height: 44px/);
  assert.match(css, /\.attachment button \{[\s\S]*min-height: 44px/);
});

test("Search sits in Work, not the folded Set up group", function () {
  const spec = readFileSync(join(here, "../../plugins/search/plugin.json"), "utf8");
  assert.match(spec, /"group": "Work"/);
  assert.doesNotMatch(html, /id="tab-search"/);
});

test("empty transcript names the new conversation, not Idle", function () {
  const empty = html.slice(html.indexOf('id="transcript-empty"'), html.indexOf('id="transcript-empty"') + 280);
  assert.match(empty, />New conversation</);
  assert.doesNotMatch(empty, />Idle</);
  assert.match(html, /id="session-title">New conversation</);
  assert.match(html, /id="chat-channel-title">Loading…</);
});

test("conversation filter says it matches titles", function () {
  assert.match(html, /id="session-filter"[^>]*placeholder="Filter by title…"/);
});

test("channel name pattern explains the allowed characters", function () {
  assert.match(html, /id="chat-new-room-name"[^>]*title="Letters, numbers, underscores, and hyphens only/);
  assert.match(html, /id="chat-new-room-hint"/);
});

test("workspace plus minus hit 44px on coarse pointers", function () {
  // The buttons are utilities now: the floor rides the element as a variant
  // rather than a media block naming a hook class.
  assert.match(html, /id="workspace-new"[^>]*pointer-coarse:min-h-11|pointer-coarse:min-h-11[^>]*id="workspace-new"/);
  assert.match(html, /id="workspace-remove"[^>]*pointer-coarse:min-h-11|pointer-coarse:min-h-11[^>]*id="workspace-remove"/);
});

test("config file picker has a visible label", function () {
  assert.match(html, /<label for="config-editor-file">File<\/label>/);
});

test("attaching an image does not wipe the plan/research hint", function () {
  const attach = readFileSync(join(here, "attachments.js"), "utf8");
  const app = readFileSync(join(here, "../app.js"), "utf8");
  assert.doesNotMatch(attach, /els\.hint\.textContent/);
  assert.match(attach, /onAttachmentsChange/);
  assert.match(app, /image attached/);
  assert.match(app, /onAttachmentsChange = updateComposerModeHint/);
});

test("toasts expose a visible dismiss control", function () {
  assert.match(uiSrc, /className = "toast-dismiss"/);
  assert.match(uiSrc, /dismiss\.textContent = "Dismiss"/);
  assert.match(chrome, /\.toast-dismiss\s*\{/);
});

test("required field labels are marked in CSS", function () {
  assert.match(css, /label:has\(\+ input\[required\]\)::after/);
});

test("parseCssColor reads rgb and hex", async function () {
  const { parseCssColor, cssColorMix, cssColorAlpha } = await import("./utils.js");
  assert.deepEqual(parseCssColor("rgb(11, 87, 208)"), [11, 87, 208]);
  assert.deepEqual(parseCssColor("#0b57d0"), [11, 87, 208]);
  assert.equal(cssColorAlpha("rgb(10, 20, 30)", 0.5), "rgba(10,20,30,0.5)");
  assert.equal(cssColorMix("rgb(0, 0, 0)", "rgb(100, 0, 0)", 0.5), "rgb(50,0,0)");
});

test("knowledge search hits open the matching collection", function () {
  const src = readFileSync(join(here, "../features/knowledge.js"), "utf8");
  assert.match(src, /openCollection\(h\.collection_id,\s*h\.doc_id\)/);
  assert.match(src, /kit\.recordRow\.row/);
  assert.match(src, /function openCollection\(id, docId\)/);
});

test("knowledge deep link opens the real collection view", function () {
  const app = readFileSync(join(here, "../app.js"), "utf8");
  const kb = readFileSync(join(here, "../features/knowledge.js"), "utf8");
  assert.doesNotMatch(app, /knowledge-preview/);
  assert.match(kb, /_pendingKnowledgeId/);
  assert.match(kb, /Show all/);
});

test("tools filter empty offers to clear the query", function () {
  const src = readFileSync(join(here, "tools.js"), "utf8");
  assert.match(src, /No tool matches “" \+ s\.filter \+ "”/);
  assert.match(src, /Clear filter/);
});

test("prompts filter empty offers to clear the query", function () {
  const src = readFileSync(join(here, "../features/prompts.js"), "utf8");
  assert.match(src, /Clear filter/);
});

test("rail title-filter empty offers to clear the query", function () {
  const app = readFileSync(join(here, "../app.js"), "utf8");
  assert.match(app, /No title matches/);
  assert.match(app, /clear the filter/);
});

test("rooms message-search empty offers to clear the query", function () {
  const app = readFileSync(join(here, "../app.js"), "utf8");
  assert.match(app, /No messages mention/);
  assert.match(app, /"Clear search"/);
  assert.match(app, /chatSearchInput\.value = ""/);
});

test("transcript filter empty offers to clear the query", function () {
  const app = readFileSync(join(here, "../app.js"), "utf8");
  assert.match(app, /No turns match/);
  assert.match(app, /"Clear filter"/);
});

test("palette tool detail failure is said where the detail would open", function () {
  const app = readFileSync(join(here, "../app.js"), "utf8");
  assert.match(app, /Could not open .* detail/);
  assert.match(app, /showLoadError\(el\.toolDetail,/);
});

test("fleet DMs-unavailable empty names both causes and offers Config and retry", function () {
  const src = readFileSync(join(here, "../features/fleet.js"), "utf8");
  assert.match(src, /If the chat module is off, enable it in Config/);
  assert.match(src, /Open Config/);
  assert.match(src, /Try again/);
});

test("a run with no nodes says why and offers the way back", function () {
  const fleet = readFileSync(join(here, "../features/fleet.js"), "utf8");
  assert.match(fleet, /No nodes recorded\. This run may have stopped/);
  assert.match(fleet, /Open Runs/);
  const runs = readFileSync(join(here, "../features/runs.js"), "utf8");
  assert.match(runs, /This run recorded no nodes\. It may have stopped/);
  assert.match(runs, /Back to run list/);
});

test("board filter empty offers to clear the filters", function () {
  assert.match(html, /id="board-filter-empty"/);
  assert.match(html, /id="board-filter-clear"/);
  const src = readFileSync(join(here, "../features/board.js"), "utf8");
  assert.match(src, /function clearBoardFilters/);
  assert.match(src, /No cards in this lane match the filters/);
});

test("knowledge sync names the empty path on the field and failures as toasts", function () {
  const src = readFileSync(join(here, "../features/knowledge.js"), "utf8");
  /* The only builder that paints a refusal where the reader is looking. */
  assert.match(src, /requireText\(input, "Enter the folder path on the server\."\)/);
  /* #knowledge-status is sr-only, so a sync failure written only there was
     invisible to a sighted reader; toasts are the visible surface. */
  assert.match(src, /toast\("Sync failed: /);
  assert.doesNotMatch(src, /status\.textContent = "Sync failed:/);
});

test("knowledge and prompts write failures name the thing that was not saved", function () {
  const knowledge = readFileSync(join(here, "../features/knowledge.js"), "utf8");
  const prompts = readFileSync(join(here, "../features/prompts.js"), "utf8");
  assert.match(knowledge, /Could not delete /);
  assert.match(knowledge, /Could not add /);
  assert.match(knowledge, /Could not create collection /);
  assert.match(prompts, /Could not delete /);
  assert.match(prompts, /Could not save /);
});

test("runs compare and export failures toast with the action named", function () {
  const runs = readFileSync(join(here, "../features/runs.js"), "utf8");
  assert.match(runs, /Could not compare runs:/);
  assert.match(runs, /toast\("Could not export run /);
  assert.doesNotMatch(runs, /Diff failed:/);
  assert.doesNotMatch(runs, /Export failed:/);
});

function creationFormPage(feature) {
  const prefix = feature === "prompts" ? "prompts" : "knowledge";
  const bodyId = prefix + (feature === "prompts" ? "-content" : "-desc");
  const nodes = Object.fromEntries([
    prefix + "-create-form", prefix + "-create", prefix + "-title", bodyId
  ].map((id) => [id, {
    value: "", disabled: false, handlers: {},
    addEventListener(type, handler) { this.handlers[type] = handler; }
  }]));
  const requests = [];
  const messages = [];
  const context = vm.createContext({
    document: { getElementById: (id) => nodes[id] || null },
    window: { localStorage: { getItem: () => null } },
    fetch: (url, options) => new Promise((resolve, reject) => requests.push({ url, options, resolve, reject })),
    readJson: (response) => response,
    wireRefresh: (button) => assert.equal(button, null),
    toast: (message) => messages.push(message)
  });
  const source = readFileSync(join(here, "../features/" + feature + ".js"), "utf8")
    .replace(/^import .*;$/gm, "").replace(/^export /gm, "");
  vm.runInContext(source, context);
  context[feature === "prompts" ? "bindPrompts" : "bindKnowledge"]();
  return {
    title: nodes[prefix + "-title"], body: nodes[bodyId], button: nodes[prefix + "-create"],
    requests, messages,
    submit() {
      let prevented = false;
      nodes[prefix + "-create-form"].handlers.submit({ preventDefault() { prevented = true; } });
      assert.equal(prevented, true);
    },
    settle: () => new Promise((resolve) => setImmediate(resolve))
  };
}

for (const feature of ["prompts", "knowledge"]) {
  for (const changed of ["title", "body", "neither"]) {
    test(feature + " creation preserves the whole draft when " + changed + " changes during save", async function () {
      const page = creationFormPage(feature);
      page.title.value = "  Original title  ";
      page.body.value = "  Original body\n";
      page.submit();
      assert.equal(page.button.disabled, true);
      const request = page.requests[0];
      assert.equal(request.options.method, "POST");
      assert.deepEqual(JSON.parse(request.options.body), feature === "prompts"
        ? { title: "Original title", content: "Original body" }
        : { title: "Original title", description: "Original body" });
      if (changed !== "neither") page[changed].value = "New draft";
      const expected = changed === "neither" ? ["", ""] : [page.title.value, page.body.value];
      request.resolve({ ok: true });
      await page.settle();
      assert.deepEqual([page.title.value, page.body.value], expected);
      assert.equal(page.button.disabled, false);
    });
  }

  test(feature + " creation failure retains the draft and permits retry", async function () {
    const page = creationFormPage(feature);
    page.title.value = "Original title";
    page.body.value = "Original body";
    page.submit();
    page.requests[0].reject(new Error("Unavailable"));
    await page.settle();
    assert.deepEqual([page.title.value, page.body.value], ["Original title", "Original body"]);
    assert.equal(page.button.disabled, false);
    assert.match(page.messages[0], /Unavailable/);
    page.submit();
    assert.equal(page.requests.length, 2);
    page.requests[1].resolve({ ok: true });
    await page.settle();
    assert.deepEqual([page.title.value, page.body.value], ["", ""]);
  });
}

function knowledgeSearchPage() {
  function element() {
    return {
      value: "", children: [], handlers: {},
      get textContent() { return this.children.map((child) => child.textContent).join(""); },
      set textContent(text) { this.children = text ? [{ textContent: text }] : []; },
      appendChild(child) { this.children.push(child); return child; },
      setAttribute(name, value) { this[name] = value; },
      addEventListener(type, handler) { this.handlers[type] = handler; },
      focus() { this.focused = true; }
    };
  }
  const nodes = Object.fromEntries([
    "knowledge-search", "knowledge-search-btn", "knowledge-search-out", "knowledge-status"
  ].map((id) => [id, element()]));
  const requests = [];
  const context = vm.createContext({
    document: {
      getElementById: (id) => nodes[id] || null,
      createElement: element,
      createTextNode: (text) => ({ textContent: text })
    },
    window: { localStorage: { getItem: () => null } },
    fetch: (url) => new Promise((resolve, reject) => requests.push({ url, resolve, reject })),
    readJson: (response) => response,
    wireRefresh: (button) => assert.equal(button, null),
    // knowledge.js builds its controls with the component kit (core/kit.js);
    // the module's imports are stripped below, so the stub stands in for it.
    kit: {
      button: (opts, text) => {
        const b = element();
        b.className = (opts && opts.variant) || "";
        b.textContent = text;
        return b;
      }
    }
  });
  const source = readFileSync(join(here, "../features/knowledge.js"), "utf8")
    .replace(/^import .*;$/gm, "").replace(/^export /gm, "");
  vm.runInContext(source, context);
  context.bindKnowledge();
  return {
    nodes, requests,
    search(query) {
      nodes["knowledge-search"].value = query;
      nodes["knowledge-search-btn"].handlers.click();
    },
    async settle(index, failure) {
      if (failure) requests[index].reject(new Error("Unavailable"));
      else requests[index].resolve({ hits: [] });
      await new Promise((resolve) => setImmediate(resolve));
    }
  };
}

for (const failure of [false, true]) {
  test("knowledge search ignores an older " + (failure ? "failure" : "result"), async function () {
    const page = knowledgeSearchPage();
    page.search("older");
    page.search("current");
    await page.settle(1);
    assert.match(page.nodes["knowledge-search-out"].textContent, /current/);
    await page.settle(0, failure);
    assert.match(page.nodes["knowledge-search-out"].textContent, /current/);
    assert.match(page.nodes["knowledge-status"].textContent, /current/);
  });
}

test("editing a knowledge query clears results and invalidates the pending search", async function () {
  const page = knowledgeSearchPage();
  page.search("older");
  const input = page.nodes["knowledge-search"];
  input.value = "";
  input.handlers.input?.();
  await page.settle(0);
  assert.equal(page.nodes["knowledge-search-out"].textContent, "");
  assert.equal(page.nodes["knowledge-status"].textContent, "");
});

test("knowledge search failure still offers a working retry", async function () {
  const page = knowledgeSearchPage();
  page.search("notes");
  await page.settle(0, true);
  const output = page.nodes["knowledge-search-out"];
  assert.match(output.textContent, /Search failed: Unavailable/);
  const retry = output.children[0].children.find((child) => child.textContent === "Try again");
  retry.handlers.click();
  assert.equal(page.requests[1].url, "/api/knowledge/search?q=notes");
  await page.settle(1);
  const clear = output.children[0].children.find((child) => child.textContent === "Clear search");
  clear.handlers.click();
  assert.equal(page.nodes["knowledge-search"].value, "");
  assert.equal(output.textContent, "");
  assert.equal(page.nodes["knowledge-status"].textContent, "");
});

test("knowledge search empty offers to clear the query", function () {
  const src = readFileSync(join(here, "../features/knowledge.js"), "utf8");
  assert.match(src, /No documents mention/);
  assert.match(src, /Clear search/);
});

test("compare and arena empty lists sit in the picker, not only the status line", function () {
  const compare = readFileSync(join(here, "../../plugins/compare/app.js"), "utf8");
  const arena = readFileSync(join(here, "../features/arena.js"), "utf8");
  assert.match(compare, /No comparisons yet\. Run one with /);
  assert.match(arena, /No matches yet\. Run one with /);
});

test("Rooms does not steal Ctrl+K from the Jump palette", function () {
  const app = readFileSync(join(here, "../app.js"), "utf8");
  assert.doesNotMatch(app, /slack-quick-switch/);
  assert.doesNotMatch(app, /Switch to channel or DM/);
  const pal = readFileSync(join(here, "palette.js"), "utf8");
  assert.match(pal, /e\.key === "k" \|\| e\.key === "K"/);
  assert.match(html, /id="palette-open"[^>]*title="Jump to anything \(Ctrl\+K\)"/);
});

test("rooms filter and message search are search inputs", function () {
  assert.match(html, /type="search" id="chat-room-filter"/);
  assert.match(html, /type="search" id="chat-search-input"/);
  const app = readFileSync(join(here, "../app.js"), "utf8");
  assert.match(app, /chat-room-filter-empty/);
  assert.match(app, /No channel matches/);
});

test("steer row has a visible label", function () {
  assert.match(html, /<label[^>]*for="steer-input"[^>]*>Steer this turn<\/label>/);
});

test("empty Run control explains the disabled state", function () {
  const submit = html.slice(html.indexOf('id="submit"'), html.indexOf('id="submit"') + 220);
  assert.match(submit, /title="Write a task first"/);
  const src = readFileSync(join(here, "modelpicker.js"), "utf8");
  assert.match(src, /Write a task first/);
});

test("empty Rooms Send control explains the disabled state", function () {
  const send = html.slice(html.indexOf('id="chat-send"'), html.indexOf('id="chat-send"') + 220);
  assert.match(send, /title="Write a message first"/);
  const app = readFileSync(join(here, "../app.js"), "utf8");
  assert.match(app, /function syncChatSend/);
  assert.match(app, /Write a message first/);
  assert.match(app, /Pick a channel first/);
});

test("required marker covers a required input nested in its label", function () {
  assert.match(css, /label:has\(> input\[required\]\)::after/);
  assert.match(html, /id="models-edit-provider"[^>]*required/);
  assert.match(html, /id="models-edit-model"[^>]*required/);
});

test("Search field names conversations, not Find", function () {
  const src = readFileSync(join(here, "../../plugins/search/app.js"), "utf8");
  assert.match(src, /Search conversations/);
  assert.match(src, /setAttribute\("for", "search-q"\)/);
});

test("Board create goal is the primary action", function () {
  assert.match(html, /id="goal-add"[^>]*class="primary"|class="primary"[^>]*id="goal-add"/);
  assert.match(html, /id="board-empty-create"[^>]*class="primary"|class="primary"[^>]*id="board-empty-create"/);
  assert.match(html, /id="board-empty-create"[^>]*>New goal</);
});

test("create and save forms use a primary CTA", function () {
  assert.match(html, /id="knowledge-create"[^>]*class="primary"|class="primary"[^>]*id="knowledge-create"/);
  assert.match(html, /id="prompts-create"[^>]*class="primary"|class="primary"[^>]*id="prompts-create"/);
  assert.match(html, /id="workspace-new-save"[^>]*class="primary"|class="primary"[^>]*id="workspace-new-save"/);
  assert.match(html, /id="text-prompt-save"[^>]*class="primary"|class="primary"[^>]*id="text-prompt-save"/);
});

test("Settings surfaces the Enter-sends composer preference", function () {
  assert.match(html, /id="settings-enter-sends"/);
  assert.match(html, /Enter sends, Shift\+Enter makes a new line/);
});

test("empty log picker names the empty state", function () {
  const src = readFileSync(join(here, "logs.js"), "utf8");
  assert.match(src, /No log files yet/);
  assert.match(src, /logSelect\.disabled = true/);
});

test("rooms composer does not park a leftover hash in the text field", function () {
  const app = readFileSync(join(here, "..", "app.js"), "utf8");
  assert.doesNotMatch(app, /chat-composer::before/);
  const form = /<form class="([^"]*)" id="chat-form"/.exec(html);
  assert.ok(form, "missing the rooms composer's class list");
  assert.match(form[1], /\bflex-col\b/);
});

test("rooms message actions stay visible without hover", function () {
  // A pointer with no hover cannot reveal them, so the row's actions carry the
  // sheet's own `hover-none` variant, which compiles to @media (hover: none).
  const app = readFileSync(join(here, "..", "app.js"), "utf8");
  const src = readFileSync(join(here, "..", "tailwind.src.css"), "utf8");
  assert.match(src, /@custom-variant hover-none \(@media \(hover: none\)\)/);
  assert.match(app, /hover-none:flex/);
  assert.match(app, /CHAT_ACTIONS_CLASS/);
});

test("the channel topic is a keyboard control, not a clickable span", function () {
  // Setting a topic is an action, so the control that does it has to be a
  // control. It was a <span> with an onclick and nothing else: no role, no tab
  // stop, no key handler, so the task was reachable by mouse only and a screen
  // reader heard a text run rather than an action.
  const tag = /<(span|button)\b[^>]*id="chat-channel-topic"/.exec(html);
  assert.ok(tag, "no element carries the channel topic id");
  assert.equal(tag[1], "button", "the channel topic must be a <button>, not a styled span");
  const app = readFileSync(join(here, "..", "app.js"), "utf8");
  // A real <button> answers Enter and Space itself, so the keyboard half is
  // the markup rather than a second answer to the same key. What the script
  // owes it is a name and a DM that is not a focusable control.
  assert.match(app, /node\.setAttribute\("aria-label", dm \? "" : \(topic \? "Change channel topic: "/);
  assert.match(app, /node\.onclick = dm \? null : setChannelTopic/);
  assert.match(app, /node\.disabled = dm;/);
  // Opening a room and setting its topic both draw the control through the one
  // function, so the announced label cannot drift from the text on screen.
  assert.match(app, /renderChannelTopic\(room\)/);
});

test("rooms channel rows are 44px on coarse pointers", function () {
  // The row is utilities now, so the guard is a variant on it rather than a
  // media block: `pointer-coarse:` compiles to `@media (pointer: coarse)`.
  const app = readFileSync(join(here, "..", "app.js"), "utf8");
  assert.match(app, /pointer-coarse:min-h-11/);
  assert.match(app, /ROOMS_ROOM_ITEM_CLASS/);
});

test("System view has an on-page jump list", function () {
  assert.match(html, /aria-label="On this page"/);
  assert.match(html, /data-system-jump="settings-section"/);
  assert.match(html, /data-system-jump="mcp-section"/);
  assert.match(html, /id="system-progress"/);
  assert.match(html, /id="system-logs"/);
});

test("Run shape summary names the modes that are on", function () {
  const app = readFileSync(join(here, "../app.js"), "utf8");
  assert.match(app, /function syncRunShape/);
  assert.match(app, /bits\.join\(" · "\)/);
  assert.match(app, /el\.worktreeMode\.addEventListener\("change", updateComposerModeHint\)/);
  // The active state is a utility on the element now (group-data-[active=true]
  // on the summary, which reads the details' data-active), not a sheet rule.
  const html2 = readFileSync(join(here, "../index.html"), "utf8");
  assert.match(html2, /group-data-\[active=true\]:border-accent/);
});

test("rail Watch and Set up folds persist across loads", function () {
  const app = readFileSync(join(here, "../app.js"), "utf8");
  assert.match(app, /clanker\.railFolds/);
  assert.match(app, /function restoreRailFolds/);
  assert.match(app, /restoreRailFolds\(\)/);
});

test("session Delete explains it is permanent", function () {
  const del = html.slice(html.indexOf('id="session-delete"'), html.indexOf('id="session-delete"') + 220);
  assert.match(del, /Permanently delete this conversation/);
});

test("Search stays disabled until the query is long enough", function () {
  const src = readFileSync(join(here, "../../plugins/search/app.js"), "utf8");
  assert.match(src, /btn\.disabled = on \|\| tooShort/);
  assert.match(src, /Type at least /);
});

test("knowledge hint tells the reader to include a collection in chat", function () {
  assert.match(html, /Check Include in chat on a collection to add its documents to the next chat/);
  assert.doesNotMatch(html, /inject documents/);
  const kb = readFileSync(join(here, "../features/knowledge.js"), "utf8");
  assert.match(kb, /Check Include in chat on a collection to add its documents to the next chat/);
  assert.match(kb, /includeTxt\.textContent="Include in chat"/);
});

test("goal Isolated worktree label matches the composer toggle", function () {
  assert.match(html, /id="worktree-mode"/);
  assert.match(html, /id="goal-worktree"/);
  const composer = html.slice(html.indexOf('id="worktree-mode"') - 80, html.indexOf('id="worktree-mode"') + 180);
  const goal = html.slice(html.indexOf('id="goal-worktree"') - 20, html.indexOf('id="goal-worktree"') + 80);
  assert.match(composer, />Isolated worktree</);
  assert.match(goal, />Isolated worktree</);
  assert.doesNotMatch(html, /Use git worktree \(isolated branch\)/);
});

test("Prompts Use confirms before replacing an unsent task", function () {
  const src = readFileSync(join(here, "../features/prompts.js"), "utf8");
  assert.match(src, /function applyPromptToComposer/);
  assert.match(src, /Replace the unsent task with this prompt\?/);
  assert.match(src, /if\(dest\.value\.trim\(\)\)/);
  assert.match(src, /applyPromptToComposer\(p\.content\)/);
});

test("Compare pick asks before recording an irreversible choice", function () {
  const src = readFileSync(join(here, "../../plugins/compare/app.js"), "utf8");
  assert.match(src, /api\.confirm\("Pick answer " \+ a\.label \+ "\? You cannot change this later\."/);
  assert.match(src, /if \(yes\) (?:\{ )?recordPick\(doc\.id, a\.label\)/);
});

test("channel create turns spaces into hyphens as you type", function () {
  const app = readFileSync(join(here, "../app.js"), "utf8");
  assert.match(app, /replace\(\/\\s\+\/g, "-"/);
  assert.match(app, /\[\^a-zA-Z0-9_\\-\]/);
});

test("disabling a web UI plugin offers a reload control", function () {
  const src = readFileSync(join(here, "plugins.js"), "utf8");
  assert.match(src, /Reload page/);
  assert.match(src, /window\.location\.reload\(\)/);
});

test("showView waits for plugins before treating an unknown view as Chat", function () {
  const app = readFileSync(join(here, "../app.js"), "utf8");
  assert.match(app, /var pluginsReady = false/);
  assert.match(app, /pendingPluginView/);
  assert.match(app, /function markPluginsReady/);
  assert.match(app, /function viewBase/);
});

test("pluginApi offers POST, live bus, dialogs, workspace, icons, storage, session", function () {
  const src = readFileSync(join(here, "plugins.js"), "utf8");
  assert.match(src, /openSession(?::\s*function|\s*\()/);
  assert.match(src, /foldFind:\s*searchFoldFind/);
  assert.match(src, /postJSON(?::\s*function|\s*\()/);
  assert.match(src, /\bonLive(?::\s*onLive)?\s*[,}\n]/);
  assert.match(src, /emit(?::\s*function|\s*\()/);
  assert.match(src, /\/api\/live/);
  assert.match(src, /confirm:\s*uiConfirm/);
  assert.match(src, /prompt:\s*uiPrompt/);
  assert.match(src, /\btoast(?::\s*toast)?\s*[,}\n]/);
  assert.match(src, /workspace(?::\s*function|\s*\()/);
  assert.match(src, /\bicon(?::\s*icon)?\s*[,}\n]/);
  assert.match(src, /storage:\s*pluginStorage/);
  assert.match(src, /clanker\.plugin\./);
});

test("Board new-goal form sits behind a disclosure", function () {
  assert.match(html, /id="board-create-fold"/);
  const fold = html.slice(html.indexOf('id="board-create-fold"'), html.indexOf('id="card-form"'));
  assert.match(fold, /id="goal-form"/);
});

test("rooms copy uses the shared copy feedback helper", function () {
  const app = readFileSync(join(here, "../app.js"), "utf8");
  assert.match(app, /copyText\(m\.text, copyBtn, "Copy"/);
  assert.match(app, /function syncChatLogEmpty/);
});

test("failed list loads keep a visible retry in the panel", function () {
  assert.match(uiSrc, /export function showLoadError/);
  assert.match(uiSrc, /btn\.textContent = "Try again"/);
  // The empty half of the same shape: a panel that loaded and has nothing
  // in it says so with `.run-empty`, the one empty style the page already
  // has, rather than an inline colour that renders unlike every sibling.
  assert.match(uiSrc, /export function showEmptyState/);
  assert.match(uiSrc, /p\.className = "run-empty"/);
  const schedule = readFileSync(join(here, "../../plugins/schedule/app.js"), "utf8");
  const prompts = readFileSync(join(here, "../features/prompts.js"), "utf8");
  const knowledge = readFileSync(join(here, "../features/knowledge.js"), "utf8");
  const plugins = readFileSync(join(here, "plugins.js"), "utf8");
  const tools = readFileSync(join(here, "tools.js"), "utf8");
  const board = readFileSync(join(here, "../features/board.js"), "utf8");
  const search = readFileSync(join(here, "../../plugins/search/app.js"), "utf8");
  const compare = readFileSync(join(here, "../../plugins/compare/app.js"), "utf8");
  const arena = readFileSync(join(here, "../features/arena.js"), "utf8");
  const app = readFileSync(join(here, "../app.js"), "utf8");
  const logs = readFileSync(join(here, "logs.js"), "utf8");
  // The MCP list and config editor moved out of app.js into the lazily
  // imported System view module; the retry they render is the same one.
  const system = readFileSync(join(here, "../features/system.js"), "utf8");
  assert.match(schedule, /Try again/);
  assert.match(schedule, /clanker\.registerView/);
  assert.match(prompts, /showLoadError\(document\.getElementById\("prompts-list"\)/);
  assert.match(knowledge, /showLoadError\(document\.getElementById\("knowledge-list"\)/);
  assert.match(plugins, /showLoadError\(_el\.webuiPlugins/);
  assert.match(tools, /showLoadError\(_el\.tools/);
  assert.match(tools, /showLoadError\(box, msg, loadWorkflows\)/);
  assert.match(tools, /showLoadError\(box, msg, loadSkills\)/);
  assert.match(board, /showLoadError\(el\.board/);
  assert.match(board, /el\.boardEmpty\.hidden = !boardLoaded \|\| s\.cards\.length > 0/);
  assert.match(search, /Try again/);
  assert.match(compare, /showError\(list, msg, load\)/);
  assert.match(arena, /showLoadError\(byId\("arena-list"\)/);
  assert.match(app, /showLoadError\(el\.usage/);
  // The pinned-messages panel is the one list in app.js that answered a
  // failed load with a bare sentence, so closing and reopening the panel was
  // the only recovery a reader could find. The retry names the room, so it
  // re-runs this channel's load rather than the last one.
  assert.match(app, /showLoadError\(el\.chatPinsList, "Could not load pins: " \+ err\.message, loadChatPins\.bind\(null, room\)\)/);
  // The history lookup resolves ids the pinned rows render from. It is a
  // second, optional request: its failure used to fall into the panel's own
  // catch and replace rows already drawn with an error. Now it degrades.
  assert.match(app, /\.catch\(function \(\) \{ return \{ messages: \[\] \}; \}\)/);
  assert.match(app, /showEmptyState\(el\.chatPinsList,/);
  assert.match(system, /showLoadError\(list, msg, load\)/);
  assert.match(system, /function syncMcpTransportFields/);
  assert.match(system, /stdio needs a command to spawn/);
  assert.match(html, /data-mcp-for="stdio"/);
  assert.match(html, /data-mcp-for="http"/);
  // The form's labels carry `flex`, which outranks the UA [hidden] default, so
  // each of them states the hidden case. This was a `.models-edit-form label
  // [hidden]` rule the deferred sheet used to carry.
  const models = readFileSync(join(here, "../index.html"), "utf8");
  assert.match(models, /class="[^"]*\[hidden\]:hidden[^"]*">Local name</);
  assert.match(logs, /els\.logView\.textContent = msg/);
  assert.match(app, /Could not load rooms: /);
  assert.match(app, /Try again/);
  assert.match(app, /Channels unavailable/);
  const roomsCatch = app.slice(app.indexOf("Could not load rooms: "));
  assert.match(roomsCatch, /loadChatRooms/);
  const kb = readFileSync(join(here, "../features/knowledge.js"), "utf8");
  assert.match(kb, /Could not open this collection/);
  assert.match(kb, /openCollection\(id, docId\)/);
  assert.match(kb, /Search failed: /);
  assert.match(kb, /retry\.addEventListener\("click",doSearch\)/);
  const activity = readFileSync(join(here, "../../plugins/activity/app.js"), "utf8");
  assert.match(activity, /function drawFailure/);
  assert.match(activity, /Try again/);
  assert.match(activity, /api\.el\("button", CARD_CLASS, label\)/);
  assert.match(activity, /var CARD_CLASS = /);
});

test("templates and skills say when none are on file", function () {
  const tools = readFileSync(join(here, "tools.js"), "utf8");
  assert.match(tools, /No templates on file/);
  assert.match(tools, /No skills on file/);
  assert.doesNotMatch(tools, /box\.hidden = list\.length === 0/);
});

test("phone fields stay at 16px so iOS does not zoom on focus", function () {
  assert.match(css, /iOS Safari zooms the page when a focused field is under 16px/);
  // The guard is one grouped rule, so a selector may follow `.composer
  // textarea` inside it (the composer's two selects are in the same group).
  assert.match(css, /@media \(max-width: 40rem\) \{[\s\S]*?\.composer textarea,[^}]*font-size:\s*16px/);
  // Every bare <select> on the page is 14px by the global rule, so the guard
  // has to name it, or focusing one zooms iOS and never zooms back.
  assert.match(css, /(^|[,\s])select\s*(,[^{]*)?\{/m);
  // The composer's selects are 12px by a later rule, and a media query adds
  // no specificity, so the 16px has to be restated after it.
  const modelSelectPhone = lastIndexOfPattern(cascade, /\.composer \.model-select \{ font-size: 16px; \}/g);
  const modelSelectDesktop = cascade.search(/\.composer \.model-select \{\s*min-height: 30px;/);
  assert.ok(modelSelectDesktop >= 0 && modelSelectPhone > modelSelectDesktop,
    "the phone composer model selects must override the 12px desktop size");
  // These selectors set a smaller size after the page-wide guard. A later
  // 40rem block has to put 16px back or iOS Safari zooms the page on focus.
  // The rail's own search field carries its phone guard as a utility, like the
  // other fields whose rule moved over.
  const railField = /<input class="([^"]*)" type="search" id="session-filter"/.exec(html);
  assert.ok(railField, "missing the rail's session filter");
  assert.match(railField[1], /max-\[640px\]:\[font-size:16px\]/, "phone rail search must override the desktop size");
  // The board's quick-add textarea wears the 14px `text-sm` class, which beats
  // the page-wide element guard, so it carries its own phone reset as a utility
  // like every other field that kept a class-level size.
  const board = readFileSync(join(here, "../features/board.js"), "utf8");
  const addField = /qaTextarea\.className = (\w+)/.exec(board);
  assert.ok(addField, "the quick-add textarea carries no class at all");
  assert.match(board,
    new RegExp(`var ${addField[1]} = "[^"]*max-\\\[640px\\\]\\:\\[font-size\\:16px\\]`),
    "phone quick-add must override the 14px desktop size");
  // The rooms field carries its own phone guard as a utility, since the class
  // the old selector named is gone.
  const roomsField = /<input class="([^"]*)" type="text" id="chat-text"/.exec(html);
  assert.ok(roomsField, "missing the rooms composer field");
  assert.match(roomsField[1], /max-\[640px\]:\[font-size:16px\]/, "phone Rooms composer must override the desktop size");
  // The rail's workspace picker carries its own guard beside the desktop size.
  assert.match(html, /\[&_select\]:max-\[640px\]:\[font-size:16px\]/, "phone workspace picker must override the desktop size");
});

test("accent pill is primary/#submit only, not every unmarked button", function () {
  // A bare `button` rule still must not paint accent.
  // `button.primary, #submit` is the accent pill; a selector list that only
  // names bare `button` must not paint it.
  assert.doesNotMatch(css, /(^|[,\s])button\s*(,[^{]*)?\{[^}]*background:\s*var\(--accent\)/m);
  const primary = ruleBody("button.primary");
  assert.match(primary, /background:\s*var\(--accent\)/);
  assert.match(html, /id="submit"[^>]*class="primary|class="primary[^"]*"[^>]*id="submit"/);
});

test("Search and Create channel use a primary CTA", function () {
  const search = readFileSync(join(here, "../../plugins/search/app.js"), "utf8");
  assert.match(search, /api\.el\("button", "primary", "Search conversations"\)/);
  assert.match(html, /id="chat-create-confirm"[^>]*class="primary"|class="primary"[^>]*id="chat-create-confirm"/);
  assert.match(html, /id="chat-create-confirm"[^>]*>Create channel</);
  assert.match(html, /id="config-editor-save"[^>]*class="primary"|class="primary"[^>]*id="config-editor-save"/);
  const app = readFileSync(join(here, "../app.js"), "utf8");
  assert.match(app, /btn\.className = "primary"/);
  assert.match(app, /btn\.textContent = "Create a channel"/);
});

test("Fleet empty roster points at System Config instead of the phonebook", function () {
  const src = readFileSync(join(here, "../features/fleet.js"), "utf8");
  assert.match(src, /Add a peer in System → Config/);
  assert.match(src, /Open Config/);
  assert.match(src, /function navToSystemConfig/);
  assert.match(src, /Open Rooms/);
  assert.match(src, /Open Chat/);
  assert.match(src, /function navToChat/);
  assert.match(src, /"primary", "Open Config"/);
  assert.doesNotMatch(src, /phonebook/);
  assert.doesNotMatch(src, /\[\[peers\]\]/);
});

test("Activity empty state offers to open the board", function () {
  const src = readFileSync(join(here, "../../plugins/activity/app.js"), "utf8");
  assert.match(src, /Nothing recorded yet/);
  assert.match(src, /Open kanban/);
  assert.match(src, /"primary", "Open kanban"/);
  assert.match(src, /api\.showView\("kanban"\)/);
  // The card button's 44px touch target was a `@media (max-width: 40rem)` rule
  // in the plugin's own sheet. The sheet is gone: the port moved it onto the
  // class string as the max-[40rem] and pointer-coarse variants, so that is
  // where the guard is asserted now.
  assert.match(src, /max-\[40rem\]:min-h-11/);
  assert.match(src, /pointer-coarse:min-h-11/);
});

test("Knowledge add-document is a primary CTA", function () {
  const src = readFileSync(join(here, "../features/knowledge.js"), "utf8");
  assert.match(src, /kit\.button\(\{variant:"primary", type:"submit"\}/);
  assert.match(src, /kit\.button\(\{variant:"primary"\}, "Add collection"\)/);
  assert.match(src, /"Add document"/);
});

function configEditorHarness() {
  const source = readFileSync(join(here, "../features/system.js"), "utf8");
  const nodes = new Map();
  const events = {};
  const requests = [];
  const confirmations = [];
  for (const name of ["file", "text", "code", "note", "save", "reload"]) {
    nodes.set("config-editor-" + name, {
      value: name === "file" ? "config.local.toml" : "",
      textContent: "",
      disabled: false,
      parentElement: {},
      handlers: {},
      addEventListener(type, handler) { this.handlers[type] = handler; },
    });
  }
  const context = vm.createContext({
    document: { getElementById: (id) => nodes.get(id) },
    window: { addEventListener: (type, handler) => { events[type] = handler; } },
    fetch(url, options) {
      return new Promise((resolve, reject) => { requests.push({ url, options, resolve, reject }); });
    },
    readJson: (data) => data,
    paintTomlInto: (text, code) => { code.textContent = text.value; },
    uiConfirm(message) { confirmations.push(message); return Promise.resolve(false); },
  });
  const start = source.indexOf("function bindConfigEditor() {");
  const end = source.indexOf("\n}\n", start) + 2;
  vm.runInContext(source.slice(start, end) + "\nbindConfigEditor();", context);
  return {
    node: (name) => nodes.get("config-editor-" + name),
    requests,
    confirmations,
    dirty() {
      let prevented = false;
      events.beforeunload({ preventDefault() { prevented = true; } });
      return prevented;
    },
    settle: () => new Promise((resolve) => setImmediate(resolve)),
  };
}

test("config save keeps edits typed during the request unsaved", async function () {
  const h = configEditorHarness();
  h.requests.shift().resolve({ content: "original" });
  await h.settle();
  h.node("text").value = "submitted";
  h.node("save").handlers.click();
  assert.equal(h.node("file").disabled, true);
  assert.equal(h.node("reload").disabled, true);
  h.node("save").handlers.click();
  assert.equal(h.requests.length, 1, "saving twice must not start competing writes");
  const save = h.requests.shift();
  assert.deepEqual(JSON.parse(save.options.body), { file: "config.local.toml", content: "submitted" });
  h.node("text").value = "newer edits";
  h.node("text").handlers.input();
  save.resolve({ ok: true });
  await h.settle();
  assert.equal(h.node("text").value, "newer edits");
  assert.equal(h.dirty(), true, "newer text must retain the unload warning");
  assert.match(h.node("note").textContent, /unsaved/i);
  h.node("reload").handlers.click();
  await h.settle();
  assert.equal(h.confirmations.length, 1, "reload must still ask before discarding newer edits");
  assert.equal(h.requests.length, 0);
  h.node("save").handlers.click();
  h.requests.shift().resolve({ ok: true });
  await h.settle();
  assert.equal(h.dirty(), false);
  assert.match(h.node("note").textContent, /^Saved\./);
});

test("config save failures retain edits and allow retry", async function () {
  const h = configEditorHarness();
  h.requests.shift().resolve({ content: "original" });
  await h.settle();
  h.node("text").value = "submitted";
  h.node("save").handlers.click();
  h.requests.shift().reject(new Error("connection lost"));
  await h.settle();
  assert.equal(h.node("text").value, "submitted");
  assert.equal(h.dirty(), true);
  assert.equal(h.node("save").disabled, false);
  assert.equal(h.node("file").disabled, false);
  assert.equal(h.node("reload").disabled, false);
  assert.match(h.node("note").textContent, /connection lost/);
});

test("rooms own-message actions are labeled and report a failed write", function () {
  const app = readFileSync(join(here, "../app.js"), "utf8");
  assert.match(app, /editBtn\.textContent = "Edit"/);
  assert.match(app, /delBtn\.textContent = "Delete"/);
  assert.match(app, /Could not pin that message/);
  assert.match(app, /Could not save the edit/);
  assert.match(app, /Could not delete that message/);
  assert.doesNotMatch(app, /editBtn\.textContent = "✏️"/);
  assert.doesNotMatch(app, /delBtn\.textContent = "🗑️"/);
});

function buttonElement(id) {
  const re = new RegExp(`<button\\b[^>]*\\bid="${id}"[^>]*>[\\s\\S]*?</button>`);
  const m = html.match(re);
  assert.ok(m, "missing button #" + id);
  return m[0];
}

test("icon actuators carry a glyph and not the labeled-button face", function () {
  const app = readFileSync(join(here, "../app.js"), "utf8");
  const icons = [
    "rail-collapse", "help-open", "voice-btn", "workspace-new", "workspace-remove",
    "chat-sidebar-toggle", "chat-search-toggle", "chat-pin-toggle", "chat-refresh",
    "chat-search-close", "chat-pins-close", "chat-emoji-btn", "chat-create-room",
  ];
  const mounted = {
    "rail-collapse": /mountIcon\(\s*document\.getElementById\("rail-collapse"\)/,
    "help-open": /mountIcon\(\s*el\.helpOpen\b/,
    "voice-btn": /mountIcon\(\s*document\.getElementById\("voice-btn"\)/,
    "chat-sidebar-toggle": /mountIcon\(\s*document\.getElementById\("chat-sidebar-toggle"\)/,
    "chat-search-toggle": /mountIcon\(\s*document\.getElementById\("chat-search-toggle"\)/,
    "chat-pin-toggle": /mountIcon\(\s*document\.getElementById\("chat-pin-toggle"\)/,
    "chat-refresh": /mountIcon\(\s*document\.getElementById\("chat-refresh"\)/,
    "chat-search-close": /mountIcon\(\s*document\.getElementById\("chat-search-close"\)/,
    "chat-pins-close": /mountIcon\(\s*document\.getElementById\("chat-pins-close"\)/,
    "chat-emoji-btn": /mountIcon\(\s*document\.getElementById\("chat-emoji-btn"\)/,
  };
  for (const id of icons) {
    const el = buttonElement(id);
    assert.doesNotMatch(el, /\bsecondary\b/, "#" + id + " wears the labeled-button face");
    assert.match(el, /\bicon-btn\b/, "#" + id + " has no icon face");
    const inner = el.replace(/^[^>]*>/, "").replace(/<\/button>$/, "").trim();
    if (inner.length === 0) {
      assert.match(app, mounted[id], "#" + id + " has no glyph mount");
    }
  }
});

test("masthead, rail, and composer labels stay inside the control", function () {
  assert.match(css, /#app-page,\s*#app-masthead,\s*#rail,\s*#task-form\s*\{[^}]*min-width:\s*0[^}]*max-width:\s*100%/);
  assert.match(css, /#app-page\s*\{[^}]*overflow-x:\s*hidden/);
  assert.match(css, /#app-masthead\s*\{[^}]*overflow:\s*hidden/);
  assert.match(css, /#rail-toggle,\s*#palette-open,\s*#theme-toggle,\s*#header-model,\s*#composer-model\s*\{[^}]*overflow:\s*hidden[^}]*text-overflow:\s*ellipsis/);
  assert.match(css, /\.rail-tab\s*\{[^}]*overflow:\s*hidden[^}]*text-overflow:\s*ellipsis/);
  // A base-layer display:none loses to the chips' inline-flex utility, so the
  // phone hide has to be a utility too or the lamps paint across Jump.
  for (const id of ["instance-chip", "peers-chip", "session-chip", "help-open"]) {
    const tag = html.match(new RegExp(`<[^>]*\\bid="${id}"[^>]*>`));
    assert.ok(tag, "missing #" + id);
    assert.match(tag[0], /max-\[640px\]:hidden/, "#" + id + " stays on a phone and collides");
  }
  for (const id of ["palette-open", "theme-toggle", "header-model"]) {
    const tag = html.match(new RegExp(`<[^>]*\\bid="${id}"[^>]*>`));
    assert.ok(tag, "missing #" + id);
    assert.match(tag[0], /min-w-0/, "#" + id + " cannot shrink");
    assert.match(tag[0], /overflow-hidden/, "#" + id + " lets its label paint outside");
  }
});

test("shell fixes use cabinet tokens, not a one-off shadow or a second palette", function () {
  const face = css.match(/button\.icon-btn\s*\{[^}]+\}/);
  assert.ok(face, "missing icon-btn rule");
  assert.match(face[0], /var\(--fg-muted\)/);
  assert.match(face[0], /var\(--radius-pill\)/);
  assert.match(face[0], /box-shadow:\s*none/);
  assert.doesNotMatch(face[0], /#[0-9a-fA-F]{3,8}\b/);
  const hover = css.match(/button\.icon-btn:hover,\s*button\.icon-btn:focus-visible\s*\{[^}]+\}/);
  assert.ok(hover, "missing icon-btn hover rule");
  assert.match(hover[0], /var\(--rule\)/);
  assert.match(hover[0], /var\(--surface-2\)/);
  assert.match(hover[0], /var\(--fg\)/);
  assert.doesNotMatch(hover[0], /#[0-9a-fA-F]{3,8}\b/);
  assert.doesNotMatch(html, /0_0_3rem/);
  assert.match(html, /shadow-\[var\(--lift-high\)\]/);
  const chat = buttonElement("new-chat");
  assert.match(chat, /\bprimary\b/);
  assert.doesNotMatch(chat, /\bsecondary\b/);
  assert.doesNotMatch(chat, /black\)/);
});

test("a count is worded through plural(), never glued to an English noun", function () {
  /* "1 characters" in a button title is the shape of the bug: `plural()` picks
     the right form for Polish one/few/many, and a hand-written `n + " " + word`
     is wrong there whichever locale ships. Walk the shipped page and plugin
     sources and flag the glued shape. A plural noun with no count at all
     ("Save prompt") does not match, and neither does a count that is one of
     two numbers ("3 of 8 nodes match"). */
  const { readdirSync } = require("node:fs");
  const roots = [join(here, ".."), join(here, "..", "..", "plugins")];
  const hits = [];
  /* `<count> + " <noun>s`", the concatenation every offender used. The
     noun is followed by whatever the sentence continues with — a space, a
     closing quote, a comma — so the boundary is any non-word character.

     The count is any formatted number, not only `.length`, and the noun is
     any bare English word, not only one ending in `s`. This scanner matched
     just `<expr>.length + " nouns"` and a bare `count + " nouns"`, so
     `fmtInt(n) + " tokens"` walked past it, and so did
     `fmtInt(n) + " prompt"` -- the noun there reads singular in English
     ("1 prompt + 2 completion") while Polish, Russian and Arabic still take
     three, four or six forms off the count. The defect this rule exists for
     is a number glued to an English word, so it keys on that, not on which
     formatter supplied the number or whether the word ends in "s".

     A unit abbreviation is not that defect and stays out of scope: `tok` is
     "tokens" shortened the way "kB" shortens "kilobyte", which is how every
     locale writes a token count per run, and Intl has no unit for it. What
     would be wrong is the separator or the digits beside it, and those are
     the number formatter's job -- see `fmtBytes` for the shipped pattern. */
  const glued = /\b(?:(\w+)\.length|count|fmtInt\([^)]*\))\s*\+\s*"\s([a-z]{3,})(?=\s|[",.·+/)])/;
  const bare = /\bcount\s*\+\s*"\s([a-z]{3,})(?=\s|[",.·+/)])/;
  // A unit abbreviation, not an English noun: it is exempt from the rule.
  const isUnit = (word) => word === "tok";
  function walk(dir) {
    for (const e of readdirSync(dir, { withFileTypes: true })) {
      const p = join(dir, e.name);
      if (e.isDirectory()) {
        if (e.name === "vendor" || e.name === "node_modules") continue;
        walk(p);
      } else if (/\.(js|mjs)$/.test(e.name) && !/\.test\./.test(e.name)) {
        const rel = p.slice(join(here, "..", "..").length + 1);
        readFileSync(p, "utf8").split("\n").forEach((line, i) => {
          const m = line.match(glued) || line.match(bare);
          if (m && !isUnit(m[2])) hits.push(rel + ":" + (i + 1) + ": " + m[0].trim());
        });
      }
    }
  }
  for (const r of roots) walk(r);
  assert.deepEqual(hits, [], "say it with plural(n, {one, other}):\n" + hits.join("\n"));
});

// A canvas has no accessible name and no fallback content: everything drawn
// into it is pixels, and a screen reader gets an unnamed graphic at best. The
// two animated floors therefore ship `aria-hidden` and carry their state in a
// sibling live region instead (#fleet-floor-status, #arena-status), which is
// what the draw loops write on every frame and on the reduced-motion still.
//
// This was documented but not shipped: features/arena.js's header, the
// index.html comment above #arena-stage3d, and syncStageMode's comment all
// say the decorative contract is "inherited from #arena-stage", and #arena-
// stage carried no aria-hidden at all, so both arenas and both fleet floors
// announced themselves as an unlabelled graphic.
test("animated canvases are hidden and their state lives in words", function () {
  // #arena-stage holds both decorative stages (the canvas and the three.js
  // one, whose labels are canvas textures), so hiding the wrapper covers both.
  // #fleet-floor cannot be hidden wholesale: its #fleet-floor-status caption
  // is the text alternative and is a descendant.
  const wrapper = html.match(/<div[^>]*\bid="arena-stage"[^>]*>/);
  assert.ok(wrapper, "missing #arena-stage");
  assert.match(wrapper[0], /\baria-hidden="true"/,
    "#arena-stage must be aria-hidden: it is decorative and #arena-status carries its state");

  const floor = html.match(/<canvas[^>]*\bid="fleet-canvas"[^>]*>/);
  assert.ok(floor, "missing #fleet-canvas");
  assert.match(floor[0], /\baria-hidden="true"/,
    "#fleet-canvas must be aria-hidden: #fleet-floor-status carries its state");

  // And the alternative has to exist, or hiding the canvas only hides
  // everything: each of the two floors names a sibling the draw loop writes.
  for (const id of ["fleet-floor-status", "fleet-status", "arena-status"]) {
    assert.ok(html.includes(`id="${id}"`), `the text alternative ${id} must exist`);
  }
});


const boardSrc2 = readFileSync(join(here, "..", "features", "board.js"), "utf8");
const fleetSrc2 = readFileSync(join(here, "..", "features", "fleet.js"), "utf8");
const paletteSrc2 = readFileSync(join(here, "palette.js"), "utf8");

test("the column menu is a menu: expanded state, first item focused, Escape returns focus", function () {
  assert.match(boardSrc2, /menuBtn\.setAttribute\("aria-haspopup", "menu"\)/);
  assert.match(boardSrc2, /menuBtn\.setAttribute\("aria-expanded", "true"\)/);
  assert.match(boardSrc2, /firstItem\.focus\(\)/);
  assert.match(boardSrc2, /closeMenu\(true\)/);
});

test("the shared popup dismissal closes on Escape and restores focus", function () {
  assert.match(boardSrc2, /closeOnEscape/);
  assert.match(boardSrc2, /extra\.focus\(\)/);
});

test("the card-detail move menu names its items and its state", function () {
  assert.match(boardSrc2, /moveBtn\.setAttribute\("aria-expanded", "true"\)/);
  assert.match(boardSrc2, /opt\.setAttribute\("role", "menuitem"\)/);
});

test("the board list view words Late and Soon, not colour alone", function () {
  assert.match(boardSrc2, /dueTd\.textContent="Late /);
  assert.match(boardSrc2, /dueTd\.textContent="Soon /);
});

test("the fleet DM card click is a mouse shortcut beside its Open button", function () {
  assert.match(fleetSrc2, /mouse shortcut to the same Open button/);
  assert.ok(!/card\.tabIndex/.test(fleetSrc2));
});

test("the palette input closes on Escape", function () {
  assert.match(paletteSrc2, /paletteInput\.addEventListener\("keydown"/);
  assert.ok(paletteSrc2.includes("overlayClose(_el.palette)"));
});

test("card-detail fields carry accessible names", function () {
  for (const label of [
    'qaTextarea.setAttribute("aria-label"',
    'txtIn.setAttribute("aria-label"',
    'bodyIn.setAttribute("aria-label"',
    'deadlineInput.setAttribute("aria-label"',
    'depPick.setAttribute("aria-label"',
  ]) {
    assert.ok(boardSrc2.includes(label), "missing " + label);
  }
});
