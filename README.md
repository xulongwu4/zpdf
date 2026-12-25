<img src="data/zpdf.svg" alt="zpdf icon" width="96">

# zpdf

A small, keyboard-driven PDF and DjVu reader written in Zig, using GTK4, poppler-glib and djvulibre.
It does not use libadwaita. The dark chrome is drawn with its own CSS and cairo.

## Requirements

- Zig 0.17
- GTK 4, poppler-glib and djvulibre (`ddjvuapi`) development packages, found through pkg-config

## Build and run

```sh
zig build                         # debug build, output in zig-out/bin/zpdf
zig build -Doptimize=ReleaseSafe  # optimized build
zig build run -- a.pdf b.pdf      # each file opens in its own tab
zig build test                    # unit tests (these do not need GTK)
```

`zig build` also installs a desktop entry and an icon under `share`. With `--prefix ~/.local`, zpdf appears in
the application launcher.

## Keys

| Keys | Action |
|---|---|
| `j` `k` / `h` `l` | scroll down/up, left/right (a count prefix works, e.g. `5j`) |
| `^d` `^u`, `space` `^b` | half screen, full screen down/up |
| `J` `K` | next / previous page |
| `gg` `G`, `nG` | first / last page, page n |
| `^o` or Backspace, `^i` | jump back / forward |
| `Tab` | outline (j/k to move, Enter to jump, Esc to close) |
| `B` | bookmark list (j/k to move, Enter to jump, `d` to delete, Esc to close) |
| `ma` `'a` | set mark `a` at the current position / jump to it (any letter `a`-`z`) |
| `''` | jump to the position before the last jump; press again to return |
| `t` | page grid: thumbnails of all pages |
| `T` | thumbnail strip on the left side |
| `f` | follow a link by its hint label |
| `p` | preview a link by its hint label; `j` / `k` scroll, Enter follows, Esc dismisses |
| `+` `-` `z` | zoom in / out / 100% |
| `s` `a` `c` | fit width / fit page / fit column |
| `d` | two pages side by side; again: with the first page alone, like a cover; again: one page (see [Two pages and rotation](#two-pages-and-rotation)) |
| `r` | rotate the pages a quarter turn clockwise; `3r` turns them the other way |
| `/`, `n` `N` | search (smart case), next / previous match; a long document is searched from the current page on while you read. In a PDF, a match can continue on the next line, but not on a third |
| `i` or `^r` | dark pages (recolor that keeps hues) |
| `^v` | paste into the search, command, comment or password prompt; line breaks become spaces |
| `F` | fullscreen |
| `o`, `R` | open a file, reload |
| `^p` | print, with annotations and without dark mode; pages larger than the paper are shrunk |
| `O` | recent files, last opened first (j/k to move, Enter to open, Esc to close); also works before any file is open |
| `v` | visual mode: select text (or drag with the mouse) |
| `;` | label every word on screen; typing a label starts visual mode there |
| `A` | annotation list |
| `L` | list of figures and tables |
| `D` | draw mode: pen, lines, arrows, rectangles, ellipses |
| right click | add a sticky note at the pointer |
| shift + right click | add free text at the pointer |
| double click | edit a text box or note |
| `?` | help card |
| `q` | close the pane; quits after the last one |

Pause the pointer over a link to preview it, or press `p` and type its label.
Internal previews use the pane's zoom and widen to fit the pane if needed.
For numbered `Figure` or `Fig.` captions, the preview shows more of the page
above the caption. For table captions such as `Table 3`, `Tab. 2`, or `TABLE IV`,
it uses nearby text and cell spacing to estimate where the rows are. If the
placement is unclear, it shows more below the caption.

Scroll inside the preview with the wheel or touchpad.
In a keyboard preview, use `h` / `l` to scroll left / right and `j` / `k` to
scroll down / up. Scrolling stops at the page edges and leaves your reading
position unchanged. Enter follows the original link. Move away from both
the link and the popup to dismiss a hover preview. External links show the
URL without opening it.

Many papers have no links. zpdf then finds references in the text, such as
`[12]`, `Fig. 3`, `Table IV` or `Eq. (5)`, and the entry, caption or equation
they refer to. They work like links: point at one to preview it, click it, or
use `f` and `p`. Where the PDF has its own link, that one is used. References
by author and year, superscript numbers and an equation number without `Eq.`
are not found, and neither is anything in a scan without text.

### Figures and tables

`L` or `:figures` lists the figures and tables with their captions. `j` / `k` select one and show it on the page,
Enter stays there (`^o` goes back) and Esc returns to where you were. The list comes from captions in the text that
start with `Figure`, `Fig.`, `Table` or `Tab.` and a number, so it is empty for scans without text and for captions in
other languages. In a very long document it can be incomplete at first; the count then ends in `…` until all pages
are read.

### Column zoom

`c` fits the column you are reading to the width of the pane. `space` then goes down that column and on to
the top of the next one, and `^b` goes back the same way. Titles, wide figures and tables get a stop of their own,
and the zoom changes only when the width clearly differs. Links, and `^o` after them, go to the right column.
On a page without text, such as a scan, and on rotated pages, `c` fits the whole page width. `s`, `a` or any other zoom ends it.

### Two pages and rotation

`d` puts two pages side by side, first as 1-2, 3-4 and then as 2-3, 4-5 with page 1 alone, which is right for most
books. `J` and `K` then move by two pages, and the status bar shows both page numbers.

`r` rotates all pages of the document in the pane. This changes only the view: the PDF, `:w` and printing stay as they
are. Text boxes and notes that you add follow the direction of the page in the PDF, so on a rotated page they are
rotated too.

Both belong to the pane. A split takes them over and `:restore` brings them back. Rotation ends when you open another
document in the pane, and zpdf does not remember it for a document. A mark or bookmark that was set on a page turned
to the side leads to the right page in another rotation, but not always to the same line.

## Thumbnails

`t` covers the focused pane with a grid of page thumbnails, centered on the current page.

| Keys | Action |
|---|---|
| `h` `j` `k` `l` or arrows | move the selection (counts work) |
| `^d` `^u`, `^f` `^b`, PageUp/PageDown | move half a screen / a screen |
| `gg` `G`, `nG` | first / last page, page n |
| Enter, `o` or click | open the selected page |
| Esc, `q` or `t` | close the grid |

`T` toggles a thumbnail strip on the left side of the window. It follows the page in the focused
pane; click a thumbnail to go to that page, and scroll over the strip to scroll it.

Thumbnails show annotations (including unsaved ones) and follow dark mode.

### File manager thumbnails

`zpdf --thumbnail SIZE INPUT OUTPUT` writes a PNG of the first page whose longer side is SIZE
pixels. It needs no display. `zig build` also installs `share/thumbnailers/zpdf.thumbnailer`, which
tells file managers that follow the freedesktop thumbnailer spec (Nautilus, Nemo, Thunar with
tumbler) to use it for PDF and DjVu files. To use it, install zpdf so that `zpdf` is on `PATH`:

```sh
zig build -Doptimize=ReleaseSafe --prefix ~/.local
```

File managers cache thumbnails, so PDFs that already have one keep the old thumbnail until the
cache in `~/.cache/thumbnails` is cleared. These thumbnails show only annotations saved in the
PDF, not ones in the zpdf store.

## Tabs and panes

Each tab holds a layout of panes, split vertically or horizontally and nested in any
combination. Panes that show the same file share its annotations and unsaved changes.
A split without a path shows the same document at the same position.

| Keys | Action |
|---|---|
| `gt` `gT`, `^PageDown` `^PageUp` | next / previous tab (`3gt` goes to tab 3) |
| `^w v` `^w s` | split the pane side by side / one above the other |
| `^w h` `^w j` `^w k` `^w l` (or arrows) | focus the pane in that direction |
| `^w w` `^w W` | focus the next / previous pane |
| `^w q` `^w c` | close the pane |
| `^w o` | close all other panes in the tab |
| `^w =` | make all panes equal |
| `^w >` `^w <`, `^w +` `^w -` | wider / narrower, taller / shorter (counts work) |
| `^w T` | move the pane to a new tab |

The mouse also works: click a pane to focus it, click a tab to select it, and scroll
the pane under the pointer.

## Reading position

zpdf opens a document where you last scrolled to in it. With several panes on one document, the
last pane you scrolled counts.

The position is saved within 5 seconds of scrolling and when the document closes, in
`$XDG_STATE_HOME/zpdf/positions/` (usually `~/.local/state/zpdf/positions/`). Like the annotation
store, the file is named after the hash of the document's contents. `:w` keeps the position. Zoom and
horizontal scroll are not saved.

A second file, `path-….json`, is named after the hash of the document's path. When a program has
written a new version of the document while zpdf was closed, the document opens at the same page and
height on the page as the old version, or on the last page if it has become too short. zpdf does not
compare the text, so an unrelated document with the same path opens there too.

## Sessions

When a window with two or more panes that show a document closes, zpdf saves its tabs and panes.
`:restore` opens them again, each at its page, zoom and rotation, after the tabs that are already open.
Horizontal scroll is not saved.

There is one session, in `$XDG_STATE_HOME/zpdf/session.json`: the last such window to close replaces
it. A window with a single document leaves it alone. The session is not saved when zpdf is killed,
for example when the desktop ends before its window is closed.

A document that has moved or was deleted is left out. A protected one opens in its own tab once you
enter the password.

## Password-protected PDFs

zpdf asks for the password in the status bar. Press Enter to open the document or Esc to cancel. If
you open several protected files, it asks for them one after another. The password is kept in memory
while the document is open, so that a reload does not ask again, and it is never saved.

`:w` keeps the encryption and the password. The annotation store is not encrypted: it holds your
annotations and the text next to them, also for a protected PDF.

## Files that change on disk

When another program writes a new version of an open PDF, for example a LaTeX build, zpdf reloads it
about half a second after the last write and keeps your position. An incomplete PDF is not loaded.
While you type a command, select text, draw or have a list open, the reload waits until you are done.
A reload clears the search and the jump list, like `R`.

Annotations and bookmarks in the store (see [Saving](#saving)) move to the new version, also when
zpdf was closed while the file changed:

- A highlight, underline or strikeout goes to where its text is now, on any page. If the text occurs
  more than once, the words around it decide. If only part of the text was edited, it is found by its
  start and end.
- Notes, text boxes, drawings and bookmarks move with the closest line of text.
- If the text is gone, the item stays at its old place and a message lists the pages of such items.
  zpdf remembers the text, so the item moves back to it when a later version has it again.
- If none of the text is in a file that you open, zpdf assumes that it is another document and leaves
  the annotations in the store.

Annotations that `:w` has written into the PDF are part of that file, so they are lost when another
program overwrites it. Do not use `:w` on a PDF that you still rebuild.

A document with unsaved changes (filled dot) is not reloaded by itself. The status bar shows "changed
on disk" instead, and `R` loads the new version.

## Bookmarks

A bookmark is a named position in a document: the page and how far the view is scrolled into it.

- `:bmark NAME` puts a bookmark at the current position. The name can contain spaces. If the
  name exists, the bookmark moves.
- `:bjump NAME` jumps to a bookmark and `:bdelete NAME` removes it. Tab completes the name.
- After a jump, `^o` goes back and `^i` goes forward again, until a new jump. `''` also goes
  back; a second `''` returns to the bookmark.
- `B` or `:bmarks` lists the bookmarks in page order.
- A mark is a bookmark with a one-letter name: `ma` is `:bmark a` and `'a` is `:bjump a`.

Bookmarks are saved at once in the same store file as the annotations (see [Saving](#saving)).
They are never written into the PDF. `:w` keeps them for the saved file; `:w <path>` does not
copy them to the new file.

## Annotations

In visual mode, move the cursor with `h` `j` `k` `l` `w` `b` `e` `0` `$` `gg` `G` (counts work).
`o` swaps the cursor and the anchor. `;` labels every word on the selection's page;
typing a label moves the cursor there (to the end of the word when it lies after the anchor). Press `;` in normal mode to start a selection the same way.
On a page with several columns, a selection goes down one column and then on to the top of the next.
Then:

| Keys | Action |
|---|---|
| `m` or Enter | highlight |
| `u` | underline |
| `s` | strike out |
| `c` | highlight with a comment |
| `2m` `3u` `4s` `2c` | the same in palette color 2, 3, 4 … (see `highlight-palette`) |
| `t` | sticky note with a comment |
| `T` | free text below the cursor |
| `y` or `^c` | copy the text |
| Esc, `v` | leave visual mode |

In the annotation list (`A`): `j` `k` move and preview, Enter jumps, `e` or `c` edits the comment
(or the text of a text box), `1`–`9` recolor the selection with that palette color, `d` or `x`
deletes, `m` moves a text box or note, Esc returns to where you were. Hover an annotation to see
its comment. Highlights, underlines and strikeouts that have a comment show a small speech-bubble
badge at their top-right corner; it scales with the page when you zoom. zpdf draws the badge on screen only; it is not written into the PDF.

### Free text

Free text is a text box drawn on the page (a PDF FreeText annotation). While typing it, a live
preview shows the final result, and these keys set its style:

| Keys | Action |
|---|---|
| `^f` | cycle font: sans, sans bold, serif, mono |
| `^k` | cycle color: red, blue, green, black, orange, purple |
| `^+` `^-`, Up Down | font size (6–72 pt) |
| Enter, Esc | save, cancel |

To edit a text box, double-click it, or press `e` on it in the list. The prompt opens with its
text and style. The last style is kept for the next text box. An empty text deletes the box.

By default the fonts are the standard PDF fonts Helvetica, Helvetica Bold, Times and Courier. They
are not embedded, so saving adds almost nothing to the file, and every PDF viewer can show them.
With `set text-fonts system` (see [Configuration](#configuration)) the fonts are your system's
default sans, serif and monospace fonts (what `fc-match sans-serif`, `serif` and `monospace`
report). Poppler then embeds each font used into the PDF when you save, so the text looks the same
in other viewers, but each font adds its whole font file (often 100 KB to 2 MB) to the saved file.

To move a text box or note, press `m` on it in the list. Then `h` `j` `k` `l` move it 2 pt and
`H` `J` `K` `L` 20 pt (counts work), Enter keeps the move and Esc cancels it. You can also drag it
with the mouse.

### Drawing

Press `D` to enter draw mode; the status bar shows `DRAW` with the tool, color and width. Drag
with the left mouse button on a page to draw. Other mouse buttons, the wheel and the normal
keys (`j`, `k`, `J`, `gg`, zoom, …) still move the view. Each stroke or shape becomes one
annotation, kept and saved like the others.

| Keys | Action |
|---|---|
| `p` | pen: freehand strokes, smoothed; with a pen tablet the width follows pressure |
| `l` `a` | line / arrow |
| `r` `e` | rectangle / ellipse (from corner to corner) |
| `f` | toggle a light fill for rectangles and ellipses |
| `x` | eraser: deletes drawings it touches (ink and shapes only) |
| `c` `C` | next / previous color |
| `+` `-` | wider / thinner (0.5–20 pt) |
| `u`, `^z` | undo the last drawing made this session |
| Esc, `q`, `D` | leave draw mode |

Pen strokes, lines and arrows are PDF Ink annotations; rectangles and ellipses are Square and
Circle annotations. Other viewers show them, and the annotation panel (`A`) lists, previews and
deletes them.

### Saving

Annotations you make in zpdf are saved automatically to a local store. Nothing is written into the
PDF until you run `:w`.

- The store keeps one JSON file per document in `$XDG_DATA_HOME/zpdf/annotations/` (usually
  `~/.local/share/zpdf/annotations/`). The file is named after the SHA-256 hash of the PDF's
  contents, so the annotations follow the document when you move, rename or copy it.
- Each new highlight, underline, strikeout, note, text box or drawing, and each later edit, move or
  deletion of it, updates the store at once. You can quit at any time without losing them.
- A hollow ring after the file name in the status bar means the document has annotations in the
  store that are not yet in the PDF.
- `:w` writes all annotations into the PDF and then removes them from the store, since the annotations
  are now part of the file. `:w <path>` writes a copy and keeps the store entry.
- If another program changed the PDF since you opened it, `:w` refuses to overwrite it. Use `:w!` to
  overwrite it anyway, or `:w <path>` to save a copy. Both fail if the other program wrote into the
  same file instead of replacing it, because zpdf can then no longer read the version you opened.
- `:w` follows symlinks and keeps the permissions of the file it overwrites.
- You can open the same PDF in several zpdf windows. Each save combines the changes from all of them;
  a window shows the others' changes the next time it saves something itself.
- If another program changes the PDF, its hash changes. The new version at the same path takes over
  the stored annotations and bookmarks (see [Files that change on disk](#files-that-change-on-disk)).
  The entry of the old version stays in the store, for copies of that version.

Annotations that were already in the PDF are not stored. Editing, moving or deleting them changes
the PDF itself, so it needs `:w`. A filled dot after the file name (and in the tab) means there
are such unsaved changes, or that the store could not be updated. Closing the last pane of a
changed file, `o`, `R` and closing the window warn once; repeat the command or add `!` to discard.

DjVu files open like PDFs: pages, text selection, search, outline, thumbnails and all annotation
kinds work. zpdf cannot write annotations into a DjVu file, so they stay in the store and `:w`
reports an error. Links inside DjVu pages are not supported, but
references in their text work.

### Exporting notes

`:export` writes the highlighted text and your comments to a Markdown file, with a heading for each
page. For `paper.pdf` the file is `paper-notes.md` in the same folder; `:export PATH` chooses
another name. `:export!` replaces an existing file.

Annotations that were already in the PDF are included. Those without text, such as drawings, are
left out. On a page with several columns, the notes of one column come before those of the next.

## Configuration

zpdf reads `$XDG_CONFIG_HOME/zpdf/zpdfrc` (usually `~/.config/zpdf/zpdfrc`) at startup. The file
is optional. Each line is a `set`, `map` or `unmap` command, or a comment starting with `#`. Errors are
reported in a message with the line number, and the rest of the file still applies.

```
# ~/.config/zpdf/zpdfrc
# Use the system fonts for free text.
set text-fonts system
set text-size 14
set text-color blue
set highlight-color #a6e3a1
set author "Jane Doe"
# Interface fonts (default: follow the system).
set ui-font Inter
set mono-font JetBrains Mono
# Start with dark pages: light text on a dark paper.
set recolor
set recolor-lightcolor #1e1e2e
set recolor-darkcolor #cdd6f4
set zoom 120%
set nosmooth-scroll

map <C-f> screen-down
map <C-b> screen-up
# Quit with x instead of q.
map x quit
unmap q
```

The same commands work at runtime: `:set text-fonts system`, `:map x half-down`. `:set zoom?`
shows the current value, `:set recolor!` toggles a boolean, and `:set nosmooth-scroll` turns one
off.

| Option | Values | Default |
|---|---|---|
| `text-fonts` | `pdf` (standard PDF fonts, not embedded) or `system` (embedded) | `pdf` |
| `text-font` | `sans`, `sans-bold`, `serif`, `mono` | `sans` |
| `text-size` | 6–72 (pt) | 12 |
| `text-color` | a color | `red` |
| `draw-color` | a color: the starting pen color in draw mode | `red` |
| `draw-width` | 0.5–20 (pt): the starting pen width | 2 |
| `highlight-color`, `underline-color`, `strikeout-color`, `note-color` | a color | `#ffe066`, `#3d8bfd`, `#e5484d`, yellow |
| `highlight-palette` | 1–9 colors separated by commas: the colors picked by a count (`2m`) or by `1`–`9` in the annotation list | `#ffe066,#b2f2bb,#a5d8ff,#fcc2d7,#ffc078,#d0bfff,#ffa8a8,#ced4da` |
| `author` | text written as the annotation author | your user name |
| `ui-font` | a font family for the status bar, tabs, sidebars, help and title bar, or `system` | `system` (the desktop's interface font) |
| `mono-font` | a font family for keys, hints, numbers and the command line, or `system` | `system` (fontconfig's `monospace`) |
| `recolor` | boolean: start with dark pages | off |
| `recolor-lightcolor` | a color: what white (the paper) becomes on dark pages | `#1b1b21` |
| `recolor-darkcolor` | a color: what black (the ink) becomes on dark pages | `#d6d6de` |
| `dark-highlight-opacity` | 0–1: how strongly highlights show on dark pages, where they are laid over the recolored page | 0.42 |
| `zoom` | `width`, `page` or a percentage such as `120%` | `width` |
| `smooth-scroll` | boolean | on |
| `tabs-in-titlebar` | boolean: with several tabs, show them in the title bar instead of in a row below it | off |
| `window-buttons` | boolean: show minimize, maximize and close buttons at the right of the title bar | off |
| `scroll-step` | pixels per `j` / `k` | 64 |

Colors are `red`, `blue`, `green`, `black`, `orange`, `purple`, `yellow`, `white`, `gray`,
or `#rgb` / `#rrggbb`. The `text-*` options set the style of the next text box; `zoom` applies
to documents opened afterwards.

`map <key> <action>` binds a key in normal mode. Keys use vim notation: `a`, `<C-d>`,
`<Space>`, `<CR>`, `<Esc>`, `<Tab>`, `<BS>`, `<Up>`, `<PageDown>`, `<Home>`, `<F1>`, `<lt>`.
Actions are `scroll-down`, `scroll-up`, `scroll-left`, `scroll-right`, `half-down`, `half-up`,
`screen-down`, `screen-up`, `next-page`, `prev-page`, `goto-first`, `goto-last`, `zoom-in`,
`zoom-out`, `zoom-reset`, `fit-width`, `fit-page`, `fit-column`, `rotate`, `two-pages`, `search`, `search-next`, `search-prev`,
`command`, `recolor`, `fullscreen`, `outline`, `help`, `hints`, `preview-hints`, `word-hints`, `visual`, `annots`,
`figures`, `bookmarks`, `set-mark`, `goto-mark`,
`thumbnails`, `thumb-strip`, `draw`,
`jump-back`, `jump-forward`, `reload`, `open`, `recent`, `print`, `quit`, `tab-next`, `tab-prev`, `split-rows`, `split-cols`,
`focus-left`, `focus-down`, `focus-up`, `focus-right`, `focus-next`, `focus-prev`,
`close-pane`, `only-pane`, `equalize`, `grow-h`, `shrink-h`, `grow-w`, `shrink-w`,
`pane-to-tab`, and `nop` (do nothing). `unmap <key>` disables a key, like `map <key> nop`. Counts work
with mapped keys. `gg`, `gt`, `gT` and the `^w` keys cannot be remapped.

## Commands (`:`)

Press `Tab` on the command line to complete the word before the cursor: command names, `:set` options and their values, `:map` actions, and paths after `:open`, `:tabnew`, `:sp`, `:vs`, `:w` and `:export` (directories, PDF and DjVu files). The first `Tab` fills in the part all matches share; further presses cycle through the matches, which are listed above the status bar. `Shift+Tab` cycles backwards.

| Command | Action |
|---|---|
| `:42`, `:page 42` | go to page 42 |
| `:open <path>`, `:open! <path>` | open in the current pane |
| `:zoom 150`, `:zoom width`, `:fit page`, `:fit column` | zoom |
| `:two-pages`, `:rotate` | same as `d` and `r` |
| `:dark`, `:toc`, `:fs`, `:annots`, `:figures`, `:bmarks`, `:help` | toggles and panels |
| `:bmark <name>`, `:bjump <name>`, `:bdelete <name>` | set, jump to, delete a bookmark |
| `:reload`, `:reload!` | reload the file |
| `:print` | open the print dialog |
| `:restore` | reopen the tabs and panes of the last session (see [Sessions](#sessions)) |
| `:w [path]`, `:wq`, `:x` | write annotations into the PDF (and close the pane); add `!` to overwrite a file that changed on disk |
| `:export [path]` | write highlighted text and comments to a Markdown file |
| `:q`, `:q!` | close the pane; quits after the last one |
| `:qa`, `:qa!` | quit |
| `:sp [path]`, `:vs [path]` | split, optionally opening another file |
| `:close`, `:only` | close this pane / all other panes |
| `:tabnew [path]`, `:tabclose`, `:tabonly` | new tab / close tab / close other tabs |
| `:tabnext [n]`, `:tabp`, `:tabfirst`, `:tablast` | switch tabs |
| `:set <option> [value]`, `:map <key> <action>`, `:unmap <key>` | change settings (see [Configuration](#configuration)) |

## Layout

| File | Role |
|---|---|
| `src/main.zig` | entry point and main loop |
| `src/viewer.zig` | window, tabs and panes, drawing, modes, input dispatch, render cache |
| `src/renderer.zig` | background thread that renders pages from its own copy of the document |
| `src/document.zig` | poppler wrapper: pages, rendering, search, links, outline, annotations, save |
| `src/djvu.zig` | djvulibre wrapper: DjVu page sizes, rendering, hidden text, outline |
| `src/pdfgen.zig` | blank PDF whose pages hold a DjVu document's annotations |
| `src/text.zig` | page text model: cursor motions and selection rectangles |
| `src/columns.zig` | reading order and columns of a page |
| `src/layout.zig` | page layout: rows of one or two pages, rotation, zoom fitting |
| `src/input.zig` | vim-style key parser and `:` command parser |
| `src/config.zig` | `zpdfrc` parser: options, key bindings, colors |
| `src/complete.zig` | command-line completion: candidates for commands, options, actions |
| `src/thumbs.zig` | thumbnail grid geometry and keyboard movement |
| `src/thumbnailer.zig` | `--thumbnail` mode for file managers |
| `src/ink.zig` | drawing geometry: stroke smoothing, pressure widths, arrows, hit tests |
| `src/store.zig` | annotation, bookmark and reading position store: JSON format, content hash, file paths |
| `src/notes.zig` | Markdown export of annotations |
| `src/bookmarks.zig` | bookmark list: set, find, remove, sorted by position |
| `src/recolor.zig` | dark-mode recolor: the GPU color matrices and the same math on the CPU |
| `src/hints.zig` | link hint labels |
| `src/search.zig` | order in which a search goes through the pages |
| `src/session.zig` | tabs and panes of a window: JSON format, file path |
| `src/carry.zig` | finds the text of annotations and bookmarks in a new version of the document |
| `src/refs.zig` | references in the text and their places |
| `src/theme.zig` | colors, fonts, CSS |
| `src/c.h` | C headers translated with `addTranslateC` |

## License

Copyright (C) 2026 Longwu Ou

zpdf is free software under the GNU General Public License, version 3 or (at your option) any later
version. See [LICENSE](LICENSE). poppler and DjVuLibre, which it uses, are also under the GPL.
