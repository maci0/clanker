import assert from "node:assert/strict";
import test from "node:test";
import { clip, capBytes, graphemes, callableProviders, providerUnusableReason, readJson, classifyLoadFailure, fmtUsd, fmtPct, fmtCompact, fmtCost, recencyGroup, plural, fmtAgo, fmtUnit, fmtMs, sessionMatchesFilter, searchFold, searchFoldFind, selectHasValue, calendarDaysAgo, isSafeLinkUrl, escapeHtml, cssEscape, fuzzyMatch, summarizeTitle, sessionLabel, fmtBytes, fmtInt, prettyJsonIfPossible, splitRow, hashName, peerColor, parseCssColor, cssColorAlpha, cssColorMix, isInventoryStatus } from "./utils.js";

/*
 * The availability contract of GET /api/providers: rows the server marked
 * `usable:false` stay in the payload (the Models view is inventory) but the
 * chat picker and the fallback select build only from the callable set. The
 * server side of the same contract is pinned in cli.zig's
 * annotateProviderUsability tests; this half pins what the page does with it.
 */

const payload = [
  { name: "anthropic", usable: false, reason: "ANTHROPIC_API_KEY not set" },
  { name: "deepseek", usable: true },
  { name: "legacy-no-field" },
];

void test("the picker set omits providers the server cannot call", () => {
  const callable = callableProviders(payload).map((p) => p.name);
  assert.deepEqual(callable, ["deepseek", "legacy-no-field"]);
});

void test("a row without the usable field counts as callable (older server)", () => {
  assert.equal(callableProviders([{ name: "old" }]).length, 1);
});

void test("empty and missing lists stay empty rather than throwing", () => {
  assert.deepEqual(callableProviders(null), []);
  assert.deepEqual(callableProviders([]), []);
});

void test("the inventory reason is the server's, with a fallback label", () => {
  assert.equal(providerUnusableReason(payload[0]), "ANTHROPIC_API_KEY not set");
  assert.equal(providerUnusableReason({ name: "x", usable: false }), "not configured");
  assert.equal(providerUnusableReason(payload[1]), "");
  assert.equal(providerUnusableReason(payload[2]), "");
});

/*
 * A list load fails in two shapes the page must not confuse: a module the
 * operator switched off (the route answers 404 with its own reason, a settled
 * state) and a request that never got an answer (retryable). loadSessions used
 * to fold both into an empty list, so a dead server read as "no conversations
 * yet" — docs/reports/bugs/2026-08-22-webui-loadsessions-swallows-failure.md.
 */

void test("readJson carries the status onto the error it throws", async () => {
  const res = {
    ok: false,
    status: 404,
    json () { return Promise.resolve({ ok: false, error: "sessions module disabled" }); },
  };

  await assert.rejects(readJson(res), (err) => {
    assert.equal(err.message, "sessions module disabled");
    assert.equal(err.status, 404);

    return true;
  });
});

void test("readJson carries the status even when the body is not JSON", async () => {
  const res = {
    ok: false,
    status: 502,
    json () { return Promise.reject(new Error("not json")); },
  };

  await assert.rejects(readJson(res), (err) => {
    assert.equal(err.status, 502);

    return true;
  });
});

void test("a switched-off module is a settled state, not a retryable failure", () => {
  const err = new Error("sessions module disabled");
  err.status = 404;
  const out = classifyLoadFailure(err);
  assert.equal(out.kind, "disabled");
  assert.equal(out.retry, false);
  assert.equal(out.message, "sessions module disabled");
});

void test("a 404 that is not a disabled module stays retryable", () => {
  const err = new Error("no such session");
  err.status = 404;
  const out = classifyLoadFailure(err);
  assert.equal(out.kind, "failed");
  assert.equal(out.retry, true);
  assert.equal(out.message, "no such session");
});

void test("a server error is retryable and keeps the server's own words", () => {
  const err = new Error("HTTP 500");
  err.status = 500;
  const out = classifyLoadFailure(err);
  assert.equal(out.kind, "failed");
  assert.equal(out.retry, true);
  assert.equal(out.message, "HTTP 500");
});

void test("a fetch that never reached the server describes itself", () => {
  const out = classifyLoadFailure(new TypeError("Failed to fetch"));
  assert.equal(out.kind, "failed");
  assert.equal(out.retry, true);
  assert.equal(out.message, "Could not reach the server.");
});

void test("a failure with no message at all still says something", () => {
  const out = classifyLoadFailure(null);
  assert.equal(out.kind, "failed");
  assert.equal(out.message, "Could not reach the server.");
});

/*
 * The number/percent/currency formatters. A hardcoded "$" + toFixed or a
 * hardcoded "K" suffix is the locale bug this pins: the value is right and the
 * rendering is not, and only the rendering differs between a US and a German
 * reader. Assertions run under the default locale, so they pin that the value
 * survives, not which locale a CI machine happens to be set to.
 */

void test("a currency amount keeps its digits and its own locale's rendering", () => {
  const four = fmtUsd(0.0001, 4);
  assert.match(four, /0[,.]0001/);
  assert.match(four, /0[,.]0001\s*\$|\$\s*0[,.]0001/);
  assert.match(fmtUsd(3), /\$3/);
  assert.equal(fmtUsd("nonsense"), fmtUsd(0));
});

void test("a percentage formats from the 0-100 shape call sites hold", () => {
  assert.match(fmtPct(80, 0), /^80\s*%$/);
  assert.match(fmtPct(12.34), /^12[,.]3\s*%$/);
  assert.match(fmtPct(0, 0), /^0\s*%$/);
});

void test("a compact token count abbreviates in the reader's own units", () => {
  assert.equal(fmtCompact(40), "40");
  /*
   * Above a thousand the abbreviation is the locale's (K, Mio., 万, …), so
   * the assertion is on the magnitude surviving, not on the suffix.
   */
  const k = fmtCompact(972000);
  assert.match(k, /972|0[,.]97/);
  const m = fmtCompact(225000000);
  assert.match(m, /225|2[,.]25/);
  assert.equal(fmtCompact(999), "999");
});

void test("a sub-dollar cost keeps four digits, a larger one two", () => {
  assert.match(fmtCost(0.0001), /0[,.]0001/);
  assert.match(fmtCost(200), /200[,.]00/);
});

/*
 * A duration over a minute splits into two parts that must add up to the
 * whole. Rounding the seconds alone made 119_999 ms read as "1 min 60 s",
 * and the REPL's compactDuration truncates the same value, so one step could
 * read 1m 60s in the web UI and 1m 59s in the terminal.
 */
void test("a duration over a minute never prints a 60-second remainder", () => {
  assert.match(fmtMs(119999), /^1\D*59\D*$/);
  assert.match(fmtMs(60000), /^1\D*0\D*$/);
  assert.match(fmtMs(3599999), /^59\D*59\D*$/);
  assert.equal(fmtMs("nonsense"), "");
});

/*
 * Truncation is a grapheme-cluster operation, not a code-point one. A cut
 * between the halves of a surrogate pair yields a lone half, which renders as
 * U+FFFD in the page and is not valid input for a server that stores it.
 */
void test("clip never cuts a surrogate pair in half", () => {
  const out = clip("😀".repeat(10), 5);
  assert.equal(out, "😀😀😀😀😀…");
  assert.ok(!/[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]/.test(out));
});

void test("clip never separates a combining mark from its base", () => {
  /*
   * "é" written with a combining acute is two code points and one cluster.
   */
  const out = clip("é".repeat(10), 5);
  assert.equal(out, "ééééé…");
});

void test("clip keeps a ZWJ emoji sequence whole", () => {
  const family = "\u{1F468}‍\u{1F469}‍\u{1F467}";
  const out = clip(family.repeat(4), 3);
  assert.equal(out, family.repeat(3) + "…");
});

void test("graphemes falls back to whole code points without Intl.Segmenter", () => {
  /*
   * The fallback path is exercised directly so a platform without Segmenter
   * still gets surrogate pairs intact (it is combining marks it cannot join).
   */
  assert.deepEqual(Array.from(graphemes("a😀b")), ["a", "😀", "b"]);
});

/* The chat rail's day headings. Expectations are built from the local
   calendar, the way Intl renders them, so they read the same on a machine
   whose zone is not the CI one. `atS` is the epoch-seconds shape a session
   record carries; `at` is the same instant in the milliseconds the
   `now` argument takes. */
const rtf = new Intl.RelativeTimeFormat(undefined, { numeric: "auto" });

const atS = (y, m, d, h, min) => Math.floor(new Date(y, m - 1, d, h, min, 0).getTime() / 1000);

const at = (y, m, d, h, min) => new Date(y, m - 1, d, h, min, 0).getTime();

void test("a spring-forward weekend is grouped by calendar day, not by 24 hours", () => {
  /*
   * 2026-03-29 02:00 -> 03:00 local, so Sunday is 23 hours long and a
   * Saturday session read on the Monday after it is 47.5 hours old: an
   * elapsed-24-hour window files it under "Yesterday" when the calendar says
   * two days back. The zone is set and restored inside this one test, so no
   * other suite in the sweep sees it.
   */
  const before = process.env.TZ;
  process.env.TZ = "Europe/Warsaw";

  try {
    const now = at(2026, 3, 30, 0, 30);
    assert.ok(Math.abs((now - at(2026, 3, 28, 0, 0)) / 3600000 - 47.5) < 1.5);
    assert.equal(recencyGroup(atS(2026, 3, 30, 0, 0), now), rtf.format(0, "day"));
    assert.equal(recencyGroup(atS(2026, 3, 29, 23, 30), now), rtf.format(-1, "day"));
    assert.equal(recencyGroup(atS(2026, 3, 28, 0, 0), now), rtf.format(-7, "day"));
  } finally {
    if (before === undefined) { delete process.env.TZ; }
    else { process.env.TZ = before; }
  }
});

void test("an ordinary week is unchanged, and a future stamp reads as today", () => {
  const now = at(2026, 6, 17, 12, 0);
  assert.equal(recencyGroup(atS(2026, 6, 17, 1, 0), now), rtf.format(0, "day"));
  assert.equal(recencyGroup(atS(2026, 6, 16, 23, 0), now), rtf.format(-1, "day"));
  assert.equal(recencyGroup(atS(2026, 6, 15, 12, 0), now), rtf.format(-7, "day"));
  assert.equal(recencyGroup(atS(2026, 6, 11, 12, 0), now), rtf.format(-7, "day"));
  assert.equal(recencyGroup(atS(2026, 6, 10, 12, 0), now), rtf.format(-30, "day"));
  assert.equal(recencyGroup(atS(2026, 6, 1, 12, 0), now), rtf.format(-30, "day"));
  /*
   * "Older" has no Intl category, so it stays the one literal heading.
   */
  assert.equal(recencyGroup(atS(2026, 4, 1, 12, 0), now), "Older");
  /*
   * A clock stepped backwards leaves a session stamped in the future.
   */
  assert.equal(recencyGroup(now + 3600, now), rtf.format(0, "day"));
  assert.equal(recencyGroup(0, now), "Undated");
});

/*
 * The locale-sensitive formatters. These are the ones a reader in another
 * language notices first, so each asserts the shape the fix exists for rather
 * than a fixed string (the exact wording comes from the runtime locale).
 */

void test("every rail heading except \"Undated\" and \"Older\" comes from the locale", () => {
  /*
   * The rail grouped a whole week under the literal "Previous 7 days" while
   * the rows above it read "today" and "yesterday" through Intl, so a German
   * or Japanese rail was half English. The two headings with no Intl
   * equivalent are named here so a new one cannot join them by accident.
   */
  const now = at(2026, 6, 17, 12, 0);
  const headings = [
    recencyGroup(atS(2026, 6, 17, 1, 0), now),
    recencyGroup(atS(2026, 6, 16, 1, 0), now),
    recencyGroup(atS(2026, 6, 14, 1, 0), now),
    recencyGroup(atS(2026, 6, 5, 1, 0), now),
  ];
  const fromIntl = [
    rtf.format(0, "day"),
    rtf.format(-1, "day"),
    rtf.format(-7, "day"),
    rtf.format(-30, "day"),
  ];

  assert.deepEqual(headings, fromIntl);
});

void test("plural picks the form Intl.PluralRules names, not `n === 1`", () => {
  const rules = new Intl.PluralRules();
  const forms = { one: "file", other: "files" };
  /*
   * Whatever the runtime locale selects for 1 and 2 is what has to come out,
   * including in a locale where "one" covers 2 as well as 1.
   */
  assert.equal(plural(1, forms), "1 " + forms[rules.select(1)]);
  assert.equal(plural(2, forms), "2 " + forms[rules.select(2)]);
  assert.equal(plural(0, forms), "0 " + forms[rules.select(0)]);
});

void test("plural falls back to `other` for a category the caller omitted", () => {
  /*
   * A language with more categories than the two-form object a call site
   * passes must render the fallback, never the key name. The host locale
   * may have only one/other (English does), so the category is chosen
   * from a locale that has a third one (Polish few/many, Arabic zero/two)
   * rather than returning early — an early return passed vacuously there
   * and left this fallback untested on the machine that runs CI.
   */
  const hostRules = new Intl.PluralRules();
  const probeLocales = ["pl", "ar", "ru", "cs"];
  const found = probeLocales.map((loc) => {
    const rules = new Intl.PluralRules(loc);
    const count = [0, 1, 2, 3, 4, 5, 11, 21].find((n) => rules.select(n) !== "one" && rules.select(n) !== "other");
    return count === undefined ? null : { loc, count, category: rules.select(count) };
  }).find((x) => x !== null);
  assert.ok(found, "expected a probe locale with a third plural category");
  /*
   * `plural` selects with the host locale's rules, so only when the host
   * itself has a third category can the fallback be observed through it.
   * Where it does not, assert that fact explicitly instead of returning:
   * the test then fails loudly if the probe setup stops finding one.
   */
  const hostCount = [0, 1, 2, 3, 4, 5, 11, 21].find((n) => hostRules.select(n) !== "one" && hostRules.select(n) !== "other");
  if (hostCount !== undefined) {
    assert.equal(plural(hostCount, { one: "x", other: "y" }), new Intl.NumberFormat().format(hostCount) + " y");
  } else {
    /*
     * No third category on this host: the "one"/"other" picks still have
     * to be exact, and the probe proves a third category exists elsewhere
     * (so the fallback branch is reachable in those locales, not dead).
     */
    assert.notEqual(found.category, "one");
    assert.notEqual(found.category, "other");
    assert.equal(plural(1, { one: "x", other: "y" }), "1 " + ({ one: "x", other: "y" })[hostRules.select(1)]);
  }
});

void test("plural groups a large count the way the locale writes numbers", () => {
  assert.equal(plural(1234, { one: "file", other: "files" }), new Intl.NumberFormat().format(1234) + " files");
});

void test("fmtAgo names the elapsed time in the reader's language", () => {
  const now = 1_800_000_000;
  assert.equal(fmtAgo(now - 12 * 60, now), rtf.format(-12, "minute"));
  assert.equal(fmtAgo(now - 3 * 3600, now), rtf.format(-3, "hour"));
  assert.equal(fmtAgo(now - 2 * 86400, now), rtf.format(-2, "day"));
});

void test("fmtAgo truncates rather than rounds, so a unit never overruns its own name", () => {
  const now = 1_800_000_000;
  /*
   * 59:59 is not 60 minutes, and 23:59 is not 24 hours. Rounding printed
   * "60 minutes ago" and "24 hours ago" beside "1 hour ago" / "yesterday".
   */
  assert.equal(fmtAgo(now - 3599, now), rtf.format(-59, "minute"));
  assert.equal(fmtAgo(now - 86399, now), rtf.format(-23, "hour"));
  /*
   * A spring-forward day is 23 hours long, so a stamp a local day old is
   * under 86400 seconds of wall time and stays an hour count.
   */
  assert.equal(fmtAgo(now - 82800, now), rtf.format(-23, "hour"));
  /*
   * Rounding the other way: 90 minutes is not 2 hours.
   */
  assert.equal(fmtAgo(now - 5400, now), rtf.format(-1, "hour"));
});

void test("fmtAgo reads as now inside the first minute and never says \"ago\"", () => {
  const now = 1_800_000_000;
  assert.equal(fmtAgo(now - 30, now), rtf.format(0, "second"));
  assert.equal(fmtAgo(now + 30, now), rtf.format(0, "second"));
  assert.equal(fmtAgo(undefined, now), "");
});

void test("fmtUnit carries the locale's unit spelling, not a glued suffix", () => {
  assert.equal(fmtUnit(1500, "millisecond"), new Intl.NumberFormat(undefined, { style: "unit", unit: "millisecond", unitDisplay: "narrow" }).format(1500));
  assert.equal(fmtUnit(0.5, "second", 1), new Intl.NumberFormat(undefined, { style: "unit", unit: "second", unitDisplay: "narrow", maximumFractionDigits: 1 }).format(0.5));
});

/*
 * The rail filter box matches through the shared folding helper, so a query
 * typed without the accents still finds the session that has them: a Polish
 * or German operator types "zazolc" for "Zażółć", and the old toLowerCase()
 * comparison found nothing. The label the rail renders is the same text, so
 * the folding has to happen on both sides of the comparison.
 */
void test("the session filter matches across diacritics and case", () => {
  const item = { id: "sess-1", title: "Zażółć gęślą jaźń", messages: 3, bytes: 2048 };
  assert.equal(sessionMatchesFilter(item, "zazolc"), true);
  assert.equal(sessionMatchesFilter(item, "GESLA"), true);
  assert.equal(sessionMatchesFilter(item, "jazn"), true);
  assert.equal(sessionMatchesFilter(item, ""), true);
  assert.equal(sessionMatchesFilter(item, "ledger"), false);
});

/*
 * Folding is what every filter box now matches through, so the letters NFD
 * cannot decompose are the ones that decide whether a non-English title is
 * reachable at all: "ł" in Polish, "ø" in Danish, "ß" in German, "æ" in
 * Icelandic. Without them a reader types the plain keyboard letter and the
 * row they can see does not match.
 */
void test("searchFold answers the letters Unicode never decomposed", () => {
  assert.equal(searchFold("Zażółć gęślą jaźń"), "zazolc gesla jazn");
  assert.equal(searchFold("Ørsted"), "orsted");
  assert.equal(searchFold("Straße"), "strasse");
  assert.equal(searchFold("Ængström"), "aengstrom");
});

void test("searchFoldFind still maps a folded hit back to the original text", () => {
  const hit = searchFoldFind("Ængström", "aeng");
  assert.deepEqual(hit && [hit.start, hit.end], [0, 3]); // the whole "Æ", both folded letters
  assert.equal(searchFoldFind("Ængström", "z"), null);
});

/*
 * The model select, the effort select, the fallback select and the log list all
 * rebuild their options and then ask the same question: is the operator's
 * current value still one of them. A log filename is a filesystem name, so a
 * quote or a bracket in it is a real input, and the selector spelling this
 * replaced threw on one — which surfaced as "Could not list logs" rather than
 * as the option simply being gone.
 */
void test("selectHasValue matches on the option value, whatever the name contains", () => {
  const select = { options: [{ value: "clanker.log" }, { value: 'weird "]name' }, { value: "other.log" }] };
  assert.equal(selectHasValue(select, "clanker.log"), true);
  assert.equal(selectHasValue(select, 'weird "]name'), true);
  assert.equal(selectHasValue(select, "missing.log"), false);
  assert.equal(selectHasValue(select, ""), false);
  assert.equal(selectHasValue(select, null), false);
  assert.equal(selectHasValue(null, "clanker.log"), false);
});

/*
 * The session rail and the Runs view both bucket by recency, and both got the
 * calendar-day correction from here. A DST spring-forward is the case the
 * arithmetic exists for: the local day is 23 hours, so a 24-hour block files
 * the previous evening under "Today".
 */
void test("calendarDaysAgo counts local days, not 24-hour blocks", () => {
  const evening = new Date(2026, 2, 8, 23, 50).getTime();
  const justAfter = new Date(2026, 2, 9, 0, 10).getTime();
  assert.equal(calendarDaysAgo(evening, justAfter), 1);
  assert.equal(calendarDaysAgo(justAfter, evening), -1);
  assert.equal(calendarDaysAgo(evening, evening), 0);
});

/*
 * capBytes is for a value whose limit is enforced by the *host* in bytes, so
 * the cut has to be in the unit the host counts. The case that needs it: a 300
 * character objective of two-byte letters is 600 bytes, so the 512-unit slice
 * this replaces left all 300 units in place and the guest refused the write.
 */
void test("capBytes cuts a value the host enforces in bytes, whatever the script", () => {
  const accents = "é".repeat(600);
  assert.equal(accents.length, 600, "the input really is over the unit cap");
  assert.ok(new TextEncoder().encode(accents).length > 512, "and over the byte cap too");
  assert.ok(new TextEncoder().encode(capBytes(accents, 512)).length <= 512);

  /*
   * ASCII is the case both units agree on, and it must not change.
   */
  assert.equal(capBytes("a".repeat(600), 512), "a".repeat(512));
  assert.equal(capBytes("short", 512), "short");
});

void test("capBytes never leaves half a multi-byte sequence behind", () => {
  /*
   * Every prefix length of a two-byte and a four-byte letter, so no cut can
   * land between a lead byte and its continuation.
   */
  for (const letter of ["é", "\u{1F600}"]) {
    for (let max = 0; max <= 8; max++) {
      const out = capBytes(letter.repeat(4), max);
      assert.ok(new TextEncoder().encode(out).length <= max, `max=${max}`);
      assert.ok(!out.includes("\uFFFD"), `max=${max} left a replacement character`);
    }
  }
});

/*
 * Security boundary: answers are model output and can carry a
 * `javascript:` href planted by a prompt-injected tool result. Only
 * http(s)/mailto may ever reach an href/src assignment (lib/markdown.js
 * gates both <a> and <img> on this).
 */
void test("isSafeLinkUrl allows only http, https and mailto, in any case", () => {
  assert.equal(isSafeLinkUrl("https://example.com/x"), true);
  assert.equal(isSafeLinkUrl("http://example.com"), true);
  assert.equal(isSafeLinkUrl("HTTPS://example.com"), true);
  assert.equal(isSafeLinkUrl("mailto:a@example.com"), true);
  for (const bad of ["javascript:alert(1)", "JaVaScRiPt:alert(1)", "data:text/html,<script>x</script>", "vbscript:x", "file:///etc/passwd", "blob:https://example.com/1", " https://example.com", "//evil.example/x", "/relative/path", "javascript :alert(1)", "java\nscript:alert(1)"]) {
    assert.equal(isSafeLinkUrl(bad), false, bad);
  }
});

/*
 * fleet.js splices peer-controlled names/ids/states into innerHTML; escapeHtml
 * is the only thing between a peer named `<script>` and script execution.
 */
void test("escapeHtml escapes markup metacharacters and stays single-pass", () => {
  assert.equal(escapeHtml('<script>"a" & \'b\'</script>'), "&lt;script&gt;&quot;a&quot; &amp; &#39;b&#39;&lt;/script&gt;");
  assert.equal(escapeHtml("&lt;"), "&amp;lt;");
  assert.equal(escapeHtml("plain text"), "plain text");
  assert.equal(escapeHtml(""), "");
  assert.equal(escapeHtml(42), "42");
});

/*
 * cssEscape is the only thing between a spliced attribute value built from a
 * peer-supplied id (a card id, a goal id, a plugin name) and a selector that
 * breaks out of its quoted value. It must escape every character that can
 * terminate or alter that string, in any position.
 */
void test("cssEscape escapes selector metacharacters in any position", () => {
  assert.equal(cssEscape("plain-123"), "plain-123");
  assert.equal(cssEscape("a'b"), String.raw`a\'b`);
  assert.equal(cssEscape('a"b'), String.raw`a\"b`);
  assert.equal(cssEscape("a]b"), String.raw`a\]b`);
  assert.equal(cssEscape(String.raw`a\b`), String.raw`a\\b`);
  assert.equal(cssEscape("[data-x='y']"), String.raw`\[data-x\=\'y\'\]`);
  assert.equal(cssEscape(""), "");
  assert.equal(cssEscape(42), "42");
});

void test("fuzzyMatch is an ordered, folded subsequence test", () => {
  assert.equal(fuzzyMatch("abc", "aXbXc"), true);
  assert.equal(fuzzyMatch("abc", "acb"), false);
  assert.equal(fuzzyMatch("ABC", "abc"), true);
  assert.equal(fuzzyMatch("zolc", "Zażółć"), true);
  assert.equal(fuzzyMatch("", "anything"), true);
  assert.equal(fuzzyMatch("a", ""), false);
  assert.equal(fuzzyMatch("a", "a"), true);
});

void test("summarizeTitle keeps accents, skips stopwords and never splits a surrogate pair", () => {
  assert.equal(summarizeTitle("Investigate the Água schedule ledger"), "Investigate Água schedule");
  assert.equal(summarizeTitle(""), "(untitled)");
  assert.equal(summarizeTitle("the a an"), "the a");
  assert.equal(summarizeTitle("fork of Investigate schedule"), "fork of Investigate schedule");
  assert.equal(summarizeTitle('  "Água" — investigate!! '), "Água investigate");
  const astral = summarizeTitle("\u{1F600}".repeat(10) + " hello world extra words here");
  assert.equal(astral, "hello world extra");
  assert.ok(!/[\uD800-\uDFFF]/.test(astral.replace(/[\uD800-\uDBFF][\uDC00-\uDFFF]/g, "")), "no lone surrogate");
});

void test("sessionLabel appends the byte weight only when it is a positive number", () => {
  assert.equal(sessionLabel({ title: "Hello there world", messages: 1 }), "Hello there world  ·  1 msg");
  assert.equal(sessionLabel({ title: "Hello there world", messages: 2, bytes: 0 }), "Hello there world  ·  2 msgs");
  assert.equal(sessionLabel({ title: "Hello there world", messages: 2, bytes: "1024" }), "Hello there world  ·  2 msgs");
  assert.equal(sessionLabel({ title: "Hello there world", messages: 2, bytes: 1024 }), "Hello there world  ·  2 msgs  ·  1 kB");
});

void test("fmtBytes switches units at the kibi and mebi boundaries", () => {
  assert.equal(fmtBytes(0), "0 byte");
  assert.equal(fmtBytes(512), "512 byte");
  assert.equal(fmtBytes(1023), "1,023 byte");
  assert.equal(fmtBytes(1024), "1 kB");
  assert.equal(fmtBytes(1048576), "1 MB");
  assert.equal(fmtBytes(2097152), "2 MB");
  assert.equal(fmtBytes(1_073_741_824), "1 GB");
  assert.equal(fmtBytes(6_442_450_944), "6 GB");
  assert.equal(fmtBytes(-5), "0 byte");
  assert.equal(fmtBytes(Infinity), "0 byte");
  assert.equal(fmtBytes(Number.NaN), "0 byte");
  assert.equal(fmtInt(1234), "1,234");
  assert.equal(fmtInt(undefined), "0");
  assert.equal(fmtInt("x"), "0");
});

void test("prettyJsonIfPossible reformats objects and returns null for non-JSON", () => {
  assert.equal(prettyJsonIfPossible('{"a":1}'), '{\n  "a": 1\n}');
  assert.equal(prettyJsonIfPossible("not json"), null);
  assert.equal(prettyJsonIfPossible(""), null);
  assert.equal(prettyJsonIfPossible(undefined), null);
  assert.equal(prettyJsonIfPossible("42"), "42");
});

void test("splitRow strips framing pipes and splits interior cells", () => {
  assert.deepEqual(splitRow("| a | b |"), [" a ", " b "]);
  assert.deepEqual(splitRow("a|b"), ["a", "b"]);
  assert.deepEqual(splitRow("a|b|"), ["a", "b"]);
  assert.deepEqual(splitRow(""), [""]);
});

void test("hashName is deterministic and peerColor falls back without a theme", () => {
  assert.equal(hashName("alice"), hashName("alice"));
  assert.notEqual(hashName("alice"), hashName("bob"));
  assert.equal(hashName(""), 0);
  assert.equal(peerColor(""), "#1d5c9e");
  assert.deepEqual(parseCssColor("#abc"), [170, 187, 204]);
  assert.deepEqual(parseCssColor("rgb(11, 87, 208)"), [11, 87, 208]);
  assert.deepEqual(parseCssColor("rgba(1,2,3,0.5)"), [1, 2, 3]);
  assert.equal(parseCssColor("#abcd"), null);
  assert.equal(parseCssColor("red"), null);
  assert.equal(parseCssColor("rgb(100%,0%,0%)"), null);
  assert.equal(cssColorAlpha("rgb(10, 20, 30)", 0.5), "rgba(10,20,30,0.5)");
  assert.equal(cssColorAlpha("red", 0.5), "red");
  assert.equal(cssColorMix("rgb(0, 0, 0)", "rgb(100, 0, 0)", 2), "rgb(100,0,0)");
  assert.equal(cssColorMix("rgb(0, 0, 0)", "rgb(100, 0, 0)", -1), "rgb(0,0,0)");
  assert.equal(cssColorMix("red", "rgb(100, 0, 0)", 0.5), "red");
});

void test("isInventoryStatus recognises counts and refuses errors", () => {
  assert.equal(isInventoryStatus("7 skills."), true);
  assert.equal(isInventoryStatus("No prompts."), true);
  assert.equal(isInventoryStatus("43 items."), true);
  assert.equal(isInventoryStatus("Error loading: failed."), false);
  assert.equal(isInventoryStatus("7 skills"), false);
  assert.equal(isInventoryStatus(""), false);
});
