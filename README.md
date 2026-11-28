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
zig build run -- file.pdf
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
| `?` | help card |
| `q` | quit |

## Annotations

In visual mode, move the cursor with `h` `j` `k` `l` `w` `b` `e` `0` `# zpdf

A small, keyboard-driven PDF reader written in Zig, using GTK4 and poppler-glib.
It does not use libadwaita. The dark chrome is drawn with its own CSS and cairo.

## Requirements

- Zig 0.17
- GTK 4 and poppler-glib development packages, found through pkg-config

## Build and run

```sh
zig build                         # debug build, output in zig-out/bin/zpdf
zig build -Doptimize=ReleaseSafe  # optimized build
zig build run -- file.pdf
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
| `?` | help card |
| `q` | quit |

 `gg` `G` (counts work).
`o` swaps the cursor and the anchor. Then:

| Keys | Action |
|---|---|
| `m` or Enter | highlight |
| `u` | underline |
| `s` | strike out |
| `c` | highlight with a comment |
| `t` | sticky note with a comment |
| `y` or `^c` | copy the text |
| Esc, `v` | leave visual mode |

In the annotation list (`A`): `j` `k` move and preview, Enter jumps, `e` or `c` edits the comment,
`d` or `x` deletes, Esc returns to where you were. Hover an annotation to see its comment.

Annotations are written into the PDF with `:w` (or `:w <path>` for a copy). A dot after the file
name in the status bar means there are unsaved changes. `q`, `o`, `R` and closing the window warn
once; `:q!` discards.

## Commands (`:`)

`:42`, `:page 42`, `:open <path>`, `:zoom 150`, `:zoom width`, `:fit page`,
`:dark`, `:toc`, `:fs`, `:reload`, `:annots`, `:help`, `:w [path]`, `:wq`, `:q`, `:q!`,
`:open! <path>`, `:reload!`

## Layout

| File | Role |
|---|---|
| `src/main.zig` | entry point and main loop |
| `src/viewer.zig` | window, drawing, modes, input dispatch, render cache |
| `src/document.zig` | poppler wrapper: pages, rendering, search, links, outline, annotations, save |
| `src/text.zig` | page text model: cursor motions and selection rectangles |
| `src/layout.zig` | page layout and zoom fitting |
| `src/input.zig` | vim-style key parser and `:` command parser |
| `src/recolor.zig` | dark-mode pixel recolor |
| `src/hints.zig` | link hint labels |
| `src/theme.zig` | colors, fonts, CSS |
| `src/c.h` | C headers translated with `addTranslateC` |
