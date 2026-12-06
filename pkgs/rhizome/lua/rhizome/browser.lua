--- The note browser: Trilium's tree in three columns -- the level above, the
--- level you are in, and a preview of the highlighted note -- driven from a
--- one-line prompt that filters the middle column as you type.
---
--- Its own UI rather than a picker plugin's: a picker is one list, and the
--- point here is seeing where you are (the level above) and what is inside
--- the highlighted note (the preview) while moving. Typing stays the main
--- way to move, since a level can hold hundreds of notes; that is also what
--- makes creating cheap -- the last row creates whatever was typed.
---
--- The same browser is the placer: with `opts.choose` it picks a note
--- instead of opening one (where to move, clone or create something).
---
--- `stack` is the trail of `{ note_id, title }` gone into so far (root when
--- empty). It is kept here rather than asking the server for "the parent",
--- because that question has no single answer for a note cloned into
--- several parents; this way `<Left>` always retraces the path taken in. A
--- level with no `note_id` is queued: typed on the create row with
--- `<Right>`, created only by the final `<CR>`.

local M = {}

local NS = vim.api.nvim_create_namespace("rhizome.browser")

local HELP = {
  "type          filter this level",
  "Down / Up     move (also C-j / C-k, C-n / C-p)",
  "Right         go into the note; on the last row, queue",
  "              the typed title as a new level",
  "Left          back out",
  "Enter         open the note, create, or choose",
  "M-a           show or hide archived notes",
  "C-r  rename      C-o  move      C-y  clone",
  "C-x  unlink      C-d  delete    C-a  archive",
  "Esc           close",
  "?             this help (on an empty prompt)",
}

local function notify(message, level)
  vim.notify("rhizome: " .. message, level or vim.log.levels.INFO)
end

--- Set on every open, so a colorscheme change between opens is picked up.
local function define_highlights()
  for name, link in pairs({
    RhizomeBrowseFolder = "Directory",
    RhizomeBrowseCount = "Comment",
    RhizomeBrowseArchived = "Comment",
    RhizomeBrowseMatch = "Special",
    RhizomeBrowseCreate = "DiagnosticOk",
    RhizomeBrowseHere = "Title",
    -- Not `CursorLine`: themes often give it the same background as a float,
    -- which makes the selection invisible here. `Visual` is meant to stand
    -- out against any background, and sets no foreground, so a note's own
    -- colour still shows on the selected row.
    RhizomeBrowseCursor = "Visual",
    -- The note the current level is, in the column above: marked, quieter.
    RhizomeBrowseTrail = "CursorLine",
    RhizomePath = "Comment",
  }) do
    vim.api.nvim_set_hl(0, name, { default = true, link = link })
  end
end

local function scratch(filetype)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  if filetype then
    pcall(vim.treesitter.start, buf, filetype)
  end
  return buf
end

--- `lines` cut to what fits in `rows` screen rows `width` columns wide once
--- wrapped, and whether anything was cut -- a cut leaves one row free for
--- the caller's "...". Counted by display width, so a line 'linebreak'
--- wraps a little early can still take one row more than counted.
function M.clip(lines, rows, width)
  local need, total = {}, 0
  for i, line in ipairs(lines) do
    need[i] = math.max(1, math.ceil(vim.fn.strdisplaywidth(line) / width))
    total = total + need[i]
  end
  if total <= rows then
    return lines, false
  end
  local out, room = {}, rows - 1
  for i, line in ipairs(lines) do
    if need[i] > room then
      if room > 0 then
        table.insert(out, vim.fn.strcharpart(line, 0, room * width))
      end
      break
    end
    table.insert(out, line)
    room = room - need[i]
  end
  return out, true
end

--- Open the browser.
---
--- `opts.start`: begin near this note, `opts.out` levels out from inside
--- it: 0 in its children, 1 (default) among its siblings with the cursor on
--- it, 2 among its parent's siblings with the cursor on the parent, ...
--- Root when omitted.
--- `opts.stack`/`opts.focus`: begin exactly there (a reopen).
--- `opts.choose = { verb, on_choose, on_cancel }` makes it the placer:
--- `on_choose(note_id)` fires once with the note picked -- `<CR>` on a note,
--- or on the "here" row above a level for the level itself -- or
--- `on_cancel()` if it is closed without one.
function M.open(opts)
  opts = opts or {}
  local rhizome = require("rhizome")
  local client = rhizome._client()
  if not client then
    return
  end
  if opts.start and not opts.stack then
    rhizome._request(client, "rhizome/children", { noteId = opts.start }, function(err, result)
      if err then
        notify("browse failed: " .. (err.message or vim.inspect(err)), vim.log.levels.ERROR)
        return
      end
      local stack = {}
      for _, t in ipairs(result.trail or {}) do
        table.insert(stack, { note_id = t.noteId, title = t.title })
      end
      local focus = opts.start
      local out = opts.out or 1
      if out == 0 then
        table.insert(stack, { note_id = opts.start, title = result.title or opts.start })
        focus = nil
      end
      -- Each level further out: the cursor on the ancestor just left, until root.
      for _ = 2, out do
        local up = table.remove(stack)
        if not up then
          break
        end
        focus = up.note_id
      end
      M.open(vim.tbl_extend("force", opts, { stack = stack, focus = focus, start = false }))
    end)
    return
  end

  define_highlights()
  local choose = opts.choose
  local stack = vim.deepcopy(opts.stack or {})
  local show_archived = opts.show_archived
  local origin = vim.api.nvim_get_current_win()

  -- Per-open caches, filled lazily: `kids[id]` a level's children,
  -- `texts[id]` a note's preview text. `render` draws from them and asks
  -- for whatever is missing; each reply draws again.
  local kids, texts, pending = {}, {}, {}
  local closed = false
  local selected = opts.focus and ("n:" .. opts.focus) or nil
  local help_shown = false
  local hidden = 0
  local rows, by_key = {}, {}
  local last_query = ""
  local render

  local function fetch(key, method, id, store, field)
    if pending[key] then
      return
    end
    pending[key] = true
    rhizome._request(client, method, { noteId = id }, function(err, result)
      pending[key] = nil
      if closed then
        return
      end
      -- `field`: keep just that part of the reply; nil: keep all of it.
      if err then
        store[id] = field and {} or { text = "(could not load: " .. (err.message or "error") .. ")" }
      elseif field then
        store[id] = result[field] or {}
      else
        store[id] = result or {}
      end
      render()
    end)
  end

  local function children_of(id)
    if not kids[id] then
      fetch("c:" .. id, "rhizome/children", id, kids, "children")
    end
    return kids[id]
  end

  -- Debounced: a preview is a round trip to Trilium, and holding <Down>
  -- would otherwise queue one for every note passed over.
  -- Only the latest request survives the pause (`token`).
  local preview_token = 0
  --- `{ text, tags }` for `id`, or nil while it loads.
  local function preview_of(id)
    if texts[id] or pending["t:" .. id] then
      return texts[id]
    end
    preview_token = preview_token + 1
    local token = preview_token
    vim.defer_fn(function()
      if token == preview_token and not closed and by_key[selected] and by_key[selected].note_id == id then
        fetch("t:" .. id, "rhizome/preview", id, texts)
      end
    end, 80)
  end

  local function here()
    for i = #stack, 1, -1 do
      if stack[i].note_id then
        return stack[i].note_id, stack[i].title
      end
    end
    return "root", "root"
  end

  -- Windows: the prompt across the top, three columns under it.
  local prompt_buf = scratch()
  vim.b[prompt_buf].completion = false
  local bufs = { parent = scratch(), current = scratch(), list = scratch(), text = scratch("markdown") }
  -- The preview window swaps between these two, so neither may be wiped
  -- when it is swapped out; `close` deletes them.
  vim.bo[bufs.list].bufhidden = "hide"
  vim.bo[bufs.text].bufhidden = "hide"
  local wins = {}

  local function layout()
    local width = math.max(math.min(vim.o.columns - 4, 160), 40)
    local height = math.max(math.min(vim.o.lines - vim.o.cmdheight - 4, 32), 8)
    local row = math.max(math.floor((vim.o.lines - height) / 2) - 1, 0)
    local col = math.max(math.floor((vim.o.columns - width) / 2), 0)
    local inner = width - 6
    local pw = math.floor(inner * 0.22)
    local cw = math.floor(inner * 0.33)
    local body = height - 5
    local base = { relative = "editor", border = "rounded", style = "minimal" }
    return {
      prompt = vim.tbl_extend("force", base, { row = row, col = col, width = width - 2, height = 1 }),
      parent = vim.tbl_extend("force", base, { row = row + 3, col = col, width = pw, height = body }),
      current = vim.tbl_extend("force", base, { row = row + 3, col = col + pw + 2, width = cw, height = body }),
      preview = vim.tbl_extend("force", base, {
        row = row + 3,
        col = col + pw + cw + 4,
        width = inner - pw - cw,
        height = body,
      }),
    }
  end

  local chosen = false
  local function close()
    if closed then
      return
    end
    closed = true
    if choose and not chosen and choose.on_cancel then
      vim.schedule(choose.on_cancel)
    end
    pcall(vim.api.nvim_del_augroup_by_name, "rhizome-browser")
    vim.cmd.stopinsert()
    for _, win in pairs(wins) do
      pcall(vim.api.nvim_win_close, win, true)
    end
    for _, buf in ipairs({ bufs.list, bufs.text }) do
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
    if vim.api.nvim_win_is_valid(origin) then
      vim.api.nvim_set_current_win(origin)
    end
  end

  local config = layout()
  for _, name in ipairs({ "parent", "current", "preview" }) do
    local buf = name == "preview" and bufs.list or bufs[name]
    wins[name] = vim.api.nvim_open_win(buf, false, vim.tbl_extend("force", config[name], { focusable = false }))
    -- The selection is an extmark (`mark_line`), not 'cursorline'.
    vim.wo[wins[name]].cursorline = false
    vim.wo[wins[name]].wrap = name == "preview"
    vim.wo[wins[name]].linebreak = true
  end
  wins.prompt = vim.api.nvim_open_win(prompt_buf, true, config.prompt)

  local function query()
    return vim.api.nvim_buf_get_lines(prompt_buf, 0, 1, false)[1] or ""
  end

  local function clear_query()
    last_query = ""
    vim.api.nvim_buf_set_lines(prompt_buf, 0, -1, false, { "" })
  end

  --- The middle column's rows for the level `stack` points at.
  local function build_rows()
    local out = {}
    local id, title = here()
    local queued = stack[#stack] and not stack[#stack].note_id
    if choose and not queued then
      -- Picks the level itself; `<CR>` on a note below picks that note.
      table.insert(out, {
        key = "here",
        kind = "here",
        text = ("-> %s here (%s)"):format(choose.verb, title),
        note_id = id,
      })
    end
    local list = queued and {} or children_of(id)
    local loading = list == nil
    hidden = 0
    local visible = {}
    for _, child in ipairs(list or {}) do
      if child.archived and not show_archived then
        hidden = hidden + 1
      else
        table.insert(visible, child)
      end
    end
    local typed = query()
    local positions
    if typed ~= "" and #visible > 0 then
      local result = vim.fn.matchfuzzypos(visible, typed, { key = "title" })
      visible, positions = result[1], result[2]
    elseif typed ~= "" then
      visible = {}
    end
    for i, child in ipairs(visible) do
      table.insert(out, {
        key = "n:" .. child.noteId,
        kind = "child",
        child = child,
        note_id = child.noteId,
        match = positions and positions[i],
      })
    end
    if loading then
      table.insert(out, { key = "loading", kind = "info", text = "loading..." })
    end
    if not choose then
      table.insert(out, {
        key = "create",
        kind = "create",
        text = typed == "" and "+ type a title to create a note here" or ("+ create '%s' here"):format(typed),
      })
    end
    return out
  end

  --- `child` drawn as one line into `buf` at `lnum`: title coloured by its
  --- `#color`, as a folder, or dimmed when archived; counts and markers
  --- dimmed after it; matched letters on top. Priorities above treesitter's
  --- 100, for the preview, where children sit under the markdown text.
  local function draw_child(buf, lnum, child, match)
    local line = child.title
    local marks = {}
    local title_hl = child.archived and "RhizomeBrowseArchived"
      or require("rhizome.links").color_group(child.color)
      or ((child.childCount or 0) > 0 and "RhizomeBrowseFolder")
      or nil
    if title_hl then
      table.insert(marks, { 0, #line, title_hl, 110 })
    end
    local suffix = ""
    if (child.childCount or 0) > 0 then
      suffix = suffix .. ("  %d"):format(child.childCount)
    end
    if (child.cloneCount or 0) > 1 then
      suffix = suffix .. "  clone"
    end
    if child.archived then
      suffix = suffix .. "  archived"
    end
    if suffix ~= "" then
      table.insert(marks, { #line, #line + #suffix, "RhizomeBrowseCount", 110 })
    end
    for _, char in ipairs(match or {}) do
      local start = vim.str_byteindex(line, "utf-32", char)
      local stop = vim.str_byteindex(line, "utf-32", char + 1)
      table.insert(marks, { start, stop, "RhizomeBrowseMatch", 120 })
    end
    return line .. suffix, function()
      for _, m in ipairs(marks) do
        vim.api.nvim_buf_set_extmark(buf, NS, lnum, m[1], { end_col = m[2], hl_group = m[3], priority = m[4] })
      end
    end
  end

  --- Fill `buf` with `children` (or a single dim `message`), cursor on `focus`.
  local function draw_list(buf, children, focus)
    local lines, painters, cursor = {}, {}, 1
    for i, child in ipairs(children or {}) do
      local line, paint = draw_child(buf, i - 1, child)
      lines[i], painters[i] = line, paint
      if child.noteId == focus then
        cursor = i
      end
    end
    vim.api.nvim_buf_clear_namespace(buf, NS, 0, -1)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, #lines > 0 and lines or { "" })
    for _, paint in ipairs(painters) do
      paint()
    end
    return cursor
  end

  local function draw_message(buf, message)
    vim.api.nvim_buf_clear_namespace(buf, NS, 0, -1)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, type(message) == "table" and message or { message })
    vim.api.nvim_buf_set_extmark(buf, NS, 0, 0, { end_row = vim.api.nvim_buf_line_count(buf), hl_group = "Comment" })
  end

  local function set_cursor(win, lnum)
    pcall(vim.api.nvim_win_set_cursor, win, { lnum, 0 })
  end

  --- Highlight line `lnum` of the buffer in `win` as selected with `group`,
  --- and scroll it into view.
  local function mark_line(win, lnum, group)
    local buf = vim.api.nvim_win_get_buf(win)
    vim.api.nvim_buf_set_extmark(buf, NS, lnum - 1, 0, { line_hl_group = group, priority = 5 })
    set_cursor(win, lnum)
  end

  local function draw_preview(row)
    local win = wins.preview
    local function show(buf, title)
      vim.api.nvim_win_set_buf(win, buf)
      vim.wo[win].cursorline = false
      vim.wo[win].wrap = true
      vim.api.nvim_win_set_config(win, { title = " " .. (title or "") .. " " })
    end
    if help_shown then
      show(bufs.list, "keys")
      vim.api.nvim_buf_clear_namespace(bufs.list, NS, 0, -1)
      vim.api.nvim_buf_set_lines(bufs.list, 0, -1, false, HELP)
      return
    end
    if not row or not row.note_id or row.kind == "here" then
      show(bufs.list)
      draw_message(bufs.list, "")
      return
    end
    -- Its tags, its text, then the notes inside it (if any) under a dim
    -- header. The text is cut short so the notes inside stay in view.
    local child = row.child or {}
    local buf = bufs.text
    show(buf, child.title)
    local preview = preview_of(row.note_id)
    local text = preview and preview.text or "loading..."
    local tags = preview and preview.tags or {}
    local list = (child.childCount or 0) > 0 and (children_of(row.note_id) or {}) or {}

    local lines, dim = {}, {}
    if #tags > 0 then
      table.insert(lines, table.concat(tags, "  "))
      dim[#lines] = true
    end
    local body = vim.trim(text) == "" and {} or vim.split(text, "\n", { plain = true })
    local cut = false
    if #list > 0 then
      local height = vim.api.nvim_win_get_height(win)
      -- Room for the tags, a blank line, the header and every child, but
      -- never less than half the column: a long list runs off instead.
      local rows = math.max(height - #lines - 2 - #list, math.floor(height / 2))
      body, cut = M.clip(body, rows, vim.api.nvim_win_get_width(win))
    end
    vim.list_extend(lines, body)
    if cut then
      table.insert(lines, "...")
      dim[#lines] = true
    end
    local header
    if #list > 0 then
      if #lines > 0 then
        table.insert(lines, "")
      end
      table.insert(lines, ("%d notes inside"):format(#list))
      header = #lines - 1
      dim[#lines] = true
    end
    local painters = {}
    for i, note in ipairs(list) do
      local line, paint = draw_child(buf, header + i, note)
      table.insert(lines, line)
      painters[i] = paint
    end
    vim.api.nvim_buf_clear_namespace(buf, NS, 0, -1)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    for lnum in pairs(dim) do
      vim.api.nvim_buf_set_extmark(buf, NS, lnum - 1, 0, { end_col = #lines[lnum], hl_group = "Comment", priority = 110 })
    end
    for _, paint in ipairs(painters) do
      paint()
    end
    set_cursor(win, 1)
  end

  local function draw()
    rows = build_rows()
    -- Keep the highlighted row across redraws; else the first match while
    -- typing, else the top.
    local index
    by_key = {}
    for i, row in ipairs(rows) do
      by_key[row.key] = row
      if row.key == selected then
        index = i
      end
    end
    if not index and query() ~= "" then
      for i, row in ipairs(rows) do
        if row.kind == "child" then
          index = i
          break
        end
      end
    end
    index = index or 1
    selected = rows[index].key

    local buf = bufs.current
    vim.api.nvim_buf_clear_namespace(buf, NS, 0, -1)
    local lines, painters = {}, {}
    for i, row in ipairs(rows) do
      if row.kind == "child" then
        lines[i], painters[i] = draw_child(buf, i - 1, row.child, row.match)
      else
        lines[i] = row.text
      end
    end
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    for i, row in ipairs(rows) do
      if painters[i] then
        painters[i]()
      else
        local group = ({ here = "RhizomeBrowseHere", create = "RhizomeBrowseCreate", info = "Comment" })[row.kind]
        if row.kind == "create" and query() == "" then
          group = "Comment"
        end
        vim.api.nvim_buf_set_extmark(buf, NS, i - 1, 0, { end_col = #row.text, hl_group = group })
      end
    end
    mark_line(wins.current, index, "RhizomeBrowseCursor")

    -- The level above, the note this level is marked in it.
    if #stack == 0 then
      draw_message(bufs.parent, "")
    else
      local above = #stack == 1 and "root" or stack[#stack - 1].note_id
      local list = above and children_of(above)
      if list then
        mark_line(wins.parent, draw_list(bufs.parent, list, stack[#stack].note_id), "RhizomeBrowseTrail")
      else
        draw_message(bufs.parent, above and "loading..." or "")
      end
    end

    draw_preview(rows[index])

    local crumbs = { { " ", "FloatTitle" } }
    for i, level in ipairs(stack) do
      local last = i == #stack
      table.insert(crumbs, {
        (level.note_id and "" or "+") .. level.title,
        last and "FloatTitle" or "RhizomePath",
      })
      table.insert(crumbs, { last and " " or " > ", last and "FloatTitle" or "RhizomePath" })
    end
    if #stack == 0 then
      table.insert(crumbs, { "root ", "FloatTitle" })
    end
    if choose then
      table.insert(crumbs, 2, { choose.verb .. ": pick where  ", "RhizomeBrowsePinned" })
    end
    vim.api.nvim_win_set_config(wins.prompt, { title = crumbs })
    vim.api.nvim_win_set_config(wins.current, {
      footer = (hidden > 0 and (" %d archived hidden  "):format(hidden) or " ") .. "? keys ",
      footer_pos = "right",
    })
  end

  local rendering, again = false, false
  render = function()
    if closed then
      return
    end
    if rendering then
      again = true
      return
    end
    rendering = true
    repeat
      again = false
      draw()
    until not again or closed
    rendering = false
  end

  --- After moving in or out: focus `focus` (the note just left), else -- in
  --- the placer -- the row that picks the level just entered.
  local function go(focus)
    selected = focus and ("n:" .. focus) or (choose and "here" or nil)
    help_shown = false
    clear_query()
    render()
  end

  local function move(delta)
    local index = 1
    for i, row in ipairs(rows) do
      if row.key == selected then
        index = i
      end
    end
    index = math.max(1, math.min(#rows, index + delta))
    selected = rows[index].key
    render()
  end

  local function current()
    return by_key[selected]
  end

  local function reopen_with(focus)
    return function()
      M.open({
        stack = stack,
        focus = focus,
        show_archived = show_archived,
        mods = opts.mods,
        choose = choose,
      })
    end
  end

  --- A key acting on the highlighted note: close, run `fn(row, parent_id,
  --- reopen)`, and `reopen` lands back on this level.
  local function verb(fn)
    return function()
      local row = current()
      if not (row and row.kind == "child") then
        return
      end
      local parent_id = here()
      local reopen = reopen_with(row.note_id)
      close()
      -- Deferred a tick so prompts land in the window the browser left.
      vim.schedule(function()
        fn(row, parent_id, reopen)
      end)
    end
  end

  --- Catch up with what was typed. `TextChangedI` only fires once no keys
  --- are pending, so a key typed hard on the heels of the query (or queued
  --- with it) would otherwise act on the rows from before it.
  local function sync()
    if query() ~= last_query then
      last_query = query()
      selected = nil
      help_shown = false
      render()
    end
  end

  local keys = {}
  local function map(lhs, fn)
    for _, key in ipairs(type(lhs) == "table" and lhs or { lhs }) do
      keys[key] = function()
        sync()
        fn()
      end
    end
  end

  map({ "<Down>", "<C-j>", "<C-n>" }, function()
    move(1)
  end)
  map({ "<Up>", "<C-k>", "<C-p>" }, function()
    move(-1)
  end)
  map({ "<Esc>", "<C-c>" }, close)
  map("<Right>", function()
    local row, typed = current(), query()
    if row and row.kind == "child" then
      table.insert(stack, { note_id = row.note_id, title = row.child.title })
    elseif row and row.kind == "create" and typed ~= "" then
      table.insert(stack, { title = typed })
    else
      return
    end
    go()
  end)
  map("<Left>", function()
    local left = table.remove(stack)
    if left then
      go(left.note_id)
    end
  end)
  map("<M-a>", function()
    show_archived = not show_archived
    render()
  end)
  map("?", function()
    if query() ~= "" then
      vim.api.nvim_feedkeys("?", "n", false)
      return
    end
    help_shown = not help_shown
    render()
  end)
  map("<CR>", function()
    local row, typed = current(), query()
    if not row or row.kind == "info" then
      return
    end
    if choose then
      if row.kind ~= "here" and row.kind ~= "child" then
        return
      end
      chosen = true
      close()
      choose.on_choose(row.note_id)
      return
    end
    if row.kind == "child" then
      close()
      rhizome.open(row.note_id, { mods = opts.mods })
      return
    end
    if row.kind == "create" and typed ~= "" then
      local titles = {}
      for _, level in ipairs(stack) do
        if not level.note_id then
          table.insert(titles, level.title)
        end
      end
      table.insert(titles, typed)
      local parent = here()
      close()
      rhizome._create_chain(parent, titles, function(created)
        rhizome.open(created.noteId, { mods = opts.mods })
      end)
    end
  end)

  if not choose then
    map("<C-r>", verb(function(row, _, reopen)
      local title = vim.fn.input({ prompt = "Rename to: ", default = row.child.title })
      if title ~= "" and title ~= row.child.title then
        rhizome.rename_note(row.note_id, title, reopen)
      else
        reopen()
      end
    end))
    map("<C-o>", verb(function(row, parent_id, reopen)
      rhizome.pick_destination("move", function(target_id)
        rhizome.move_note_to(row.note_id, parent_id, target_id, reopen)
      end, row.note_id)
    end))
    map("<C-y>", verb(function(row, _, reopen)
      rhizome.pick_destination("clone", function(target_id)
        rhizome.clone_note_to(row.note_id, target_id, reopen)
      end, row.note_id)
    end))
    map("<C-x>", verb(function(row, parent_id, reopen)
      rhizome.unlink_note_from(row.note_id, parent_id, reopen)
    end))
    map("<C-d>", verb(function(row, _, reopen)
      -- One keystroke from <C-f>, so unlike `:Rhizome delete` it asks.
      if vim.fn.confirm(("Delete '%s' everywhere?"):format(row.child.title), "&Delete\n&Cancel", 2) == 1 then
        rhizome.delete_note(row.note_id, reopen)
      else
        reopen()
      end
    end))
    map("<C-a>", verb(function(row, _, reopen)
      (row.child.archived and rhizome.unarchive_note or rhizome.archive_note)(row.note_id, reopen)
    end))
  end

  for lhs, fn in pairs(keys) do
    vim.keymap.set("i", lhs, fn, { buffer = prompt_buf, nowait = true })
  end
  vim.keymap.set("n", "<Esc>", close, { buffer = prompt_buf, nowait = true })
  vim.keymap.set("n", "q", close, { buffer = prompt_buf, nowait = true })

  local group = vim.api.nvim_create_augroup("rhizome-browser", { clear = true })
  vim.api.nvim_create_autocmd({ "TextChangedI", "TextChanged" }, {
    group = group,
    buffer = prompt_buf,
    -- A new query starts from its best match, not wherever the cursor was.
    -- Only on a real change (see `sync`): clearing the prompt on a level
    -- change fires this too, after the note just left was focused.
    callback = sync,
  })
  -- Focus moving anywhere else (a mouse click, `<C-w>`) closes it: the
  -- columns cannot be focused, so there is nothing to come back to.
  vim.api.nvim_create_autocmd("WinLeave", {
    group = group,
    buffer = prompt_buf,
    callback = function()
      vim.schedule(close)
    end,
  })
  vim.api.nvim_create_autocmd("VimResized", {
    group = group,
    callback = function()
      local c = layout()
      for name, win in pairs(wins) do
        -- `style` only applies when a window is created.
        c[name].style = nil
        pcall(vim.api.nvim_win_set_config, win, c[name])
      end
    end,
  })

  render()
  vim.cmd.startinsert()
end

return M
