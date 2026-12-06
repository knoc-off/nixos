# rhizome nixvim module
#
# Trilium notes as Neovim buffers. The plugin talks to a `rhizome lsp` process
# over stdio, so the only real configuration is how to reach the server and
# where to get a token.
{
  lib,
  config,
  pkgs,
  ...
}:
let
  inherit (lib)
    types
    mkEnableOption
    mkOption
    mkIf
    ;

  cfg = config.plugins.rhizome;

  # Default keymaps: option name -> default key, what it runs, and what it is
  # for. An action ending in a space leaves the command line open for an
  # argument.
  keymapSpecs = {
    pick = {
      key = "<leader>nn";
      action = "<cmd>Rhizome<cr>";
      desc = "pick a note";
    };
    search = {
      key = "<leader>ns";
      action = ":Rhizome search ";
      desc = "search notes";
    };
    browse = {
      key = "<leader>nb";
      action = "<cmd>Rhizome browse<cr>";
      desc = "browse the tree";
    };
    today = {
      key = "<leader>nt";
      action = "<cmd>Rhizome today<cr>";
      desc = "today's note";
    };
    inbox = {
      key = "<leader>ni";
      action = "<cmd>Rhizome inbox<cr>";
      desc = "today's inbox";
    };
    new = {
      key = "<leader>nN";
      action = ":Rhizome new ";
      desc = "new note in the inbox";
    };
    child = {
      key = "<leader>nc";
      action = ":Rhizome child ";
      desc = "new child of this note";
    };
    metadata = {
      key = "<leader>nm";
      action = "<cmd>Rhizome meta<cr>";
      desc = "note metadata";
    };
    actions = {
      key = "<leader>na";
      action = "<cmd>Rhizome actions<cr>";
      desc = "all actions";
    };
  };
in
{
  options.plugins.rhizome = {
    enable = mkEnableOption "rhizome - Trilium notes in Neovim";

    package = mkOption {
      type = types.package;
      default = pkgs.rhizome;
      defaultText = lib.literalExpression "pkgs.rhizome";
      description = ''
        The rhizome package. Its `passthru.plugin` supplies the Lua side with
        the engine's store path already baked in, so the binary never has to be
        on $PATH.
      '';
    };

    url = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "https://trilium.example.com";
      description = ''
        Base URL of the Trilium server. Read from `urlEnv` when null.
      '';
    };

    urlEnv = mkOption {
      type = types.str;
      default = "RHIZOME_URL";
      description = "Environment variable holding the server URL, used when `url` is null.";
    };

    tokenEnv = mkOption {
      type = types.str;
      default = "RHIZOME_TOKEN";
      example = "TRILIUM_TOKEN";
      description = ''
        Environment variable holding the ETAPI token.

        This is the seam that keeps the editor configuration independent of any
        particular secret manager: whatever populates the environment (sops,
        direnv, a password manager) is none of nixvim's business. The variable
        must be visible to the process running Neovim, not merely to an
        interactive shell.
      '';
    };

    tokenCommand = mkOption {
      type = types.nullOr (types.listOf types.str);
      default = null;
      example = [
        "pass"
        "trilium/etapi"
      ];
      description = ''
        Command printing an ETAPI token on stdout, for when the token is not in
        the environment. Takes precedence over `tokenEnv`.
      '';
    };

    linkTitles = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Render `[[noteId|Title]]` links as just their live title, by concealing
        the link syntax around it.

        `conceallevel` is window-global: there is no way to conceal the link
        scaffolding without also concealing every other markdown construct in
        the note (`**bold**`, `[text](url)`, code fences).

        Needs conceal-aware `'wrap'` (neovim/neovim#42370, 0.13). On older
        builds concealed cells still take layout columns, so with `softWrap` a
        line of links wraps earlier than its visible text needs.
      '';
    };

    softWrap = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Soft-wrap note buffers for prose editing: `wrap`/`linebreak` so long
        paragraphs wrap at word boundaries, `breakindent` (+ a Markdown-aware
        `formatlistpat`) so wrapped list continuations align under the marker,
        and the conform.nvim `disable_autoformat` buffer flag so a project-wide
        markdown formatter/linter leaves the note alone -- every newline in a
        rhizome buffer round-trips to a `<br>`, so a reflow would rewrite the
        note's HTML. The bundled `languages` module's `format_on_save` and
        nvim-lint hooks honour that flag.
      '';
    };

    browseOut = mkOption {
      type = types.ints.unsigned;
      default = 0;
      description = ''
        How many levels out from the current note `:Rhizome browse` opens:
        0 inside it (its children), 1 among its siblings, 2 among its
        parent's siblings, ... `:Rhizome browse <n>` overrides it once.
      '';
    };

    # One option per entry of `keymapSpecs`, e.g. `keymaps.browse`.
    keymaps = {
      enable = mkEnableOption "default rhizome keymaps" // {
        default = true;
      };
    }
    // lib.mapAttrs (
      _: spec:
      mkOption {
        type = types.nullOr types.str;
        default = spec.key;
        description = "Key for: ${spec.desc}. Null to skip.";
      }
    ) keymapSpecs;
  };

  config = mkIf cfg.enable {
    extraPlugins = [ cfg.package.passthru.plugin ];

    # `rhizome` in $PATH is not needed by the plugin, but having the CLI
    # available makes `rhizome roundtrip` and friends usable from :terminal.
    extraPackages = [ cfg.package ];

    extraConfigLua =
      let
        luaString = s: ''"${lib.escape [ "\"" "\\" ] s}"'';
        tokenCommandLua =
          if cfg.tokenCommand == null then
            "nil"
          else
            "{ ${lib.concatMapStringsSep ", " luaString cfg.tokenCommand} }";
      in
      ''
        require("rhizome").setup({
          url = ${if cfg.url == null then "nil" else luaString cfg.url},
          url_env = ${luaString cfg.urlEnv},
          token_env = ${luaString cfg.tokenEnv},
          token_cmd = ${tokenCommandLua},
          soft_wrap = ${lib.boolToString cfg.softWrap},
          link_titles = ${lib.boolToString cfg.linkTitles},
          browse_out = ${toString cfg.browseOut},
        })
      '';

    # What typing a link needs from blink.cmp, when that is the completion
    # plugin. The hooks are no-ops outside a note; see `typing_link`,
    # `blink_blocked_trigger_characters` and `blink_sort` in the plugin for
    # the why.
    plugins.blink-cmp.settings = mkIf config.plugins.blink-cmp.enable {
      # Notes in the order the server ranked them, which knows a note the
      # query names from one filed under it; blink's own sorts follow.
      fuzzy.sorts = [
        (lib.nixvim.mkRaw "function(a, b) return require('rhizome').blink_sort(a, b) end")
        "score"
        "sort_text"
      ];
      # Keep the menu open across a space inside `[[`, so `[[john doe` and
      # `[[3 days from now` complete as one query.
      completion.trigger.show_on_blocked_trigger_characters = lib.nixvim.mkRaw "function() return require('rhizome').blink_blocked_trigger_characters() end";
      # Only notes while a link is being typed: the other sources match just
      # the last word and outrank the note the whole query names.
      sources.providers =
        lib.genAttrs
          [
            "snippets"
            "buffer"
            "path"
          ]
          (_: {
            enabled = lib.nixvim.mkRaw "function() return not require('rhizome').typing_link() end";
          });
    };

    keymaps = lib.optionals cfg.keymaps.enable (
      lib.concatLists (
        lib.mapAttrsToList (
          name: spec:
          lib.optional (cfg.keymaps.${name} != null) {
            mode = "n";
            key = cfg.keymaps.${name};
            inherit (spec) action;
            options.desc = "Trilium: ${spec.desc}";
          }
        ) keymapSpecs
      )
    );
  };
}
