// OpenCode plugin for browser-exec.
// One tool, browser_exec: evaluate JS against a Firefox instance running
// pkgs/browser-exec/bridge.sys.mjs, over the unix socket it listens on.
//
// Silhouette matches script-exec's opencode-plugin.js deliberately (same
// header format, same save/list/re-run shapes) but there is no `nix build`
// in the loop -- eval is a live socket round-trip, so it's fast enough to be
// genuinely ephemeral.
//
// Usage shapes:
//   script only          -- throwaway: evals against the bridge, nothing saved
//   script + name        -- save to the snippet library, then eval it
//   name only            -- re-eval a saved snippet
//   list: true/"substr"  -- list (optionally filter) saved snippets by header
//   reload: true         -- ask the bridge to re-scan the userscript library
//
// Saved snippets carry their own metadata (Tampermonkey-style is for
// *.user.js in the userscript library; this header is script-exec's own
// JSON-in-comment style, since these are eval snippets, not userscripts):
//
//   // /// browser-exec
//   // description = "One line: what it does"
//   // world = "chrome" | "page"
//   // ///
//
// The userscript library itself (~/.local/share/browser-exec/userscripts/)
// is not managed by this tool -- write *.user.js files there with the normal
// file tools, then call `reload`. Userscripts are files; this tool is eval
// and orchestration.

import { createRequire } from "node:module";
import { execFile } from "node:child_process";
import { mkdir, readFile, writeFile, readdir, stat, rm } from "node:fs/promises";
import { homedir } from "node:os";
import { join } from "node:path";
import net from "node:net";
import { promisify } from "node:util";

const run = promisify(execFile);

// Lazy, same reasoning as script-exec: zod resolves from opencode's own
// install, which only exists once this plugin loads inside the jail. Pure
// header functions below must import cleanly without it (see test.mjs).
function loadZod() {
  const require = createRequire((process.env.HOME || "/root") + "/.config/opencode/package.json");
  return require("zod").z;
}

const LIB_DIR = join(homedir(), ".local", "share", "browser-exec");
const SNIPPETS_DIR = join(LIB_DIR, "snippets");
const TEMP_DIR = join(SNIPPETS_DIR, ".temp");
const TEMP_KEEP = 20;
const SOCK_PATH =
  process.env.BROWSER_EXEC_SOCKET ||
  join(process.env.XDG_RUNTIME_DIR || "/tmp", "browser-exec", "bridge.sock");

const NAME_RE = /^[A-Za-z0-9_-]+$/;
const HEADER_START = "// /// browser-exec";
const HEADER_END = "// ///";
const OUTPUT_CAP = 15000; // lower than script-exec's 50k -- DOM dumps are the common failure mode

export function makeHeader(description, world) {
  return [
    HEADER_START,
    `// description = ${JSON.stringify(description || "")}`,
    `// world = ${JSON.stringify(world || "chrome")}`,
    HEADER_END,
  ].join("\n");
}

export function parseHeader(source) {
  const lines = source.split("\n");
  const start = lines.findIndex((l) => l.trim() === HEADER_START);
  const out = { description: "", world: "chrome" };
  if (start === -1) return out;
  for (let i = start + 1; i < lines.length; i++) {
    if (lines[i].trim() === HEADER_END) break;
    const mDesc = lines[i].match(/^\/\/\s*description\s*=\s*("(?:[^"\\]|\\.)*")\s*$/);
    if (mDesc) {
      try {
        out.description = JSON.parse(mDesc[1]);
      } catch {
        // malformed: stays ""
      }
      continue;
    }
    const mWorld = lines[i].match(/^\/\/\s*world\s*=\s*("(?:[^"\\]|\\.)*")\s*$/);
    if (mWorld) {
      try {
        const w = JSON.parse(mWorld[1]);
        if (w === "chrome" || w === "page") out.world = w;
      } catch {
        // malformed: stays "chrome"
      }
    }
  }
  return out;
}

export function stripHeader(source) {
  const lines = source.split("\n");
  const start = lines.findIndex((l) => l.trim() === HEADER_START);
  if (start === -1) return source;
  let end = start;
  for (let i = start + 1; i < lines.length; i++) {
    if (lines[i].trim() === HEADER_END) {
      end = i;
      break;
    }
  }
  lines.splice(start, end - start + 1);
  return lines.join("\n").replace(/^\n+/, "");
}

export function withHeader(body, description, world) {
  const header = makeHeader(description, world);
  return `${header}\n${stripHeader(body)}`;
}

function clip(s) {
  if (s.length <= OUTPUT_CAP) return s;
  return s.slice(0, OUTPUT_CAP) + `\n... (output truncated at ${OUTPUT_CAP} chars)`;
}

// Put arrays of plain values back on one line: a table row per line instead
// of a line per cell. Safe on JSON text because a JSON string never holds a
// literal newline, so "[\n" can only be structure.
export function compactJson(json) {
  return json.replace(
    /\[\n((?:[ \t]*(?:"(?:[^"\\]|\\.)*"|[^\s"[\]{},]+),?\n)+)[ \t]*\]/g,
    (_, items) => "[" + items.trim().split(/,\n[ \t]*/).join(", ") + "]",
  );
}

// The bridge replies {ok, value | error, stack?, note?}. Render it for a
// reader instead of echoing the envelope: a string value prints raw (real
// newlines, not "\n" escapes inside a JSON string), anything else as
// indented JSON; errors print as "Error: ..." so they can't be mistaken for
// a result.
export function renderReply(raw) {
  let r;
  try {
    r = JSON.parse(raw);
  } catch {
    return raw.trim() || "(no output)";
  }
  if (!r || typeof r !== "object" || !("ok" in r)) return raw.trim();
  if (!r.ok) return `Error: ${r.error}${r.stack ? `\n${r.stack}` : ""}`;
  const v = r.value;
  const body = typeof v === "string" ? v : compactJson(JSON.stringify(v, null, 2));
  return r.note ? `${body}\n(${r.note})` : body;
}

// One base64-encoded JS body per connection, newline-terminated; reply is one
// line of JSON then EOF. See pkgs/browser-exec/bridge.sys.mjs for the server
// side of this protocol.
function evalOverBridge(source, timeoutMs) {
  return new Promise((resolve, reject) => {
    const sock = net.createConnection(SOCK_PATH);
    let buf = "";
    let settled = false;
    const done = (fn, arg) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      sock.destroy();
      fn(arg);
    };
    const timer = setTimeout(() => {
      done(reject, new Error(`bridge eval timed out after ${timeoutMs}ms`));
    }, timeoutMs);
    sock.on("connect", () => {
      // write() only, never end() -- on a unix socket, bun's net.Socket
      // (opencode's tools run under bun, not node) drops or corrupts the
      // pending write the moment end() is called on the same socket, even
      // from a write() callback confirming the flush already completed.
      // Confirmed empirically: sock.end(data), and write()+end() as two
      // calls, both reproduce the client reading a clean close with zero
      // bytes. The bridge doesn't need the client's EOF anyway -- it reads
      // up to the first newline and responds by closing its own end (see
      // bridge.sys.mjs), which is what actually terminates this connection.
      sock.write(Buffer.from(source).toString("base64") + "\n");
    });
    sock.on("data", (chunk) => {
      buf += chunk.toString("utf8");
    });
    sock.on("close", () => done(resolve, buf));
    sock.on("error", (e) => {
      if (e.code === "ENOENT" || e.code === "ECONNREFUSED") {
        done(
          reject,
          new Error(
            `no bridge listening at ${SOCK_PATH} -- is firefox-neo running with browser-exec's bridge.sys.mjs loaded?`,
          ),
        );
        return;
      }
      done(reject, e);
    });
  });
}

async function ensureRepo() {
  await mkdir(SNIPPETS_DIR, { recursive: true });
  try {
    await stat(join(SNIPPETS_DIR, ".git"));
  } catch {
    await run("git", ["init", "-q"], { cwd: SNIPPETS_DIR });
    await writeFile(join(SNIPPETS_DIR, ".gitignore"), ".temp/\n");
  }
}

async function commit(message) {
  try {
    await run("git", ["add", "-A", "--", ":!.temp"], { cwd: SNIPPETS_DIR });
    await run("git", ["commit", "-q", "-m", message, "--allow-empty-message"], {
      cwd: SNIPPETS_DIR,
    });
  } catch {
    // e.g. nothing to commit -- fine
  }
}

async function listSaved(filter) {
  let files;
  try {
    files = (await readdir(SNIPPETS_DIR)).filter((f) => f.endsWith(".js"));
  } catch {
    return [];
  }
  const needle = typeof filter === "string" ? filter.toLowerCase() : null;
  const out = [];
  for (const f of files) {
    const name = f.slice(0, -3);
    let description = "";
    let world = "chrome";
    try {
      ({ description, world } = parseHeader(await readFile(join(SNIPPETS_DIR, f), "utf8")));
    } catch {
      continue;
    }
    if (
      needle &&
      !name.toLowerCase().includes(needle) &&
      !description.toLowerCase().includes(needle)
    ) {
      continue;
    }
    out.push({ name, description, world });
  }
  out.sort((a, b) => a.name.localeCompare(b.name));
  return out;
}

function formatList(entries) {
  if (!entries.length) return "(no saved snippets match)";
  return entries
    .map((e) => `${e.name} [${e.world}] -- ${e.description || "(no description)"}`)
    .join("\n");
}

async function pruneTemp() {
  let files;
  try {
    files = await readdir(TEMP_DIR);
  } catch {
    return;
  }
  if (files.length <= TEMP_KEEP) return;
  const withTimes = await Promise.all(
    files.map(async (f) => {
      const p = join(TEMP_DIR, f);
      const s = await stat(p).catch(() => null);
      return { p, mtime: s ? s.mtimeMs : 0 };
    }),
  );
  withTimes.sort((a, b) => b.mtime - a.mtime);
  for (const { p } of withTimes.slice(TEMP_KEEP)) {
    await rm(p, { force: true });
  }
}

// Wraps a snippet body so it can call the bridge's pageEval() from a chrome-
// world script -- `world: "page"` snippets are just `return pageEval(...)`
// under the hood, but that indirection would be tedious to write by hand for
// every request, so the tool does it based on the header/arg instead.
//
// The body travels as a JSON string literal: no template-literal escaping to
// get wrong. `tab` (URL prefix, or a numeric tab id) pins the target tab, so
// a page-world call doesn't silently hit whatever the user has focused.
//
// The bridge's own content-probe timeout is passed explicitly and set below
// this tool's socket timeout. Otherwise the bridge's 8s default silently caps
// every page-world snippet: ask for `timeout: 60`, wait 8s, get "page eval
// timed out" and go looking for the bug in the page.
export function wrapForWorld(body, world, timeoutMs, tab) {
  if (world === "page") {
    const budget = Math.max(1000, Math.floor((timeoutMs || 15000) * 0.9));
    const target =
      tab == null || tab === ""
        ? "null"
        : /^\d+$/.test(String(tab))
          ? `{tab:${Number(tab)}}`
          : JSON.stringify(String(tab));
    return `return await pageEval(${JSON.stringify(body)}, ${target}, ${budget});`;
  }
  return body;
}

// ---- reuse check ----
//
// Agents kept rewriting `document.body.innerText.slice(...)` and one-off URL
// builders instead of re-running or extending a saved snippet, despite the
// "list first" instruction. So each unsaved script (and each new name) gets
// one Jev request against the library before it runs: an exact match blocks,
// a near match or a repeat of a recent throwaway gets a one-line nudge.
const JEV_ENDPOINT = "https://api.typesafe.ai/v1/systemone";
const JEV_TIMEOUT_MS = 3000;
const BLOCK_MIN_P = 0.8;
const NOTE_MIN_P = 0.6;
const RECENT_INTENTS = 20;
const SHORT_SCRIPT = 200;
// Bridge helpers are not snippets, but "read the page text" should land on
// readable() rather than a fourth innerText one-liner.
const BUILTINS = {
  "readable()": "built-in helper: readable(target?) returns the page's main text content",
  "openTab()": "built-in helper: openTab(url, {selector?}) opens a tab and waits for it to load",
  "jev.observe()":
    "built-in helper: jev.observe() returns a page snapshot {url, title, text, actions}",
  "snap()":
    "built-in helper: snap(target?) lists what can be clicked or filled (buttons, links, fields, open menu items with checked/expanded state) as [ref] lines; click(ref)/fill(ref, text)/select(ref, option) act on one",
  "tables()": "built-in helper: tables(target?) returns every visible table or grid as rows of cell text",
};
const VERDICTS = {
  reuse: "an existing snippet or helper in `library` already does what `intent` describes",
  extend:
    "an existing snippet does nearly this; it should gain a parameter or helper instead of a new script",
  save: "not in the library, and `recent_intents` already contains this same task at least once",
  throwaway: "a one-off probe specific to this moment, not worth saving",
};

export function buildClassifyRequest({ intent, script, url, snippets, recent }) {
  const library = Object.fromEntries(
    snippets.map((s) => [s.name, s.description || "(no description)"]),
  );
  const candidates = { ...library, ...BUILTINS, none: "nothing in the library does this" };
  return {
    state: {
      intent,
      script: script.length > 2000 ? script.slice(0, 2000) + "\n…" : script,
      ...(url ? { tab: url } : {}),
      library: { ...library, ...BUILTINS },
      recent_intents: recent,
    },
    questions: {
      match: {
        type: "choice",
        instructions:
          "Which `library` entry is closest to doing what `intent` (implemented by `script`) describes?",
        criteria: candidates,
      },
      verdict: {
        type: "choice",
        instructions: "How should this script be handled?",
        criteria: VERDICTS,
      },
    },
  };
}

// Jev answers -> {block?: string, note?: string} or null (nothing to say).
// `saving`: the call saves a new name, so never block, only flag a duplicate.
export function readVerdict(answers, { force = false, saving = false } = {}) {
  const verdict = answers?.verdict?.choice;
  const p = answers?.verdict?.probabilities?.[verdict] ?? 0;
  const match = answers?.match?.choice;
  const hit = match && match !== "none" ? match : null;
  if (!verdict || p < NOTE_MIN_P) return null;
  const isBuiltin = hit && hit in BUILTINS;
  const how = isBuiltin ? `call ${hit} inside a script` : `run name:${JSON.stringify(hit)}`;
  if (verdict === "reuse" && hit) {
    if (saving)
      return {
        note: `[browser-exec] looks like a duplicate of ${hit}; consider extending that instead`,
      };
    if (!force && p >= BLOCK_MIN_P)
      return {
        block: `[browser-exec] not run: ${hit} already does this -- ${how}, or pass force:true if it really doesn't`,
      };
    return { note: `[browser-exec] ${hit} may already do this -- ${how}` };
  }
  if (verdict === "extend" && hit && !isBuiltin)
    return {
      note: `[browser-exec] close to ${hit}: extend that snippet and save it under its name rather than a new one`,
    };
  // Fired on nearly every call at the note threshold and got ignored.
  if (verdict === "save" && !saving && p >= BLOCK_MIN_P)
    return {
      note: "[browser-exec] looks repeatable: save it with name+description so the next session can re-run it",
    };
  return null;
}

async function jevKey() {
  return (
    process.env.TYPESAFE_API_KEY?.trim() ||
    (await readFile("/run/secrets/jev/api-key", "utf8")).trim()
  );
}

async function recentIntents() {
  const files = await readdir(TEMP_DIR).catch(() => []);
  const rows = await Promise.all(
    files.map(async (f) => {
      const p = join(TEMP_DIR, f);
      const [s, src] = await Promise.all([
        stat(p).catch(() => null),
        readFile(p, "utf8").catch(() => ""),
      ]);
      return { mtime: s?.mtimeMs ?? 0, intent: parseHeader(src).description };
    }),
  );
  return rows
    .filter((r) => r.intent)
    .sort((a, b) => b.mtime - a.mtime)
    .slice(0, RECENT_INTENTS)
    .map((r) => r.intent);
}

// Any failure (no key, offline, slow) -> null: the call runs as if unchecked.
async function classify(input, opts) {
  try {
    const { state, questions } = buildClassifyRequest({
      ...input,
      snippets: await listSaved(null),
      recent: await recentIntents(),
    });
    const res = await fetch(JEV_ENDPOINT, {
      method: "POST",
      headers: { Authorization: `Bearer ${await jevKey()}`, "Content-Type": "application/json" },
      body: JSON.stringify({ model: "jev-latest", state, questions }),
      signal: AbortSignal.timeout(JEV_TIMEOUT_MS),
    });
    if (!res.ok) return null;
    return readVerdict((await res.json()).answers, opts);
  } catch {
    return null;
  }
}

const DESCRIPTION =
  "Drive the user's running Firefox (firefox-neo). Three ways to call " +
  "it, simplest first.\n" +
  "1. ACTIONS, no script. Give `tab` (URL prefix or tab id) plus any of " +
  "`open`, `lock`, `click`, `fill`+`text`, `select`+`option`, `key`, `scroll`, `snap`, " +
  "`goal`, `tables`, `unlock`; they run in that order and the last " +
  "result is returned. `snap` lists what can be operated, one line " +
  'each: `[12] menuitemcheckbox "Team" checked` (role, label, value, ' +
  "checked/expanded/offscreen); an open menu or popup shows up as its " +
  "items. `snap: 'text'` filters the lines; `goal: '...'` keeps only " +
  "the ~12 elements most relevant to that goal. click/fill/select take " +
  "the [ref], send real mouse and keyboard input (scrolling the element " +
  "into view), wait for the page to settle and return only the elements " +
  "that are new or changed. Do not sleep or dispatch events by hand. " +
  "click refuses labels like Save/Delete/Submit unless `confirm: true`; " +
  "pass that only when the user asked for the change. `tables` returns " +
  "every visible table/grid as rows of cell text, icons stripped. " +
  "Typical: {open: url, lock: true, snap: true}, then {click: 12}, then " +
  "{tables: true, unlock: true}.\n" +
  "LOCK the tab you work in (click/fill/select lock it for you). A " +
  "locked tab keeps running at full speed while the user is on another " +
  "tab; an unlocked background tab is throttled, so its menus and " +
  "scrolling lag by seconds. Later calls default to it (no `tab` " +
  "needed), other sessions are refused on it, and the user sees an " +
  "orange frame showing your `intent` (give one with any call), plus a " +
  "live thumbnail while they are on another tab. If the browser window " +
  "is off screen, the tab moves into a small floating window of its own " +
  "until it is unlocked; its tab id stays the same. " +
  "click/fill/select refuse to run without a `tab` or a lock; reads " +
  "without either use the focused tab. Unlock when done (a lock lapses " +
  "after 5 idle minutes).\n" +
  "2. SCRIPT, for what actions cannot do. `world: 'page'` runs in the " +
  "tab's own JS environment like the devtools console, with `sleep(ms)`, " +
  "`text(el)`, `tables(root?)`, `settle()` and `scrollPage('down' | " +
  "'up' | 'top' | 'bottom')` predefined. Never scroll with `behavior: " +
  "'smooth'`: a background tab gets no animation frames, so it does " +
  "not move. `world: " +
  "'chrome'` (default) is browser-privileged and has every action as a " +
  "function, the target always optional: snap(target?, {grep, goal, " +
  "text}), click(ref, target?, {confirm}), fill(ref, text, target?), " +
  "select(ref, option, target?), key(name, target?, {confirm}), scroll(where, target?), tables(target?), settle(target?), " +
  "lock(target?), unlock(), use(target) (default for the rest of the " +
  "script). Also tabs() -> [{tab, url, title, selected, ...}], await " +
  "openTab(url, {selector?, select?}) -> target with the final url, " +
  "selectTab, closeTab, await waitFor(target?, {selector?, timeout?}), " +
  "await pageEval(code, target?, timeoutMs?), readable(target?) -> " +
  "article text, sleep(ms). A target is {tab: id}, a URL prefix, a " +
  "RegExp or a window id; tab ids survive navigation. Less common: " +
  "sidebarEval(code) (the Sidebery sidebar, not a page), $/$$/cs/R on " +
  "the browser's own UI, reloadUserscripts(), snippet(name), and `jev`, " +
  "a fast model that answers typed questions about a JSON state and " +
  "never writes text: jev.noul(state, question) -> 0..1, " +
  "jev.choose(state, instr, options) -> {choice, probabilities, " +
  "confidence}, jev.score(state, instr, levels), jev.ask(state, {id: " +
  "{type, instructions, criteria}}) for several at once, and " +
  "jev.run({goal, values, ops, maxSteps}) -> {status, history}, an " +
  "agent loop. A script over 200 characters needs a one-line `intent` " +
  "and is checked against the snippet library: it is not run when a " +
  "saved snippet already does it (`force: true` overrides).\n" +
  "3. SNIPPETS. `list: true | 'substr'` shows saved ones; `name` alone " +
  "re-runs one; `script` + `name` + `description` saves it " +
  "(git-committed) and runs it. `reload: true` re-scans the userscript " +
  "library (~/.local/share/browser-exec/userscripts/*.user.js) after " +
  "you edit one with the file tools.\n" +
  "Needs firefox-neo running with browser-exec's bridge loaded.";

const str = (description) => ({ type: "string", description });
const bool = (description) => ({ type: "boolean", description });
const num = (description) => ({ type: "number", description });
const INPUT = {
  type: "object",
  properties: {
    script: str(
      "JS body. `return` is optional: a lone expression (e.g. " +
        "`document.title`) returns its value; a multi-statement body " +
        "needs `return`. Bare `await` works. In `world: 'page'` the " +
        "body runs in the page's own window (document, location, " +
        "fetch, page globals). Omit to re-run a saved snippet by name, " +
        "reload, or list.",
    ),
    world: {
      type: "string",
      enum: ["chrome", "page"],
      description: "'chrome' (default) or 'page' (a tab's content window; see `tab`).",
    },
    tab: {
      anyOf: [{ type: "string" }, { type: "number" }],
      description:
        "Which tab this call works on: a URL prefix (e.g. " +
        "'https://www.kingston.com/en/support/rma') or a tab id. Default: " +
        "the tab you locked, else the focused tab, which the user may " +
        "change under you.",
    },
    open: str("Action: open this URL in a new tab, wait for it to load, and make it this call's tab."),
    lock: bool("Action: lock the tab for this session (see LOCK)."),
    click: num("Action: click the element with this [ref] from snap."),
    confirm: bool("With `click`: allow a label that looks like Save/Delete/Submit; with `key`: allow Enter. Only when the user asked for that change."),
    fill: num("Action: replace the content of the field with this [ref] by `text`."),
    text: str("With `fill`: the text to enter."),
    select: num("Action: in the dropdown with this [ref], choose `option`."),
    option: str("With `select`: the option's label or value."),
    key: str(
      "Action: press this key on whatever has focus in the tab: Escape (closes a menu or dialog), Tab, " +
        "ArrowUp/Down/Left/Right, Home, End, PageUp, PageDown, or Enter (needs `confirm`).",
    ),
    scroll: {
      type: "string",
      enum: ["down", "up", "top", "bottom"],
      description: "Action: scroll the page's main scroll area by one screen, or to an end.",
    },
    snap: {
      anyOf: [{ type: "boolean" }, { type: "string" }],
      description: "Action: list the page's operable elements. `true` lists all; a string keeps lines containing it.",
    },
    goal: str("With or instead of `snap`: keep only the elements most relevant to this goal."),
    tables: bool("Action: return every visible table/grid as rows of cell text."),
    unlock: bool("Action: release this session's tab lock."),
    name: str(
      "Snippet name ([A-Za-z0-9_-]). With `script`: save (or update, " +
        "git-committed) then eval. Alone: re-eval the saved snippet.",
    ),
    description: str("One-line summary. Required the first time a `name` is saved."),
    message: str("Git commit message for this save."),
    intent: str(
      "One line on what this call is for (e.g. 'open the billing menu'), on any call: " +
        "the user reads it on the locked tab while you work. Required with an unsaved " +
        "`script` over 200 characters, where it is also checked against saved snippets.",
    ),
    force: bool("Run an unsaved `script` even though a saved snippet was judged to do the same."),
    timeout: {
      type: "number",
      description:
        "Eval timeout in seconds (default 15). For `world: 'page'` the " +
        "bridge's content probe is budgeted just under this, so a " +
        "slow page-world snippet gets the time you asked for.",
    },
    list: {
      anyOf: [{ type: "boolean" }, { type: "string" }],
      description:
        "List saved snippets instead of evaluating anything. `true` lists all; a string filters by substring.",
    },
    reload: bool("Ask the bridge to re-scan the userscript library."),
  },
};

// Per-request context for the bridge (see runChrome in bridge.sys.mjs): the
// call's tab, who is asking and what for (shown on the locked tab), as a
// leading comment. "/" is escaped so a URL cannot close the comment.
export function ctxComment(tab, holder, intent) {
  const ctx = {};
  if (tab != null && tab !== "") ctx.tab = /^\d+$/.test(String(tab)) ? Number(tab) : String(tab);
  if (holder) ctx.holder = holder;
  if (intent) ctx.intent = String(intent).trim().slice(0, 200);
  return `/*bx:${JSON.stringify(ctx).replace(/\//g, "\\u002f")}*/\n`;
}

// Tool-call args can arrive with a boolean stringified ("true").
const on = (v) => v === true || v === "true";

// The action arguments as one chrome-world script, in a fixed order; null
// when the call has none.
export function actionScript(a) {
  const J = JSON.stringify;
  const lines = [];
  if (a.open) lines.push(`out = opened = use(await openTab(${J(String(a.open))}));`);
  if (on(a.lock)) lines.push("out = lock();");
  if (a.click != null) lines.push(`out = await click(${Number(a.click)}, undefined, {confirm: ${on(a.confirm)}});`);
  if (a.fill != null) lines.push(`out = await fill(${Number(a.fill)}, ${J(String(a.text ?? ""))});`);
  if (a.select != null) lines.push(`out = await select(${Number(a.select)}, ${J(String(a.option ?? ""))});`);
  if (a.key) lines.push(`out = await key(${J(String(a.key))}, undefined, {confirm: ${on(a.confirm)}});`);
  if (a.scroll) lines.push(`out = await scroll(${J(String(a.scroll))});`);
  const wantSnap = a.snap != null && a.snap !== false && a.snap !== "false";
  if (wantSnap || a.goal) {
    const grep = typeof a.snap === "string" && a.snap !== "true" ? a.snap : undefined;
    lines.push(`out = await snap(undefined, ${J({ grep, goal: a.goal || undefined })});`);
  }
  if (on(a.tables)) lines.push("out = await tables();");
  if (on(a.unlock)) lines.push("{ const u = unlock(); out = out ?? u; }");
  // A later action's text result would otherwise hide the id of the tab just opened.
  const ret = 'return opened && typeof out === "string" ? "tab " + opened.tab + "\\n" + out : out;';
  return lines.length ? `let out, opened;\n${lines.join("\n")}\n${ret}` : null;
}

async function execute(args, holder) {
  const ctx = ctxComment(args.tab, holder, args.intent);
  if (!args.script && !args.name) {
    const actions = actionScript(args);
    if (actions) {
      try {
        const ms = Math.min(Number(args.timeout) || 30, 120) * 1000;
        return `$ browser_exec [action]\n${clip(renderReply(await evalOverBridge(ctx + actions, ms)))}`;
      } catch (e) {
        return `$ browser_exec [action]\nError: ${e.message}`;
      }
    }
  }

  if (args.reload) {
    try {
      const out = await evalOverBridge("return await reloadUserscripts();", 15000);
      return `reload: ${renderReply(out)}`;
    } catch (e) {
      return `Error: ${e.message}`;
    }
  }

  // Tool-call args can arrive with the boolean stringified ("true").
  if (args.list && args.list !== "false") {
    const entries = await listSaved(
      typeof args.list === "string" && args.list !== "true" ? args.list : null,
    );
    return formatList(entries);
  }

  const script = args.script;
  let name = String(args.name || "")
    .trim()
    .replace(/\.js$/, "");
  if (name && !NAME_RE.test(name)) {
    return `Error: invalid name ${JSON.stringify(name)} (allowed: [A-Za-z0-9_-])`;
  }
  if (!script && !name) {
    return "Error: provide an action (`snap`, `click`, `open`, ...), `script`, `name`, `list`, or `reload`";
  }

  let world = args.world === "page" ? "page" : "chrome";
  let body;
  let label;
  let savedMsg = "";
  const intent = String(args.intent || "").trim();
  // A one-liner around a helper is not worth a library check (up to 3s, and
  // it can block); only real scripts are.
  const short = !!script && script.length <= SHORT_SCRIPT;
  if (script && !name && !intent && !short) {
    return `Error: \`intent\` is required for an unsaved script over ${SHORT_SCRIPT} characters (one line: what it is for)`;
  }
  const force = args.force === true || args.force === "true";
  const tabUrl = typeof args.tab === "string" ? args.tab : undefined;

  if (script) {
    if (name) {
      await ensureRepo();
      const snippetPath = join(SNIPPETS_DIR, `${name}.js`);
      let existingDescription = "";
      let isUpdate = false;
      try {
        ({ description: existingDescription } = parseHeader(await readFile(snippetPath, "utf8")));
        isUpdate = true;
      } catch {
        // new snippet
      }
      const description = args.description || existingDescription;
      if (!description) {
        return "Error: `description` is required the first time a snippet is saved";
      }
      const check = isUpdate
        ? null
        : await classify({ intent: intent || description, script, url: tabUrl }, { saving: true });
      await writeFile(snippetPath, withHeader(script, description, world));
      const commitMsg = args.message || (isUpdate ? `update ${name}` : `add ${name}`);
      await commit(commitMsg);
      label = `${name}.js`;
      savedMsg = `${check?.note ? check.note + "\n" : ""}saved to ${snippetPath} (${commitMsg}); re-run with name only\n`;
    } else {
      const check = short ? null : await classify({ intent, script, url: tabUrl }, { force });
      if (check?.block) return check.block;
      if (check?.note) savedMsg = check.note + "\n";
      await mkdir(TEMP_DIR, { recursive: true });
      const tempName = `${Date.now()}-${Math.random().toString(36).slice(2)}`;
      await writeFile(join(TEMP_DIR, `${tempName}.js`), withHeader(script, intent, world));
      await pruneTemp();
      label = `${tempName}.js`;
    }
    body = script;
  } else {
    const snippetPath = join(SNIPPETS_DIR, `${name}.js`);
    let source;
    try {
      source = await readFile(snippetPath, "utf8");
    } catch {
      const entries = await listSaved(null);
      return `Error: no saved snippet ${name}.js in ${SNIPPETS_DIR}\nSaved snippets:\n${formatList(entries)}`;
    }
    ({ world } = parseHeader(source));
    body = stripHeader(source);
    label = `${name}.js`;
  }

  const timeoutMs = Math.min(Number(args.timeout) || 15, 120) * 1000;
  try {
    const out = await evalOverBridge(ctx + wrapForWorld(body, world, timeoutMs, args.tab), timeoutMs);
    return `${savedMsg}$ browser_exec [${world}] ${label}\n${clip(renderReply(out))}`;
  } catch (e) {
    return `${savedMsg}$ browser_exec [${world}] ${label}\nError: ${e.message}`;
  }
}

// For cj-mcp (private input, cj-mcp/server.mjs), which loads this file by
// path and registers only a module's TOOLS export. One cj-mcp process serves
// one agent session, so its pid stands in for the session id as lock holder.
export const TOOLS = {
  browser_exec: {
    description: DESCRIPTION,
    input: INPUT,
    run: (args) => execute(args, process.env.OPENCODE_SESSION_ID || `cj-mcp-${process.pid}`),
  },
};

// Dual entrypoint: opencode v2 calls setup(), v1 (>= 1.18.29) calls
// server(). An object default also keeps v1's legacy loader from calling
// every named export as a plugin (one throwing helper aborted the whole
// file; see axiom-ledger's plugin for the same fix).
// TODO: drop server() and loadZod once v1 is gone.
export default {
  id: "browser-exec",

  async setup(ctx) {
    await ctx.tool.transform((editor) =>
      editor.add({
        name: "browser_exec",
        description: DESCRIPTION,
        input: INPUT,
        options: { codemode: false },
        execute: async (args, context) => ({ content: await execute(args, context?.sessionID) }),
      }),
    );
  },

  async server() {
    const z = loadZod();
    const p = INPUT.properties;
    const s = (k) => z.string().optional().describe(p[k].description);
    const b = (k) => z.boolean().optional().describe(p[k].description);
    const n = (k) => z.number().optional().describe(p[k].description);
    return {
      tool: {
        browser_exec: {
          description: DESCRIPTION,
          args: {
            script: s("script"),
            world: z.enum(["chrome", "page"]).optional().describe(p.world.description),
            tab: z.union([z.string(), z.number()]).optional().describe(p.tab.description),
            open: s("open"),
            lock: b("lock"),
            click: n("click"),
            confirm: b("confirm"),
            fill: n("fill"),
            text: s("text"),
            select: n("select"),
            option: s("option"),
            key: s("key"),
            scroll: z.enum(["down", "up", "top", "bottom"]).optional().describe(p.scroll.description),
            snap: z.union([z.boolean(), z.string()]).optional().describe(p.snap.description),
            goal: s("goal"),
            tables: b("tables"),
            unlock: b("unlock"),
            name: s("name"),
            description: s("description"),
            message: s("message"),
            intent: s("intent"),
            force: b("force"),
            timeout: z.number().optional().describe(p.timeout.description),
            list: z.union([z.boolean(), z.string()]).optional().describe(p.list.description),
            reload: b("reload"),
          },
          execute: (args, context) => execute(args, context?.sessionID),
        },
      },
    };
  },
};
