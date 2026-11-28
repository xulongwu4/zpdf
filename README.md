# zpdf

A small, keyboard-driven PDF reader written in Zig, using GTK4 and poppler-glib.
It does not use libadwaita. The dark chrome is drawn with its own CSS and cairo.

## Requirements

- Zig 0.17
- GTK 4 and poppler-glib development packages, found through pkg-config

## Build and run

```sh
zig build                         # debug build, output in zig-out/bin/zpdf
zig build -Doptimize=ReleaseSafe  # optimized build
zig build run -- a.pdf b.pdf      # each file opens in its own tab
zig build test                    # unit tests (these do not need GTK)
```

## Keys

| Keys | Action |
|---|---|
| `j` `k` / `h` `l` | scroll down/up, left/right (a count prefix works, e.g. `5j`) |
| `^d` `^u`, `space` `^b` | half screen, full screen down/up |
| `J` `K` | next / previous page |
| `gg` `G`, `nG` | first / last page, page n |
| `^o` or Backspace | jump back |
| `Tab` | outline (j/k to move, Enter to jump, Esc to close) |
| `f` | follow a link by its hint label |
| `+` `-` `z` | zoom in / out / 100% |
| `s` `a` | fit width / fit page |
| `/`, `n` `N` | search (smart case), next / previous match |
| `i` or `^r` | dark pages (recolor that keeps hues) |
| `F` | fullscreen |
| `o`, `R` | open a file, reload |
| `v` | visual mode: select text (or drag with the mouse) |
| `A` | annotation list |
| right click | add a sticky note at the pointer |
| shift + right click | add free text at the pointer |
| double click | edit a text box or note |
| `?` | help card |
| `q` | close the pane; quits after the last one |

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

## Annotations

In visual mode, move the cursor with `h` `j` `k` `l` `w` `b` `e` `0` `$` `gg` `G` (counts work).
`o` swaps the cursor and the anchor. Then:

| Keys | Action |
|---|---|
| `m` or Enter | highlight |
| `u` | underline |
| `s` | strike out |
| `c` | highlight with a comment |
| `t` | sticky note with a comment |
| `T` | free text below the cursor |
| `y` or `^c` | copy the text |
| Esc, `v` | leave visual mode |

In the annotation list (`A`): `j` `k` move and preview, Enter jumps, `e` or `c` edits the comment
(or the text of a text box), `d` or `x` deletes, `m` moves a text box or note, Esc returns to where
you were. Hover an annotation to see its comment.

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

The fonts are your system's default sans, serif and monospace fonts (what `fc-match sans-serif`,
`serif` and `monospace` report). Poppler embeds each font used into the PDF when you save, so the
text looks the same in other viewers. Each font adds its whole font file (often 100 KB to 2 MB) to
the saved file.

To move a text box or note, press `m` on it in the list. Then `h` `j` `k` `l` move it 2 pt and
`H` `J` `K` `L` 20 pt (counts work), Enter keeps the move and Esc cancels it. You can also drag it
with the mouse.

Annotations are written into the PDF with `:w` (or `:w <path>` for a copy). A dot after the file
name in the status bar and in the tab means there are unsaved changes. Closing the last pane of a
changed file, `o`, `R` and closing the window warn once; repeat the command or add `!` to discard.

## Commands (`:`)

| Command | Action |
|---|---|
| `:42`, `:page 42` | go to page 42 |
| `:open <path>`, `:open! <path>` | open in the current pane |
| `:zoom 150`, `:zoom width`, `:fit page` | zoom |
| `:dark`, `:toc`, `:fs`, `:annots`, `:help` | toggles and panels |
| `:reload`, `:reload!` | reload the file |
| `:w [path]`, `:wq`, `:x` | save annotations (and close the pane) |
| `:q`, `:q!` | close the pane; quits after the last one |
| `:qa`, `:qa!` | quit |
| `:sp [path]`, `:vs [path]` | split, optionally opening another file |
| `:close`, `:only` | close this pane / all other panes |
| `:tabnew [path]`, `:tabclose`, `:tabonly` | new tab / close tab / close other tabs |
| `:tabnext [n]`, `:tabp`, `:tabfirst`, `:tablast` | switch tabs |

## Layout

| File | Role |
|---|---|
| `src/main.zig` | entry point and main loop |
| `src/viewer.zig` | window, tabs and panes, drawing, modes, input dispatch, render cache |
| `src/document.zig` | poppler wrapper: pages, rendering, search, links, outline, annotations, save |
| `src/text.zig` | page text model: cursor motions and selection rectangles |
| `src/layout.zig` | page layout and zoom fitting |
| `src/input.zig` | vim-style key parser and `:` command parser |
| `src/recolor.zig` | dark-mode pixel recolor |
| `src/hints.zig` | link hint labels |
| `src/theme.zig` | colors, fonts, CSS |
| `src/c.h` | C headers translated with `addTranslateC` |
