// node:test coverage for the pure functions in match.mjs (glob matching,
// Tampermonkey-header parsing) and the header helpers in opencode-plugin.js
// (save/list metadata round-trip). Run with `node --test test.mjs`, or via
// `nix flake check` (see this package's `passthru.tests.plugin`).
import test from "node:test";
import assert from "node:assert/strict";
import { parseUserscript, globToRegExp, matchesAny } from "./match.mjs";
import { makeHeader, parseHeader, stripHeader, withHeader, wrapForWorld, renderReply, compactJson, ctxComment, actionScript, buildClassifyRequest, readVerdict } from "./opencode-plugin.js";
import { validateChoice, actionSpace, decisionRequest, readDecision, rateWindow, toCriteria, actJs, renderSnap, snapLines, snapshotJs, PAGE_HELPERS } from "./jevkit.mjs";

test("default export is the V1 {id, server} shape (legacy shape calls every named export)", async () => {
  const mod = await import("./opencode-plugin.js");
  assert.equal(typeof mod.default.id, "string");
  assert.equal(typeof mod.default.server, "function");
});

const ans = (verdict, p, match) => ({
  verdict: { choice: verdict, probabilities: { [verdict]: p } },
  match: { choice: match },
});

test("buildClassifyRequest offers snippets, builtins and none as match candidates", () => {
  const { state, questions } = buildClassifyRequest({
    intent: "read page text",
    script: "x".repeat(3000),
    url: "https://a/",
    snippets: [{ name: "notion-read", description: "read a notion page" }],
    recent: ["probe logs"],
  });
  assert.equal(state.library["notion-read"], "read a notion page");
  assert.ok("readable()" in state.library);
  assert.ok(state.script.length < 2100);
  assert.equal(state.tab, "https://a/");
  assert.deepEqual(state.recent_intents, ["probe logs"]);
  assert.ok("none" in questions.match.criteria && "notion-read" in questions.match.criteria);
  assert.deepEqual(Object.keys(questions.verdict.criteria), ["reuse", "extend", "save", "throwaway"]);
});

test("readVerdict blocks a confident reuse unless forced", () => {
  assert.match(readVerdict(ans("reuse", 0.9, "notion-read")).block, /name:"notion-read".*force:true/);
  assert.match(readVerdict(ans("reuse", 0.9, "readable()")).block, /call readable\(\) inside a script/);
  const forced = readVerdict(ans("reuse", 0.9, "notion-read"), { force: true });
  assert.ok(!forced.block && /may already do this/.test(forced.note));
  const unsure = readVerdict(ans("reuse", 0.7, "notion-read"));
  assert.ok(!unsure.block && unsure.note);
});

test("readVerdict notes extend/save, stays silent otherwise", () => {
  assert.match(readVerdict(ans("extend", 0.8, "page-blocks")).note, /extend that snippet/);
  assert.equal(readVerdict(ans("extend", 0.8, "readable()")), null);
  assert.match(readVerdict(ans("save", 0.8, "none")).note, /save it/);
  assert.equal(readVerdict(ans("save", 0.7, "none")), null);
  assert.equal(readVerdict(ans("throwaway", 0.95, "none")), null);
  assert.equal(readVerdict(ans("reuse", 0.5, "notion-read")), null);
  assert.equal(readVerdict(ans("reuse", 0.9, "none")), null);
  assert.equal(readVerdict(null), null);
  assert.equal(readVerdict({}), null);
});

test("readVerdict never blocks a save, only flags the duplicate", () => {
  const r = readVerdict(ans("reuse", 0.95, "notion-read"), { saving: true });
  assert.ok(!r.block && /duplicate of notion-read/.test(r.note));
  assert.equal(readVerdict(ans("save", 0.9, "none"), { saving: true }), null);
});

test("parseUserscript collects @grant, dropping none", () => {
  const src = ["// ==UserScript==", "// @match https://a/*", "// @grant none", "// @grant jev", "// ==/UserScript=="].join("\n");
  assert.deepEqual(parseUserscript(src).grants, ["jev"]);
  assert.deepEqual(parseUserscript("x").grants, []);
});

const goodChoice = { choice: "a", probabilities: { a: 0.7, b: 0.3 }, confidence: 0.6 };

test("validateChoice accepts a well-formed answer", () => {
  assert.equal(validateChoice(goodChoice, ["a", "b"]).choice, "a");
  assert.equal(validateChoice(goodChoice, { a: null, b: "x" }).choice, "a");
});

test("validateChoice rejects anything that could become a wrong action", () => {
  const bad = [
    { ...goodChoice, choice: "c" }, // not offered
    { ...goodChoice, choice: "b" }, // not the argmax
    { ...goodChoice, probabilities: { a: 0.7 } }, // missing option
    { ...goodChoice, probabilities: { a: 0.9, b: 0.9 } }, // doesn't sum to 1
    { ...goodChoice, confidence: NaN },
    undefined,
  ];
  for (const a of bad) assert.throws(() => validateChoice(a, ["a", "b"]));
});

test("toCriteria turns an option list into a null-described map", () => {
  assert.deepEqual(toCriteria(["x", "y"]), { x: null, y: null });
  assert.deepEqual(toCriteria({ x: "d" }), { x: "d" });
});

const page = {
  url: "https://e/",
  title: "t",
  text: "hello",
  actions: [
    { id: "e1", node: 1, kind: "fill", role: "textbox", label: "Search", value: "" },
    { id: "e2", node: 1, kind: "click", role: "textbox", label: "Open Search", value: "" },
    { id: "e3", node: 2, kind: "click", role: "button", label: "Go", value: "" },
    { id: "e4", node: 3, kind: "select", role: "combobox", label: "Size -> L", value: "l", current_value: "M" },
    { id: "scroll_down", kind: "scroll", label: "Scroll down", delta: 560 },
    { id: "wait", kind: "wait", label: "Wait" },
  ],
};

test("actionSpace groups actions per element and splits controls", () => {
  const { elements, targets, controls } = actionSpace(page.actions);
  assert.equal(elements.length, 3);
  assert.deepEqual(elements[0].operations, ["TYPE_TEXT", "CLICK"]);
  assert.deepEqual(Object.keys(targets.CLICK), ["1", "2"]);
  assert.deepEqual(Object.keys(targets.SELECT), ["3:1"]);
  assert.deepEqual(Object.keys(controls), ["SCROLL_DOWN", "WAIT"]);
});

test("decisionRequest offers caller ops, and TYPE_TEXT only when typing is possible", () => {
  const req = decisionRequest(page, "g", [], { extraOps: { DISMISS: "close the banner" }, canType: false });
  assert.ok(!("TYPE_TEXT" in req.operations));
  assert.ok(!("type_text_target" in req.questions));
  assert.equal(req.operations.DISMISS, "close the banner");
  assert.ok("DONE" in req.operations && "BLOCKED" in req.operations);
  assert.ok("click_target" in req.questions);
});

test("readDecision maps operation+target back to the observed action", () => {
  const req = decisionRequest(page, "g", []);
  const ops = Object.keys(req.operations);
  const probs = (keys, pick) => Object.fromEntries(keys.map((k) => [k, k === pick ? 1 : 0]));
  const d = readDecision(
    {
      answers: {
        operation: { choice: "CLICK", probabilities: probs(ops, "CLICK"), confidence: 1 },
        click_target: { choice: "2", probabilities: probs(["1", "2"], "2"), confidence: 1 },
      },
    },
    req
  );
  assert.equal(d.action.id, "e3");
  const w = readDecision({ answers: { operation: { choice: "WAIT", probabilities: probs(ops, "WAIT"), confidence: 1 } } }, req);
  assert.equal(w.action.kind, "wait");
});

test("renderSnap prints one line per element, keyed by node id", () => {
  const out = renderSnap({
    url: "https://e/",
    title: "t",
    text: "hello",
    scroll: { y: 0, height: 900 },
    actions: [
      ...page.actions,
      { id: "e5", node: 7, kind: "click", role: "menuitemcheckbox", label: "Team", value: "", checked: "true" },
    ],
  });
  assert.deepEqual(out.split("\n").slice(2), [
    '[1] textbox "Search"',
    '[2] button "Go"',
    '[3] combobox "Size" = "M" {L}',
    '[7] menuitemcheckbox "Team" checked',
  ]);
  const grepped = renderSnap({ ...page, scroll: { y: 0, height: 1 } }, { grep: "BUTTON", text: true });
  assert.deepEqual(grepped.split("\n").slice(2), ['[2] button "Go"', "", "hello"]);
});

test("PAGE_HELPERS parses and declares the helpers", () => {
  const names = new Function(PAGE_HELPERS + "; return [sleep, text, tables, settle, scrollPage].map((f) => typeof f)")();
  assert.deepEqual(names, Array(5).fill("function"));
});

test("compactJson puts arrays of plain values on one line and stays valid JSON", () => {
  const v = { rows: [["a, [b]", "c\n"], [1, null]], o: [{ k: "[" }], e: [] };
  const out = compactJson(JSON.stringify(v, null, 2));
  assert.deepEqual(JSON.parse(out), v);
  assert.ok(out.includes('["a, [b]", "c\\n"]') && out.includes("[1, null]"));
});

test("ctxComment survives a URL that would close the comment, and parses back", () => {
  const c = ctxComment("https://a/*/b", "ses_1", " close the */ menu\n");
  assert.equal(c.indexOf("*/"), c.length - 3); // only the terminator
  // The bridge's own parse (runChrome).
  assert.deepEqual(JSON.parse(/^\/\*bx:(.*?)\*\/\n/.exec(c + "1")[1]), {
    tab: "https://a/*/b",
    holder: "ses_1",
    intent: "close the */ menu",
  });
  assert.match(ctxComment("42"), /"tab":42/);
  assert.equal(ctxComment(undefined, undefined), "/*bx:{}*/\n");
});

test("actionScript orders actions, quotes input as data, and is null without any", () => {
  assert.equal(actionScript({ tab: "x", world: "page" }), null);
  assert.equal(actionScript({ snap: false }), null);
  const s = actionScript({ unlock: true, tables: "true", snap: "menu", goal: "g", click: "12", open: "https://a/'\"", lock: true });
  const order = ["openTab(", "lock()", "click(12, undefined, {confirm: false})", 'snap(undefined, {"grep":"menu","goal":"g"})', "tables()", "unlock()"];
  let at = -1;
  for (const o of order) {
    const i = s.indexOf(o);
    assert.ok(i > at, o);
    at = i;
  }
  assert.ok(s.includes(JSON.stringify("https://a/'\"")));
  new Function(`return (async () => {${s}})`); // parses
  assert.match(actionScript({ fill: 3, text: 'a"); alert(1); ("' }), /fill\(3, "a\\"\); alert\(1\); \(\\""\)/);
  assert.match(actionScript({ click: 5, confirm: true }), /confirm: true/);
  assert.match(actionScript({ key: 'Escape"' }), /key\("Escape\\"", undefined, \{confirm: false\}\)/);
});

test("renderSnap keeps only the given ids, in that order, and flags offscreen", () => {
  const p = {
    url: "u",
    title: "t",
    scroll: { y: 0, height: 1 },
    actions: [
      { node: 1, kind: "click", role: "button", label: "A", value: "" },
      { node: 2, kind: "click", role: "button", label: "B", value: "", offscreen: true },
    ],
  };
  assert.deepEqual(renderSnap(p, { only: ["2", 1, 99] }).split("\n").slice(2), ['[2] button "B" offscreen', '[1] button "A"']);
  assert.equal(snapLines(p).get(1), '[1] button "A"');
});

test("rateWindow caps calls per sliding minute", () => {
  let t = 0;
  const hit = rateWindow(2, () => t);
  hit();
  hit();
  assert.throws(hit);
  t = 60001;
  hit();
});

test("actJs embeds model-free data only as JSON literals", () => {
  const js = actJs({ kind: "fill", node: 1 }, "g", "a'); alert(1); ('");
  assert.ok(js.includes(JSON.stringify("a'); alert(1); ('")));
  new Function(`return (async () => {${js}})`); // parses
  for (const all of [false, true]) new Function(`return (async () => {${snapshotJs(all)}})`);
});

test("parseUserscript extracts name/description/match/run-at", () => {
  const src = [
    "// ==UserScript==",
    "// @name         yt-hide-shorts",
    "// @description  Removes Shorts shelf",
    "// @match        https://www.youtube.com/*",
    "// @run-at       document-idle",
    "// ==/UserScript==",
    "console.log(1);",
  ].join("\n");
  const meta = parseUserscript(src);
  assert.equal(meta.name, "yt-hide-shorts");
  assert.equal(meta.description, "Removes Shorts shelf");
  assert.deepEqual(meta.match, ["https://www.youtube.com/*"]);
  assert.equal(meta.runAt, "document-idle");
});

test("parseUserscript collects repeated @match lines", () => {
  const src = [
    "// ==UserScript==",
    "// @match https://a.example/*",
    "// @match https://b.example/*",
    "// ==/UserScript==",
  ].join("\n");
  assert.deepEqual(parseUserscript(src).match, ["https://a.example/*", "https://b.example/*"]);
});

test("parseUserscript defaults run-at to document-idle when absent", () => {
  const src = ["// ==UserScript==", "// @match https://a.example/*", "// ==/UserScript=="].join("\n");
  assert.equal(parseUserscript(src).runAt, "document-idle");
});

test("parseUserscript on a file with no header returns empty defaults", () => {
  const meta = parseUserscript("console.log(1);");
  assert.equal(meta.name, "");
  assert.deepEqual(meta.match, []);
});

test("globToRegExp: * is a wildcard, everything else literal", () => {
  const re = globToRegExp("https://example.com/*");
  assert.ok(re.test("https://example.com/foo/bar"));
  assert.ok(!re.test("https://evil.com/example.com/"));
});

test("globToRegExp escapes regex metacharacters outside of *", () => {
  const re = globToRegExp("https://example.com/a.b?c=*");
  assert.ok(re.test("https://example.com/a.b?c=1"));
  assert.ok(!re.test("https://exampleXcom/a.b?c=1"));
});

test("matchesAny is true if any pattern matches", () => {
  assert.ok(matchesAny(["https://a.example/*", "https://b.example/*"], "https://b.example/page"));
  assert.ok(!matchesAny(["https://a.example/*"], "https://c.example/page"));
});

test("browser-exec header round-trips description and world", () => {
  const src = withHeader("return 1+1;", "does a thing", "page");
  const parsed = parseHeader(src);
  assert.equal(parsed.description, "does a thing");
  assert.equal(parsed.world, "page");
});

test("browser-exec header defaults world to chrome when absent", () => {
  const parsed = parseHeader("return 1;");
  assert.equal(parsed.world, "chrome");
});

test("browser-exec header rejects an invalid world value, keeping the default", () => {
  const src = [
    "// /// browser-exec",
    '// description = "x"',
    '// world = "nonsense"',
    "// ///",
    "return 1;",
  ].join("\n");
  assert.equal(parseHeader(src).world, "chrome");
});

test("stripHeader removes exactly the header block", () => {
  const body = "return 1;\nreturn 2;\n";
  const withHdr = makeHeader("d", "chrome") + "\n" + body;
  assert.equal(stripHeader(withHdr), body);
});

test("withHeader replaces an existing header rather than stacking", () => {
  const once = withHeader("return 1;\n", "first", "chrome");
  const twice = withHeader(once, "second", "page");
  assert.equal((twice.match(/\/\/\/ browser-exec/g) || []).length, 1);
  assert.equal(parseHeader(twice).world, "page");
  assert.equal(parseHeader(twice).description, "second");
});

test("wrapForWorld leaves a chrome-world body untouched", () => {
  assert.equal(wrapForWorld("return 1;", "chrome", 15000), "return 1;");
});

// Regression: the bridge's own content probe defaults to 8s, so a page-world
// snippet used to be capped there no matter what `timeout` the caller asked
// for -- it has to receive an explicit budget derived from that timeout.
test("wrapForWorld budgets the page-world probe under the caller's timeout", () => {
  const wrapped = wrapForWorld("return 1;", "page", 60000);
  const budget = Number(wrapped.match(/,\s*null,\s*(\d+)\)/)[1]);
  assert.ok(budget > 8000, "budget must exceed the bridge's 8s default");
  assert.ok(budget < 60000, "budget must stay under the socket timeout");
});

test("wrapForWorld embeds the body as an inert JSON string", () => {
  const src = "return `a${b}` + '\\\\' + \"q\";";
  const wrapped = wrapForWorld(src, "page", 15000);
  // The first argument must parse back to exactly the original source.
  const lit = wrapped.slice(wrapped.indexOf("(") + 1, wrapped.indexOf(", null,"));
  assert.equal(JSON.parse(lit), src);
});

test("wrapForWorld pins the tab: URL prefix as string, numeric id as {tab}", () => {
  assert.match(wrapForWorld("1", "page", 15000, "https://a/"), /, "https:\/\/a\/", \d+\);$/);
  assert.match(wrapForWorld("1", "page", 15000, 42), /, \{tab:42\}, \d+\);$/);
  assert.match(wrapForWorld("1", "page", 15000, "42"), /, \{tab:42\}, \d+\);$/);
});

test("renderReply prints strings raw, objects as JSON, errors as Error:", () => {
  assert.equal(renderReply('{"ok":true,"value":"a\\nb"}'), "a\nb");
  assert.equal(renderReply('{"ok":true,"value":{"x":1}}'), '{\n  "x": 1\n}');
  assert.equal(renderReply('{"ok":false,"error":"boom"}'), "Error: boom");
  assert.match(renderReply('{"ok":true,"value":null,"note":"missing return"}'), /missing return/);
  assert.equal(renderReply("not json"), "not json");
});
