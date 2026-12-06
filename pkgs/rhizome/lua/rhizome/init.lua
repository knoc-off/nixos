--- rhizome.nvim -- Trilium notes as Neovim buffers.
---
--- The Lua side is deliberately thin. All conversion, verification and splicing
--- happens in the `rhizome` binary, which speaks LSP; this module owns buffers,
--- commands and the picker. Completion, hover, diagnostics and goto-definition
--- are handled by Neovim's built-in LSP client and need no code here.

local M = {}

local dates = require("rhizome.date")

local state = {
  ---@type table<integer, { note_id: string, blob_id: string, read_only: boolean }>
  buffers = {},
  --- Reverse of `buffers`, so a second `M.open` for a note already open
  --- (via a link, the picker, note-graph navigation, ...) reuses that buffer
  --- instead of creating another one. Needed because the buffer's *name*
  --- carries the note's title (see `M.open`) and is not itself a stable key:
  --- it changes on rename, and `vim.fn.bufadd` only matches by exact name.
  ---@type table<string, integer>
  note_bufnr = {},
  opts = {},
  client_id = nil,
  --- Requests in flight. `:w` stays fire-and-forget for responsiveness, but
  --- quitting needs to know when it is safe to let the process exit.
  pending = 0,
}

local defaults = {
  --- Path to the rhizome binary.
  bin = "rhizome",
  --- Trilium server root, e.g. "https://trilium.example.com".
  url = nil,
  --- Environment variable to read the URL from when `url` is unset.
  url_env = "RHIZOME_URL",
  --- ETAPI token. Prefer `token_env` so it never sits in your config.
  token = nil,
  --- Shell command printing the token on stdout.
  token_cmd = nil,
  --- Environment variable holding the token. This is the seam that keeps the
  --- editor config free of any particular secret manager: whatever populates
  --- the environment (sops, direnv, a password manager) is none of its
  --- business.
  token_env = "RHIZOME_TOKEN",
  --- Fold opaque HTML fences on open.
  fold_opaque = true,
  --- Render `[[noteId|Title]]` links with their live title instead of
  --- whatever text is stored in the link (which Trilium itself ignores).
  ---
  --- Showing the title means concealing the link syntax, and `conceallevel`
  --- is window-global, so this also conceals every other markdown construct
  --- in the note. Needs conceal-aware `'wrap'` (neovim/neovim#42370, 0.13):
  --- on older builds concealed cells still take layout columns, so with
  --- `soft_wrap` a line of links wraps earlier than its visible text needs.
  link_titles = true,
  --- Where a note opens when the triggering command carries no explicit
  --- `:split`/`:vsplit`/`:tab` modifier of its own: "current" (switch the
  --- current window's buffer -- the note becomes a listed buffer, so it
  --- shows up as its own entry in bufferline/tabline; this is the default),
  --- "tab" (a real new tabpage), "vsplit", or "split". An explicit modifier
  --- on the command always wins over this. Ignored if the note is already
  --- open in a visible window -- that window is focused instead, rather
  --- than opening a second view of it.
  open_mode = "current",
  --- Soft-wrap notes for prose editing: turn on `wrap`/`linebreak` so long
  --- paragraphs wrap at word boundaries instead of scrolling off-screen,
  --- `breakindent` so a wrapped line keeps its block's indent, and a
  --- Markdown-aware `formatlistpat` so wrapped list continuations align under
  --- the marker rather than the bullet. Also sets `disable_autoformat` on the
  --- buffer so a project-wide `markdown` formatter/linter (prettierd,
  --- markdownlint) does not reflow a note whose whitespace is load-bearing --
  --- every newline in a rhizome buffer round-trips to a `<br>`, so a reflow
  --- would rewrite the note's HTML. Window-local, applied the same way as
  --- `fold_opaque`/`link_titles`.
  soft_wrap = true,
  --- How many levels out from the current note `:Rhizome browse` opens:
  --- 0 inside it (its children), 1 among its siblings, 2 among its
  --- parent's siblings, ... `:Rhizome browse <n>` overrides it once.
  browse_out = 0,
}

local function notify(message, level)
  vim.notify("rhizome: " .. message, level or vim.log.levels.INFO)
end

function M.resolve_token()
  if state.opts.token then
    return state.opts.token
  end
  if state.opts.token_cmd then
    local out = vim.fn.system(state.opts.token_cmd)
    if vim.v.shell_error ~= 0 then
      error("token_cmd failed: " .. out)
    end
    return vim.trim(out)
  end
  local value = vim.env[state.opts.token_env or defaults.token_env]
  -- An unset variable and one set to "" are the same mistake from here.
  if value == nil or value == "" then
    return nil
  end
  return vim.trim(value)
end

function M.resolve_url()
  return state.opts.url or vim.env[state.opts.url_env or defaults.url_env]
end

function M.resolve_bin()
  return state.opts.bin or defaults.bin
end

--- Which variables the health check should tell you to set.
function M.token_env()
  return state.opts.token_env or defaults.token_env
end

function M.url_env()
  return state.opts.url_env or defaults.url_env
end

--- Neovim renamed the client request method; support both call styles.
local function request(client, method, params, handler, bufnr)
  state.pending = state.pending + 1
  local function done(...)
    state.pending = math.max(0, state.pending - 1)
    if handler then
      handler(...)
    end
  end
  if vim.fn.has("nvim-0.11") == 1 then
    return client:request(method, params, done, bufnr)
  end
  return client.request(method, params, done, bufnr)
end

--- Like `request`, but blocks until the reply arrives (or `timeout_ms` elapses).
--- Used where async would race something observable: quitting the editor,
--- or a `BufReadCmd` that a preview window is about to render.
local function request_sync(client, method, params, bufnr, timeout_ms)
  local response
  request(client, method, params, function(err, result)
    response = { err = err, result = result }
  end, bufnr)
  local ok = vim.wait(timeout_ms or 10000, function()
    return response ~= nil
  end, 20)
  if not ok then
    return { message = "timed out waiting for rhizome" }, nil
  end
  return response.err, response.result
end

--- `textDocument/definition`-style params for the cursor in the current
--- window, against `uri` rather than the buffer's own -- `uri_from_bufnr`
--- would try to file-path-encode a `trilium-meta://` buffer name, which the
--- server's `canonical_uri` doesn't parse back out. The position itself
--- (UTF-16 columns, not the bytes `nvim_win_get_cursor` deals in) is exactly
--- what `vim.lsp.util.make_position_params` already gets right; the second
--- `pcall` only exists for Neovim versions old enough to reject the explicit
--- `offset_encoding` argument.
local function position_params(uri)
  local ok, params = pcall(vim.lsp.util.make_position_params, 0, "utf-16")
  if not ok then
    params = vim.lsp.util.make_position_params()
  end
  params.textDocument = { uri = uri }
  return params
end

local function client_config()
  local url = M.resolve_url()
  if not url then
    error(("no server url configured (set opts.url or $%s)"):format(
      state.opts.url_env or defaults.url_env
    ))
  end
  local token = M.resolve_token()
  if not token then
    error(("no ETAPI token configured (set opts.token_cmd or $%s)"):format(
      state.opts.token_env or defaults.token_env
    ))
  end
  return {
    name = "rhizome",
    cmd = { state.opts.bin, "lsp" },
    cmd_env = { RHIZOME_URL = url, RHIZOME_TOKEN = token },
    root_dir = vim.uv.cwd(),
    -- Fired once, when the background fetch that `serve` kicks off at
    -- startup lands (or fails). Not fired for `:Rhizome reindex`, which
    -- reports its own result synchronously since it is a deliberate,
    -- already-waited-for action rather than something happening in the
    -- background.
    handlers = {
      ["rhizome/indexStatus"] = function(_, result)
        if result.ok then
          notify(("indexed %d notes"):format(result.count))
        else
          notify("background index refresh failed: " .. tostring(result.error), vim.log.levels.WARN)
        end
      end,
    },
    -- Completing a date (`@today`, `[[3 days from now`) or "+ Create ..."
    -- never creates anything just by being browsed: the item's textEdit only
    -- deletes what was typed, and these handlers (run after that edit lands)
    -- create the note and insert the link. That split exists because both
    -- are writes -- Trilium's calendar endpoint creates a day note as a side
    -- effect of reading it.
    commands = {
      ["rhizome.dateLink"] = function(command, ctx)
        local date = command.arguments and command.arguments[1] and command.arguments[1].date
        if not date then
          return
        end
        M.insert_date_link(date, ctx.bufnr)
      end,
      ["rhizome.createChild"] = function(command, ctx)
        local arg = command.arguments and command.arguments[1]
        if not arg then
          return
        end
        M.create_child_link(arg.title, arg.parentNoteId, ctx.bufnr)
      end,
      ["rhizome.createPlaced"] = function(command, ctx)
        local arg = command.arguments and command.arguments[1]
        if not arg then
          return
        end
        M.create_placed_link(arg.title, arg.noteId, ctx.bufnr)
      end,
      ["rhizome.createFromLink"] = function(command, ctx)
        local arg = command.arguments and command.arguments[1]
        if not arg then
          return
        end
        M.create_from_link(arg.oldNoteId, arg.title, ctx.bufnr)
      end,
      ["rhizome.repointLink"] = function(_, ctx)
        M.repoint_link(ctx.bufnr)
      end,
      ["rhizome.convertToList"] = function(command, ctx)
        local arg = command.arguments and command.arguments[1]
        if not arg then
          return
        end
        M.convert_metadata_to_list(arg.line, arg.name, arg.value, ctx.bufnr)
      end,
      ["rhizome.createFromMetadataValue"] = function(command, ctx)
        local arg = command.arguments and command.arguments[1]
        if not arg then
          return
        end
        M.create_from_metadata_value(arg.value, arg.line, ctx.bufnr)
      end,
      ["rhizome.simplifyLink"] = function(command, ctx)
        local arg = command.arguments and command.arguments[1]
        if not arg then
          return
        end
        M.simplify_link(arg.path, arg.noteId, ctx.bufnr)
      end,
    },
  }
end

--- Insert a `[[noteId|Title]]` link at the cursor and leave the cursor after
--- it. `note` is any server reply carrying `noteId` and `title`.
local function insert_link_at_cursor(bufnr, note)
  local link = ("[[%s|%s]]"):format(note.noteId, note.title)
  local row, col = unpack(vim.api.nvim_win_get_cursor(0))
  vim.api.nvim_buf_set_text(bufnr, row - 1, col, row - 1, col, { link })
  vim.api.nvim_win_set_cursor(0, { row, col + #link })
end

--- Resolve (and, via Trilium's calendar endpoint, get-or-create) the day note
--- for `date` (`YYYY-MM-DD`) and insert a reference link at the cursor.
function M.insert_date_link(date, bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local client = vim.lsp.get_client_by_id(state.client_id)
  if not client then
    notify("backend is not running", vim.log.levels.ERROR)
    return
  end
  request(client, "rhizome/dateNote", { date = date }, function(err, result)
    if err then
      notify(err.message or vim.inspect(err), vim.log.levels.ERROR)
      return
    end
    insert_link_at_cursor(bufnr, result)
  end, bufnr)
end

--- Whether the cursor, in a note, is part-way through typing a link: after an
--- unclosed `[[`, or (when `mention` is set) in an `@name`.
local function typing_link(mention)
  if not state.buffers[vim.api.nvim_get_current_buf()] then
    return false
  end
  local before = vim.api.nvim_get_current_line():sub(1, vim.api.nvim_win_get_cursor(0)[2])
  local open = before:match(".*()%[%[")
  if open and not before:find("]]", open, true) then
    return true
  end
  return mention and (before:match("^@%S*$") or before:match("%s@%S*$")) ~= nil
end

--- The hooks a completion plugin needs for links to feel right, written for
--- blink.cmp (the nixvim module wires all three; `M.blink_sort` is the third).
---
--- `M.typing_link()`: true while a link is being typed. Other sources
--- (snippets, buffer words) should stand down then: they match only the last
--- word typed, and outrank the note the whole query names.
function M.typing_link()
  return typing_link(true)
end

--- For `completion.trigger.show_on_blocked_trigger_characters`. blink refuses
--- to treat a space as a trigger character, so its menu closes at every
--- space; this lifts that only inside an unclosed `[[`, which is what keeps
--- `[[john doe` and `[[3 days from now` completing as one query. Everywhere
--- else it returns blink's own default.
function M.blink_blocked_trigger_characters()
  return typing_link(false) and { "\n", "\t" } or { " ", "\n", "\t" }
end

--- For `fuzzy.sorts`, ahead of blink's own: rhizome's items in the order the
--- server ranked them (`sortText`). blink scores every item with its own
--- matcher, which cannot tell a note the query names from one merely filed
--- under such a note, or a journal note from an ordinary one; the server can.
--- blink still decides which items are shown at all.
---
--- Rhizome's items also go ahead of every other source's. Leaving those
--- pairs to blink's score would make the comparison contradict itself (A
--- before B by `sortText`, B before C and C before A by score), which
--- `table.sort` does not tolerate. Returns nil for a pair it has no opinion
--- on, and blink moves on to its next sort.
function M.blink_sort(a, b)
  local ours_a, ours_b = a.client_name == "rhizome", b.client_name == "rhizome"
  if ours_a ~= ours_b then
    return ours_a
  end
  local key_a, key_b = a.sortText or "", b.sortText or ""
  if ours_a and key_a ~= key_b then
    return key_a < key_b
  end
end

--- Start (or reuse) the backend and attach it to `bufnr`.
local function attach(bufnr)
  local id = vim.lsp.start(client_config(), { bufnr = bufnr })
  if not id then
    error("could not start '" .. state.opts.bin .. "'")
  end
  state.client_id = id
  return vim.lsp.get_client_by_id(id)
end

--- Fold the `=html` fences that carry opaque blocks.
--- Exposed because 'foldexpr' needs a global-reachable function.
function M.foldexpr(lnum)
  local line = vim.fn.getline(lnum)
  if line:match("^`+=html") then
    return "a1"
  end
  if line:match("^`+$") then
    return "s1"
  end
  return "="
end

--- `includeexpr` for `gf` on a `[[noteId|Title]]`.
---
--- `v:fname` is useless here: `isfname` extraction is word-oriented and knows
--- nothing about link syntax, so with the cursor on the title half of
--- `[[JEppDgkHmgUf|David Selby]]` it yields `David`, and on ordinary prose it
--- yields whatever word the cursor sits on. Prefixing either with `trilium://`
--- sent `gf` off to fetch a note by that name, which 404s -- and no pattern on
--- the string alone can tell a note id from an English word. So the link is
--- found by scanning the current line directly (`rhizome.links` already does
--- this to place virtual titles), and `v:fname` is returned untouched for
--- anything that is not a link, where normal `gf` behavior is what's wanted.
function M.includeexpr(fname)
  local ok, cursor = pcall(vim.api.nvim_win_get_cursor, 0)
  if ok then
    local link = require("rhizome.links").link_at(vim.api.nvim_get_current_line(), cursor[2])
    if link then
      -- `target`, not `note_id`: the link may be written as a full
      -- notePath, and only the resolved note is fetchable.
      return "trilium://" .. link.target
    end
  end
  return fname
end

local DIRTY_SIGN_GROUP = "rhizome-dirty"
vim.fn.sign_define("RhizomeDirty", { text = "~", texthl = "DiffChange" })

--- Mark the lines `rhizome/save` would actually rewrite, so unsaved edits are
--- visible per-block rather than as one buffer-wide "modified" flag.
--- Debounced on a timer rather than every keystroke, since it costs a
--- round-trip through the same block matcher the save path uses.
local dirty_timer = {}
--- Bumped by every refresh and by `M.save`, and captured by each in-flight
--- `rhizome/dirty` request. A reply only applies its signs if the epoch it
--- was sent under is still current -- otherwise it is describing a buffer
--- state that a save (or a newer edit) has already superseded, and applying
--- it would resurrect signs for text that no longer exists. Without this, a
--- request fired just before `:w` and answered just after it would redraw
--- the exact "~" marks the save was supposed to clear.
local dirty_epoch = {}
local function refresh_dirty_signs(bufnr)
  local entry = state.buffers[bufnr]
  local client = vim.lsp.get_client_by_id(state.client_id)
  if not entry or not client or entry.read_only then
    return
  end
  if dirty_timer[bufnr] then
    dirty_timer[bufnr]:stop()
  end
  dirty_epoch[bufnr] = (dirty_epoch[bufnr] or 0) + 1
  local epoch = dirty_epoch[bufnr]
  dirty_timer[bufnr] = vim.defer_fn(function()
    if not vim.api.nvim_buf_is_valid(bufnr) then
      return
    end
    request(client, "rhizome/dirty", { uri = "trilium://" .. entry.note_id }, function(err, result)
      if err or dirty_epoch[bufnr] ~= epoch or not vim.api.nvim_buf_is_valid(bufnr) then
        return
      end
      vim.fn.sign_unplace(DIRTY_SIGN_GROUP, { buffer = bufnr })
      for _, span in ipairs(result.lines or {}) do
        for line = span.start, span["end"] do
          vim.fn.sign_place(0, DIRTY_SIGN_GROUP, "RhizomeDirty", bufnr, { lnum = line + 1 })
        end
      end
    end, bufnr)
  end, 300)
end

--- Start of every winbar rhizome sets: truncate from the left (the title is
--- the end that matters) and dim the ancestors. Also how the `BufWinEnter`
--- handler in `M.setup` recognises a winbar as ours when a window moves on
--- to some other buffer -- like `conceallevel` below, `winbar` is
--- window-local and would otherwise stay behind.
local WINBAR_PREFIX = "%<%#RhizomePath#"

--- `conceallevel`/`concealcursor`/`foldmethod` are window-local, not
--- buffer-local -- setting them once at buffer-construction time either
--- errors outright (`vim.bo[buf].conceallevel = ...` rejects window-local
--- options) or silently vanishes (`nvim_buf_call` + `vim.wo.foldmethod` sets
--- it on a throwaway autocmd window when the buffer has no real one yet,
--- which is exactly the state a buffer is in inside `BufReadCmd`). Applying
--- these on every window that currently shows the buffer, and again on
--- `BufWinEnter` for windows opened later (`:split`, a `:pedit` preview),
--- is the only place they reliably stick.
local function apply_window_options(bufnr, read_only)
  local entry = state.buffers[bufnr]
  local function literal(s)
    return (s:gsub("%%", "%%%%"))
  end
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_buf(win) == bufnr then
      if entry then
        -- Where this note lives, ancestors dimmed: `Waystone > People > John
        -- Doe`. pcall because a window too short for a winbar rejects one.
        local path = literal(table.concat(entry.path or {}, " > "))
        local text = WINBAR_PREFIX .. (path ~= "" and path .. " > " or "") .. "%*" .. literal(entry.title or "")
        pcall(function()
          vim.wo[win].winbar = text
        end)
      end
      if state.opts.fold_opaque then
        vim.wo[win].foldmethod = "expr"
        -- The server knows exactly where every fence starts and ends
        -- (`textDocument/foldingRange`); fall back to the hand-rolled regex
        -- only on Neovim versions that predate `vim.lsp.foldexpr`.
        vim.wo[win].foldexpr = vim.lsp.foldexpr and "v:lua.vim.lsp.foldexpr()"
          or "v:lua.require'rhizome'.foldexpr(v:lnum)"
      end
      if state.opts.link_titles and not read_only then
        vim.wo[win].conceallevel = 2
        -- Reveal the cursor line, so a `[text](url)` shows its URL there.
        -- `rhizome.links` keeps its marks off the cursor line (redrawn on
        -- every move), so its title virt_text is never drawn on top of the
        -- revealed raw link.
        vim.wo[win].concealcursor = ""
      else
        -- `conceallevel` is window-local and sticky: a window that previously
        -- displayed a buffer with concealing on keeps the value when a note is
        -- loaded into it. Leaving it inherited would conceal markdown syntax
        -- in a note that has no link marks placed to justify it, so pin it.
        vim.wo[win].conceallevel = 0
      end
      if state.opts.soft_wrap then
        vim.wo[win].wrap = true
        -- Wrap at word boundaries, not mid-word.
        vim.wo[win].linebreak = true
        -- A wrapped line keeps the indent of the line it continues, so a
        -- wrapped paragraph or blockquote stays visually inside its block.
        vim.wo[win].breakindent = true
        -- `list:-1` lines wrapped list-item continuations up under the text
        -- after the marker (`- `, `1. `), not under the marker itself --
        -- which is exactly how the item reads as Markdown.
        vim.wo[win].breakindentopt = "list:-1"
        -- Teach that indent machinery what a list marker looks like: an
        -- optional indent, then a `-`/`+`/`*` bullet or an `N.`/`N)` ordered
        -- marker, then trailing whitespace. Buffer-local, but set here
        -- alongside the window options it feeds so the wrap behaviour is
        -- configured in one place.
        vim.bo[bufnr].formatlistpat = [[^\s*[-+*]\s\+\|^\s*\d\+[.)]\s\+]]
      end
    end
  end
end

local function configure_buffer(bufnr, read_only)
  vim.bo[bufnr].filetype = "markdown"
  vim.bo[bufnr].buftype = "acwrite"
  vim.bo[bufnr].swapfile = false
  vim.bo[bufnr].modifiable = not read_only
  -- `bufadd` (used to create this buffer -- see `M.open`) never lists it, so
  -- without this a note would load and edit fine but never show up as its
  -- own tab in a bufferline/tabline running in "buffers" mode -- it would
  -- structurally not exist as far as that mode's buffer list is concerned.
  vim.bo[bufnr].buflisted = true
  -- `gf` on a `[[noteId|Title]]` under the cursor -- see `M.includeexpr` for
  -- why this can't just trust the filename Vim hands it.
  vim.bo[bufnr].includeexpr = "v:lua.require'rhizome'.includeexpr(v:fname)"
  vim.keymap.set("n", "g?", M.help, { buffer = bufnr, nowait = true, desc = "rhizome: what can I do here?" })
  -- Here rather than in `setup`, so it survives a colorscheme change.
  vim.api.nvim_set_hl(0, "RhizomePath", { default = true, link = "Comment" })

  -- A rhizome buffer has `filetype = "markdown"`, so any project-wide
  -- markdown formatter (prettierd) or linter (markdownlint) wired to run on
  -- save would fire on it too. Their reflowing is actively wrong here: every
  -- newline in the buffer round-trips to a `<br>`, and blank-line runs encode
  -- spacer blocks, so collapsing blank lines or re-wrapping a paragraph would
  -- silently rewrite the note's HTML. `disable_autoformat` is the conform.nvim
  -- convention for a per-buffer opt-out; the nixvim `format_on_save`/lint
  -- guards honour it.
  if state.opts.soft_wrap then
    vim.b[bufnr].disable_autoformat = true
  end

  apply_window_options(bufnr, read_only)
  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = vim.api.nvim_create_augroup("rhizome-winopts-" .. bufnr, { clear = true }),
    buffer = bufnr,
    callback = function()
      apply_window_options(bufnr, read_only)
    end,
  })

  if not read_only then
    vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
      group = vim.api.nvim_create_augroup("rhizome-dirty-" .. bufnr, { clear = true }),
      buffer = bufnr,
      callback = function()
        refresh_dirty_signs(bufnr)
      end,
    })
  end
end

local function set_lines(bufnr, text)
  local modifiable = vim.bo[bufnr].modifiable
  vim.bo[bufnr].modifiable = true
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, vim.split(text, "\n", { plain = true }))
  vim.bo[bufnr].modified = false
  vim.bo[bufnr].modifiable = modifiable
end

--- True when `mods` (a `:command` modifier table, e.g. from `smods`) asks
--- for a specific window placement. `smods` always has all ~19 fields
--- present with zero-value defaults (`split = ""`, `tab = -1`, ...), so
--- `next(mods) ~= nil` is true even for a bare `:Rhizome today` -- checking
--- for a truthy field is the only way to tell "no modifier" from "one was
--- given".
local function wants_split(mods)
  return mods ~= nil
    and (mods.split ~= "" or mods.vertical or mods.horizontal or (mods.tab and mods.tab >= 0))
end

--- The `trilium://<id>` scheme optionally carries a `/<title>` suffix purely
--- for display -- see `M.open`. The id is the only part that means anything;
--- this is the one place that gets to assume otherwise.
local function note_id_from_uri(uri)
  return uri:match("^trilium://([^/]+)")
end

--- ASCII substitute for characters that would either be eaten by `:t` (a
--- literal `/`) or corrupt the buffer name (control characters).
---
--- Kept in lockstep with `sanitize_title` in `crates/rhizomed/src/lsp/mod.rs`:
--- the same title has to sanitize to the same string on both sides, or a note
--- opened directly and the same note reached through a link end up as two
--- different buffer names for one note.
local function sanitize_title(title)
  if not title or title == "" then
    return "untitled"
  end
  return (title:gsub("[/\n\r\t]", "-"))
end

--- The window already showing `bufnr`, in any tab, or nil.
local function window_showing(bufnr)
  for _, win in ipairs(vim.fn.win_findbuf(bufnr)) do
    if vim.api.nvim_win_is_valid(win) then
      return win
    end
  end
  return nil
end

--- Reopening a note already visible somewhere jumps to that window rather
--- than opening a second view of it -- `nvim_set_current_win` switches
--- tabpages on its own when the target window lives in a different one, so
--- this covers both "already in this tab" and "open in another tab".
---
--- Otherwise, an explicit `:split`/`:vsplit`/`:tab` modifier on the
--- triggering command always wins; absent one, `state.opts.open_mode`
--- decides where a note lands, defaulting to a new tab so that opening a
--- note never silently overwrites whatever the current window was already
--- showing.
local function place_window(bufnr, mods)
  local existing_win = window_showing(bufnr)
  if existing_win then
    vim.api.nvim_set_current_win(existing_win)
    return
  end

  if wants_split(mods) then
    vim.cmd({ cmd = "sbuffer", args = { bufnr }, mods = mods })
    return
  end

  local mode = state.opts.open_mode
  if mode == "tab" then
    vim.cmd({ cmd = "sbuffer", args = { bufnr }, mods = { tab = vim.fn.tabpagenr() } })
  elseif mode == "vsplit" then
    vim.cmd({ cmd = "sbuffer", args = { bufnr }, mods = { vertical = true } })
  elseif mode == "split" then
    vim.cmd({ cmd = "sbuffer", args = { bufnr } })
  else
    vim.api.nvim_win_set_buf(0, bufnr)
  end
end

--- Open a note by id, in a buffer named `trilium://<noteId>/<title>` once its
--- title is known (bare `trilium://<noteId>` until then).
---@param note_id string
---@param opts? { focus?: boolean, sync?: boolean, mods?: table, scratch_buf?: integer }
function M.open(note_id, opts)
  opts = opts or {}

  -- The buffer's name carries its title (set below, once fetched), so it is
  -- not a stable key: `vim.fn.bufadd` only matches by exact name, and would
  -- create a second buffer for a note already open under its titled name.
  -- `note_bufnr` is the actual identity.
  local existing = state.note_bufnr[note_id]
  -- `existing == scratch_buf`: the note's own buffer, unloaded and now being
  -- loaded again (see the `BufUnload` autocmd), so it needs fetching.
  if existing and existing ~= opts.scratch_buf and vim.api.nvim_buf_is_valid(existing) then
    if opts.scratch_buf and opts.scratch_buf ~= existing then
      -- A preview window (quickfix, `:pedit`, Neovim's own definition jump)
      -- already created and is about to show `scratch_buf` -- a fresh, empty
      -- buffer, because whatever built its target URI did not know this
      -- note was already open. This runs *inside* `vim.fn.bufload`, called
      -- from Neovim's own `vim.lsp.util.get_lines` (in turn called from
      -- `locations_to_items`, which builds preview text for every jump
      -- target before any window is touched) -- so `scratch_buf` is still
      -- in use by that caller and must not be torn down synchronously here.
      -- `bufhidden = "wipe"` lets Neovim reclaim it on its own once nothing
      -- shows it any more, and the redirect itself is deferred a tick so it
      -- runs after that caller has finished reading from it.
      vim.bo[opts.scratch_buf].bufhidden = "wipe"
      local scratch_buf = opts.scratch_buf
      vim.schedule(function()
        if not vim.api.nvim_buf_is_valid(scratch_buf) then
          return
        end
        for _, win in ipairs(vim.fn.win_findbuf(scratch_buf)) do
          if vim.api.nvim_win_is_valid(win) then
            vim.api.nvim_win_set_buf(win, existing)
          end
        end
      end)
      return
    end
    if opts.focus ~= false then
      place_window(existing, opts.mods)
    end
    return
  end

  -- `scratch_buf`, when given, is a buffer Neovim's own LSP machinery
  -- already created for a jump target (see `BufReadCmd` below) -- fetch
  -- straight into it rather than creating a second buffer under a bare
  -- name, which would collide with it once this one is renamed to the same
  -- titled name below.
  local bufnr = opts.scratch_buf
  if not bufnr then
    bufnr = vim.fn.bufadd("trilium://" .. note_id)

    -- `bufload` on a not-yet-read buffer fires `BufReadCmd`, whose handler
    -- (below) calls back into `M.open` itself to do the actual fetch. If
    -- that happens, this call must not repeat the fetch: doing so doubles
    -- every request and doubles the "N blocks, M raw HTML" notification.
    local was_loaded = vim.fn.bufloaded(bufnr) == 1
    vim.fn.bufload(bufnr)
    if not was_loaded and state.buffers[bufnr] then
      if opts.focus ~= false then
        place_window(bufnr, opts.mods)
      end
      return
    end
  end

  local ok, client = pcall(attach, bufnr)
  if not ok then
    notify(tostring(client), vim.log.levels.ERROR)
    return
  end

  local function place(result)
    -- Before `configure_buffer`, which reads the path back out for the winbar.
    state.buffers[bufnr] = {
      note_id = result.noteId,
      blob_id = result.blobId,
      read_only = result.readOnly,
      title = result.title,
      path = result.path,
    }
    state.note_bufnr[result.noteId] = bufnr
    configure_buffer(bufnr, result.readOnly)
    set_lines(bufnr, result.buffer)
    vim.api.nvim_buf_set_name(bufnr, "trilium://" .. result.noteId .. "/" .. sanitize_title(result.title))
    if opts.focus ~= false then
      place_window(bufnr, opts.mods)
    end

    if state.opts.link_titles and not result.readOnly then
      require("rhizome.links").attach(bufnr, client)
    end
    if not result.readOnly then
      vim.fn.sign_unplace(DIRTY_SIGN_GROUP, { buffer = bufnr })
    end

    if result.readOnly then
      notify(("%s -- %s note, read-only"):format(result.title, result.noteType))
    elseif result.stats and result.stats ~= vim.NIL then
      notify(("%s -- %d blocks, %d raw HTML"):format(
        result.title,
        result.stats.total,
        result.stats.opaque
      ))
    else
      notify(("%s -- %s"):format(result.title, result.mime))
    end
  end

  if opts.sync then
    -- A preview window (quickfix, BufReadCmd) renders the buffer the moment
    -- this call returns, so the fetch cannot be left to a callback.
    local err, result = request_sync(client, "rhizome/open", { noteId = note_id }, bufnr)
    if err then
      notify(err.message or vim.inspect(err), vim.log.levels.ERROR)
      -- Nothing will ever be read into this buffer now. It cannot be wiped
      -- synchronously -- a preview window may still be about to show it --
      -- so mark it for reclaim once nothing does, the same as the redirect
      -- above.
      vim.bo[bufnr].bufhidden = "wipe"
      return
    end
    place(result)
    return
  end

  request(client, "rhizome/open", { noteId = note_id }, function(err, result)
    if err then
      notify(err.message or vim.inspect(err), vim.log.levels.ERROR)
      vim.bo[bufnr].bufhidden = "wipe"
      return
    end
    place(result)
  end, bufnr)
end

--- Write the buffer back to Trilium.
---@param bufnr integer
---@param force? boolean
---@param sync? boolean Block until Trilium confirms. Used when quitting, since
---   a fire-and-forget save can lose data if the process exits before the
---   reply arrives.
function M.save(bufnr, force, sync)
  local entry = state.buffers[bufnr]
  if not entry then
    notify("buffer is not a Trilium note", vim.log.levels.ERROR)
    return
  end
  if entry.read_only then
    notify("this note type is read-only", vim.log.levels.WARN)
    return
  end
  local client = vim.lsp.get_client_by_id(state.client_id)
  if not client then
    notify("backend is not running", vim.log.levels.ERROR)
    return
  end

  local text = table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n")
  local params = {
    uri = "trilium://" .. entry.note_id,
    text = text,
    force = force or false,
  }

  local function handle(err, result)
    if err then
      notify("save failed: " .. (err.message or vim.inspect(err)), vim.log.levels.ERROR)
      return
    end
    if result.conflict then
      -- ETAPI cannot reject a stale write, so the decision has to be the
      -- user's rather than silently going either way.
      local choice = vim.fn.confirm(
        "This note changed in Trilium since it was opened.\nOverwrite those changes?",
        "&Overwrite\n&Cancel",
        2
      )
      if choice == 1 then
        M.save(bufnr, true, sync)
      end
      return
    end
    entry.blob_id = result.blobId
    if dirty_timer[bufnr] then
      dirty_timer[bufnr]:stop()
    end
    dirty_epoch[bufnr] = (dirty_epoch[bufnr] or 0) + 1
    set_lines(bufnr, result.buffer)
    vim.fn.sign_unplace(DIRTY_SIGN_GROUP, { buffer = bufnr })
    notify("saved")
  end

  if sync then
    local err, result = request_sync(client, "rhizome/save", params, bufnr, 15000)
    handle(err, result)
    return
  end
  request(client, "rhizome/save", params, handle, bufnr)
end

--- The running client, or a freshly attached one on a scratch buffer if
--- nothing is open yet. Used by anything that needs to talk to the server
--- without requiring a Trilium buffer to already be focused.
local function any_client()
  local client = vim.lsp.get_client_by_id(state.client_id)
  if client then
    return client
  end
  local scratch = vim.api.nvim_create_buf(false, true)
  local ok, started = pcall(attach, scratch)
  if not ok then
    notify(tostring(started), vim.log.levels.ERROR)
    return nil
  end
  return started
end

--- Fire a `rhizome/*` request against `note_id` regardless of which buffer
--- (if any) is current -- unlike `metadata_request` below, which is always
--- the *current* buffer's note. The browse picker's mutation verbs routinely
--- act on a note other than the one open in the active window.
local function mutate(method, note_id, params, on_done)
  local client = any_client()
  if not client then
    return
  end
  params = vim.tbl_extend("force", { noteId = note_id }, params or {})
  request(client, method, params, function(err, result)
    if err then
      notify(err.message or vim.inspect(err), vim.log.levels.ERROR)
      return
    end
    if on_done then
      on_done(result)
    end
  end)
end

--- `:Rhizome undo`: what this session changed in the tree, newest last,
--- each `{ what, run }` with `run` reversing it. Buffer text has `u`.
local undo = {}
--- True while an undo runs, so the actions it calls are not recorded. Read
--- when an action starts: its reply arrives after the undo returned.
local undoing = false

--- Record that `what` happened; `run()` reverses it.
local function remember(what, run)
  table.insert(undo, { what = what, run = run })
  if #undo > 100 then
    table.remove(undo, 1)
  end
end

--- Fold the last `n` entries into one `what`, reversed newest first, after
--- `before` (e.g. putting text back).
--- shortcut: assumes nothing else was recorded in between (the user waits
--- on these); a per-action token if that stops holding.
local function merge(n, what, before)
  local parts = {}
  for _ = 1, math.min(n, #undo) do
    table.insert(parts, table.remove(undo))
  end
  remember(what, function()
    if before then
      before()
    end
    for _, part in ipairs(parts) do
      part.run()
    end
  end)
end

function M.undo()
  local last = table.remove(undo)
  if not last then
    notify("nothing to undo")
    return
  end
  notify("undo: " .. last.what)
  undoing = true
  local ok, err = pcall(last.run)
  undoing = false
  if not ok then
    notify(tostring(err), vim.log.levels.ERROR)
  end
end

--- Create a text note titled `title` under `parent_id` and hand the reply
--- (`noteId`, `title`, and `path`, its ancestors' titles) to `on_done`.
--- `content`: optional buffer text for its body.
local function create(parent_id, title, on_done, content)
  local client = any_client()
  if not client then
    return
  end
  local record = not undoing
  local params = { parentNoteId = parent_id, title = title, type = "text", content = content }
  request(client, "rhizome/create", params, function(err, created)
    if err then
      notify(err.message or vim.inspect(err), vim.log.levels.ERROR)
      return
    end
    if record then
      remember(("create '%s'"):format(created.title), function()
        M.delete_note(created.noteId)
      end)
    end
    on_done(created)
  end)
end

--- Say where a note created without being opened ended up. (One that is
--- opened shows its path in the winbar instead.)
local function notify_created(created)
  local path = table.concat(created.path or {}, " > ")
  notify(("created '%s'%s"):format(created.title, path ~= "" and " under " .. path or " at the top level"))
end

--- Keep an already-open buffer for `note_id` in sync with a title changed
--- elsewhere (rename, or any mutation that returns a fresh title) -- the
--- buffer may not be the current one, so this cannot go through `M.rename`'s
--- own bufnr-bound path.
local function sync_open_buffer(note_id, title)
  local bufnr = state.note_bufnr[note_id]
  if not (bufnr and vim.api.nvim_buf_is_valid(bufnr)) then
    return
  end
  if state.buffers[bufnr] then
    state.buffers[bufnr].title = title
    apply_window_options(bufnr, state.buffers[bufnr].read_only)
  end
  vim.api.nvim_buf_set_name(bufnr, "trilium://" .. note_id .. "/" .. sanitize_title(title))
end

--- Wipe an open buffer for a note that no longer exists (deleted). The usual
--- `BufWipeout` autocmd (see `M.setup`) still runs and clears `state.buffers`/
--- `state.note_bufnr` itself -- this only has to trigger it.
local function close_open_buffer(note_id)
  local bufnr = state.note_bufnr[note_id]
  if bufnr and vim.api.nvim_buf_is_valid(bufnr) then
    vim.api.nvim_buf_delete(bufnr, { force = true })
  end
end

--- `rhizome/search` returns one of two shapes depending on which branch of
--- the server's index-first-with-fallback answered: a local-index match
--- carries `path` (the note's ancestor titles, no type/mime), a live-search
--- match carries `noteType` instead (no path). Picker item text uses
--- whichever is present.
local function display_text(note)
  if note.path and #note.path > 0 then
    return table.concat(note.path, " > ") .. " > " .. note.title
  elseif note.noteType then
    return ("%s  (%s)"):format(note.title, note.noteType)
  else
    return note.title
  end
end

--- `mini.pick` if it's installed and available to `require`, else `nil`.
local function mini_pick()
  local ok, pick = pcall(require, "mini.pick")
  return ok and pick or nil
end

--- `mini.pick` if available, else `vim.ui.select`. Every picker in this
--- module (open a note, insert a link, insert a link from the full local
--- index) is the same shape: a flat list of `{ text, ... }` items and a
--- callback for whichever one gets chosen. `mini.pick` closes its window
--- before running `choose`, so the callback is deferred a tick to land in
--- the window the user is left looking at.
local function pick_one(name, items, choose)
  local pick = mini_pick()
  if pick then
    pick.start({
      source = {
        items = items,
        name = name,
        choose = function(item)
          vim.schedule(function()
            choose(item)
          end)
        end,
      },
    })
  else
    vim.ui.select(items, {
      prompt = name,
      format_item = function(item)
        return item.text
      end,
    }, function(item)
      if item then
        choose(item)
      end
    end)
  end
end

--- Pick one note out of the whole local index, each shown with its ancestor
--- path, and hand the chosen `{ noteId, title, path }` to `on_choose`.
--- `mini.pick`'s own fuzzy filter narrows it, with no per-keystroke round
--- trip, and its prompt takes spaces ("work proj alpha").
local function pick_note(name, on_choose)
  local client = any_client()
  if not client then
    return
  end
  request(client, "rhizome/notes", {}, function(err, notes)
    if err then
      notify("index unavailable: " .. (err.message or vim.inspect(err)), vim.log.levels.ERROR)
      return
    end
    if not notes or #notes == 0 then
      notify("no notes indexed yet -- try :Rhizome reindex")
      return
    end
    local items = {}
    for _, note in ipairs(notes) do
      table.insert(items, { text = display_text(note), note = note })
    end
    pick_one(name, items, function(item)
      on_choose(item.note)
    end)
  end)
end

--- Search notes and open the chosen one. An empty query browses the entire
--- local index -- `mini.pick`'s own live fuzzy filter narrows it
--- interactively, with no per-keystroke round trip -- while a typed query is
--- narrowed server-side first (see `rhizome/search`'s index-first-with-fallback
--- search).
function M.pick(query, mods)
  if query == "" or query == nil then
    pick_note("Trilium notes", function(note)
      M.open(note.noteId, { mods = mods })
    end)
    return
  end
  local client = any_client()
  if not client then
    return
  end

  request(client, "rhizome/search", { query = query, limit = 200 }, function(err, results)
    if err then
      notify("search failed: " .. (err.message or vim.inspect(err)), vim.log.levels.ERROR)
      return
    end
    if not results or #results == 0 then
      notify("no notes matched")
      return
    end

    local items = {}
    for _, note in ipairs(results) do
      table.insert(items, {
        text = display_text(note),
        note_id = note.noteId,
      })
    end

    pick_one("Trilium notes", items, function(item)
      M.open(item.note_id, { mods = mods })
    end)
  end)
end

--- Create `titles[1]` under `parent_id`, `titles[2]` under that, and so on,
--- then hand the last one created to `on_done`.
local function create_chain(parent_id, titles, on_done)
  local function step(i, parent)
    create(parent, titles[i], function(created)
      if i == #titles then
        merge(#titles, ("create '%s'"):format(table.concat(titles, " > ")))
        on_done(created)
      else
        step(i + 1, created.noteId)
      end
    end)
  end
  step(1, parent_id)
end

--- `:Rhizome browse` -- see `rhizome.browser` for `opts`.
function M.browse(opts)
  require("rhizome.browser").open(opts)
end

--- Let the user pick a note in the browser (its placer form), then hand its
--- id to `on_choose`. Behind the browser's move/clone keys and the
--- buffer-bound `:Rhizome move`/`clone`. Starts with the cursor on `start`
--- (`out = 0`: inside it, on the row that picks it); `on_cancel` runs if
--- the user backs out instead.
function M.pick_destination(verb, on_choose, start, on_cancel, out)
  M.browse({ start = start, out = out, choose = { verb = verb, on_choose = on_choose, on_cancel = on_cancel } })
end

--- Ask where a note titled `title` should go -- the browser opens on `from`
--- (the note being edited, if any), so `<CR>` puts it under that note --
--- create it there, and hand the reply to `on_done`.
function M.create_placed(title, from, on_done, on_cancel)
  M.pick_destination(("create '%s'"):format(title), function(parent_id)
    create(parent_id, title, function(created)
      notify_created(created)
      on_done(created)
    end)
  end, from, on_cancel)
end

--- Resolve which of `note_id`'s parents an action should act relative to:
--- straight through if there is only one, otherwise a picker, since a
--- cloned note's placements are not ordered and none is "the" parent.
--- `on_done` is the sole continuation -- nothing is asked at all if
--- `note_id` has no known parent (e.g. the index has never been warmed).
local function pick_parent(note_id, on_choose)
  local client = any_client()
  if not client then
    return
  end
  request(client, "rhizome/parents", { noteId = note_id }, function(err, result)
    if err then
      notify(err.message or vim.inspect(err), vim.log.levels.ERROR)
      return
    end
    local parents = (result and result.parents) or {}
    if #parents == 0 then
      notify("no known parent for this note -- try :Rhizome reindex")
      return
    end
    if #parents == 1 then
      on_choose(parents[1].noteId)
      return
    end
    local items = {}
    for _, parent in ipairs(parents) do
      table.insert(items, { text = parent.title, note_id = parent.noteId })
    end
    pick_one("which parent?", items, function(item)
      on_choose(item.note_id)
    end)
  end)
end

--- Attach `#archived`, idempotently on the server side. `on_done` is only
--- ever called on success -- an error already notified is not also treated
--- as "done".
function M.archive_note(note_id, on_done)
  local record = not undoing
  mutate("rhizome/archive", note_id, {}, function(result)
    if record and result.changed then
      remember(("archive '%s'"):format(result.title), function()
        M.unarchive_note(note_id)
      end)
    end
    notify("archived '" .. result.title .. "'")
    if on_done then
      on_done()
    end
  end)
end

--- Remove `#archived`, idempotently.
function M.unarchive_note(note_id, on_done)
  local record = not undoing
  mutate("rhizome/unarchive", note_id, {}, function(result)
    if record and result.changed then
      remember(("unarchive '%s'"):format(result.title), function()
        M.archive_note(note_id)
      end)
    end
    notify("unarchived '" .. result.title .. "'")
    if on_done then
      on_done()
    end
  end)
end

--- Record a `rhizome/rename` reply for `:Rhizome undo`.
local function remember_rename(result)
  if result.previousTitle and result.previousTitle ~= result.title then
    remember(("rename '%s' to '%s'"):format(result.previousTitle, result.title), function()
      M.rename_note(result.noteId, result.previousTitle)
    end)
  end
end

--- Rename an arbitrary note (not necessarily the current buffer's, unlike
--- `M.rename`) and keep an already-open buffer for it in sync.
function M.rename_note(note_id, new_title, on_done)
  local record = not undoing
  mutate("rhizome/rename", note_id, { title = new_title }, function(result)
    if record then
      remember_rename(result)
    end
    sync_open_buffer(note_id, result.title)
    require("rhizome.links").invalidate()
    notify("renamed to " .. result.title)
    if on_done then
      on_done()
    end
  end)
end

--- Place `note_id` under `to_parent_id` as an additional branch -- the raw
--- mutation, once a destination is already known. See `M.clone_note` for
--- the interactive form that picks one.
function M.clone_note_to(note_id, to_parent_id, on_done)
  local record = not undoing
  mutate("rhizome/clone", note_id, { parentNoteId = to_parent_id }, function(result)
    if record and result.changed then
      remember(("clone '%s'"):format(result.title), function()
        M.unlink_note_from(note_id, to_parent_id)
      end)
    end
    notify("cloned '" .. result.title .. "'")
    if on_done then
      on_done()
    end
  end)
end

--- `:Rhizome clone`: pick a destination via `browse`, then clone there.
function M.clone_note(note_id, on_done)
  M.pick_destination("clone", function(target_id)
    M.clone_note_to(note_id, target_id, on_done)
  end, note_id)
end

--- Move `note_id` from `from_parent_id` to `to_parent_id` -- the raw
--- mutation, once both ends are already known. See `M.move_note` for the
--- interactive form that resolves and picks them.
function M.move_note_to(note_id, from_parent_id, to_parent_id, on_done)
  local record = not undoing
  mutate(
    "rhizome/move",
    note_id,
    { fromParentNoteId = from_parent_id, toParentNoteId = to_parent_id },
    function(result)
      if record then
        -- shortcut: if it was already cloned under `to_parent_id`, undo
        -- removes that placement too; the server would need to report it.
        remember(("move '%s'"):format(result.title), function()
          M.move_note_to(note_id, to_parent_id, from_parent_id)
        end)
      end
      notify("moved '" .. result.title .. "'")
      if on_done then
        on_done()
      end
    end
  )
end

--- `:Rhizome move`: disambiguate which parent to move from (only asks if
--- `note_id` is a clone with more than one), then pick a destination via
--- `browse`.
function M.move_note(note_id, on_done)
  pick_parent(note_id, function(from_parent_id)
    M.pick_destination("move", function(target_id)
      M.move_note_to(note_id, from_parent_id, target_id, on_done)
    end, note_id)
  end)
end

--- Remove `note_id` from `parent_id` without touching its other placements
--- -- the raw mutation. See `M.unlink_note` for the interactive form.
function M.unlink_note_from(note_id, parent_id, on_done)
  local record = not undoing
  mutate("rhizome/unlink", note_id, { parentNoteId = parent_id }, function(result)
    if record then
      remember(("unlink '%s'"):format(result.title), function()
        M.clone_note_to(note_id, parent_id)
      end)
    end
    notify("unlinked '" .. result.title .. "'")
    if on_done then
      on_done()
    end
  end)
end

--- `:Rhizome unlink`: disambiguate which parent to unlink from, same as
--- `M.move_note`. The server refuses when this would be the note's last
--- parent (it would silently delete the note instead) rather than this
--- side trying to detect that first -- see `rhizome/unlink`.
function M.unlink_note(note_id, on_done)
  pick_parent(note_id, function(parent_id)
    M.unlink_note_from(note_id, parent_id, on_done)
  end)
end

--- `:Rhizome delete`: remove `note_id` everywhere (every branch/clone at
--- once). Soft on Trilium's side and does not prompt -- see
--- `rhizome/delete`.
function M.delete_note(note_id, on_done)
  local record = not undoing
  mutate("rhizome/delete", note_id, {}, function()
    if record then
      -- Still an entry, so `:R undo` does not reverse whatever came before.
      remember("delete", function()
        notify("a delete is not undone from here: restore the note in Trilium (Recent changes)", vim.log.levels.WARN)
      end)
    end
    close_open_buffer(note_id)
    notify("deleted")
    if on_done then
      on_done()
    end
  end)
end

--- Open the day note for `keyword` ("today", "yesterday", "tomorrow") or a
--- literal `YYYY-MM-DD`.
function M.open_date_note(keyword, mods)
  local date = dates.keyword(keyword) or keyword
  local client = any_client()
  if not client then
    return
  end
  request(client, "rhizome/dateNote", { date = date }, function(err, result)
    if err then
      notify(err.message or vim.inspect(err), vim.log.levels.ERROR)
      return
    end
    M.open(result.noteId, { mods = mods })
  end)
end

function M.open_inbox(mods)
  local date = dates.today()
  local client = any_client()
  if not client then
    return
  end
  request(client, "rhizome/inbox", { date = date }, function(err, result)
    if err then
      notify(err.message or vim.inspect(err), vim.log.levels.ERROR)
      return
    end
    M.open(result.noteId, { mods = mods })
  end)
end

--- `:Rhizome child`: create a note under `parent_note_id` and open it.
function M.create_note(title, parent_note_id, mods)
  if title == "" then
    notify("child needs a title: :Rhizome child <title>", vim.log.levels.ERROR)
    return
  end
  create(parent_note_id, title, function(created)
    M.open(created.noteId, { mods = mods })
  end)
end

--- `:Rhizome new`: ask for a title if none was given, then where the note
--- goes (see `M.create_placed`), then open it.
function M.new_note(title, mods)
  local from = state.buffers[vim.api.nvim_get_current_buf()]
  local function place(typed)
    typed = vim.trim(typed or "")
    if typed ~= "" then
      M.create_placed(typed, from and from.note_id, function(created)
        M.open(created.noteId, { mods = mods })
      end)
    end
  end
  if vim.trim(title or "") ~= "" then
    place(title)
  else
    vim.ui.input({ prompt = "New note: " }, place)
  end
end

--- "+ Create '...' under this note" in the `[[`/`@` menu: make `title` a
--- child of the note being edited and link it where the cursor is.
function M.create_child_link(title, parent_note_id, bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  create(parent_note_id, title, function(created)
    insert_link_at_cursor(bufnr, created)
    notify_created(created)
  end)
end

--- "+ Create '...'" in the `[[`/`@` menu: ask where `title` goes (see
--- `M.create_placed`), create it there, and link it where the cursor was.
--- Choosing the item already deleted what was typed; backing out of the
--- placer puts `[[title` back, so nothing typed is lost.
function M.create_placed_link(title, from, bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local win = vim.api.nvim_get_current_win()
  local row, col = unpack(vim.api.nvim_win_get_cursor(win))
  local inserting = vim.fn.mode():sub(1, 1) == "i"

  local function put(text)
    if not vim.api.nvim_buf_is_valid(bufnr) then
      return
    end
    vim.api.nvim_buf_set_text(bufnr, row - 1, col, row - 1, col, { text })
    if not (vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == bufnr) then
      return
    end
    vim.api.nvim_set_current_win(win)
    local after = col + #text
    pcall(vim.api.nvim_win_set_cursor, win, { row, after })
    if inserting then
      -- Normal mode cannot put the cursor past the last character, so at the
      -- end of the line insert has to be entered by appending.
      local line = vim.api.nvim_buf_get_lines(bufnr, row - 1, row, false)[1] or ""
      vim.cmd(after >= #line and "startinsert!" or "startinsert")
    end
  end

  M.create_placed(title, from, function(created)
    put(("[[%s|%s]]"):format(created.noteId, created.title))
  end, function()
    put("[[" .. title)
  end)
end

local function link_to(note)
  return ("[[%s|%s]]"):format(note.noteId, note.title)
end

--- `lines` without blank lines at either end.
local function trim_blank(lines)
  local first, last = 1, #lines
  while first <= last and vim.trim(lines[first]) == "" do
    first = first + 1
  end
  while last >= first and vim.trim(lines[last]) == "" do
    last = last - 1
  end
  return vim.list_slice(lines, first, last)
end

--- Markup a line starts with that is not part of its text: a heading's
--- `#`s, a list bullet or number, a checkbox.
local function line_prefix(line)
  return line:match("^%s*#+%s+")
    or line:match("^%s*[-*+]%s+%[.%]%s+")
    or line:match("^%s*[-*+]%s+")
    or line:match("^%s*%d+[.)]%s+")
    or line:match("^%s*")
end

--- What `:'<,'>R <verb>` was given: `{ bufnr, first, last, lines, cols? }`,
--- rows 0-based. Several lines are whole lines, blank ones at either end
--- dropped. One line also gets `cols` (byte start, end exclusive) framing
--- its text: the selected characters if the last visual selection was
--- characterwise on that line, else the line without its markup.
local function selection(range)
  local bufnr = vim.api.nvim_get_current_buf()
  local first, last = range[1] - 1, range[2] - 1
  local lines = vim.api.nvim_buf_get_lines(bufnr, first, last + 1, false)
  while #lines > 1 and vim.trim(lines[1]) == "" do
    table.remove(lines, 1)
    first = first + 1
  end
  while #lines > 1 and vim.trim(lines[#lines]) == "" do
    table.remove(lines)
    last = last - 1
  end
  local sel = { bufnr = bufnr, first = first, last = last, lines = lines }
  if first == last then
    local line = lines[1]
    local start, stop = #line_prefix(line), #line
    local s, e = vim.api.nvim_buf_get_mark(bufnr, "<"), vim.api.nvim_buf_get_mark(bufnr, ">")
    if vim.fn.visualmode() == "v" and s[1] == range[1] and e[1] == range[1] and #line > 0 then
      start = s[2]
      -- `'>` is the last character's first byte (or past the end after `$`).
      local last_char = math.min(e[2], #line - 1)
      stop = last_char + 1 + vim.str_utf_end(line, last_char + 1)
    end
    -- Spaces at either edge stay outside the link.
    local text = line:sub(start + 1, stop)
    start = start + #text:match("^%s*")
    stop = stop - #text:match("%s*$")
    sel.cols = { start, math.max(start, stop) }
  end
  return sel
end

--- Whether `sel` starts or ends inside a ``` fence: cutting there would
--- break the fence in both notes.
local function cuts_fence(sel)
  local inside = false
  for i, line in ipairs(vim.api.nvim_buf_get_lines(sel.bufnr, 0, sel.last + 1, false)) do
    if i - 1 == sel.first and inside then
      return true
    end
    if line:match("^%s*```") then
      inside = not inside
    end
  end
  return inside
end

--- Put `new` (lines) where `sel` was -- unless that text changed while the
--- placer or picker was open: then say so (`what` happened, e.g. "created
--- 'X'") and leave the buffer alone rather than overwrite the change.
--- Returns a function that puts the selected text back, for `:R undo`: it
--- does so only while the lines are still exactly as `replace` left them
--- (after `u` they already hold the original again).
local function replace(sel, new, what)
  local now = vim.api.nvim_buf_is_valid(sel.bufnr)
    and vim.api.nvim_buf_get_lines(sel.bufnr, sel.first, sel.last + 1, false)
  if not vim.deep_equal(now, sel.lines) then
    notify(what .. ", but the selected text changed meanwhile, so it was left as it is", vim.log.levels.WARN)
    return nil
  end
  if sel.cols then
    vim.api.nvim_buf_set_text(sel.bufnr, sel.first, sel.cols[1], sel.first, sel.cols[2], new)
  else
    vim.api.nvim_buf_set_lines(sel.bufnr, sel.first, sel.last + 1, false, new)
  end
  local stop = sel.first + (sel.cols and 1 or #new)
  local after = vim.api.nvim_buf_get_lines(sel.bufnr, sel.first, stop, false)
  return function()
    if
      vim.api.nvim_buf_is_valid(sel.bufnr)
      and vim.deep_equal(vim.api.nvim_buf_get_lines(sel.bufnr, sel.first, stop, false), after)
    then
      vim.api.nvim_buf_set_lines(sel.bufnr, sel.first, stop, false, sel.lines)
    end
  end
end

--- `:'<,'>R extract`: the selection becomes a note, placed with the placer,
--- and a link to it takes its place. Text on one line is the new note's
--- title. Several lines are its body, titled by the first line if that is
--- a heading (which then leaves the body), else by what the user types.
function M.extract(range)
  local sel = selection(range)
  if cuts_fence(sel) then
    notify("the selection starts or ends inside a fence", vim.log.levels.ERROR)
    return
  end
  local tracked = state.buffers[sel.bufnr]
  -- Placed from inside this note: its children are where extracts usually go.
  local function go(title, body)
    M.pick_destination(("create '%s'"):format(title), function(parent_id)
      create(parent_id, title, function(created)
        notify_created(created)
        local restore = replace(sel, { link_to(created) }, ("created '%s'"):format(created.title))
        merge(1, ("extract '%s'"):format(created.title), restore)
      end, body and table.concat(body, "\n"))
    end, tracked and tracked.note_id, nil, 0)
  end
  if sel.cols then
    local title = sel.lines[1]:sub(sel.cols[1] + 1, sel.cols[2])
    if title == "" then
      notify("nothing selected to name the note", vim.log.levels.ERROR)
      return
    end
    go(title)
    return
  end
  local heading = sel.lines[1]:match("^#+%s+(.-)%s*$")
  if heading and heading ~= "" then
    go(heading, trim_blank(vim.list_slice(sel.lines, 2)))
    return
  end
  local default = vim.trim(sel.lines[1]:sub(#line_prefix(sel.lines[1]) + 1))
  vim.ui.input({ prompt = "Title: ", default = default }, function(title)
    title = vim.trim(title or "")
    if title ~= "" then
      go(title, sel.lines)
    end
  end)
end

--- `:'<,'>R split`: each section under a heading of the selection's top
--- heading level becomes a note (the heading its title, the rest its body),
--- all under one note the user picks, each replaced by a link. Text before
--- the first such heading stays.
function M.split(range)
  local sel = selection(range)
  if sel.cols or cuts_fence(sel) then
    notify("split takes whole lines that do not cut through a fence", vim.log.levels.ERROR)
    return
  end
  -- `#` lines inside a fence are not headings (shell comments, say).
  local headings, inside, top = {}, false, math.huge
  for i, line in ipairs(sel.lines) do
    if line:match("^%s*```") then
      inside = not inside
    elseif not inside then
      local hashes, title = line:match("^(#+)%s+(.-)%s*$")
      if hashes and title ~= "" then
        table.insert(headings, { i = i, level = #hashes, title = title })
        top = math.min(top, #hashes)
      end
    end
  end
  local sections = vim.tbl_filter(function(h)
    return h.level == top
  end, headings)
  if #sections == 0 then
    notify("split needs headings in the selection", vim.log.levels.ERROR)
    return
  end
  for n, section in ipairs(sections) do
    local stop = sections[n + 1] and sections[n + 1].i - 1 or #sel.lines
    section.body = table.concat(trim_blank(vim.list_slice(sel.lines, section.i + 1, stop)), "\n")
  end

  local tracked = state.buffers[sel.bufnr]
  M.pick_destination(("create %d notes"):format(#sections), function(parent_id)
    local links = {}
    local function step(n)
      if n <= #sections then
        -- shortcut: a failed create stops here (already notified); notes made
        -- before it stay, and their text stays in the buffer too.
        create(parent_id, sections[n].title, function(created)
          table.insert(links, link_to(created))
          step(n + 1)
        end, sections[n].body)
        return
      end
      -- One paragraph per link: lines without a blank between would join.
      local new = trim_blank(vim.list_slice(sel.lines, 1, sections[1].i - 1))
      for _, link in ipairs(links) do
        if #new > 0 then
          table.insert(new, "")
        end
        table.insert(new, link)
      end
      local restore = replace(sel, new, ("created %d notes"):format(#links))
      merge(#links, ("split into %d notes"):format(#links), restore)
      notify(("created %d notes"):format(#links))
    end
    step(1)
  end, tracked and tracked.note_id, nil, 0)
end

--- `:'<,'>R link`: search for the selected text and replace it with a link
--- to the note picked.
function M.link_selection(range)
  local sel = selection(range)
  if not sel.cols or cuts_fence(sel) then
    notify("link takes text on one line, outside a fence", vim.log.levels.ERROR)
    return
  end
  M.insert_link(sel.lines[1]:sub(sel.cols[1] + 1, sel.cols[2]), function(note)
    replace(sel, { link_to(note) }, ("picked '%s'"):format(note.title))
  end)
end

--- Code action on a broken link -- `[[New Idea]]` typed by hand, or a
--- `[[oldId|Title]]` whose note is gone: create a child of this note with
--- that title and repoint every occurrence of the old target, in this
--- buffer, at it. The new note gets a fresh id from Trilium rather than
--- reusing `oldId`, since ETAPI create-note does not let a caller choose one.
function M.create_from_link(old_id, title, bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local entry = state.buffers[bufnr]
  if not entry then
    notify("not a Trilium buffer", vim.log.levels.ERROR)
    return
  end
  create(entry.note_id, title, function(created)
    local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local pattern = "%[%[" .. vim.pesc(old_id)
    for i, line in ipairs(lines) do
      -- A bare `[[x]]` gains a `|Title`: without one it is not a link at
      -- all once saved, just literal text. Function replacements, so a `%`
      -- in a title is not read as a capture reference.
      lines[i] = line
        :gsub(pattern .. "|", function()
          return "[[" .. created.noteId .. "|"
        end)
        :gsub(pattern .. "%]%]", function()
          return ("[[%s|%s]]"):format(created.noteId, created.title)
        end)
    end
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
    notify_created(created)
  end)
end

--- Code action on a link: pick another note and point this one link (the
--- one under the cursor, not every link to the same note) at it.
function M.repoint_link(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local row, col = unpack(vim.api.nvim_win_get_cursor(0))
  local link = require("rhizome.links").link_at(vim.api.nvim_get_current_line(), col)
  if not link then
    notify("no link under the cursor", vim.log.levels.ERROR)
    return
  end
  pick_note("Point link at", function(note)
    local replacement = ("[[%s|%s]]"):format(note.noteId, note.title)
    vim.api.nvim_buf_set_text(bufnr, row - 1, link.start_col, row - 1, link.end_col, { replacement })
  end)
end

--- Code action on `[[a/b/c|Title]]`: rewrite every occurrence of that exact
--- notePath, in this buffer, down to `[[c|Title]]`. Opt-in rather than
--- automatic -- a notePath is not actually broken, just a form Trilium
--- itself also writes, so this is a tidy-up the user asks for rather than a
--- fix rhizome imposes.
function M.simplify_link(path, note_id, bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local pattern = vim.pesc(path)
  for i, line in ipairs(lines) do
    lines[i] = line:gsub("%[%[" .. pattern .. "([|%]])", "[[" .. note_id .. "%1")
  end
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
end

--- Code action in the metadata pop-out: rewrite a bare `name: value` line
--- into `name:` plus a one-item `- value` list, so a second value can be
--- added without hand-restructuring the YAML. `name`/`value` come from the
--- server's own parse of that exact line (`textDocument/codeAction` ->
--- `convertible_value_at`), not re-derived here, so this can never
--- disagree with what the server saw.
function M.convert_metadata_to_list(line, name, value, bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(bufnr, line, line + 1, false, {
    ("  %s:"):format(name),
    ("    - %s"):format(value),
  })
end

--- Code action on a metadata relation value that doesn't resolve to a note:
--- create one titled `value` and replace `value` with its new id, on the
--- line the action was raised on. Unlike `create_from_link`, a metadata
--- value has no `[[...]]` delimiters to bound the replacement, so it is
--- scoped to that single line rather than a buffer-wide substitution.
function M.create_from_metadata_value(value, line, bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local client = any_client()
  if not client then
    return
  end
  local date = dates.today()
  request(client, "rhizome/inbox", { date = date }, function(err, inbox)
    if err then
      notify(err.message or vim.inspect(err), vim.log.levels.ERROR)
      return
    end
    request(client, "rhizome/create", { parentNoteId = inbox.noteId, title = value, type = "text" }, function(err2, created)
      if err2 then
        notify(err2.message or vim.inspect(err2), vim.log.levels.ERROR)
        return
      end
      local text = vim.api.nvim_buf_get_lines(bufnr, line, line + 1, false)[1]
      if not text then
        notify("created '" .. created.title .. "' but its line moved -- edit the buffer manually", vim.log.levels.WARN)
        return
      end
      local replaced, count = text:gsub(vim.pesc(value), created.noteId, 1)
      if count == 0 then
        notify("created '" .. created.title .. "' but its line moved -- edit the buffer manually", vim.log.levels.WARN)
        return
      end
      vim.api.nvim_buf_set_lines(bufnr, line, line + 1, false, { replaced })
      notify("created '" .. created.title .. "' and linked it")
    end)
  end)
end

--- Insert a link to a note picked from search, at the cursor, or hand the
--- picked note to `put` instead.
function M.insert_link(query, put)
  put = put or function(note)
    insert_link_at_cursor(0, note)
  end
  local client = any_client()
  if not client then
    return
  end
  request(client, "rhizome/search", { query = query, limit = 200 }, function(err, results)
    if err then
      notify("search failed: " .. (err.message or vim.inspect(err)), vim.log.levels.ERROR)
      return
    end
    if not results or #results == 0 then
      notify("no notes matched")
      return
    end
    local items = {}
    for _, note in ipairs(results) do
      table.insert(items, { text = display_text(note), note = note })
    end

    pick_one("Link a note", items, function(item)
      put(item.note)
    end)
  end)
end

--- `:Rhizome notes`: pick from every note by title or path and link it at
--- the cursor -- the `[[` menu's job, in a picker.
---@param bufnr? integer
function M.insert_link_from_index(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  pick_note("All notes", function(note)
    insert_link_at_cursor(bufnr, note)
  end)
end

--- Force a full refresh of the local note index behind the pickers and the
--- `[[` menu.
function M.reindex()
  local client = any_client()
  if not client then
    return
  end
  request(client, "rhizome/reindex", {}, function(err, result)
    if err then
      notify("reindex failed: " .. (err.message or vim.inspect(err)), vim.log.levels.ERROR)
      return
    end
    notify(("reindexed %d notes"):format(result.count))
  end)
end

--- Resolve the note the user means: the current buffer, if it holds one.
local function current_note(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local tracked = state.buffers[bufnr]
  if not tracked then
    notify("not a Trilium buffer", vim.log.levels.ERROR)
    return nil
  end
  local client = vim.lsp.get_client_by_id(state.client_id)
  if not client then
    notify("no connection to the server", vim.log.levels.ERROR)
    return nil
  end
  return tracked.note_id, client, bufnr
end

--- Read-only accessor for `actions.lua`, which lives outside this module's
--- closure and has no other way to see which buffer holds which note.
function M._buffer(bufnr)
  return state.buffers[bufnr]
end

--- Read-only accessor for `actions.lua`: the options `setup` was given,
--- defaults filled in.
function M._opts()
  return state.opts
end

--- Exposed for `links.lua`, which needs to issue its own LSP requests but has
--- no other way to reach the counted/async-aware `request` wrapper.
M._request = request

--- For `rhizome.browser`, which talks to the server and creates notes the
--- same way this module does.
M._client = any_client
M._create_chain = create_chain

--- `:Rhizome collapse`: this note, unsaved edits included, with every link
--- that stands alone on a line replaced by the note it points at. `depth`
--- above 1 cascades: each further level also inlines what those notes link
--- and lists the notes mentioning them. Shown in a scratch buffer rather than
--- edited in place: saving the result would write the linked notes' text
--- into this one.
function M.collapse(depth, mods)
  local note_id, client, bufnr = current_note()
  if not note_id then
    return
  end
  local text = table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n")
  request(client, "rhizome/collapse", { noteId = note_id, text = text, depth = depth }, function(err, result)
    if err then
      notify(err.message or vim.inspect(err), vim.log.levels.ERROR)
      return
    end
    notify(("inlined %d note%s%s"):format(
      result.notes,
      result.notes == 1 and "" or "s",
      result.truncated and " and stopped there: that is the limit, so some are missing" or ""
    ), result.truncated and vim.log.levels.WARN or nil)
    local out = vim.api.nvim_create_buf(true, true)
    vim.api.nvim_buf_set_lines(out, 0, -1, false, vim.split(result.text, "\n", { plain = true }))
    vim.bo[out].filetype = "markdown"
    vim.bo[out].bufhidden = "wipe"
    place_window(out, mods)
  end, bufnr)
end

--- Metadata lives outside the buffer text, so it is edited through the
--- `:Rhizome meta` pop-out. Splicing it inline would put lines in the buffer
--- with no corresponding block in the note, which is exactly what the
--- byte-identity guarantee rests on not happening.
local function metadata_request(method, params, on_done)
  local note_id, client, bufnr = current_note()
  if not note_id then
    return
  end
  params = vim.tbl_extend("force", { noteId = note_id }, params or {})
  request(client, method, params, function(err, result)
    if err then
      notify(err.message or vim.inspect(err), vim.log.levels.ERROR)
      return
    end
    on_done(result, bufnr)
  end, bufnr)
end

function M.rename(title)
  local record = not undoing
  metadata_request("rhizome/rename", { title = title }, function(result)
    if record then
      remember_rename(result)
    end
    sync_open_buffer(result.noteId, result.title)
    -- Any open buffer may hold a `[[thisNoteId|old title]]` link; its cached
    -- display title is now stale.
    require("rhizome.links").invalidate()
    notify("renamed to " .. result.title)
  end)
end

--- Appends a schema section (`rhizome/metadataSchema`'s `labels` or
--- `relations` array) to `lines`: names with a `label:`/`relation:`
--- definition first, each with its `promoted, single, type` detail, then
--- every other name seen anywhere in the vault with no detail at all --
--- same split `metadata_completion` ranks by, just listed instead of
--- filtered against what's being typed.
local function append_schema_section(lines, heading, items)
  if #items == 0 then
    return
  end
  local defined, other = {}, {}
  for _, item in ipairs(items) do
    table.insert(item.defined and defined or other, item)
  end
  table.insert(lines, "")
  table.insert(lines, heading .. " defined for this note")
  if #defined == 0 then
    table.insert(lines, "  (none)")
  else
    for _, item in ipairs(defined) do
      table.insert(lines, ("  %-12s %s"):format(item.name, item.detail))
    end
  end
  if #other > 0 then
    local names = {}
    for _, item in ipairs(other) do
      table.insert(names, item.name)
    end
    table.insert(lines, ("Other %s in this vault: %s"):format(heading:lower(), table.concat(names, ", ")))
  end
end

--- A read-only float of `lines`, closed with `q`.
local function help_float(title, lines)
  local help_buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(help_buf, 0, -1, false, lines)
  vim.bo[help_buf].modifiable = false
  vim.bo[help_buf].bufhidden = "wipe"
  local width = 0
  for _, line in ipairs(lines) do
    width = math.max(width, #line)
  end
  vim.api.nvim_open_win(help_buf, true, {
    relative = "editor",
    width = math.min(width + 2, vim.o.columns - 8),
    height = math.min(#lines + 1, vim.o.lines - 10),
    row = 4,
    col = 4,
    border = "rounded",
    title = title,
    footer = " q close ",
  })
  vim.keymap.set("n", "q", "<cmd>close<cr>", { buffer = help_buf, nowait = true })
end

--- `g?` in a note: what can be typed here, and every `:Rhizome` verb. The
--- verbs come from the action table itself, so this cannot go stale.
function M.help()
  local lines = {
    "Linking, as you type",
    "  [[name               a note, by any part of its title or path",
    "  [[3 days from now    a day: tomorrow, next friday, nov 20, in 2 weeks",
    "  + Create ...         last item in that menu: a new note, placed where you pick",
    "  @name                the same menu; a bare @ offers today and tomorrow",
    "",
    "On a link",
    "  gf                   open it",
    "  code action          create a missing note, or point the link elsewhere",
    "",
    "This note",
    "  :w                   save to Trilium",
    "  :R browse            the tree around it; ? in the browser lists the keys",
    "",
    "Commands -- :R <verb> (or :Rhizome <verb>)",
  }
  local actions = require("rhizome.actions").actions
  local names = vim.tbl_keys(actions)
  table.sort(names)
  for _, name in ipairs(names) do
    table.insert(lines, ("  %-20s %s"):format(name, actions[name].desc))
  end
  help_float(" rhizome ", lines)
end

--- `g?` in the metadata pop-out: a second float over the keymap and syntax
--- reference, plus (once `rhizome/metadataSchema` answers) what this
--- specific note's labels and relations actually are. The syntax half needs
--- no round trip and is shown immediately; the schema half is appended if
--- and when the request comes back, rather than delaying the float on it.
local function metadata_help(client, note_id, parent_buf)
  local lines = {
    "Keys",
    "  :w         apply changes to Trilium",
    "  q          close",
    "  K          explain a name, or preview a relation's target",
    "  gf / gd    jump to the note a relation points at",
    "",
    "Syntax",
    "  labels:",
    "    todo:                          name with no value",
    "    priority: 3                    value (always a string, never coerced)",
    "    genre:                         a name repeated for multiple values",
    "      - sci-fi",
    "      - cyberpunk",
    "    shared: {value: x, inheritable: true}",
    "",
    "  relations:",
    "    template: abc123               value is a noteId",
  }

  local function show(extra)
    if extra then
      vim.list_extend(lines, extra)
    end
    help_float(" metadata help ", lines)
  end

  request(client, "rhizome/metadataSchema", { noteId = note_id }, function(err, schema)
    if err or not schema then
      show()
      return
    end
    local extra = {}
    append_schema_section(extra, "Labels", schema.labels)
    append_schema_section(extra, "Relations", schema.relations)
    show(extra)
  end, parent_buf)
end

--- An editable float over a note's title, labels and relations, as YAML
--- (`crates/rhizomed/src/meta.rs` parses it with `marked-yaml`, whose scalars
--- never resolve a type -- `draft: yes` round-trips as the string `"yes"`,
--- not a boolean, so quoting is only ever a YAML-syntax concern). `:w` diffs
--- the edited text against the live note and issues only the ETAPI calls
--- needed to close the gap. The buffer is attached to the same LSP client as
--- note buffers, so completion, hover and diagnostics apply here too.
function M.metadata()
  local note_id, client, _ = current_note()
  if not note_id then
    return
  end
  local name = "trilium-meta://" .. note_id
  local bufnr = vim.fn.bufnr(name)
  if bufnr == -1 then
    bufnr = vim.api.nvim_create_buf(false, false)
    vim.api.nvim_buf_set_name(bufnr, name)
  end
  vim.bo[bufnr].buftype = "acwrite"
  vim.bo[bufnr].swapfile = false
  -- A dedicated filetype, not "yaml" -- so this buffer never triggers a
  -- user's own yaml-language-server autocmd (which would double-attach an
  -- LSP client and fight rhizome's completion/hover). The parser is
  -- registered once in `M.setup`, before any buffer ever sets this
  -- filetype -- setting `filetype` fires `FileType` synchronously, and
  -- registering afterwards left the very first pop-out of a session
  -- unhighlighted (every later one worked, since registration is global
  -- and sticks). `vim.treesitter.start` below is a second, direct
  -- safety net against the same race, independent of nvim-treesitter's own
  -- `FileType` autocmd ever firing at all.
  vim.bo[bufnr].filetype = "rhizomemeta"
  pcall(vim.treesitter.start, bufnr, "yaml")

  local ok, attached = pcall(attach, bufnr)
  if not ok then
    notify(tostring(attached), vim.log.levels.ERROR)
    return
  end
  vim.lsp.inlay_hint.enable(true, { bufnr = bufnr })

  request(client, "rhizome/metadataDocument", { noteId = note_id }, function(err, result)
    if err then
      notify(err.message or vim.inspect(err), vim.log.levels.ERROR)
      return
    end

    set_lines(bufnr, result.text)

    local group = vim.api.nvim_create_augroup("rhizome-meta-" .. bufnr, { clear = true })
    vim.api.nvim_create_autocmd("BufWriteCmd", {
      group = group,
      buffer = bufnr,
      callback = function()
        local text = table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n")
        request(client, "rhizome/applyMetadata", { noteId = note_id, text = text }, function(apply_err, applied)
          if apply_err then
            notify(apply_err.message or vim.inspect(apply_err), vim.log.levels.ERROR)
            return
          end
          set_lines(bufnr, applied.text)
          -- A metadata edit can change the title; treat it the same as
          -- `M.rename` for cache purposes.
          require("rhizome.links").invalidate()
          notify(("metadata saved (%d change%s)"):format(applied.applied, applied.applied == 1 and "" or "s"))
        end, bufnr)
      end,
    })
    vim.api.nvim_create_autocmd("BufWinLeave", {
      group = group,
      buffer = bufnr,
      once = true,
      callback = function()
        vim.diagnostic.reset(nil, bufnr)
      end,
    })

    local width = 0
    for _, line in ipairs(vim.split(result.text, "\n", { plain = true })) do
      width = math.max(width, #line)
    end
    vim.api.nvim_open_win(bufnr, true, {
      relative = "editor",
      width = math.min(math.max(width + 2, 40), vim.o.columns - 4),
      height = math.min(vim.api.nvim_buf_line_count(bufnr) + 1, vim.o.lines - 6),
      row = 2,
      col = 2,
      border = "rounded",
      title = " metadata ",
      footer = " q close | :w apply | g? help ",
    })
    vim.keymap.set("n", "q", "<cmd>close<cr>", { buffer = bufnr, nowait = true })

    -- `gf`/`gd` on a relation's value jumps to the note it names. Bound
    -- explicitly rather than left to `includeexpr`/plain goto-definition:
    -- both would try to open the target *inside* this float (sized and
    -- titled for metadata), so the float has to be closed first. The server
    -- decides whether the cursor is even on a relation value; this only
    -- acts on the answer.
    local function goto_relation()
      local win = vim.api.nvim_get_current_win()
      request(client, "textDocument/definition", position_params(name), function(def_err, location)
        if def_err or not location or location == vim.NIL then
          return
        end
        local target = note_id_from_uri(location.uri)
        if not target then
          return
        end
        if vim.api.nvim_win_is_valid(win) then
          vim.api.nvim_win_close(win, false)
        end
        M.open(target)
      end, bufnr)
    end
    vim.keymap.set("n", "gf", goto_relation, { buffer = bufnr, nowait = true })
    vim.keymap.set("n", "gd", goto_relation, { buffer = bufnr, nowait = true })
    vim.keymap.set("n", "g?", function()
      metadata_help(client, note_id, bufnr)
    end, { buffer = bufnr, nowait = true })
  end)
end

function M.setup(opts)
  state.opts = vim.tbl_deep_extend("force", defaults, opts or {})

  -- Registered once, up front, rather than in `M.metadata` where the
  -- buffer that needs it is actually created -- setting a buffer's
  -- `filetype` fires `FileType` synchronously, and nvim-treesitter's
  -- highlight hook resolves a parser for it right then. Registering after
  -- that point left the first metadata pop-out of a session unhighlighted.
  vim.treesitter.language.register("yaml", "rhizomemeta")

  local group = vim.api.nvim_create_augroup("rhizome", { clear = true })

  vim.api.nvim_create_autocmd("BufWriteCmd", {
    group = group,
    pattern = "trilium://*",
    callback = function(args)
      M.save(args.buf, false)
    end,
  })

  -- Goto-definition on a `[[noteId|Title]]` resolves to a `trilium://` URI, and
  -- Neovim will try to read it like a file. This is what makes that work.
  -- A preview window (quickfix, `:pedit`) renders the buffer the instant this
  -- autocmd returns, so the open must be synchronous and must not steal focus.
  vim.api.nvim_create_autocmd("BufReadCmd", {
    group = group,
    pattern = "trilium://*",
    callback = function(args)
      local note_id = note_id_from_uri(args.file)
      if note_id and not state.buffers[args.buf] then
        M.open(note_id, { focus = false, sync = true, scratch_buf = args.buf })
      end
    end,
  })

  -- A window that showed a note keeps the note's winbar when it moves on to
  -- another buffer; take ours (and only ours) back down.
  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = group,
    callback = function(args)
      if not state.buffers[args.buf] and vim.startswith(vim.wo.winbar, WINBAR_PREFIX) then
        vim.wo.winbar = ""
      end
    end,
  })

  -- An unloaded note (`:bdelete`) is closed on the server too: Neovim's LSP
  -- sends `didClose`. Forget it here as well, so loading the buffer again
  -- goes through `BufReadCmd` and fetches the note, instead of showing an
  -- empty buffer that cannot be saved ("note is not open"). `note_bufnr`
  -- stays: the buffer still holds the note's name and is reused.
  vim.api.nvim_create_autocmd("BufUnload", {
    group = group,
    pattern = "trilium://*",
    callback = function(args)
      state.buffers[args.buf] = nil
    end,
  })

  -- Nothing else clears `buffers`/`note_bufnr` for a buffer that closes --
  -- without this, a session that opens and wipes many notes would keep
  -- accumulating stale entries for its whole lifetime.
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    pattern = "trilium://*",
    callback = function(args)
      local entry = state.buffers[args.buf]
      if entry and state.note_bufnr[entry.note_id] == args.buf then
        state.note_bufnr[entry.note_id] = nil
      end
      state.buffers[args.buf] = nil
    end,
  })

  -- `:w` on a Trilium buffer stays async for responsiveness. Quitting is
  -- different: the process can exit before an in-flight write lands, silently
  -- losing the edit. Flush every dirty Trilium buffer synchronously first.
  local function flush_before_quit()
    for bufnr, entry in pairs(state.buffers) do
      if not entry.read_only and vim.api.nvim_buf_is_valid(bufnr) and vim.bo[bufnr].modified then
        M.save(bufnr, false, true)
      end
    end
    vim.wait(15000, function()
      return state.pending == 0
    end, 20)
  end

  vim.api.nvim_create_autocmd({ "QuitPre", "VimLeavePre" }, {
    group = group,
    pattern = "*",
    callback = flush_before_quit,
  })

  local actions = require("rhizome.actions")
  actions.setup(M)

  -- `:R` too: `:r` is `:read`, and a user command has to start uppercase.
  for _, name in ipairs({ "Rhizome", "R" }) do
    vim.api.nvim_create_user_command(name, function(cmd)
      actions.dispatch(cmd.fargs, cmd.smods, cmd.range > 0 and { cmd.line1, cmd.line2 } or nil)
    end, {
      nargs = "*",
      range = true,
      desc = "Trilium notes: :Rhizome <verb> [args], or :Rhizome actions to browse",
      complete = function(arg_lead, cmd_line)
        return actions.complete(arg_lead, cmd_line)
      end,
    })
  end
end

return M
