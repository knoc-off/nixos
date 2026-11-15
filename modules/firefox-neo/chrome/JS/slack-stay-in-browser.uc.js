// ==UserScript==
// @name           slack-stay-in-browser
// @description    Keep Slack links in the browser; Ctrl+Alt+S hands the current Slack tab to the desktop app.
// @onlyonce
// ==/UserScript==

// Loading https://<ws>.slack.com/archives/... both fires a slack:// iframe and
// makes Slack push the channel to the logged-in desktop app server-side. The
// same path under /messages/ opens only the web client, so rewrite before the
// request leaves. Top-level documents only, so the web client's own fetches
// are untouched.
//
// Do NOT block slack:// itself (network.protocol-handler.external.slack=false):
// the desktop app's sign-in hands its token back through a slack:// redirect.

(function () {
  const RE = /^(https:\/\/[^/]+\.slack\.com)\/archives\//;
  Services.obs.addObserver({
    observe(subject) {
      const ch = subject.QueryInterface(Ci.nsIHttpChannel);
      if (ch.loadInfo.externalContentPolicyType !== Ci.nsIContentPolicy.TYPE_DOCUMENT) return;
      const url = ch.URI.spec;
      if (!RE.test(url)) return;
      ch.redirectTo(Services.io.newURI(url.replace(RE, "$1/messages/")));
    },
  }, "http-on-modify-request");
})();

// Ctrl+Alt+S: open the current app.slack.com/client/<team>/<chan>[/thread/<chan>-<ts>]
// tab in the desktop app. Launched through GIO directly so it never depends on
// Firefox's per-site "allow slack://" prompt state.
UC_API.Hotkeys.define({
  id: "slackOpenInApp",
  modifiers: "ctrl alt",
  key: "S",
  command: (win) => {
    const m = win.gBrowser.currentURI.spec.match(
      /^https:\/\/app\.slack\.com\/client\/(T\w+)\/([CDG]\w+)(?:\/thread\/\w+-(\d+\.\d+))?/,
    );
    if (!m) return;
    let uri = `slack://channel?team=${m[1]}&id=${m[2]}`;
    if (m[3]) uri += `&message=${m[3]}`;
    Cc["@mozilla.org/gio-service;1"]
      .getService(Ci.nsIGIOService)
      .getAppForURIScheme("slack")
      ?.launchWithURI(Services.io.newURI(uri), null);
  },
}).autoAttach();
