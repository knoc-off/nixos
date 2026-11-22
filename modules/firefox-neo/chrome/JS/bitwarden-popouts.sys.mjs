// Two of Bitwarden's pop-out windows open in the native sidebar instead, and
// the window is never created:
//   - "unlock" (inline menu, notification bar, context menu)
//   - the "pop out to a new window" button in its popup
//
// The rest stay windows on purpose (passkey prompts, SSO and 2FA results,
// add/edit item): Bitwarden ends those by closing their window, and a sidebar
// panel is not a window it can close. That is also why this is a list of known
// cases and not "every extension pop-up goes to the sidebar": an extension
// expects a window back that it can track and close.
//
// A *.sys.mjs so fx-autoconfig imports it once for the whole browser rather
// than per window: the hook below is on a browser-wide object.
//
// The hook is where the parent process runs an extension's API call. Further
// out there is nothing to patch (the message handlers are bound when their
// conduit is built), and further in the window already exists. Closing or
// hiding the window afterwards is not an option either: windows.create() only
// resolves once the new window has finished starting, and Bitwarden waits for
// that before it registers what to retry after the unlock (autofill, save).
//
// If Firefox renames or reshapes callAndLog, or Bitwarden renames its URL
// parameters, this stops redirecting and the pop-outs are back.

import { ExtensionParent } from "resource://gre/modules/ExtensionParent.sys.mjs";
import { BrowserWindowTracker } from "resource:///modules/BrowserWindowTracker.sys.mjs";

const ID = "{446900e4-71c2-419f-a6a7-df9c091e268b}";
// An extension's sidebar id is "_<uuid-without-braces>_-sidebar-action".
const PANEL = `_${ID.slice(1, -1)}_-sidebar-action`;

// `route` is the page the pop-out button was clicked on ("#/tabs/vault", an
// open item, ...); the unlock has none and gets the panel as it is.
async function showPanel(win, extension, route) {
  const sidebar = win.SidebarController;
  await sidebar.show(PANEL);
  const panels = sidebar.browser.contentWindow;
  // The sidebar's own URL plus the route, not the pop-out's URL: with
  // uilocation=popout Bitwarden would treat the browser window as its pop-out.
  if (route) panels.loadPanel(ID, extension.manifest.sidebar_action.default_panel + route);
  // Firefox does not focus an extension's sidebar panel when it opens; the
  // pop-out it replaces had focus.
  panels.document.getElementById("webext-panels-browser")?.focus();
}

const manager = ExtensionParent.ParentAPIManager;
const callAndLog = manager.callAndLog;
manager.callAndLog = function (...args) {
  // Every API call of every extension passes through here, so whatever goes
  // wrong in this block may only cost the redirect, never the call.
  try {
    const [context, data] = args;
    if (data.path === "windows.create" && context.extension.id === ID) {
      const url = URL.parse(String(data.args?.[0]?.url));
      const action = url?.searchParams.get("singleActionPopout");
      // The browser window the click happened in; pop-ups are skipped. With
      // none to host the sidebar, the pop-out opens as usual.
      const win = BrowserWindowTracker.getTopWindow();
      if (win && url?.searchParams.get("uilocation") === "popout" && (!action || action === "auth_unlockExtension")) {
        // Bitwarden ignores the window these two calls return, so resolve
        // with nothing, and at once rather than when the panel is up.
        args[2] = () => void showPanel(win, context.extension, url.hash).catch(console.error);
      }
    }
  } catch (e) {
    console.error(e);
  }
  return callAndLog.apply(this, args);
};
