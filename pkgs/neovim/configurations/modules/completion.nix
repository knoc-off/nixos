# Completion via blink.cmp + LuaSnip
# Enter to accept, Tab/S-Tab for snippet placeholder jumping
# Sources: LSP, snippets (LuaSnip + friendly-snippets), buffer, path
{ lib, ... }: {
  # LuaSnip snippet engine
  plugins.luasnip = {
    enable = true;
    settings = {
      keep_roots = true;
      link_roots = true;
      link_children = true;
      update_events = "TextChanged,TextChangedI";
      region_check_events = "CursorMoved";
      delete_check_events = "TextChanged";
    };
  };

  # Community snippet collection -- nixvim auto-wires this into LuaSnip via fromVscode
  plugins.friendly-snippets.enable = true;

  plugins.blink-cmp = {
    enable = true;
    setupLspCapabilities = true;

    settings = {
      keymap = {
        preset = "enter";
        "<Tab>" = [
          "snippet_forward"
          "select_next"
          "fallback"
        ];
        "<S-Tab>" = [
          "snippet_backward"
          "select_prev"
          "fallback"
        ];
        "<C-j>" = [
          "select_next"
          "fallback"
        ];
        "<C-k>" = [
          "select_prev"
          "fallback"
        ];
      };

      completion = {
        # Nothing selected by default: <CR> stays a real Enter (the "enter"
        # preset binds <CR> = { accept, fallback }, and accept only fires when an
        # item is actually selected). Select explicitly with <Tab>/arrows first.
        list.selection = {
          preselect = false;
          auto_insert = false;
        };

        accept.auto_brackets.enabled = true;

        menu = {
          border = "rounded";
          scrollbar = true;
          draw = {
            treesitter = [ "lsp" ];
            columns = lib.nixvim.mkRaw ''
              { { "kind_icon" }, { "label", "label_description", gap = 1 }, { "source_name" } }
            '';
          };
        };

        documentation = {
          auto_show = true;
          auto_show_delay_ms = 200;
          window.border = "rounded";
        };

        ghost_text.enabled = true;
      };

      signature.enabled = true;

      snippets.preset = "luasnip";

      sources = {
        default = lib.nixvim.mkRaw ''
          function()
            local ok, in_comment = pcall(function()
              local cursor = vim.api.nvim_win_get_cursor(0)
              local row = cursor[1] - 1
              local col = math.max(0, cursor[2] - 1)
              for _, cap in ipairs(vim.treesitter.get_captures_at_pos(0, row, col)) do
                if cap.capture == "comment" then return true end
              end
              return false
            end)
            if ok and in_comment then
              return { "buffer", "path" }
            end
            return { "lsp", "snippets", "buffer", "path" }
          end
        '';
        # friendly-snippets registers global.json for both "markdown" (and
        # plaintext/tex/html) and "all", so LuaSnip holds two copies of each
        # and blink lists both there. Keep the first.
        providers.snippets.transform_items = lib.nixvim.mkRaw ''
          function(_, items)
            local seen = {}
            return vim.tbl_filter(function(item)
              local key = item.label .. "\0" .. (item.insertText or "")
              if seen[key] then return false end
              seen[key] = true
              return true
            end, items)
          end
        '';
      };

      cmdline = {
        enabled = true;
        sources = [
          "cmdline"
          "buffer"
        ];
        # Stock cmdline preset: <Tab> reveals+inserts then cycles (menu stays
        # open), <S-Tab> cycles back, arrows / <C-n>/<C-p> navigate, <C-y> accept,
        # <C-e> cancel (arrows: see below). <CR> is "accept" (not accept_and_enter): if an item is
        # selected it just fills the command line without running it, so a typo
        # or an auto-picked match never gets executed by accident -- press <CR>
        # again to actually run it. With nothing selected, <CR> falls back to a
        # normal Enter and runs the typed command immediately.
        keymap = {
          preset = "cmdline";
          "<CR>" = [
            "accept"
            "fallback"
          ];
          # The preset selects with <Left>/<Right>; keep those for moving the
          # cursor and select with <Up>/<Down>, which recall history when the
          # menu is closed.
          "<Left>" = false;
          "<Right>" = false;
          "<Up>" = [
            "select_prev"
            "fallback"
          ];
          "<Down>" = [
            "select_next"
            "fallback"
          ];
        };
        completion = {
          menu.auto_show = true;
          # Nothing pre-highlighted: selecting is explicit (<Tab>/arrows), so a
          # single <CR> never fills+runs something you didn't choose.
          list.selection = {
            preselect = false;
            auto_insert = false;
          };
        };
      };

      appearance = {
        nerd_font_variant = "mono";
      };

      # The Rust matcher in blink.cmp 1.10.2 (frizbee 0.9.0) panics on some
      # inputs with "could not find max score in score matrix final row" and
      # smears the message over the screen: saghen/blink.cmp#2499.
      # TODO: back to "prefer_rust" once blink.cmp ships 96e4d7b (frizbee 0.13).
      fuzzy.implementation = "lua";
    };
  };
}
