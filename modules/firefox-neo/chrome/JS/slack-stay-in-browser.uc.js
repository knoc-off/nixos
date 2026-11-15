// ==UserScript==
// @name           slack-stay-in-browser
// @description    Keep Slack message links in the browser instead of the desktop app.
// @onlyonce
// ==/UserScript==

// Loading https://<ws>.slack.com/archives/... makes Slack push the channel to
// the logged-in desktop app (server-side -- nothing local to block; the
// slack:// iframe on that page is already dead via
// network.protocol-handler.external.slack=false). The same path under
// /messages/ opens only the web client, so rewrite before the request leaves.
// Top-level documents only, so the web client's own fetches are untouched.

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
