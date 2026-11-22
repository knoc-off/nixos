// browser-exec bridge: evaluate chrome JS sent over a unix-domain socket.
//
// Loaded as a *background module*, not a per-window *.uc.js. That distinction
// is the entire reason this file is reliable, so it is worth stating plainly:
// fx-autoconfig re-injects a classic *.uc.js into every chrome window, and a
// script that binds a socket as a side effect cannot survive that. The failure
// modes, both observed:
//
//   Without @onlyonce -- every new window unlinked the live socket file and
//   bound a fresh nsIServerSocket, orphaning the previous listener. Three
//   LISTEN entries on one path from one pid with a single window open.
//
//   With @onlyonce -- bound exactly once, in the *first* chrome window's JS
//   compartment. When that window closed the compartment was torn down and
//   the accept callback died with it, but the native nsIServerSocket kept the
//   path bound. The socket then accepted connections at the kernel level and
//   answered none: five ESTAB connections against a backlog of five, every
//   client hanging until its own timeout.
//
// A *.sys.mjs under chrome/JS is imported once per process via
// ChromeUtils.importESModule, into the shared system module global (see
// boot.sys.mjs: filename.endsWith(".sys.mjs") is sufficient, no header
// directive needed). That global outlives every window, so there is no
// compartment to die with and nothing to rebind. Closing all windows and
// opening a new one leaves the bridge answering throughout.
//
// This also means no window may be captured at load time. Everything below
// resolves its window per request and tolerates there being none at all --
// with the last window closed the bridge stays up and window-dependent
// helpers report that honestly instead of throwing an opaque null-deref.
//
// Protocol unchanged: one base64-encoded JS body per connection,
// newline-terminated. The reply is one line of JSON, then EOF. The body is
// wrapped in an async function, so bare `await`/`return` work.
//
// nsIServerSocket.initWithFilename is the same call DevTools' own socket
// server uses for its unix-domain listener (devtools/shared/security/socket.js):
// unlink any stale path, then bind with the given permissions.

// setTimeout is a window property, not a system-global one. In a *.uc.js this
// came free from the chrome window; here it has to be imported.
const { setTimeout, setInterval, clearInterval } = ChromeUtils.importESModule(
  "resource://gre/modules/Timer.sys.mjs"
);

// Pure strings only (no Gecko, no I/O), so this import cannot fail at load
// the way jev.sys.mjs could; that one stays lazy.
import { PAGE_HELPERS } from "./jevkit.mjs";

const SOCK_PATH = (() => {
  try {
    return Services.prefs.getStringPref("browserexec.socket");
  } catch (_) {
    const runtimeDir = Services.env.get("XDG_RUNTIME_DIR") || "/tmp";
    return runtimeDir + "/browser-exec/bridge.sock";
  }
})();

// Sidebery, the default `sidebarEval` target. Overridable via pref.
const DEFAULT_EXT_ID = "{3c078156-979c-498b-8990-85f7987dd929}";
const extensionId = () => {
  try {
    return Services.prefs.getStringPref("ucbridge.extensionId");
  } catch (_) {
    return DEFAULT_EXT_ID;
  }
};

// Window addressing.
//
// `getMostRecentWindow` alone cannot express "that other window" -- with two
// windows open every helper silently targeted whichever was focused last,
// which is a race when the caller is an agent rather than a human watching the
// screen. Each window therefore gets a stable numeric id (its browsing context
// id, which survives navigation and tab changes) and every helper takes an
// optional target.
const idOf = (obj) => {
  try {
    if (obj.browsingContext) return obj.browsingContext.id;
  } catch (_) {}
  try {
    return obj.docShell.browsingContext.id;
  } catch (_) {}
  return -1;
};

// Tabs are addressed by browserId, not the browsing context id: Firefox
// replaces the browsing context when a navigation switches process, so that
// id went stale after a redirect ("no tab with id"). browserId stays.
const tabId = (browser) => browser.browserId;

// The app id (Wayland) / WM_CLASS of a pop-out window, see popOut. The
// compositor rule that floats and pins it matches on this
// (modules/hyprland/hyprland.lua).
const AGENT_CLASS = "firefox-agent";
const isPop = (w) => w.document?.documentElement?.getAttribute("windowclass") === AGENT_CLASS;

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

const allWins = () => {
  try {
    return Array.from(Services.wm.getEnumerator("navigator:browser"));
  } catch (_) {
    return [];
  }
};

// Resolve a window from an optional target. `null`/undefined means "most
// recent", a number means that window id. Returns null rather than throwing
// when there are no windows at all.
const getWin = (target) => {
  const id = target && typeof target === "object" ? target.window : target;
  if (id == null) {
    const w = Services.wm.getMostRecentWindow("navigator:browser");
    // Never a pop-out (see popOut): that is one agent's tab, not the browser
    // the user is in. A window that just opened counts as the most recent
    // one even though it never had focus.
    // shortcut: with several normal windows this takes the oldest, not the
    // last used; switch to BrowserWindowTracker.orderedWindows if that matters.
    return w && isPop(w) ? allWins().find((x) => !isPop(x)) || w : w;
  }
  return allWins().find((w) => idOf(w) === id) || null;
};

const needWin = (target) => {
  const win = getWin(target);
  if (!win) {
    throw new Error(
      target == null
        ? "no browser window open"
        : "no browser window with id " + JSON.stringify(target)
    );
  }
  return win;
};

const windows = () =>
  allWins().map((w) => ({
    id: idOf(w),
    title: w.document && w.document.title,
    tabs: w.gBrowser ? w.gBrowser.tabs.length : 0,
    active: w === getWin(),
  }));

const tabsOf = (target) => {
  const wins = target == null ? allWins() : [needWin(target)];
  const out = [];
  for (const w of wins) {
    if (!w.gBrowser) continue;
    const windowId = idOf(w);
    for (const t of w.gBrowser.tabs) {
      out.push({
        id: tabId(t.linkedBrowser),
        // Same id under the key targets use, so a row from tabs() can be
        // passed straight to pageEval/selectTab/waitFor as a target.
        tab: tabId(t.linkedBrowser),
        window: windowId,
        url: t.linkedBrowser.currentURI.spec,
        title: t.label,
        selected: t.selected,
        // Epoch ms, and narrower than it looks: it tracks selection *within
        // a window*, not global focus. Firefox keeps bumping it on each
        // window's selected tab for as long as that tab stays selected, so
        // with N windows open all N selected tabs read as "now" no matter
        // which window you are actually in -- it cannot rank windows by
        // recency, only tabs inside one. Meaningful for ordering the
        // non-selected tabs of a given window; meaningless on a selected row.
        lastAccessed: t.lastAccessed,
        // A discarded tab has no live content process, so pageEval against it
        // resurrects the page (and re-runs its scripts) instead of reading
        // what was there. Worth seeing before targeting one.
        discarded: !!t.discarded,
        pinned: !!t.pinned,
        // Tabs hidden by a tab-group addon still show up here; they are
        // addressable but invisible to the user, which makes a write to one
        // of them surprising.
        hidden: !!t.hidden,
        audible: !!t.soundPlaying,
      });
    }
  }
  return out;
};

// Locate the <browser> hosting an extension's sidebar document, by URI
// rather than by id -- sidebar_action.default_panel is author-defined and
// Firefox recreates the inner element whenever the loaded URL changes, so a
// cached reference goes stale. Always re-resolve.
function findExtensionBrowser(win, extId) {
  if (!win) return null;
  const policy = WebExtensionPolicy.getByID(extId);
  if (!policy) return null;
  const base = policy.getURL();
  const matches = (b) => {
    try {
      return b.currentURI && b.currentURI.spec.startsWith(base);
    } catch (_) {
      return false;
    }
  };

  const outer = win.SidebarController && win.SidebarController.browser;
  if (outer) {
    try {
      const inner =
        outer.contentDocument &&
        outer.contentDocument.getElementById("webext-panels-browser");
      if (inner && matches(inner)) return inner;
    } catch (_) {}
  }

  const seen = new Set();
  const walk = (doc, depth) => {
    if (!doc || depth > 3 || seen.has(doc)) return null;
    seen.add(doc);
    for (const b of doc.querySelectorAll("browser")) {
      if (matches(b)) return b;
      let sub = null;
      try {
        sub = b.contentDocument;
      } catch (_) {}
      const hit = walk(sub, depth + 1);
      if (hit) return hit;
    }
    return null;
  };
  return walk(win.document, 0);
}

// Resolve the <browser> a page-level helper should target. A target of
// `{ tab: id }` addresses one specific tab in any window; a URL string or
// RegExp addresses the first tab whose URL matches (and is how a snippet
// pins "the page I opened" instead of racing the user's focus); a window id
// (bare number or `{ window: id }`) addresses that window's selected tab;
// nothing addresses the most recent window's selected tab.
const findTab = (pred) => {
  for (const w of allWins()) {
    if (!w.gBrowser) continue;
    for (const t of w.gBrowser.tabs) if (pred(t, w)) return { tab: t, win: w };
  }
  return null;
};

const urlMatches = (spec, m) =>
  m instanceof RegExp ? m.test(spec) : spec === m || spec.startsWith(m);

const targetBrowser = (target) => {
  if (typeof target === "string" || target instanceof RegExp) {
    const hit = findTab((t) => urlMatches(t.linkedBrowser.currentURI.spec, target));
    if (!hit) throw new Error("no tab matching " + String(target));
    return hit.tab.linkedBrowser;
  }
  if (target && typeof target === "object" && target.tab != null) {
    const hit = findTab((t) => tabId(t.linkedBrowser) === target.tab);
    if (!hit) throw new Error("no tab with id " + JSON.stringify(target.tab));
    return hit.tab.linkedBrowser;
  }
  const win = needWin(target);
  if (!win.gBrowser) throw new Error("window has no gBrowser");
  return win.gBrowser.selectedBrowser;
};

// ---- tab locks ----
//
// A session locks the tab it is working in. That does three things: the tab
// becomes that session's default target (no racing the user's focus), any
// other session that touches it is refused ("busy"), and the user can see it
// -- an orange frame around the page that says what the agent is doing, and
// while they are on another tab a small live picture of it in the corner
// (click it to go there). If the whole window is off screen the tab moves
// into a window of its own (see popOut).
// A lock lapses after LOCK_TTL_MS without a call from its holder, so a
// session that died does not leave a tab framed forever.
// It is etiquette between sessions and a signal to the user, not a security
// boundary: chrome-world code can reach any tab by other means.
const LOCK_TTL_MS = 5 * 60 * 1000;
const PIP_WIDTH = 320;
// browserId -> { id, holder, until, browser, canvas, frame, label, timer,
//                intent?, home?, popping? }
const locks = new Map();
// Not browser.ownerGlobal: that reads undefined from this module's global.
const winOf = (browser) => browser.ownerDocument.defaultView;

// Firefox treats an unselected tab as hidden: requestAnimationFrame and
// timers drop to about one tick a second, so a click arrives but the menu it
// opens, or a smooth scroll, shows up seconds later or not at all. A locked
// tab is kept running as if it were visible.
// That only helps while the window itself is drawn. Firefox takes its frames
// from the compositor, which sends none to a window on another workspace: a
// second later Firefox calls the window occluded and a forced-active tab in
// it gets no animation frames at all, worse than one a second. Such a tab is
// popped out (see popOut). Every action still measures it (see A in
// mkSandbox) and falls back to the throttled page, waiting in frames.
const wake = (browser, on) => {
  browser.renderLayers = on;
  browser.docShellIsActive = on;
};

// A popped-out page is laid out at 1/POP_SCALE the size of its small window
// and drawn scaled down: laid out as narrow as the window, most sites would
// switch to their mobile version under the agent.
const POP_SCALE = 0.5;
const SCALED = {
  minWidth: 100 / POP_SCALE + "%",
  minHeight: 100 / POP_SCALE + "%",
  transform: "scale(" + POP_SCALE + ")",
  transformOrigin: "0 0",
};

// A pop-out is something to watch, not a browser: no toolbars, no sidebar
// (whatever sits beside the tabs in #browser), only the page.
const POP_SHEET =
  "data:text/css," +
  encodeURIComponent("#navigator-toolbox, #browser > :not(#tabbrowser-tabbox) { display: none !important; }");

const short = (s, n) => (s.length > n ? s.slice(0, n - 1) + "\u2026" : s);
// With no address bar the label of a pop-out has to say which site it is on.
const relabel = (l) => {
  let host = "";
  try {
    if (l.home) host = l.browser.currentURI.displayHost + " \u2014 ";
  } catch (_) {} // about:blank and the like have no host
  l.label.textContent = host + short(l.intent, 120);
};
const showIntent = (l, text) => {
  l.intent = text;
  relabel(l);
};

// The lock's visible parts, in the window its tab is in now.
const adorn = (l) => {
  const { browser } = l;
  const win = winOf(browser);
  const el = (name, css) => {
    const e = win.document.createElementNS("http://www.w3.org/1999/xhtml", name);
    e.style.cssText = css;
    return e;
  };
  l.canvas = el(
    "canvas",
    "position:fixed;right:16px;bottom:16px;z-index:2147483647;cursor:pointer;" +
      "border:2px solid orange;border-radius:6px;box-shadow:0 4px 16px #0008"
  );
  l.canvas.hidden = true;
  l.canvas.title = "An agent is working in this tab";
  l.canvas.addEventListener("click", () => {
    win.gBrowser.selectedTab = win.gBrowser.getTabForBrowser(browser);
  });
  win.document.documentElement.appendChild(l.canvas);
  // Sizes are divided by the scale so they come out the same on screen.
  const k = l.home ? POP_SCALE : 1;
  if (l.home) Object.assign(browser.parentElement.style, SCALED);
  // A layer in the tab's own stack, above the page. An outline on the
  // container is painted under the page and only showed as a 1px sliver.
  l.frame = el("div", "position:relative;pointer-events:none;z-index:1;border:" + 3 / k + "px solid orange");
  l.label = el(
    "span",
    "position:absolute;top:0;left:50%;transform:translateX(-50%);max-width:80%;" +
      "overflow:hidden;white-space:nowrap;text-overflow:ellipsis;background:orange;color:black;" +
      "font:" + 11 / k + "px sans-serif;padding:" + 2 / k + "px " + 10 / k + "px;" +
      "border-radius:0 0 " + 6 / k + "px " + 6 / k + "px"
  );
  l.frame.appendChild(l.label);
  browser.parentElement.appendChild(l.frame);
  showIntent(l, l.intent || "agent working here");
};

const strip = (l) => {
  l.canvas.remove();
  l.frame.remove();
  const stack = l.browser.parentElement; // null once the tab has left its window
  if (stack) for (const k in SCALED) stack.style[k] = "";
};

// ---- pop-out ----
//
// A locked tab in a window that is off screen is moved into a window of its
// own, and back when the lock goes. The new window carries AGENT_CLASS, which
// the compositor is told to float and show on every workspace: always drawn,
// so it always gets frames, and the user can watch the agent from anywhere.
// With no such rule it is an ordinary new window, which is drawn as well.
// The tab keeps its id and its page: the browser is swapped, not reloaded.
// If Firefox quits meanwhile, session restore brings the pop-out back as a
// normal window.
const popOut = async (l) => {
  if (!l || l.home) return false;
  return (l.popping ??= (async () => {
    const win = winOf(l.browser);
    const tab = win.gBrowser.getTabForBrowser(l.browser);
    const index = win.gBrowser.tabs.indexOf(tab);
    // null for the window's only tab, which stays where it is.
    const pop = win.gBrowser.replaceTabWithWindow(tab);
    if (!pop) return false;
    // Before the window is shown: compositor rules apply to a window as it
    // appears, and Firefox copies the attribute to the app id when it loads.
    pop.addEventListener(
      "DOMContentLoaded",
      () => {
        pop.document.documentElement.setAttribute("windowclass", AGENT_CLASS);
        pop.windowUtils.loadSheetUsingURIString(POP_SHEET, pop.windowUtils.USER_SHEET);
      },
      { once: true }
    );
    // The new window takes the tab over while it starts up.
    const arrived = () => pop.gBrowser?.selectedBrowser.browserId === l.id;
    for (let i = 0; i < 100 && !arrived(); i++) await sleep(50);
    if (!arrived()) return false; // the lock then lapses with its browser
    strip(l);
    l.home = { win, index };
    l.browser = pop.gBrowser.selectedBrowser;
    adorn(l);
    // The page still has the size of the window it left. Lay the new window
    // out and wait for a frame of the page, by which the new size has reached
    // it, before anyone reads positions from it.
    l.browser.clientWidth;
    await evalInBrowser(l.browser, "new Promise(requestAnimationFrame)", 1000).catch(() => {});
    return true;
  })().finally(() => (l.popping = null)));
};

const release = (id) => {
  const l = locks.get(id);
  if (!l) return;
  locks.delete(id);
  clearInterval(l.timer);
  // A pop-out under way has to land before the tab can go back.
  Promise.resolve(l.popping)
    .catch(() => {})
    .then(() => {
      strip(l);
      const win = winOf(l.browser);
      if (!l.home) {
        if (win.gBrowser.selectedBrowser !== l.browser) wake(l.browser, false);
      } else if (!l.home.win.closed) {
        // Back where it came from; the pop-out closes with its last tab.
        l.home.win.gBrowser.adoptTab(win.gBrowser.getTabForBrowser(l.browser), { tabIndex: l.home.index });
      } else {
        // The window it came from is gone: the pop-out keeps the tab, and
        // gets its toolbars back so it can be used as a browser.
        win.windowUtils.removeSheetUsingURIString(POP_SHEET, win.windowUtils.USER_SHEET);
      }
    })
    .catch(() => {}); // tab or window already gone
};

// Not while popping: the tab's old browser goes away before the new one is known.
const expired = (l) => !l.popping && (l.until < Date.now() || !l.browser.isConnected);
const lockOf = (browser) => {
  const l = locks.get(tabId(browser));
  if (l && expired(l)) release(l.id);
  return locks.get(tabId(browser));
};

// Refuse a tab another session holds; keep our own lock alive.
const checkLock = (browser, holder) => {
  const l = lockOf(browser);
  if (!l) return;
  if (l.holder !== holder) {
    throw new Error("tab " + tabId(browser) + " is busy: another session has it locked. Use a different tab or try later");
  }
  l.until = Date.now() + LOCK_TTL_MS;
};

const paintPip = async (l) => {
  // By l.id: a closed tab's browser no longer reports its id, so looking the
  // lock up through the browser would leak it, thumbnail and all.
  if (expired(l)) return release(l.id);
  if (l.popping) return;
  const win = winOf(l.browser);
  // Off screen: nothing in this window gets a frame, selected tab or not.
  if (win.isFullyOccluded && (await popOut(l))) return;
  relabel(l); // the page may have moved to another site
  const selected = win.gBrowser.selectedBrowser === l.browser;
  l.canvas.hidden = selected; // the user is looking at the real thing
  // Every tick, not once: switching tabs puts unselected tabs back to sleep.
  // Also when selected: a window on another workspace sleeps as a whole.
  wake(l.browser, !l.noWake);
  if (selected) return;
  // null rect = the page's own viewport. A rect in the browser element's
  // pixels is wrong on a zoomed tab: at 140% the page is only 1/1.4 as wide
  // in its own pixels, so it filled a corner and left the rest transparent.
  const viewportWidth = (l.browser.clientWidth || 1280) / (l.browser.fullZoom || 1);
  const bmp = await l.browser.browsingContext.currentWindowGlobal.drawSnapshot(
    null,
    PIP_WIDTH / viewportWidth,
    "white"
  );
  l.canvas.width = bmp.width;
  l.canvas.height = bmp.height;
  const c = l.canvas.getContext("2d");
  c.drawImage(bmp, 0, 0);
  c.fillStyle = "orange";
  c.fillRect(0, 0, bmp.width, 16);
  c.fillStyle = "black";
  c.font = "11px sans-serif";
  c.fillText(short(l.intent, 52), 6, 12);
};

const claim = (browser, holder) => {
  checkLock(browser, holder);
  if (lockOf(browser)) return;
  const l = { id: tabId(browser), holder, until: Date.now() + LOCK_TTL_MS, browser };
  adorn(l);
  l.timer = setInterval(() => paintPip(l).catch(() => {}), 1000);
  locks.set(l.id, l);
  paintPip(l).catch(() => {});
};

// How long a content probe may run before evalInBrowser gives up. Callers
// that know they need longer (a retry loop waiting on lazily-rendered DOM)
// pass their own; the opencode plugin derives it from the tool's `timeout`
// so a page-world snippet is never capped below what the caller asked for.
const CONTENT_TIMEOUT_MS = 8000;

// Wrap a user-supplied *statement body* for evaluation in a frame script.
// Pure string building, kept separate from the IPC so the shape below is
// readable and reviewable on its own.
//
// The body is evaluated with Cu.evalInSandbox in a sandbox whose prototype
// is the page's own window and `wantXrays: false`. That buys three things
// over a plain frame-script eval, each of which previously cost a debugging
// round-trip:
//
//   1. Every page global (`document`, `location`, `fetch`, ...) is in scope
//      via the prototype chain -- no hand-maintained alias list, no `with`.
//
//   2. No Xray wrappers: the body sees the page's real objects, so
//      `[...document.querySelectorAll(..)]`, page-defined globals and
//      framework internals all work like they would in the page's console.
//      (Through Xrays, spreading a NodeList throws "Permission denied to
//      access property Symbol.iterator" -- the single most common failure.)
//
//   3. `return` is optional. A body with no `return` is wrapped as an
//      expression first, so `document.title` alone yields the title; only
//      if that doesn't parse (a real multi-statement body) is it wrapped as
//      a function body. A syntax error in either form is caught and reported
//      *as a syntax error* instead of the probe silently timing out.
//
// Awaiting before sending matters: a pending Promise structured-clones to
// `{}` with no error, silently swallowing every async probe. A thrown error
// comes back tagged so the chrome side can reject rather than hand the
// caller a successful-looking result object (see receiveMessage).
//
// mode "frame" is the old behaviour, kept for internal callers that need it:
// the body runs in the frame script's own (system-principal) scope with the
// page reached through Xrays. readable() needs that for ChromeUtils, and
// jev needs it because its node cache lives on an Xray expando
// (window.__jevFast) -- expandos are per-compartment, so a fresh sandbox per
// call would lose the cache between observe() and act().
export const frameScriptFor = (code, id, mode = "page") => {
  const send =
    "sendAsyncMessage('bxdbg-result',{__id:" + JSON.stringify(id) + ",result:r})";
  if (mode === "frame") {
    return (
      "(async function(){var window=content,document=content.document;var r;" +
      "try{r=await (async function(){with(window){" +
      code +
      "\n}})()}catch(e){r={__bxError:String(e)}}" +
      send +
      "})()"
    );
  }
  // Expression form first (trailing `;` stripped so `document.title;` still
  // counts), statement-body form as the fallback. Compiling either does not
  // run it, so nothing executes twice.
  const expr = "(async function(){return (\n" + code.replace(/[\s;]+$/, "") + "\n)})";
  const body = "(async function(){\n" + code + "\n})";
  return (
    "(async function(){var r;try{var Cu=Components.utils;" +
    "var sb=Cu.Sandbox(content,{sandboxPrototype:content,wantXrays:false," +
    "sandboxName:'browser-exec:pageEval'});var fn;" +
    // sleep/text/tables/settle, so page scripts stop redefining them.
    "Cu.evalInSandbox(" + JSON.stringify(PAGE_HELPERS) + ",sb);" +
    "try{fn=Cu.evalInSandbox(" + JSON.stringify(expr) + ",sb)}" +
    "catch(e1){try{fn=Cu.evalInSandbox(" + JSON.stringify(body) + ",sb)}" +
    "catch(e2){throw new Error('syntax error in page code: '+e2.message)}}" +
    "r=await fn();" +
    // Page objects (wantXrays:false) don't structured-clone reliably; a JSON
    // round-trip through the frame script's own JSON makes them plain data.
    "if(r&&typeof r==='object'){try{r=JSON.parse(JSON.stringify(r))}catch(_){r=String(r)}}" +
    "}catch(e){r={__bxError:String(e&&e.message||e)}}" +
    send +
    "})()"
  );
};

// Run code inside a remote <browser>'s content document via a frame-script
// round trip -- the only way to reach a process-separated document from
// chrome. Shared by sidebarEval, pageEval, readable and jev.
const evalInBrowser = (browserEl, code, timeoutMs, mode = "page") =>
  new Promise((resolve, reject) => {
    if (!browserEl) {
      reject(new Error("target browser not found"));
      return;
    }
    const mm = browserEl.messageManager;
    if (!mm) {
      reject(new Error("browser has no messageManager"));
      return;
    }
    const limit = Number(timeoutMs) > 0 ? Number(timeoutMs) : CONTENT_TIMEOUT_MS;
    const id = "p" + Date.now() + Math.random().toString(36).slice(2);
    const onMsg = {
      receiveMessage(m) {
        if (!m.data || m.data.__id !== id) return;
        mm.removeMessageListener("bxdbg-result", onMsg);
        const r = m.data.result;
        // An error in content must fail the call. Resolving with an error
        // *object* reports ok:true and buries the message in a result the
        // caller is busy destructuring -- so a typo in page code reads as a
        // successful probe that happened to find nothing. The content-side
        // stack is deliberately dropped: it is the frame script's own
        // data: URL, i.e. the percent-encoded source the caller just sent,
        // which is pages of noise carrying no information.
        if (r && typeof r === "object" && r.__bxError) {
          reject(new Error("error in content: " + r.__bxError));
          return;
        }
        resolve(r);
      },
    };
    mm.addMessageListener("bxdbg-result", onMsg);
    // Unique id in the URL doubles as a cache-buster; frame scripts are
    // keyed by URL and would otherwise be reused. The explicit charset is
    // load-bearing: a bare `data:,` script is decoded as Latin-1, so every
    // non-ASCII character in the code ("°", "ü") reached the page mangled.
    mm.loadFrameScript(
      "data:text/javascript;charset=utf-8," +
        encodeURIComponent(frameScriptFor(code, id, mode)),
      false
    );
    setTimeout(() => {
      try {
        mm.removeMessageListener("bxdbg-result", onMsg);
      } catch (e) {}
      // Page-mode syntax errors are caught and reported in content; a timeout
      // here means the code is still running (or, in frame mode only, failed
      // to parse).
      reject(new Error("page eval timed out after " + limit + "ms"));
    }, limit);
  });

// Evaluate in an extension's sidebar document (Sidebery by default). This
// used to be called `contentEval`, a name that read as "evaluate in the
// page" and sent people poking at a sidebar that had no idea what
// `document.getElementById('PartNo')` was. The page helper is `pageEval`.
const sidebarEval = (code, target, timeoutMs) =>
  evalInBrowser(
    findExtensionBrowser(getWin(target), extensionId()),
    code,
    timeoutMs
  );

// A tab on its way into a pop-out has no browser to talk to for a moment.
const landed = (target) => locks.get(target?.tab)?.popping?.catch(() => {});

const pageEval = async (code, target, timeoutMs) => {
  await landed(target);
  return evalInBrowser(targetBrowser(target), code, timeoutMs);
};

// Internal: old frame-scope semantics (see frameScriptFor). Not exposed to
// snippets.
const frameEval = async (code, target, timeoutMs) => {
  await landed(target);
  return evalInBrowser(targetBrowser(target), code, timeoutMs, "frame");
};

// Wait until a tab's document is loaded (and optionally until `selector`
// exists in it). The common pattern "openTab(); sleep(7000); probe" guesses
// at a delay and either wastes seconds or races the page; this polls.
const waitFor = async (target, { selector, timeout = 15000, interval = 250 } = {}) => {
  // A fresh tab is about:blank -- already "complete" -- before it navigates,
  // so a bare readyState check would return before the real page started.
  const notBlank = "location.href !== 'about:blank' && ";
  const probe = selector
    ? notBlank + "document.readyState !== 'loading' && !!document.querySelector(" + JSON.stringify(selector) + ")"
    : notBlank + "document.readyState === 'complete'";
  const deadline = Date.now() + timeout;
  for (;;) {
    let ok = false;
    try {
      ok = await pageEval(probe, target, 2000);
    } catch (_) {
      // document mid-navigation: try again
    }
    if (ok) return true;
    if (Date.now() > deadline) {
      throw new Error(
        "waitFor: timed out after " + timeout + "ms waiting for " + (selector || "load")
      );
    }
    await new Promise((r) => setTimeout(r, interval));
  }
};

// Article extraction via Firefox's own bundled Readability, on a page
// holding your real session. No dependency, no separate extraction lib.
// Import path varies across recent Firefox versions (moz-src:// vs
// resource://); try both.
const READABLE_SNIPPET = `
    let ReaderMode;
    try {
      ({ ReaderMode } = ChromeUtils.importESModule("moz-src:///toolkit/components/reader/ReaderMode.sys.mjs"));
    } catch (e) {
      ({ ReaderMode } = ChromeUtils.importESModule("resource://gre/modules/ReaderMode.sys.mjs"));
    }
    const article = await ReaderMode.parseDocument(content.document);
    if (!article) return null;
    return { title: article.title, byline: article.byline, textContent: article.textContent, length: article.length };
  `;
const readable = (target) => frameEval(READABLE_SNIPPET, target);

// A system-principal sandbox with no window prototype. Evaluating in the
// chrome window's own scope trips its CSP ("Missing 'unsafe-eval'"), and a
// sandbox taking the window as sandboxPrototype inherits that CSP too. A
// bare system-principal sandbox has no CSP, so helpers are injected by hand
// instead of arriving via the prototype chain.
//
// `ctx` is per request: { tab?, holder? } from the plugin (the call's `tab`
// argument and the opencode session id).
const mkSandbox = (ctx = {}) => {
  const s = Cu.Sandbox(Services.scriptSecurityManager.getSystemPrincipal(), {
    wantGlobalProperties: ["TextEncoder", "TextDecoder"],
  });
  const holder = ctx.holder || "anon";
  const held = () => {
    for (const [id, l] of locks) if (l.holder === holder && lockOf(l.browser)) return { tab: id };
  };
  // Which tab a page helper means: the one named, else this call's `tab`,
  // else the tab this session locked, else the focused one. Only reads may
  // fall through to the focused tab; `act` names a helper that must not
  // guess. Returns {tab: id}, so a URL-prefix target is resolved only once.
  const T = (t, act) => {
    const target = t ?? ctx.tab ?? held();
    if (target == null && act) {
      throw new Error(act + " needs a tab: pass `tab`, or lock one first");
    }
    const browser = targetBrowser(target);
    checkLock(browser, holder);
    // Reading a size flushes the window's layout. A window on another
    // workspace stops doing that by itself, which leaves a tab that was never
    // shown with a 0x0 viewport: nothing can be hit-tested ("target covered").
    browser.clientWidth;
    // Acting on a tab locks it: that is what keeps it awake (see wake) and
    // keeps other sessions off it.
    if (act) claim(browser, holder);
    const l = lockOf(browser);
    if (l && ctx.intent) showIntent(l, ctx.intent);
    return { tab: tabId(browser) };
  };
  s.use = (t) => (ctx.tab = t);
  s.lock = (t) => {
    const target = T(t, "lock");
    const browser = targetBrowser(target);
    claim(browser, holder);
    return {
      ...target,
      url: browser.currentURI.spec,
      locked: "until unlock(), or 5 min without a call from this session",
    };
  };
  s.unlock = (t) => {
    const only = t == null ? null : T(t).tab;
    let n = 0;
    for (const [id, l] of [...locks]) {
      if (l.holder === holder && (only == null || only === id)) {
        release(id);
        n++;
      }
    }
    return n ? "unlocked" : "nothing was locked";
  };
  const win = getWin();
  s.win = win;
  s.doc = win && win.document;
  s.Services = Services;
  s.Cc = Cc;
  s.Ci = Ci;
  s.Cu = Cu;
  s.ChromeUtils = ChromeUtils;
  s.WebExtensionPolicy = WebExtensionPolicy;
  s.setTimeout = setTimeout;
  try {
    s.InspectorUtils = InspectorUtils;
  } catch (e) {}
  s.sidebarEval = sidebarEval;
  // Hard failure, not a silent alias: the old name was the trap (see
  // sidebarEval's comment), so a stale snippet should fail loudly.
  s.contentEval = () => {
    throw new Error(
      "contentEval was removed: use pageEval(code, target?) for the page, " +
        "or sidebarEval(code) for the extension sidebar"
    );
  };
  s.pageEval = (code, t, ms) => pageEval(code, T(t), ms);
  s.waitFor = (t, opts) => waitFor(T(t), opts);
  s.sleep = sleep;
  s.readable = (t) => readable(T(t));
  s.sidebarBrowser = (id) => findExtensionBrowser(getWin(), id || extensionId());

  // Window addressing, exposed to snippets. `windows()` lists ids; every
  // other helper takes an optional target so a snippet can pin the window or
  // tab it means instead of racing whichever is focused.
  s.windows = windows;
  s.getWindow = (target) => getWin(target);
  s.tabs = tabsOf;
  // Open a tab and, unless {wait:false}, resolve once its document has
  // loaded. Returns a target usable by every page helper, so
  //   const t = await openTab(url); await pageEval("document.title", t)
  // addresses that tab no matter what the user clicks on meanwhile.
  s.openTab = async (url, opts = {}) => {
    const w = needWin(opts.window);
    const tab = w.gBrowser.addTab(url, {
      triggeringPrincipal: Services.scriptSecurityManager.getSystemPrincipal(),
    });
    if (opts.select !== false) w.gBrowser.selectedTab = tab;
    const target = { tab: tabId(tab.linkedBrowser), window: idOf(w), url };
    if (opts.wait !== false) {
      await waitFor(target, { selector: opts.selector, timeout: opts.timeout || 15000 });
      // Where it ended up, which after a redirect is not what was asked for.
      target.url = tab.linkedBrowser.currentURI.spec;
    }
    return target;
  };
  // Bring an existing tab (by id, URL prefix or RegExp) to the front.
  s.selectTab = (target) => {
    const hit =
      typeof target === "string" || target instanceof RegExp
        ? findTab((t) => urlMatches(t.linkedBrowser.currentURI.spec, target))
        : findTab((t) => tabId(t.linkedBrowser) === (target && target.tab != null ? target.tab : target));
    if (!hit) throw new Error("selectTab: no tab matching " + String(target && target.tab != null ? target.tab : target));
    hit.win.gBrowser.selectedTab = hit.tab;
    hit.win.focus();
    return { tab: tabId(hit.tab.linkedBrowser), window: idOf(hit.win), url: hit.tab.linkedBrowser.currentURI.spec };
  };
  s.closeTab = (target) => {
    const hit =
      typeof target === "string" || target instanceof RegExp
        ? findTab((t) => urlMatches(t.linkedBrowser.currentURI.spec, target))
        : findTab((t) => tabId(t.linkedBrowser) === (target && target.tab != null ? target.tab : target));
    if (!hit) return false;
    hit.win.gBrowser.removeTab(hit.tab);
    return true;
  };

  // Window-scoped DOM helpers. Resolved against the target window at call
  // time, so they keep working after the window they last ran in is closed.
  s.$ = (q, target) => needWin(target).document.querySelector(q);
  s.$$ = (q, target) =>
    Array.from(needWin(target).document.querySelectorAll(q));
  s.cs = (e, target) => needWin(target).getComputedStyle(e);
  s.R = (e) => {
    if (!e) return null;
    const r = e.getBoundingClientRect();
    return {
      x: Math.round(r.x),
      y: Math.round(r.y),
      w: Math.round(r.width),
      h: Math.round(r.height),
    };
  };
  s.reloadUserscripts = async () => {
    try {
      const { ScriptStore } = ChromeUtils.importESModule(
        "chrome://userscripts/content/actor/store.sys.mjs"
      );
      return await ScriptStore.reload();
    } catch (e) {
      return { error: String(e) };
    }
  };
  // Jev decision engine (see jev.sys.mjs). Lazy getter so a broken jev
  // module can't take the whole bridge down with it.
  const jev = () =>
    // Relative to this module, so a bridge loaded from elsewhere (a dev copy)
    // gets the jev that belongs to it.
    ChromeUtils.importESModule(new URL("./jev.sys.mjs", import.meta.url).href).makeJev(
      (code, t, ms) => frameEval(code, T(t), ms),
      s.pageEval
    );
  Object.defineProperty(s, "jev", { get: jev });
  // Wake the tab and check that it really runs: visible, and an animation
  // frame within 300ms. If not, leave it throttled and mark the target slow.
  const A = async (t, act) => {
    const target = T(t, act);
    // Off screen: into a window of its own first (see popOut), not only on
    // the lock's next tick.
    const l = locks.get(target.tab);
    if (winOf(l.browser).isFullyOccluded) await popOut(l).catch(() => {});
    // What the user reads on the frame when the call gave no intent: the
    // action, which jev narrows down to the element (never the text typed).
    target.note = (text) => ctx.intent || showIntent(l, text);
    target.note(act);
    const browser = targetBrowser(target);
    wake(browser, true);
    const runs =
      "innerWidth > 0 && document.visibilityState === 'visible' && " +
      "await Promise.race([new Promise(r => requestAnimationFrame(() => r(true))), sleep(300).then(() => false)])";
    let ok = false;
    for (let i = 0; i < 3 && !ok; i++) {
      if (i) await sleep(150); // waking reaches the tab's process a moment later
      ok = await pageEval(runs, target, 3000).catch(() => false);
    }
    l.noWake = !ok;
    if (!ok) wake(browser, false);
    target.slow = !ok;
    return target;
  };
  s.snap = (t, opts) => jev().snap(T(t), opts);
  s.click = async (ref, t, opts) => jev().click(ref, await A(t, "click"), opts);
  s.fill = async (ref, text, t) => jev().fill(ref, text, await A(t, "fill"));
  s.select = async (ref, option, t) => jev().select(ref, option, await A(t, "select"));
  s.key = async (name, t, opts) => jev().key(name, await A(t, "key"), opts);
  // Waits afterwards, so content that loads on scroll is there for the next read.
  s.scroll = async (where = "down", t) => {
    const target = T(t);
    const at = await pageEval("scrollPage(" + JSON.stringify(where) + ")", target);
    await pageEval("settle()", target, 6000).catch(() => {});
    return at;
  };
  s.tables = (t) => s.pageEval("tables()", t);
  s.settle = (t, quiet = 400, timeout = 5000) =>
    s.pageEval("settle(" + Number(quiet) + "," + Number(timeout) + ")", t, Number(timeout) + 1000);
  // Run a saved browser_exec snippet by name, in the world its header says.
  // Lets a script hand a reviewed snippet to jev.run({ops}) as an operation.
  s.snippet = async (name, target) => {
    if (!/^[A-Za-z0-9_-]+$/.test(name)) throw new Error("bad snippet name " + JSON.stringify(name));
    const src = await IOUtils.readUTF8(
      Services.env.get("HOME") + "/.local/share/browser-exec/snippets/" + name + ".js"
    );
    if (/^\/\/\s*world\s*=\s*"page"\s*$/m.test(src)) return s.pageEval(src, target);
    return runChrome(src, ctx);
  };
  return s;
};

// The wire carries base64 of UTF-8 bytes. atob alone yields one char per
// *byte* (Latin-1), so any non-ASCII text in a script ("42 °C", umlauts in a
// form value) arrived mangled. Decode the bytes as UTF-8 explicitly.
// atob is a window property in a *.uc.js and not reliably a system-global
// one: prefer the global, else borrow a window's.
const b64decode = (text) => {
  const raw =
    typeof atob === "function"
      ? atob(text)
      : getWin()
        ? getWin().atob(text)
        : null;
  if (raw == null) throw new Error("no base64 decoder available");
  return new TextDecoder().decode(Uint8Array.from(raw, (c) => c.charCodeAt(0)));
};

// Compile a chrome-world body: expression form first, so a bare
// `tabs().length` returns its value; statement-body form as the fallback.
// Same rule as page-world code (see frameScriptFor), so the two worlds can't
// disagree about whether `return` is needed.
//
// The plugin prefixes a request with `/*bx:{"tab":..,"holder":..}*/`: the
// per-request context, as a comment so the body stays plain JS either way.
const runChrome = (src, ctx) => {
  if (!ctx) {
    const m = /^\/\*bx:(.*?)\*\/\n/.exec(src);
    ctx = m ? JSON.parse(m[1]) : {};
    if (typeof ctx.tab === "number") ctx.tab = { tab: ctx.tab };
  }
  const sb = mkSandbox(ctx);
  let fn;
  try {
    fn = Cu.evalInSandbox("(async function(){return (\n" + src.replace(/[\s;]+$/, "") + "\n)})", sb);
  } catch (_) {
    fn = Cu.evalInSandbox("(async function(){\n" + src + "\n})", sb);
  }
  return fn();
};

function handleConnection(transport) {
  const rawIn = transport
    .openInputStream(0, 0, 0)
    .QueryInterface(Ci.nsIAsyncInputStream);
  const output = transport.openOutputStream(
    Ci.nsITransport.OPEN_BLOCKING,
    0,
    0
  );
  const sin = Cc["@mozilla.org/scriptableinputstream;1"].createInstance(
    Ci.nsIScriptableInputStream
  );
  sin.init(rawIn);
  const mainThread = Services.tm.mainThread;
  let buf = "";

  const respond = async (line) => {
    let payload;
    try {
      const value = await runChrome(b64decode(line.trim()));
      payload =
        value === undefined
          ? { ok: true, value: null, note: "script returned undefined (missing `return`?)" }
          : { ok: true, value };
    } catch (e) {
      payload = { ok: false, error: String(e) };
      // Bridge-internal frames are pure noise (every error "comes from"
      // respond/onInputStreamReady); keep only frames from the caller's code.
      const own = String((e && e.stack) || "")
        .split("\n")
        .filter((l) => l && !/(bridge|jev)\.sys\.mjs|jevkit\.mjs/.test(l));
      if (own.length) payload.stack = own.join("\n");
    }

    let text;
    try {
      text =
        JSON.stringify(payload, null, 2) ??
        '{"ok":true,"value":"<undefined>"}';
    } catch (e) {
      text = JSON.stringify({
        ok: false,
        error: "unserialisable result: " + String(e),
      });
    }

    try {
      const conv = Cc[
        "@mozilla.org/intl/converter-output-stream;1"
      ].createInstance(Ci.nsIConverterOutputStream);
      conv.init(output, "UTF-8");
      conv.writeString(text + "\n");
      conv.close(); // closes the output half, signalling EOF to the client
    } catch (e) {}
    try {
      rawIn.close();
    } catch (e) {}
  };

  const waiter = {
    onInputStreamReady() {
      let avail = 0;
      try {
        avail = sin.available();
      } catch (e) {
        try {
          rawIn.close();
        } catch (_) {}
        return;
      }
      if (avail) buf += sin.read(avail);
      const nl = buf.indexOf("\n");
      if (nl >= 0) {
        respond(buf.slice(0, nl));
        return;
      }
      rawIn.asyncWait(waiter, 0, 0, mainThread);
    },
  };
  rawIn.asyncWait(waiter, 0, 0, mainThread);
}

// Bind and start accepting. Kept as a named function so onStopListening can
// retry it: an accept loop that stops for any reason other than shutdown is
// indistinguishable from the hang this module exists to avoid.
let stopping = false;
let rebinds = 0;

function listen() {
  const socket = Cc["@mozilla.org/network/server-socket;1"].createInstance(
    Ci.nsIServerSocket
  );
  try {
    const file = Cc["@mozilla.org/file/local;1"].createInstance(Ci.nsIFile);
    // Parent dir has to exist -- initWithFilename does not mkdir -p.
    const parent = Cc["@mozilla.org/file/local;1"].createInstance(Ci.nsIFile);
    parent.initWithPath(SOCK_PATH.slice(0, SOCK_PATH.lastIndexOf("/")));
    if (!parent.exists()) parent.create(Ci.nsIFile.DIRECTORY_TYPE, 0o700);
    file.initWithPath(SOCK_PATH);
    if (file.exists()) file.remove(false); // stale node from a prior run
    socket.initWithFilename(file, 0o600, -1);
  } catch (e) {
    console.error("browser-exec: failed to bind " + SOCK_PATH + ": " + e);
    return;
  }

  socket.asyncListen({
    onSocketAccepted(serv, transport) {
      // One malformed connection must not take down the listener for the rest
      // of the session -- an exception thrown out of onSocketAccepted would
      // leave the socket bound and unserviced.
      try {
        handleConnection(transport);
      } catch (e) {
        console.error("browser-exec: connection handler failed: " + e);
      }
    },
    onStopListening(serv, status) {
      if (stopping) return;
      console.warn("browser-exec: listener stopped, status " + status);
      if (rebinds++ < 3) setTimeout(listen, 1000);
    },
  });

  // Shutdown is the one stop that must not trigger a rebind.
  Services.obs.addObserver(
    {
      observe() {
        stopping = true;
        try {
          socket.close();
        } catch (e) {}
      },
    },
    "quit-application-granted"
  );

  console.log("browser-exec: listening on unix:" + SOCK_PATH);
}

listen();
