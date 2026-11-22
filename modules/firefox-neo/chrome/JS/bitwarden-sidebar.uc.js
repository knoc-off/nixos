// The toolbar's sidebar button opens and closes the native sidebar panel: the
// last one opened in this window, Bitwarden to start with. Its keyboard
// shortcut goes through the same function.
//
// Natively the button only expands the launcher strip, which
// sidebery-collapse.css hides, so it did nothing visible. Firefox's own
// "button toggles the panel" mode is sidebar.visibility=hide-launcher, but
// SidebarManager resets that value whenever vertical tabs are on.
//
// See bitwarden-popouts.sys.mjs for what sends Bitwarden's pop-outs there.

(function () {
  if (!window.toolbar.visible) return; // pop-ups have no sidebar button
  // An extension's sidebar id is "_<uuid-without-braces>_-sidebar-action".
  const BITWARDEN = "_446900e4-71c2-419f-a6a7-df9c091e268b_-sidebar-action";
  SidebarController.handleToolbarButtonClick = () =>
    SidebarController.toggle(SidebarController.lastOpenedId || BITWARDEN);
})();
