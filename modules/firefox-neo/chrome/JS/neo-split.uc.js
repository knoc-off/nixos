// Selecting a Sidebery group that has exactly two child tabs shows both side
// by side; selecting any other tab (a child included) ends the view, so the
// child is full width again.
//
// This reuses the layout of Firefox's native split view (the CSS classes on
// the tab panels) but not the split itself: a native split is a persistent
// pairing that shows whenever either tab is selected, which is the opposite of
// "full width when I pick the tab". The group tab stays the selected tab, so
// the URL bar and back/forward still belong to the group page.

(function () {
  if (!window.gBrowser || gBrowser.__neoSplit) return;
  gBrowser.__neoSplit = true;

  // Sidebery writes {id, parentId, ...} per tab via sessions.setTabValue. It
  // saves with a delay, so a tab moved into a group a moment ago can be missed.
  const KEY = "extension:{3c078156-979c-498b-8990-85f7987dd929}:data";
  const data = (tab) => {
    try {
      return JSON.parse(SessionStore.getCustomTabValue(tab, KEY));
    } catch (e) {
      return null; // no Sidebery data on this tab
    }
  };
  const panel = (tab) => document.getElementById(tab.linkedPanel);

  let shown = null; // { group, kids } while the view is up

  const hide = () => {
    if (!shown) return;
    const { group, kids } = shown;
    shown = null;
    for (const tab of kids) {
      panel(tab)?.classList.remove("split-view-panel", "split-view-panel-active");
      panel(tab)?.removeAttribute("column");
      if (!tab.linkedBrowser) continue; // tab closed
      gBrowser._printPreviewBrowsers.delete(tab.linkedBrowser);
      if (!tab.selected) tab.linkedBrowser.docShellIsActive = false;
    }
    gBrowser.tabpanels.removeAttribute("splitview");
    panel(group)?.style.removeProperty("visibility");
  };

  const children = (group) => {
    if (!/\/sidebery\/group\.html/.test(group.linkedBrowser.currentURI.spec)) return [];
    const id = data(group)?.id;
    return id == null ? [] : gBrowser.tabs.filter((t) => !t.pinned && data(t)?.parentId === id);
  };

  // A group we just built ourselves: its children are known before Sidebery
  // has saved them. Used for the first selection only.
  let built = null; // { group, kids }

  const show = (group) => {
    const kids = built?.group === group ? built.kids : children(group);
    built = null;
    if (kids.length !== 2) return;
    kids.forEach((tab, i) => {
      gBrowser.insertBrowser(tab); // an unloaded tab has no panel in the DOM yet
      // Firefox's tab switcher puts every unselected tab to sleep and drops its
      // rendering. This is its own exemption list (print preview uses it too).
      gBrowser.activateBrowserForPrintPreview(tab.linkedBrowser);
      // An unloaded tab only loads when selected; a reload makes session
      // restore load it in place.
      if (tab.hasAttribute("pending")) tab.linkedBrowser.reload();
      panel(tab).classList.add("split-view-panel", "split-view-panel-active");
      panel(tab).setAttribute("column", i);
    });
    gBrowser.tabpanels.setAttribute("splitview", "");
    panel(group).style.visibility = "hidden"; // else the group page shows through the gap
    shown = { group, kids };
  };

  gBrowser.tabContainer.addEventListener("TabSelect", () => {
    hide();
    show(gBrowser.selectedTab);
  });
  gBrowser.tabContainer.addEventListener("TabClose", (e) => {
    if (shown && (e.target === shown.group || shown.kids.includes(e.target))) hide();
  });
  // "Open Link in Split View" natively pairs the two tabs in a split Sidebery
  // cannot show. Instead build a Sidebery group in the background (group page
  // tab, link as its child, current tab moved in) and only then switch to it.
  //
  // Done as a capturing listener on this window's menu rather than by patching
  // nsContextMenu.prototype: that class is shared by every window, so a patch
  // per window stacks wrappers and keeps closed windows alive. Firefox handles
  // the command in a bubbling listener on the same element, so stopping
  // propagation here replaces it; returning early leaves the native split.
  document.getElementById("contentAreaContextMenu").addEventListener("command", (e) => {
    if (e.target.id !== "context-openlinkinsplitview") return;
    const menu = gContextMenu;
    // Looked up per click: this script can run before the extension has started.
    const sidebery = WebExtensionPolicy.getByID("{3c078156-979c-498b-8990-85f7987dd929}");
    const current = gBrowser.getTabForBrowser(menu.browser);
    if (!sidebery || !current || current.pinned) return;
    e.stopPropagation();

    const group = gBrowser.addTab(sidebery.getURL("sidebery/group.html") + "#" + encodeURIComponent(current.label), {
      triggeringPrincipal: sidebery.extension.principal,
    });
    let link = null;
    openLinkIn(menu.linkURL, "tab", {
      ...menu._openLinkInParameters({
        userContextId: current.userContextId,
        ...menu._getGlobalHistoryOptions(),
      }),
      openerBrowser: group.linkedBrowser, // Sidebery nests a new tab under its opener
      inBackground: true,
      resolveOnNewTabCreated: (browser) => (link = gBrowser.getTabForBrowser(browser)),
    });

    // Sidebery only nests a moved tab once it knows the group and its child
    // (~250ms); moved earlier, the current tab stays outside the group.
    const started = Date.now();
    const timer = setInterval(() => {
      if (!group.isConnected || !link?.isConnected) return clearInterval(timer);
      const known = data(group) && data(link)?.parentId === data(group).id;
      if (!known && Date.now() - started < 3000) return;
      clearInterval(timer);
      if (!known) return void (gBrowser.selectedTab = link); // Sidebery never caught up: plain new tab
      gBrowser.moveTabBefore(current, link);
      built = { group, kids: [current, link] };
      gBrowser.selectedTab = group;
    }, 25);
  }, true);

  // Exposed so the view can be driven and checked from outside (browser-exec).
  gBrowser.__neoSplit = { show, hide, get shown() { return shown; } };
})();
