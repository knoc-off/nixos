# Declarative per-window key remapping for kanata + Hyprland.
#
# When caps (rmet via kanata) is held, keys can be remapped via capsbinds.
# Keys can also be unconditionally remapped per-window via binds.
# Unlisted keys pass through as Super_R+key (triggering Hyprland WM binds).
#
# "base" is the wildcard fallback for windows not matching any other class.
#
# Layers match windows by class, optionally narrowed by title:
#   classes  = ["firefox" "chromium-browser"];
#   titles   = [" — calendar%.google%.com$"];  # Lua patterns (string.find);
#                                               # match any one. Title rules
#                                               # win over class-only rules and
#                                               # re-evaluate on title change.
#
# capsbinds: keys remapped when caps is held
#   Bulk shorthand:  ctrl = ["a" "b" "c"];   alt = ["1" "2" "3"];   (also shift, super)
#   Per-key actions:  keys = { a = "ctrl"; b = { mod = "shift"; key = "z"; }; };
#
#   Per-key action values (string = modifier shorthand):
#     "ctrl" / "shift" / "alt" / "super" -> modifier + same key
#     { mod = "ctrl"; }               -> modifier + same key  (explicit)
#     { key = "z"; }                  -> bare key, no modifier
#     { mod = "shift"; key = "z"; }   -> modifier + different key
#     { cmd = "some-command"; }       -> run a command
#     { raw = "(tap-hold 200 ...)"; } -> raw kanata action (escape hatch)
#
# capsSuper (default true): caps holds Super while pressed. Set false for
# windows whose app reacts to a bare Super tap (e.g. a Windows VM opening
# Start): caps then only activates the layer, capsbinds emit plain chords,
# and unlisted keys pass through bare. List keys as "super" to keep a few
# Hyprland binds reachable via a quick Super+key chord.
#
# binds: keys remapped unconditionally (no caps required)
#   Simple values (string = target key):
#     tab = "down";                         -> remap tab to down
#     esc = "nop";                          -> disable esc (kanata's nop)
#   Action attrsets:
#     f1 = { key = "f2"; };                -> explicit remap
#     f3 = { mod = "ctrl"; key = "t"; };   -> emit ctrl+t when f3 pressed
#     f5 = { cmd = "notify-send hi"; };    -> run a command
#     f6 = { raw = "(tap-hold ...)"; };    -> raw kanata (escape hatch)
#   Forks (conditional on held modifiers):
#     tab = { default = "down"; shift = "up"; };
#     tab = { default = { mod = "ctrl"; key = "t"; }; shift = { raw = "..."; }; };
#
#   Fork fields: default, shift, ctrl, alt, ctrl_shift, alt_ctrl,
#                alt_shift, alt_ctrl_shift
#   Fork values accept the same action types as simple binds.
#   Priority: shift > ctrl > alt (unspecified compounds inherit from
#   the highest-priority matching single modifier).
#
# Example:
#   result = mkKeyLayers {
#     base = {
#       capsbinds = {
#         ctrl = ["a" "b" "c"];
#         keys = {
#           h = { key = "left"; };
#           F5 = { cmd = "notify-send hello"; };
#         };
#       };
#     };
#     browser = {
#       classes = ["firefox" "chromium-browser"];
#       capsbinds = {
#         ctrl = ["a" "c" "f" "t" "v" "w"];
#       };
#       binds = {
#         tab = { default = "down"; shift = "up"; };
#       };
#     };
#     terminal = {
#       classes = ["com.mitchellh.ghostty" "foot"];
#       capsbinds = {
#         alt = ["e"];
#         keys = { h = { key = "left"; }; };
#       };
#     };
#   };
#
#   result.windowRules    -- list of { class; title?; layer; } window match rules,
#                            consumed by modules/keylayers to generate Lua
#   result.kanataConfig   -- function: extraAliases string -> kanata config string
{ lib }:
let
  # Modifier configuration
  modPrefix = {
    ctrl = "C";
    shift = "S";
    alt = "A";
    super = "M";
  };
  modNames = builtins.attrNames modPrefix;

  # Actual key name for each modifier, used when a chord must be split into
  # component keys (e.g. inside `unmod`, which rejects output-chord syntax).
  modKey = {
    ctrl = "lctl";
    shift = "lsft";
    alt = "lalt";
    super = "lmet";
  };

  # Fork configuration
  # Check order determines priority: shift > ctrl > alt
  modCheckOrder = [
    "shift"
    "ctrl"
    "alt"
  ];
  modForkKeys = {
    shift = "(lsft rsft)";
    ctrl = "(lctl rctl)";
    alt = "(lalt ralt)";
  };
  forkFields = [
    "default"
    "shift"
    "ctrl"
    "alt"
    "alt_ctrl"
    "alt_shift"
    "ctrl_shift"
    "alt_ctrl_shift"
  ];

  # Detection
  # An attrset is a fork if it has fork fields and NO simple action fields.
  isFork =
    value:
    builtins.isAttrs value
    && !(value ? raw)
    && !(value ? cmd)
    && !(value ? key)
    && !(value ? mod)
    && builtins.any (field: value ? ${field}) forkFields;

  # Shared key expression compilation
  # Core compilation used by both capsbinds and binds.
  compileKeyExpr =
    keyName: action:
    if action ? raw then
      action.raw
    else if action ? cmd then
      "(cmd ${action.cmd})"
    else
      let
        targetKey = action.key or keyName;
      in
      if action ? mod then "${modPrefix.${action.mod}}-${targetKey}" else targetKey;

  # Caps: wraps non-raw/cmd expressions with (unmod (rmet) ...) because
  # caps/rmet is physically held during these actions and must be suppressed
  # for the output, then re-engaged.
  #
  # We use `unmod` rather than the older `(multi (release-key rmet) ...)`:
  # release-key emits a one-shot release *edge* that is decoupled from the
  # action's lifecycle. If a layer switch (e.g. the generated Lua sending one
  # over TCP)
  # swaps out the `layer-while-held` parent that is holding rmet while this
  # edge is mid-flight, the release can be lost and rmet strands as a
  # logically-held Super on the virtual device -- a dead keyboard with a
  # "stuck" modifier. `unmod` deactivates rmet for the duration of the output
  # and re-engages it on release as a matched pair, so it cannot strand.
  #
  # `unmod` rejects output-chord syntax (e.g. `C-a`); it only accepts bare key
  # names. So when the action carries a modifier we emit the component keys
  # (`lctl a`) rather than the chord (`C-a`).
  #
  # Layers with `capsSuper = false` never hold rmet, so there is nothing to
  # suppress: the action compiles to a plain chord.
  compileCapsAction =
    capsSuper: keyName: action:
    if action ? raw || action ? cmd || !capsSuper then
      compileKeyExpr keyName action
    else
      let
        targetKey = action.key or keyName;
        keys = if action ? mod then "${modKey.${action.mod}} ${targetKey}" else targetKey;
      in
      "(unmod (rmet) ${keys})";

  # Normalization
  # In capsbinds, string shorthand = modifier name: "ctrl" -> { mod = "ctrl"; }
  normalizeCapsAction =
    keyName: action: if builtins.isString action then { mod = action; } else action;

  # In binds, string shorthand = target key name: "down" -> { key = "down"; }
  normalizeBindAction =
    keyName: action: if builtins.isString action then { key = action; } else action;

  # Fork compilation
  # Canonical name for a set of held modifiers (sorted alphabetically).
  modComboName =
    mods:
    if mods == [ ] then "default" else lib.concatStringsSep "_" (builtins.sort (a: b: a < b) mods);

  # Build a kanata fork expression from a fork definition.
  # Generates a nested fork tree checking shift, then ctrl, then alt.
  # Unspecified compounds fall back to the highest-priority matching
  # single modifier (priority: shift > ctrl > alt), then to default,
  # then to passthrough (the base key).
  compileFork =
    keyName: forkDef:
    let
      # Resolve the action for a specific set of held modifiers.
      # Falls back by removing the lowest-priority held modifier until a match.
      resolveAction =
        heldMods:
        let
          tryMatch =
            mods:
            let
              name = modComboName mods;
            in
            if forkDef ? ${name} then
              forkDef.${name}
            else
              let
                reversed = lib.reverseList modCheckOrder;
                lowest = lib.findFirst (m: builtins.elem m mods) null reversed;
              in
              if lowest == null then null else tryMatch (builtins.filter (m: m != lowest) mods);
          actionValue = tryMatch heldMods;
        in
        if actionValue == null then
          keyName
        else
          compileKeyExpr keyName (normalizeBindAction keyName actionValue);

      # Recursively build the fork tree.
      # At each level, check one modifier. If both branches produce
      # the same output, the fork is optimized away.
      buildTree =
        heldMods: remainingMods:
        if remainingMods == [ ] then
          resolveAction heldMods
        else
          let
            mod = builtins.head remainingMods;
            rest = builtins.tail remainingMods;
            withoutMod = buildTree heldMods rest;
            withMod = buildTree (heldMods ++ [ mod ]) rest;
          in
          if withoutMod == withMod then
            withoutMod
          else
            "(fork ${withoutMod} ${withMod} ${modForkKeys.${mod}})";
    in
    buildTree [ ] modCheckOrder;

  # Bind compilation (dispatches to simple or fork)
  compileBind =
    keyName: value:
    if isFork value then
      compileFork keyName value
    else
      compileKeyExpr keyName (normalizeBindAction keyName value);

  # Capsbinds normalization
  # Expands bulk modifier lists + per-key overrides into { key = action; }
  normalizeCapsBinds =
    capsbinds:
    let
      bulkEntries = lib.foldl' (
        acc: mod:
        if capsbinds ? ${mod} then
          acc
          // lib.genAttrs capsbinds.${mod} (_: {
            inherit mod;
          })
        else
          acc
      ) { } modNames;

      keyEntries = lib.mapAttrs normalizeCapsAction (capsbinds.keys or { });
    in
    # keys takes priority over bulk
    bulkEntries // keyEntries;

  # Shared building blocks reused across user/app layers. Exported as
  # `presets` so app modules can compose layers without copy-pasting.
  presets = {
    # caps-held navigation: hjkl arrows + d/u accelerated mouse wheel.
    #
    # `unmod` only outputs bare key names, so the mouse-wheel actions can't be
    # wrapped in it directly. Instead we pair `(unmod (rmet) nop0)` -- which
    # releases rmet for the duration and re-presses it on release as a matched
    # pair (no stranding, unlike bare `release-key`) -- with the wheel action
    # inside a single `multi`, so the wheel scrolls while Super is suppressed.
    navKeys = {
      h = {
        key = "left";
      };
      j = {
        key = "down";
      };
      k = {
        key = "up";
      };
      l = {
        key = "right";
      };
      d = {
        raw = "(multi (unmod (rmet) nop0) (mwheel-accel-down 50 150 1.05 0.80))";
      };
      u = {
        raw = "(multi (unmod (rmet) nop0) (mwheel-accel-up 50 150 1.05 0.80))";
      };
    };

    # Standard ctrl-shortcut letters for the base (fallback) layer.
    baseCtrlKeys = [
      "a"
      "b"
      "c"
      "f"
      "i"
      "n"
      "o"
      "p"
      "q"
      "r"
      "s"
      "t"
      "v"
      "w"
      "x"
      "y"
      "z"
    ];

    # App layers also forward ctrl+enter and ctrl+tab.
    appCtrlKeys = [
      "enter"
      "tab"
      "a"
      "b"
      "c"
      "f"
      "i"
      "n"
      "o"
      "p"
      "q"
      "r"
      "s"
      "t"
      "v"
      "w"
      "x"
      "y"
      "z"
    ];

    # caps+g tap-dance: single -> C-end, double -> C-home (doc top/bottom).
    docNavG = {
      raw = "(tap-dance 200 ((unmod (rmet) lctl end) (unmod (rmet) lctl home)))";
    };
  };

  mkKeyLayers =
    layers:
    let
      layerNames = builtins.attrNames layers;

      # Normalize capsbinds for all layers
      normalizedCaps = lib.mapAttrs (_: layer: normalizeCapsBinds (layer.capsbinds or { })) layers;
      capsSuperOf = n: layers.${n}.capsSuper or true;

      # Caps alias generation
      allCapsAliases =
        let
          pairs = lib.concatLists (
            lib.mapAttrsToList (
              n: keyMap:
              lib.mapAttrsToList (keyName: action: {
                inherit keyName action;
                compiled = compileCapsAction (capsSuperOf n) keyName action;
              }) keyMap
            ) normalizedCaps
          );
        in
        lib.foldl' (
          acc: pair:
          let
            name = "caps-${pair.keyName}-${builtins.hashString "md5" pair.compiled}";
          in
          if acc ? ${name} then acc else acc // { ${name} = pair; }
        ) { } pairs;

      getCapsAliasName =
        capsSuper: keyName: action:
        let
          compiled = compileCapsAction capsSuper keyName action;
        in
        "caps-${keyName}-${builtins.hashString "md5" compiled}";

      capsAliasLines = lib.mapAttrsToList (name: pair: "${name} ${pair.compiled}") allCapsAliases;

      # Bind alias generation
      allBindAliases =
        let
          pairs = lib.concatLists (
            lib.mapAttrsToList (
              _: layer:
              lib.mapAttrsToList (keyName: value: {
                inherit keyName value;
                compiled = compileBind keyName value;
              }) (layer.binds or { })
            ) layers
          );
        in
        lib.foldl' (
          acc: pair:
          let
            name = "remap-${pair.keyName}-${builtins.hashString "md5" pair.compiled}";
          in
          if acc ? ${name} then acc else acc // { ${name} = pair; }
        ) { } pairs;

      getBindAliasName =
        keyName: value:
        let
          compiled = compileBind keyName value;
        in
        "remap-${keyName}-${builtins.hashString "md5" compiled}";

      bindAliasLines = lib.mapAttrsToList (name: pair: "${name} ${pair.compiled}") allBindAliases;

      # Combined alias lines
      allAliasLines = capsAliasLines ++ bindAliasLines;

      # Layermap generation
      mkCapsLayermap =
        n:
        lib.concatStringsSep "  " (
          lib.mapAttrsToList (
            keyName: action: "${keyName} @${getCapsAliasName (capsSuperOf n) keyName action}"
          ) normalizedCaps.${n}
        );

      mkBindEntries =
        layer:
        lib.concatStringsSep "\n      " (
          lib.mapAttrsToList (keyName: value: "${keyName} @${getBindAliasName keyName value}") (
            layer.binds or { }
          )
        );
    in
    {
      # Flat class -> layer match list for non-"base" layers, deduped
      # per-class (multiple app modules can independently declare the same
      # class, e.g. firefox and zen-browser both claiming "firefox").
      # Layers with `titles` emit one rule per class x title, ordered before
      # every class-only rule so a site layer beats its browser's layer.
      windowRules =
        let
          nonBase = lib.filterAttrs (n: _: n != "base") layers;
          rulesFor =
            name: layer:
            let
              classes = lib.unique (layer.classes or [ ]);
              titles = lib.unique (layer.titles or [ ]);
            in
            if titles == [ ] then
              map (class: {
                inherit class;
                layer = name;
              }) classes
            else
              lib.concatMap (
                class:
                map (title: {
                  inherit class title;
                  layer = name;
                }) titles
              ) classes;
          all = lib.concatLists (lib.mapAttrsToList rulesFor nonBase);
          titled = lib.partition (r: r ? title) all;
        in
        titled.right ++ titled.wrong;

      kanataConfig =
        extraAliases:
        let
          hasBinds = n: (layers.${n}.binds or { }) != { };
          bindEntries = n: mkBindEntries layers.${n};
        in
        ''
          ;; Force-release every modifier. Used both as a manual panic escape
          ;; (see the lctl+lalt+spc chord below) and as an automatic self-heal
          ;; via on-physical-idle. Modifiers can only strand while a key is held,
          ;; so releasing them whenever the keyboard goes physically idle makes any
          ;; stray stuck-modifier state self-clearing without a reboot.
          (defvirtualkeys
            relall (multi
              (release-key lsft) (release-key rsft)
              (release-key lctl) (release-key rctl)
              (release-key lalt) (release-key ralt)
              (release-key lmet) (release-key rmet)))

          (defalias
            ${extraAliases}

            ;; Auto self-heal: once all physical keys are up, release any modifier
            ;; that may have stranded. 200ms after idle so it never fights a real
            ;; chord mid-press.
            heal (on-physical-idle 200 tap-vkey relall)

            ;; Manual panic escape. Hold lctl+lalt+spc to force-release all
            ;; modifiers WITHOUT quitting kanata (unlike the native lctl+spc+esc
            ;; which exits the process). Keys are in defsrc so this works even if
            ;; the active layer's remapping logic has wedged.
            panic (on-press tap-vkey relall)

            ${lib.concatStringsSep "\n      " (
              map (
                n:
                "cap-${n} (multi @heal ${lib.optionalString (capsSuperOf n) "rmet "}@dbl (layer-while-held shortcuts-${n}))"
              ) layerNames
            )}

            ${lib.concatStringsSep "\n      " allAliasLines}
          )

          (defsrc caps lctl lalt spc)
          ${lib.concatStringsSep "\n    " (
            map (
              n:
              "(deflayermap (${n})\n      caps @cap-${n}"
              # `fork` is any-of: a bare (lctl lalt) list would hijack ctrl+space
              # and alt+space. `switch` with `and` is the only all-of form.
              + "\n      spc (switch ((and lctl lalt)) @panic break () spc break)"
              + lib.optionalString (hasBinds n) "\n      ${bindEntries n}"
              + "\n    )"
            ) layerNames
          )}

          ${lib.concatStringsSep "\n    " (
            map (
              n: "(deflayermap (shortcuts-${n})\n      ${mkCapsLayermap n}\n    )"
            ) layerNames
          )}
        '';
    };
in
{
  inherit mkKeyLayers presets;
}
