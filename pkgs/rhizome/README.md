# rhizome

Trilium notes as Neovim buffers, over ETAPI, with honest lossy-by-exception
HTML/Markdown round-tripping.

## The problem

Trilium stores text notes as CKEditor HTML. There is no Markdown representation
that round-trips arbitrary CKEditor output: admonitions, nested lists in tables,
inline styles, sized images, math and relation links have no faithful Markdown
form. Making conversion generically lossless is the trap.

So the container is lossless and conversion is allowed to be incomplete, as long
as it is honest about what it could not handle.

## Core rule: transparent by proof

A note is an ordered list of blocks, each either:

- **transparent** — shown as editable Markdown
- **opaque** — shown as a verbatim HTML fence, never reinterpreted

A block is only transparent if the engine can *prove*, for that specific block,
that converting it to Markdown and back reproduces an equivalent DOM. Everything
else stays opaque.

This inverts the usual arrangement, where a converter tries its best and the
damage is found later or never. Here losslessness is a checked invariant on
every block on every open, and an incomplete rule set costs transparency rather
than content. The measured cost on Trilium's own User Guide is **6.4% of blocks
opaque**; the remaining 93.6% are editable prose.

Two consequences worth stating plainly:

- Adding a conversion rule can only ever move blocks *into* transparency. A
  wrong rule is caught by verification and the block stays opaque.
- The only content that can degrade is content the user actively edited and can
  see. Untouched blocks are re-emitted from their original bytes.

## Why not pandoc

The obvious design is to let pandoc's HTML reader do the segmenting: it emits
`RawBlock (Format "html")` for anything it cannot map, so the transparent/opaque
partition ought to come out for free from something with far better HTML
coverage than anything hand-rolled.

Measured against 274 real Trilium notes, that does not hold:

| Measurement | Result |
| --- | --- |
| `RawBlock` nodes emitted across 4 524 blocks | **0** |
| Notes losing DOM elements through HTML→MD→HTML | **111 / 274 (40.5%)** |
| Most common casualty | `<aside>` admonitions, in 88 notes |

Pandoc's HTML reader is *absorbing*, not *preserving*. It maps unknown elements
onto the nearest AST node and drops the wrapper and its attributes silently.
There is no partition to harvest.

Worse, the natural verification strategy — read both sides with pandoc and
compare ASTs — is blind to exactly this failure:

```
<aside class="admonition important"><p>hello world</p></aside>
```

reads to the *same* pandoc AST as a bare `<p>hello world</p>`, because the
reader drops the wrapper on both sides. A verifier built on it reports "no loss"
at the moment it destroys the admonition.

Hence `dom.rs`: rhizome keeps its own tree and compares that. The regression is
pinned by `dom::tests::dropping_an_admonition_wrapper_is_detected`.

Trilium itself reaches the same conclusion from the other direction — its
exporter (`services/export/markdown.ts`) is a curated Turndown rule set with
`keep([...])` and `outerHTML` fallbacks, not a general converter.

## Byte-identical writes

Re-serialising a parsed tree normalises attribute order, entity spelling and
whitespace. Doing that on save would rewrite every note on first open, make
every sync diff meaningless, and expand the blast radius of a bad rule from one
block to the whole vault.

So blocks are split at the level of the *source bytes* (`source.rs`), each block
keeps the exact substring it came from, and splicing is concatenation. Blocks
absent from the edit set go back unchanged.

Enforced by `every_note_splices_back_byte_identical`, which passes on 274/274
notes.

## Buffer format

Transparent blocks are plain Markdown. Opaque blocks are fenced and carry their
block id:

````markdown
Ordinary prose, edited as Markdown.

```=html b7-1a2b3c4d
<figure class="image"><img style="aspect-ratio:959/547;" src="x.png"></figure>
```
````

Fences rather than extmarks: extmarks do not survive a buffer reload, do not
survive being yanked into another buffer, and leave the user looking at content
they can see but cannot address. A fence is debuggable, survives a crash, folds
away, and doubles as the escape hatch for hand-editing the HTML.

Internal note references use wiki-link syntax, because CKEditor distinguishes a
reference link (which renders the target's title) from a plain link to the same
note, and Markdown link syntax cannot:

```markdown
See [[_help_KC1HB96bqqHX|Templates]] for details.
```

### Newlines and blank lines

Every newline you type inside a block is a hard line break: it round-trips to a
literal `<br>` in the note's HTML, and every `<br>` comes back as a real newline
in the buffer. This is what CKEditor's <kbd>Shift-Enter</kbd> produces, so a
soft break typed in the web UI and one typed in the editor are the same thing.
The one exception is inside a table cell, where a real newline would end the
cell's row: there a `<br>` stays literal `<br>` in the buffer, since Markdown
table rows are single-line.

Blank lines between blocks are preserved as written. CKEditor cannot represent
a run of empty paragraphs as content, so *N* blank lines in the buffer encode
as *N−1* invisible spacer blocks in the note; deleting or adding a blank line
adds or removes a spacer. An unedited note round-trips its blank lines
byte-for-byte.

Because every newline is load-bearing, a formatter or linter that reflows the
buffer will rewrite the note's HTML -- see the formatter caveat below.

### Lists

Plain lists and CKEditor's two-state todo list both edit as ordinary Markdown,
including nested lists, multi-paragraph items and CKEditor's per-`<li>`
bookkeeping id (`data-list-item-id`, which is not semantic and does not block
transparency):

```markdown
- [ ] unchecked
- [x] checked

  a continuation paragraph

  - [ ] a nested item
```

CKEditor's schema has no construct for a single list mixing plain bullets and
checkboxes (writing Trilium's own "any task item makes the whole list a
todo-list" form back would get silently normalised the next time the note is
opened in the web UI), so a mixed Markdown list is written back as two
adjacent lists instead, one plain and one todo, which is a shape CKEditor is
perfectly happy with:

```markdown
- a plain item
- [ ] a checked item
```

writes back as `<ul><li>a plain item</li></ul><ul class="todo-list">...`.

One shape genuinely has nowhere to go: an **ordered task list** (`1. [ ] a`).
`listType` is `bulleted | numbered | todo` -- mutually exclusive, so there is
no numbered todo list to write. It still saves safely: the surrounding list
stays a plain Markdown list and the checkbox itself is written out as literal
`[ ]`/`[x]` text instead of being dropped or left as invalid HTML, with an LSP
warning at the spot where it happened.

**A markdown formatter attached to the buffer can corrupt a note.** Note
buffers are `filetype = "markdown"`, so a formatter (prettierd) or linter
(markdownlint) wired to run on `markdown` reaches rhizome buffers too. Two
things break: it reindents or rewraps text *inside* `=html` fences, reformatting
the verbatim HTML they carry; and it reflows prose or collapses blank-line runs,
which -- because every newline round-trips to a `<br>` and blank lines encode
spacer blocks -- silently rewrites the note's HTML. Either turns a no-op save
into a real diff written back to Trilium. The plugin defends against this: with
`soft_wrap` (on by default) it sets the conform.nvim `disable_autoformat` flag
on each note buffer, and the NixOS module's `format_on_save`/lint hooks honour
it. If you wire up formatting yourself, gate it on that flag, or review a
fence's diff before saving if one looks unexpectedly large.

Two lists of the same *flavour* (`ul`/`ul`, `ol`/`ol`, or
`ul.todo-list`/`ul.todo-list`) with nothing between them would concatenate
into a single Markdown chunk when the buffer is re-split, so the second of
any such pair is held opaque instead -- otherwise an *unedited* save could
silently merge them. Lists of *different* flavours (a plain list next to a
todo list) don't need this: a merged chunk there is exactly the mixed-list
shape described above, so it splits straight back into both original lists
losslessly. This is rare enough in practice that a more permissive fix for
the same-flavour case (grouping adjacent lists into one block, so both stay
editable) has been deferred pending real usage data; `rhizome spike <vault>`
reports the count as `ambiguous`.

## Concurrency

ETAPI exposes no `ETag` and honours no `If-Match`; `PUT /notes/:id/content` is
unconditional last-write-wins. Optimistic concurrency is therefore only
available client-side: rhizome compares `blobId` before writing and prompts,
which converts silent clobbering into a decision. A narrow race remains and
cannot be closed from this side of the protocol.

`POST /notes/:id/revision` *is* unconditional, unlike Trilium's automatic
`saveRevisionIfNeeded` (debounced by `revisionSnapshotTimeInterval`, and so not
dependable as a safety net). rhizome forces one snapshot per note per session
before its first write, so recovery does not depend on rhizome being correct.

## Layout

| Path | Role |
| --- | --- |
| `crates/rhizome-core/src/dom.rs` | Canonical DOM, normalisation, equivalence |
| `crates/rhizome-core/src/source.rs` | Byte-exact top-level block splitting |
| `crates/rhizome-core/src/convert/` | HTML↔Markdown rules |
| `crates/rhizome-core/src/segment.rs` | Segment list, verification, splice |
| `crates/rhizome-core/src/buffer.rs` | Buffer text render/parse |
| `crates/rhizome-etapi/` | Blocking ETAPI client |
| `crates/rhizomed/` | CLI + LSP server |
| `lua/rhizome/` | Neovim plugin |

## Usage

```vim
lua require("rhizome").setup({ url = "https://trilium.example", token_cmd = { "pass", "trilium/etapi" } })
:Rhizome                " pick a note
:Rhizome open <noteId>  " open one directly
:Rhizome search <query>
:Rhizome browse         " walk the tree inside this note: type, <Right> in, <Left> out, ? for keys
:Rhizome browse ..      " ...among its siblings (2, 3, ...: that many levels out)
:Rhizome browse /       " ...from root
:Rhizome new <title>    " create a note, picking where it goes
:Rhizome move           " move the current note to a different parent
```

`:R` is the same command, shorter (`:r` is Vim's `:read`). `g?` in a note
lists what can be typed there and every verb; `?` in the browser lists its
keys. A note's window shows where the note lives (`Waystone > People > John
Doe`) in its winbar.

`:w` writes back. On a `blobId` mismatch you are asked before anything is
overwritten. `:checkhealth rhizome` diagnoses configuration and connectivity.

The engine speaks LSP over stdio, so completion on `[[`, hover, goto-definition,
document symbols and diagnostics come from Neovim's built-in LSP client with no
extra plugin code.

`:Rhizome pick`/`:Rhizome search` are flat, fuzzy-matched over every note's
title and path -- fastest when you roughly know what you're looking for.
`:Rhizome browse` is the complement: Trilium's own tree in three columns --
the level above, the level you are in, and a preview of the highlighted
note (its labels and relations, its text -- cut short when notes inside it
follow -- then those notes) -- with a
prompt on top. It opens on the current note, the cursor on it (at root
outside a note). Typing filters the level you are in.

| Key | Does |
| --- | --- |
| `<Down>`/`<Up>` | move (also `<C-j>`/`<C-k>`, `<C-n>`/`<C-p>`) |
| `<Right>` | go into the highlighted note |
| `<Left>` | back out one level, onto the note you just left |
| `<CR>` | open the highlighted note |
| `<Esc>` | close |
| `?` | list every key (on an empty prompt) |

Notes with notes inside are drawn like directories, with their count; a
note's `#color` label colours it, here and in links, as it does in Trilium.

The last row of every level creates a note there from whatever you have
typed, so creating is the same motion as navigating: go to where the note
belongs, type its title, `<CR>`. `<Right>` on that row queues the title as a
level instead, so a whole path can be typed before any of it exists --
`Clients<Right>Acme<CR>` makes Clients and Acme under it, and nothing is
created until that last `<CR>`. The title bar shows where you are, queued
levels marked `+`.

The same browser places notes. `:Rhizome new <title>`, and "+ Create '...'..."
in the `[[` menu, open it on the note you are editing: `<CR>` on a note puts
the new one under it, `<CR>` on the "create here" row above a level puts it
in that level. Closing it creates nothing, and from `[[` puts back what you
had typed.

A note cloned into more than one place is shown under every parent that has
it, marked `clone` rather than picked arbitrarily -- Trilium's tree is a
DAG, not a strict hierarchy, and the browser does not pretend otherwise. The
trail is kept client-side rather than asking the server for "the parent",
since that question has no single answer for a clone. `:Rhizome browse
<noteId>` starts inside any note. `#archived` notes are hidden by default,
matching Trilium's own tree; the footer counts them and `<M-a>` shows them.

Every mutation -- `:Rhizome move`, `clone`, `unlink`, `delete`, `archive`,
`unarchive` -- acts on the current buffer's note, and each also has a key in
the browser that acts on the highlighted note and returns to the same level:
`<C-r>` rename, `<C-o>` move, `<C-y>` clone, `<C-x>` unlink from this parent,
`<C-a>` archive or unarchive, `<C-d>` delete. `move`/`clone` place the note
the same way new notes are placed, starting next to it. `move`/`unlink` ask which parent to act
relative to only when the note is a clone with more than one; a single
parent is used without asking. `delete` removes a note everywhere (every
clone at once). `:Rhizome delete` does not prompt; `<C-d>` in the browser
does, being one slip from the scroll keys. Either way it is
soft on Trilium's side (`:Rhizome reindex` will not bring it back, but
Trilium's own trash/undelete will, until erase runs). `unlink` refuses
instead of prompting when it would remove a note's last placement, since
ETAPI would otherwise delete the note outright; use `delete` when that is
actually what you want.

### From a selection

Select text, then `:'<,'>R <verb>` (`:` in visual mode fills in `'<,'>`):

- `extract` makes the selection a note and puts a link to it in its place.
  Text on one line -- a word, or a whole line without its `#`/`-`/`1.` --
  becomes the new note's title. Several lines become its text, titled by the
  first line if it is a heading (which then leaves the text), else by what
  you type. The placer opens inside this note: `<CR>` puts it under this
  one, and its children are listed below to put it under one of them.
- `split` makes each section under the selection's top-level headings a note
  (the heading its title), all placed under the one note you pick, each
  replaced by a link. Text before the first heading stays.
- `link` searches for the selected text and replaces it with a link to the
  note you pick.

Several lines are always taken as whole lines. A selection that starts or
ends inside a fence is refused, and if the selected text changed while you
were picking, the note is still made but the text is left alone.
A link alone on a line is what `collapse` inlines, so collapsing a note
shows extracted sections back in place.

### Undo

`u` only undoes buffer text; a note created, moved or renamed is already
changed in Trilium. `:Rhizome undo` reverses the last such change made this
session, then the one before, and so on: it deletes notes created (by
`extract`/`split` putting the selected text back too, if the links are still
where they were put), moves a note back, unclones, reclones, renames back,
unarchives. A delete is not undone from here: restore it from Trilium's
Recent changes.

### Collapsing

`:Rhizome collapse` opens a scratch copy of the current note in which every
link that stands alone on a line is replaced by the note it points at,
wrapped in `<Title>` ... `</Title>`. Links inside a sentence are left as
links. The copy is not a note and cannot be saved back.

On its own it goes one level deep: links inside the inlined notes stay
links. `:Rhizome collapse deep` follows them. Each further level inlines the
links of the notes before it the same way, and lists the notes that mention
them in a `<mentioned-in>` block after their body -- so from a note linking
a person you get the person, then every note about them, then what those
link and who mentions those. `deep` is three levels; `:Rhizome collapse 5`
picks another depth.

That grows fast, so three things bound it: the depth, a note appearing only
once (under the note it was first reached from, which is also what stops two
notes linking each other from looping), and a ceiling of 50 notes. Levels
are filled nearest first, so it is the far end that is dropped, and the
message says so when the ceiling was hit.

### Metadata

Title, labels and relations are not part of a note's content, so they are
edited in a separate pop-out rather than spliced into the buffer. Putting
them inline would place lines in the buffer with no corresponding block in
the note, which is precisely what the byte-identity guarantee rests on not
happening.

```vim
:Rhizome meta          " open the pop-out; :w applies it, q closes it
:Rhizome rename New title
```

The pop-out is YAML -- `title`, then `labels:` and `relations:` sections,
always present even when empty so there is somewhere for completion to
anchor to -- attached to the same LSP client as note buffers. `marked-yaml`
never resolves a scalar's type, so `draft: yes` round-trips as the string
`"yes"`, not a boolean; quoting a value is only ever a YAML-syntax concern,
never needed to stop coercion. A name with no value is a bare label
(`todo:`); a name repeated as a YAML list gives it several values; a value
that needs `inheritable: true` is written as `{value: x, inheritable: true}`.
`g?` opens this reference along with the label/relation definitions and
vocabulary actually in scope for the note being edited.

Completion on a name suggests every `label:`/`relation:` definition in scope
plus every name seen anywhere else in the vault; completion on a value offers
values observed for that name, or for a relation, notes already used for that
same name (nothing typed yet) or a note search (once something is). All of
this works the same on a multivalued name's own list items as it does on a
single `name: value` line. Hover shows a name's definition or a relation's
target note, on a list item the same as a bare value. Every resolvable
relation value gets its target's title as an inlay hint, so a value never has
to be looked up by eye. Diagnostics catch invalid YAML and values that
violate a definition's type or single/multi constraint, anchored at the
actual line the offending value is on. `gf`/`gd` on a relation's value --
list item or not -- closes the float and jumps straight to that note. A code
action offers "convert to list" on a single-valued name (to add a second
value without hand-restructuring the YAML) and "create note" on a relation
value that does not resolve to one. `:w` diffs the edited text against the
live note and issues only the ETAPI calls needed to close the gap.

### On NixOS

The nixvim module wires the plugin to its own engine build, so the binary is
never expected on `$PATH`:

```nix
imports = [ ../plugins/rhizome/module.nix ];
plugins.rhizome = {
  enable = true;
  url = "https://trilium.example.com";
  tokenEnv = "RHIZOME_TOKEN";
};
```

The token is named, not embedded. How that variable gets into the environment is
deliberately outside the editor's configuration -- sops, direnv, a password
manager, or a plain `export` all work, and none of them become a dependency of
the nixvim build. Never set `token` to a literal: the Nix store is
world-readable.

On a host using `modules/shell.nix`, declaring the secret is enough, since every
`shell_environment/` secret is exported automatically:

```nix
sops.secrets."shell_environment/RHIZOME_TOKEN" = { mode = "0644"; };
```

`:checkhealth rhizome` reports which variable it looked at and whether the
server accepted the token.

## Auditing a vault

Before trusting the write path with a vault, point the tooling at its note HTML:

```console
$ rhizome spike ./notes          # how much is editable as prose, and what is not
$ rhizome check ./notes          # assert every note splices back byte-identical
$ rhizome diff  ./notes          # show blocks where a rule claimed a block and got it wrong
$ rhizome roundtrip ./note.html  # trace one note through render → parse
$ rhizome doctor                 # check the server is reachable and the token works
```

`spike` ranks the constructs keeping blocks opaque, which is the list of rules
worth writing next.

## Tests

```console
$ cargo test --workspace
$ RHIZOME_CORPUS=…/apps/server/src/assets/doc_notes/en cargo test -p rhizome-core
```

The corpus tests run against real Trilium note HTML and are skipped when
`RHIZOME_CORPUS` is unset. They assert byte-identical splicing, buffer
round-tripping, and that transparency has not regressed below 96%.

## Status

Read and write paths work against real notes. Text notes are editable as
Markdown, code notes as plain text, and every other type opens read-only.

Beyond editing, the LSP surface covers navigation: goto-definition and `gf`
on a `[[noteId|Title]]`, references for backlinks (backed by Trilium's own
`~internalLink` relation, not a text search), workspace-symbol search, folding
and diagnostics driven by the server rather than a hand-maintained regex, and
hover with a short content preview of the linked note. None of these bind a
key of their own -- they use whatever your Neovim config already wires up to
the standard LSP methods (`vim.lsp.buf.definition`, `references`, `hover`,
...). `[[noteId|Title]]` links render with the note's *current* title as
virtual text; the text stored in the link is display-only and Trilium itself
overwrites it on every render, so rhizome never rewrites it either. A link's
target is not always a bare noteId -- Trilium sometimes writes a full notePath
(`ancestor/ancestor/id`) instead, even linking the same note both ways from
different pages of its own User Guide. Every navigation and completion
feature resolves the path down to its target note, so this is transparent;
a code action, "Simplify link target", is offered to rewrite the path down to
a bare id in the buffer, but this is opt-in, since the path form is not
actually broken. `:Rhizome` is a single dispatcher (`:Rhizome today`,
`:Rhizome new <title>`, `:Rhizome actions` to browse); `:wq` blocks until a
pending save is confirmed so quitting cannot outrun the write.

`[[` completion is served from a local index of every note's title and
ancestor path -- one bulk fetch on startup, cached to `$XDG_CACHE_HOME/rhizome/`
so a restart isn't a cold start, refreshed in the background and kept current
in place on any rename or create rhizome itself performs (`:Rhizome reindex`
forces a full refresh). Matching happens instantly, with no round trip per
keystroke, and falls back to a live server search (Trilium's own `fastSearch`)
for the brief window before the first index load completes. A query is split
on word boundaries and matched as a sequence of prefixes against the note's
own title *and* its ancestor path, in order, with no separator required --
`waystonepeople` matches a note filed under Waystone > People, and
`waypeoplejohn` matches "John Doe" filed there, without typing any of
"Waystone", "People" or "John" in full. `-`/`_` work as optional, readable
separators (`waystone-people`) without changing the match, since blink.cmp
treats both as ordinary keyword characters and so never closes the menu on
them the way it would on a space. Each item's `filterText` is the same path
reduced to a lowercase, dash-joined slug (`waystone-people-john-doe`) rather
than its title or breadcrumb, since blink.cmp fuzzy-matches and ranks against
that field using its own matcher, not the server's -- measured directly
against blink's matcher, this is the one shape that lets a full-path query
actually match: a title-first breadcrumb puts the path out of order, and a
plain title alone is invisible to any query that also names a path segment.
A query can also contain spaces (`[[john doe`): the server lists a space as a
trigger character, and the nixvim module tells blink.cmp to honour it inside
an unclosed `[[` (`blink_blocked_trigger_characters`) and to silence its
other sources while a link is being typed (`typing_link`), since those match
only the last word and would outrank the note. `:Rhizome notes` is the same
search in a picker.

blink's matcher decides which items are shown; the order is the server's
(`blink_sort`, also wired by the nixvim module, sorts by the `sortText` the
server sends). Best first: a title the query names outright, a title it
starts, a match that reaches the title, then a match only in the path --
and within each of those an ordinary note before one of Trilium's journal
notes. So `[[july` gives a note about July, then every July with its year
beside it (newest first), then notes merely filed under a July.

The same menu does three more things:

- **Days.** A phrase that reads as a date -- `[[tomorrow`, `[[next friday`,
  `[[nov 20`, `[[3 days from now`, `[[in 2 weeks` -- offers that day's note,
  first in the menu. Trilium's own day notes are left out of the search
  itself, so they do not crowd it; notes filed under a day are ordinary
  notes and still found, and so are its year, quarter, month and week notes.
- **Creating.** The last two items make a note with the typed text as its
  title and link it: "+ Create '...'..." asks where it goes (see the browser
  above), "+ Create '...' under this note" puts it under the note being
  edited without asking. Neither is offered when a note with exactly that
  title matched. A `[[New Idea]]` typed by hand gets a code action that
  creates it under this note.
- **Mentions.** `@name` opens the same menu, so a person or a tag note can be
  mentioned inline and found again through backlinks; a bare `@` lists
  today, yesterday and tomorrow.

Nothing is created by browsing the menu, only by accepting an item. A code
action on an existing link, "Point link at another note...", repoints that
one link.

`:Rhizome` with no query, `:Rhizome search` with a query, and
`pick`/`insert_link` in Lua all read from the same local index rather than
hitting Trilium on every keystroke. A bare `:Rhizome` opens the picker over
the whole index and lets it fuzzy-filter live, the same as `:Rhizome notes`;
a query narrows against the index first and only falls back to a live
`fastSearch` request if the index is still cold (before the first load
completes) or genuinely has zero matches for that query -- a query that
matches nothing locally might still match content Trilium's own search
looks inside notes for, which the index does not index. Either way each
result shows its ancestor path (`Waystone > People > John Doe`) rather than
just a title, so entries with the same title in different places stay
distinguishable.

Buffers are named `trilium://<noteId>/<title>` once a note's title is known
(bare `trilium://<noteId>` until the fetch lands), so bufferline, `:t`, and
the tabline show something readable with no configuration of their own.
Buffers are also marked listed (`bufadd`, used to create them, does not do
this on its own), so a note shows up as its own entry in a bufferline/tabline
running in "buffers" mode the moment it opens, same as any other file. The
LSP document map is keyed by noteId alone -- every standard request
(`didChange`, hover, completion, ...) canonicalizes the buffer's current name
back down to its id before touching it, so a rename mid-session or a title
containing an oddball character never desyncs diagnostics or save-conflict
detection from what the buffer actually shows. Opening the same note twice
(a link, the picker, a `gd` jump) reuses the existing buffer rather than
creating a second one, keyed by noteId rather than by name.

Opening a note (`:Rhizome search`, `pick`, `today`, `new`, ...) never
overwrites whatever the current window happens to be showing purely because
of timing: with no explicit `:split`/`:vsplit`/`:tab` modifier on the
command it switches the current window to the note's buffer by default
(`open_mode` in `setup()`, also `"vsplit"`, `"split"`, or `"tab"` for a real
new tabpage), and if the note is already open and visible somewhere -- a
split, another tab -- it jumps there instead of opening a second view of it.
An explicit modifier always overrides the default: `:vsplit Rhizome search
foo` splits regardless of `open_mode`. `gd`/references jumps are Neovim's own
LSP navigation and follow whatever split/tab keymaps you already use for
those, not `open_mode`.

`soft_wrap` (on by default) tunes a note buffer for prose. It turns on `wrap`
and `linebreak` so long paragraphs wrap at word boundaries instead of scrolling
off-screen, `breakindent` + `breakindentopt=list:-1` with a Markdown-aware
`formatlistpat` so a wrapped list item's continuation aligns under the text
after its marker rather than under the bullet, and sets the conform.nvim
`disable_autoformat` flag so a project-wide markdown formatter/linter leaves the
note alone (see the formatter caveat above). Turn it off if you manage these
options yourself.

`link_titles` (on by default) renders a `[[id|Title]]` link as its live title
by concealing the link syntax around it. It needs a Neovim with conceal-aware
`'wrap'` ([neovim/neovim#42370](https://github.com/neovim/neovim/pull/42370),
0.13 nightlies from 2026-10-31). On older builds the concealed source still
takes layout columns, so a line of links wraps earlier than its visible text
needs; set `link_titles = false` there.

One rough edge remains upstream: a title the buffer does not hold -- a bare
`[[id]]`, or a note renamed since the last sync -- is drawn as inline virtual
text, and `linebreak` does not apply inside that, so such a title can wrap
mid-word.

Not yet built: a raw/parsed toggle.
