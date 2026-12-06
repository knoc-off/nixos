--- Drives the note browser (`rhizome.browser`) with real keys against a
--- fake, in-process server. Run from the plugin root:
---
---   nvim --headless -u NORC --cmd "set rtp^=$PWD" \
---     -c "luafile tests/browse.lua" -c "cquit 1"
---
--- (not `-l`: script mode has no typeahead for the prompt to read. The test
--- quits by itself on success, so reaching `cquit` means it threw.)
---
--- The fake answers synchronously, so a whole key sequence can be queued at
--- once and read like typing. What is checked is what the keys are for:
--- `<Right>` goes in, `<Left>` backs out onto the note it left, a path of
--- new notes is created only by the final `<CR>`, and the placer hands back
--- the note picked (or nothing, when closed).

local tree = {
  root = { { noteId = "way", title = "Waystone" }, { noteId = "jou", title = "Journal" } },
  way = { { noteId = "peo", title = "People" }, { noteId = "pro", title = "Projects" } },
  peo = {
    { noteId = "john", title = "John Doe", color = "#ff8800" },
    { noteId = "ali", title = "Alice Smith" },
    { noteId = "old", title = "Old Friend", archived = true },
  },
}
local titles = { root = "root", way = "Waystone", peo = "People", john = "John Doe", ali = "Alice Smith" }
local parent = {}
for id, children in pairs(tree) do
  for _, child in ipairs(children) do
    parent[child.noteId] = id
    child.childCount = tree[child.noteId] and #tree[child.noteId] or 0
  end
end
local created, opened, contents = {}, {}, {}
--- Deletes and moves the server was asked for, as "delete new1", "move x to y".
local changed = {}

local function serve(method, params)
  if method == "initialize" then
    return { capabilities = {} }
  elseif method == "rhizome/children" then
    local trail, at = {}, parent[params.noteId]
    while at and at ~= "root" do
      table.insert(trail, 1, { noteId = at, title = titles[at] })
      at = parent[at]
    end
    return { title = titles[params.noteId], trail = trail, children = tree[params.noteId] or {} }
  elseif method == "rhizome/preview" then
    return { text = "body of " .. params.noteId, tags = params.noteId == "peo" and { "#kind=group", "~owner=John Doe" } or {} }
  elseif method == "rhizome/inbox" then
    return { noteId = "inbox" }
  elseif method == "rhizome/create" then
    local id = "new" .. (#created + 1)
    table.insert(created, params.parentNoteId .. "/" .. params.title)
    contents[#created] = params.content
    titles[id] = params.title
    return { noteId = id, title = params.title, path = {} }
  elseif method == "rhizome/delete" or method == "rhizome/move" then
    table.insert(changed, method:sub(9) .. " " .. params.noteId .. (params.toParentNoteId and " to " .. params.toParentNoteId or ""))
    return { noteId = params.noteId, title = titles[params.noteId] }
  elseif method == "rhizome/open" then
    table.insert(opened, params.noteId)
    return {
      noteId = params.noteId,
      title = titles[params.noteId],
      path = { "Somewhere" },
      blobId = "b",
      buffer = "body of " .. params.noteId,
      noteType = "text",
      mime = "text/html",
      readOnly = false,
    }
  end
end

-- The plugin only ever starts its server through `vim.lsp.start`, so swapping
-- the command there is the one seam a fake needs.
local start = vim.lsp.start
vim.lsp.start = function(config, opts)
  config.cmd = function()
    return {
      request = function(method, params, callback)
        callback(nil, serve(method, params))
        return true, 1
      end,
      notify = function()
        return true
      end,
      is_closing = function()
        return false
      end,
      terminate = function() end,
    }
  end
  return start(config, opts)
end

local warnings = {}
vim.notify = function(message, level)
  if (level or 0) >= vim.log.levels.WARN then
    table.insert(warnings, message)
  end
end

local rhizome = require("rhizome")
rhizome.setup({ url = "http://fake.invalid", token = "fake" })

local failures = 0
local function eq(got, want, label)
  if not vim.deep_equal(got, want) then
    failures = failures + 1
    print(("FAIL %s: got %s, want %s"):format(label, vim.inspect(got), vim.inspect(want)))
  end
end

local function floats()
  return vim.tbl_filter(function(win)
    return vim.api.nvim_win_get_config(win).relative ~= ""
  end, vim.api.nvim_list_wins())
end

--- Every line shown in the browser's windows, joined.
local function shown()
  local out = {}
  for _, win in ipairs(floats()) do
    vim.list_extend(out, vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false))
  end
  return table.concat(out, "\n")
end

--- Open the browser via `open` (default: at root), type `keys`, and return
--- once whatever it set off has landed. `keys` must close the browser:
--- typed keys only return once Insert mode ends (see `press`).
local function browse(keys, open)
  created, opened = {}, {}
  ;(open or function()
    rhizome.browse()
  end)()
  -- The browser's own `startinsert` only takes effect once this script has
  -- returned, which is after every key below has been read.
  vim.api.nvim_feedkeys(vim.keycode("i" .. keys), "xt!", false)
  vim.wait(200)
end

--- Press `key` in the open browser by calling its mapping, for checks made
--- while it stays open.
local function press(key)
  vim.fn.maparg(key, "i", false, true).callback()
  vim.wait(200)
end

browse("Way<Right>Peo<Right>John<CR>")
eq(opened, { "john" }, "<Right> twice, then <CR> opens the match")
eq(created, {}, "opening creates nothing")
eq(vim.wo.winbar, "%<%#RhizomePath#Somewhere > %*John Doe", "the opened note shows its path")
eq(#floats(), 0, "and the browser is gone")

browse("Way<Right>Peo<Right><Left><CR>")
eq(opened, { "peo" }, "<Left> lands on the note just left")

browse("Way<Right>Clients<Right>Acme<CR>")
eq(created, { "way/Clients", "new1/Acme" }, "a queued path is created top-down")
eq(opened, { "new2" }, "and its last note is opened")

browse("Way<Right>Clients<Right>Acme<Esc>")
eq(created, {}, "backing out of a queued path creates nothing")

browse("Way<Right><CR>")
-- People is already open from above, so this is a switch, not a fetch.
eq(vim.api.nvim_buf_get_name(0), "trilium://peo/People", "<CR> with nothing typed opens the first note")

browse("<CR>", function()
  rhizome.browse({ start = "ali" })
end)
eq(opened, { "ali" }, "starting at a note puts the cursor on it")

browse("<Left><CR>", function()
  rhizome.browse({ start = "ali" })
end)
-- People is already open, so `opened` stays empty: check the buffer.
eq(vim.api.nvim_buf_get_name(0), "trilium://peo/People", "and <Left> from there backs out onto its parent")

-- An unloaded note (`:bdelete`) has been closed on the server too, so
-- opening it again must fetch it again rather than show the empty buffer.
vim.cmd("bdelete! " .. vim.api.nvim_get_current_buf())
browse("Way<Right>Peo<Right><Left><CR>")
eq(opened, { "peo" }, "reopening an unloaded note fetches it again")
eq(vim.api.nvim_buf_get_lines(0, 0, -1, false), { "body of peo" }, "...and shows its text")

-- `:R browse` from a note opens inside it (`browse_out = 0`); a number
-- opens that many levels out, the cursor on the ancestor it came out of.
browse("<CR>", function()
  vim.cmd("R browse")
end)
eq(vim.api.nvim_buf_get_name(0), "trilium://john/John Doe", ":R browse opens inside the current note")
browse("<CR>", function()
  vim.cmd("R browse 2")
end)
eq(vim.api.nvim_buf_get_name(0), "trilium://peo/People", ":R browse 2 puts the cursor on its parent")
browse("<CR>", function()
  vim.cmd("R browse 9")
end)
eq(vim.api.nvim_buf_get_name(0), "trilium://way/Waystone", "...and stops at the top level")

-- The preview is fetched after a short pause on a note.
rhizome.browse({ start = "ali" })
vim.wait(200)
eq(shown():find("body of ali", 1, true) ~= nil, true, "a note without children previews its text")
eq(shown():find("John Doe", 1, true) ~= nil, true, "the middle column lists its level")
local coloured = false
for _, win in ipairs(floats()) do
  local marks = vim.api.nvim_buf_get_extmarks(vim.api.nvim_win_get_buf(win), -1, 0, -1, { details = true })
  for _, mark in ipairs(marks) do
    coloured = coloured or mark[4].hl_group == "RhizomeColorff8800"
  end
end
eq(coloured, true, "a note's #color colours its title")
--- Lines (1-based) of `win`'s buffer carrying `group` as a whole-line mark.
local function marked(group)
  local out = {}
  for _, win in ipairs(floats()) do
    local buf = vim.api.nvim_win_get_buf(win)
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buf, -1, 0, -1, { details = true })) do
      if mark[4].line_hl_group == group then
        table.insert(out, vim.api.nvim_buf_get_lines(buf, mark[2], mark[2] + 1, false)[1])
      end
    end
  end
  return out
end
eq(marked("RhizomeBrowseCursor"), { "Alice Smith" }, "the selected row is highlighted")
eq(marked("RhizomeBrowseTrail"), { "People  3" }, "...and the level it is in, in the column above")
local footers = table.concat(vim.tbl_map(function(win)
  local footer = vim.api.nvim_win_get_config(win).footer
  return type(footer) == "table" and footer[1][1] or tostring(footer or "")
end, floats()), "|")
eq(footers:find("1 archived hidden", 1, true) ~= nil, true, "archived notes are hidden and counted")
eq(shown():find("Old Friend", 1, true), nil, "...so not shown")
press("<M-a>")
eq(shown():find("Old Friend", 1, true) ~= nil, true, "<M-a> shows them")
press("?")
eq(shown():find("this help", 1, true) ~= nil, true, "? on an empty prompt shows the keys")
vim.cmd("doautocmd VimResized")
eq(#floats(), 4, "a resize keeps it open")
eq(shown():find("Waystone\nJournal", 1, true) == nil, true, "the left column is the level above, not root")
eq(shown():find("People  3\nProjects", 1, true) ~= nil, true, "...which lists People, with its count")
press("<Left>")
eq(
  shown():find("#kind=group  ~owner=John Doe\nbody of peo\n\n3 notes inside\nJohn Doe\nAlice Smith", 1, true) ~= nil,
  true,
  "a note with children previews its tags, its text, then them"
)

-- The text above a note's children is cut to fit, by wrapped screen rows.
local clip = require("rhizome.browser").clip
eq({ clip({ "a", "b" }, 2, 10) }, { { "a", "b" }, false }, "clip: what fits is kept whole")
eq({ clip({ "a", "b", "c" }, 2, 10) }, { { "a" }, true }, "clip: a cut leaves a row for '...'")
eq(
  { clip({ "a", ("x"):rep(25), "c" }, 3, 10) },
  { { "a", ("x"):rep(10) }, true },
  "clip: a wrapped line counts its rows and is cut mid-way"
)
press("<Esc>")
eq(#floats(), 0, "<Esc> closes it")

--- Place a note via `create_placed` from John Doe; returns what it created.
local function place(keys)
  local result = "nothing"
  browse(keys, function()
    rhizome.create_placed("Idea", "john", function(note)
      result = note.noteId
    end, function()
      result = "cancelled"
    end)
  end)
  return result
end
eq(place("<CR>"), "new1", "placing opens on the note being edited, so <CR> puts it under that note")
eq(created, { "john/Idea" }, "...which is where the cursor starts")
place("<Up><CR>")
eq(created, { "peo/Idea" }, "the row above the level picks the level itself")
place("Ali<CR>")
eq(created, { "ali/Idea" }, "typing finds any note at this level to place under")
place("<Left><Down><Down><Right><CR>")
eq(created, { "pro/Idea" }, "or anywhere, by browsing to it and picking it")
eq(place("<Esc>"), "cancelled", "closing the placer cancels")
eq(created, {}, "...and creates nothing")

-- From a link being typed: the note lands where the cursor was, and backing
-- out puts back what was typed (choosing the menu item had deleted it).
local buf = vim.api.nvim_create_buf(true, true)
vim.api.nvim_set_current_buf(buf)
local function typed_link(keys)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "ab" })
  vim.api.nvim_win_set_cursor(0, { 1, 1 })
  browse(keys, function()
    rhizome.create_placed_link("Idea", nil, buf)
  end)
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false)[1]
end
eq(typed_link("<CR>"), "a[[new1|Idea]]b", "a placed link is inserted where the cursor was")
eq(typed_link("<Esc>"), "a[[Ideab", "cancelling restores what was typed")

-- `:'<,'>R extract`/`split`: the selection becomes notes, linked in place.
--- Run `cmd` on `lines` after `select` (normal-mode keys, if any), place
--- with `keys` (default <CR>; false: no placer opens), and return the
--- buffer and each note's `title: content`.
local function on_selection(lines, select, cmd, keys)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  if select then
    vim.cmd.normal({ select .. "\27", bang = true })
  end
  contents = {}
  if keys == false then
    created = {}
    vim.cmd(cmd)
  else
    browse(keys or "<CR>", function()
      vim.cmd(cmd)
    end)
  end
  local notes = {}
  for i, path in ipairs(created) do
    table.insert(notes, path:match("/(.*)$") .. ": " .. tostring(contents[i]))
  end
  return vim.api.nvim_buf_get_lines(buf, 0, -1, false), notes
end
eq(
  { on_selection({ "we played Yokohama today" }, "gg0wwviw", "'<,'>R extract") },
  { { "we played [[new1|Yokohama]] today" }, { "Yokohama: nil" } },
  "extract: a word is the title of an empty note"
)
eq(
  { on_selection({ "- [ ] call Tom " }, "ggV", "'<,'>R extract") },
  { { "- [ ] [[new1|call Tom]] " }, { "call Tom: nil" } },
  "extract: a whole line is the title, without its markup"
)
eq(
  { on_selection({ "intro", "", "## Plan", "", "step one", "step two", "", "outro" }, nil, "3,7R extract") },
  { { "intro", "", "[[new1|Plan]]", "", "outro" }, { "Plan: step one\nstep two" } },
  "extract: lines under a heading become the body of a note titled by it"
)
eq(
  { on_selection({ "top", "", "# A", "a", "## sub", "```", "# not a heading", "```", "", "# B", "b" }, nil, "%R split") },
  {
    { "top", "", "[[new1|A]]", "", "[[new2|B]]" },
    { "A: a\n## sub\n```\n# not a heading\n```", "B: b" },
  },
  "split: each top-level section becomes a note"
)
-- From a note: the placer opens inside it, on the row that picks it.
buf = vim.fn.bufnr("trilium://peo/People")
vim.api.nvim_set_current_buf(buf)
on_selection({ "Carla" }, nil, "1R extract")
eq(created, { "peo/Carla" }, "extract from a note: <CR> puts it under that note")
on_selection({ "Carla" }, nil, "1R extract", "<Down><CR>")
eq(created, { "john/Carla" }, "...whose children are listed below that row")

-- `:R undo` reverses the last change to the tree, and only that.
local function undo()
  changed = {}
  vim.cmd("R undo")
  return { vim.api.nvim_buf_get_lines(buf, 0, -1, false), changed }
end
on_selection({ "Tom" }, nil, "1R extract")
eq(undo(), { { "Tom" }, { "delete new1" } }, ":R undo after extract deletes the note and puts the text back")
on_selection({ "Tom" }, nil, "1R extract")
vim.cmd.normal({ "u", bang = true })
eq(undo(), { { "Tom" }, { "delete new1" } }, "...or only deletes it once u put the text back")
rhizome.move_note_to("ali", "peo", "pro")
eq(undo(), { { "Tom" }, { "move ali to peo" } }, ":R undo moves a note back")
eq(undo(), { { "Tom" }, { "delete new1" } }, "...is not itself recorded, so the next undo goes further back")
eq(warnings, {}, "no warnings")

eq(
  { on_selection({ "```=html b1-x", "<p>x</p>", "```" }, nil, "2R extract", false) },
  { { "```=html b1-x", "<p>x</p>", "```" }, {} },
  "extract refuses to cut through a fence"
)
eq(#warnings, 1, "...and says so")
warnings = {}

-- `blink_sort` ahead of a score sort, chained the way blink chains its sorts.
local menu = {
  { label = "buffer word", score = 90 },
  { label = "create", client_name = "rhizome", sortText = "2", score = 99 },
  { label = "July 2024", client_name = "rhizome", sortText = "10001", score = 80 },
  { label = "date", client_name = "rhizome", sortText = "0", score = 10 },
  { label = "July plan", client_name = "rhizome", sortText = "10000", score = 20 },
}
table.sort(menu, function(a, b)
  local first = rhizome.blink_sort(a, b)
  if first ~= nil then
    return first
  end
  return a.score > b.score
end)
eq(
  vim.tbl_map(function(item)
    return item.label
  end, menu),
  { "date", "July plan", "July 2024", "create", "buffer word" },
  "blink_sort: the server's order whatever blink scored, ahead of other sources"
)

if failures > 0 then
  print(failures .. " failed")
  vim.cmd("cquit 1")
end
print("browse: ok")
vim.cmd("qall!")
