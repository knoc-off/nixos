--- Drives `:Rhizome browse` with real keys against a fake, in-process server.
--- Needs `mini.pick`; run from the plugin root with both on the runtimepath:
---
---   nvim --headless -u NORC --cmd "set rtp^=$PWD,<mini.nvim>" \
---     -c "luafile tests/browse.lua" -c "cquit 1"
---
--- (not `-l`: script mode has no typeahead for the picker to read. The test
--- quits by itself on success, so reaching `cquit` means it threw.)
---
--- The fake answers synchronously, so a whole key sequence can be queued at
--- once and the picker reads it like typing. What is checked is what the
--- keys are for: `<Right>` goes in, `<Left>` backs out onto the note it left,
--- and a path of new notes is created only by the final `<CR>`.

local tree = {
  root = { { noteId = "way", title = "Waystone" }, { noteId = "jou", title = "Journal" } },
  way = { { noteId = "peo", title = "People" }, { noteId = "pro", title = "Projects" } },
  peo = { { noteId = "john", title = "John Doe" }, { noteId = "ali", title = "Alice Smith" } },
}
local titles = { way = "Waystone", peo = "People", john = "John Doe" }
local created, opened = {}, {}

local function serve(method, params)
  if method == "initialize" then
    return { capabilities = {} }
  elseif method == "rhizome/children" then
    return { children = tree[params.noteId] or {} }
  elseif method == "rhizome/create" then
    local id = "new" .. (#created + 1)
    table.insert(created, params.parentNoteId .. "/" .. params.title)
    titles[id] = params.title
    return { noteId = id, title = params.title, path = {} }
  elseif method == "rhizome/open" then
    table.insert(opened, params.noteId)
    return {
      noteId = params.noteId,
      title = titles[params.noteId],
      path = { "Somewhere" },
      blobId = "b",
      buffer = "",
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

require("mini.pick").setup()
local rhizome = require("rhizome")
rhizome.setup({ url = "http://fake.invalid", token = "fake" })

local failures = 0
local function eq(got, want, label)
  if not vim.deep_equal(got, want) then
    failures = failures + 1
    print(("FAIL %s: got %s, want %s"):format(label, vim.inspect(got), vim.inspect(want)))
  end
end

--- Type `keys` into a browser opened at root; returns once it has closed and
--- whatever it set off has landed.
local function browse(keys)
  created, opened = {}, {}
  -- mini.pick sets its items a tick after it starts; keys queued any earlier
  -- would be read against an empty list.
  vim.api.nvim_create_autocmd("User", {
    pattern = "MiniPickStart",
    once = true,
    callback = function()
      vim.api.nvim_feedkeys(vim.keycode(keys), "t", false)
    end,
  })
  rhizome.browse()
  vim.wait(200)
end

browse("Way<Right>Peo<Right>John<CR>")
eq(opened, { "john" }, "<Right> twice, then <CR> opens the match")
eq(created, {}, "opening creates nothing")
eq(vim.wo.winbar, "%<%#RhizomePath#Somewhere > %*John Doe", "the opened note shows its path")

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

eq(warnings, {}, "no warnings (mini.pick warns when a mapping shadows a live built-in)")

if failures > 0 then
  print(failures .. " failed")
  vim.cmd("cquit 1")
end
print("browse: ok")
vim.cmd("qa!")
