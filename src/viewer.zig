//! The viewer window: custom chrome, cairo drawing, keyboard modes.

const std = @import("std");
const c = @import("c");
const theme = @import("theme.zig");
const L = @import("layout.zig");
const input = @import("input.zig");
const hints = @import("hints.zig");
const docmod = @import("document.zig");
const inkgeo = @import("ink.zig");
const recolor = @import("recolor.zig");
const pagetext = @import("text.zig");
const columns = @import("columns.zig");
const refs = @import("refs.zig");
const config = @import("config.zig");
const store = @import("store.zig");
const notes = @import("notes.zig");
const carry = @import("carry.zig");
const bmarks = @import("bookmarks.zig");
const Jumps = @import("jumps.zig").Jumps;
const search_mod = @import("search.zig");
const session = @import("session.zig");
const renderer = @import("renderer.zig");
const thumbs = @import("thumbs.zig");
const completion = @import("complete.zig");
const Document = docmod.Document;

const pi = std.math.pi;
const bar_h: f64 = 30;
/// Largest page surface we render, in device pixels; beyond it pages are upscaled.
const max_render_px: f64 = 40e6;
const zoom_min: f64 = 10;
const zoom_max: f64 = 800;

const Mode = enum { normal, command, search, password, outline, hints, help, visual, note, annots, figures, bookmarks, recent, move, thumbs, draw };

/// Where a document goes when it is opened.
const Place = enum { pane, tab, rows, cols, reload };

/// A document that needs a password before it can open.
const Locked = struct { path: [:0]u8, place: Place };

/// Draw-mode tools.
const Tool = enum {
    pen,
    line,
    arrow,
    rect,
    ellipse,
    eraser,

    fn label(t: Tool) []const u8 {
        return switch (t) {
            .pen => "Pen",
            .line => "Line",
            .arrow => "Arrow",
            .rect => "Rectangle",
            .ellipse => "Ellipse",
            .eraser => "Eraser",
        };
    }
};

/// A drawing made this session, for undo: its buffer, page and poppler-core
/// annotation (see `Document.annotCore`).
const Stroke = struct { buf: *Buffer, page: usize, core: ?*anyopaque };
const places_busy = "Still looking for the references";

fn overlaps(a: L.Rect, b: L.Rect) bool {
    // Boxes of neighboring lines can overlap a little.
    return a.x < b.x + b.w and b.x < a.x + a.w and a.y + 0.3 * a.h < b.y + b.h and b.y < a.y + 0.7 * a.h;
}

const ZoomMode = session.Zoom;

/// A part of a page that column zoom shows, from columns.stops.
const Stop = session.Column;

/// A rendered page, in its own colors and without highlights: dark mode
/// and highlights are applied when it is drawn. `tex` wraps the same pixels
/// for the GPU; it is made on first draw and freed with the surface.
/// `outdated` keeps the old pixels on screen until a re-render (after an
/// annotation change) replaces them.
const Cached = struct {
    surface: *c.cairo_surface_t,
    scale: f64,
    tex: ?*c.GdkTexture = null,
    outdated: bool = false,

    fn free(self: Cached) void {
        if (self.tex) |t| c.g_object_unref(t);
        c.cairo_surface_destroy(self.surface);
    }

    /// The GPU texture for the surface; it shares the surface's memory.
    fn texture(self: *Cached) ?*c.GdkTexture {
        if (self.tex) |t| return t;
        const sf = self.surface;
        const h = c.cairo_image_surface_get_height(sf);
        const stride = c.cairo_image_surface_get_stride(sf);
        const bytes = c.g_bytes_new_with_free_func(
            c.cairo_image_surface_get_data(sf),
            @intCast(stride * h),
            &releaseSurface,
            c.cairo_surface_reference(sf),
        ) orelse return null;
        defer c.g_bytes_unref(bytes);
        // Cairo's ARGB32 is premultiplied BGRA in memory on little-endian.
        self.tex = c.gdk_memory_texture_new(c.cairo_image_surface_get_width(sf), h, c.GDK_MEMORY_B8G8R8A8_PREMULTIPLIED, bytes, @intCast(stride));
        return self.tex;
    }
};

fn releaseSurface(data: ?*anyopaque) callconv(.c) void {
    c.cairo_surface_destroy(@ptrCast(data));
}

/// A text selection on one page: char indices, both ends inclusive.
const Sel = struct { page: usize = 0, anchor: usize = 0, cursor: usize = 0 };
/// The first character of a word, labeled by `;`.
const WordHint = struct { page: usize, idx: usize };

const LinkPreview = struct {
    pane: *Pane,
    anchor: L.Rect,
    target: docmod.Target,
    keyboard: bool,
    surface: ?*c.cairo_surface_t = null,
    crop: L.PreviewCrop = .{},
    card: ?L.Rect = null,
};

const AnnotRef = struct { page: usize, idx: usize };
const PagePoint = struct { page: usize, x: f64, y: f64 };

/// What the note prompt writes to when it is submitted.
const NoteTarget = union(enum) {
    none,
    markup: struct { sel: Sel, kind: docmod.MarkupKind, color: ?[3]u8 = null },
    sticky: PagePoint,
    free_text: PagePoint,
    edit: Edit,
};

/// An annotation being dragged or nudged; `x`, `y` is its top-left in page points.
/// An annotation whose comment or text is being edited.
const Edit = struct {
    ref: AnnotRef,
    /// Opened from the annotations panel, which it returns to.
    panel: bool,
};

/// A free text or note being dragged. Poppler hides it while it moves: the
/// page is rendered once without it and `sprite` (its pixels) is drawn at the
/// moving position, so no page re-render happens per step.
const Move = struct {
    buf: *Buffer,
    obj: *c.PopplerAnnot,
    page: usize,
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    ox: f64,
    oy: f64,
    /// Started from the annotations panel, which it returns to.
    panel: bool,
    flags: c.PopplerAnnotFlag,
    sprite: ?*c.cairo_surface_t = null,
    sprite_scale: f64 = 1,
    /// Sprite origin relative to the annotation's top-left corner, in points.
    sprite_dx: f64 = 0,
    sprite_dy: f64 = 0,
};

const Cursor = enum { default, text, move, crosshair };

/// A document with its annotation state and bookmarks, shared by every pane
/// that shows it.
const Buffer = struct {
    doc: Document,
    /// Loaded on demand per page.
    texts: []?pagetext.PageText,
    /// Where the figures, references etc. are. Read when first needed.
    places: refs.Index = .{},
    places_wanted: bool = false,
    annots: []?std.ArrayList(docmod.Annot),
    /// Changes to annotations that came from the PDF itself since the last
    /// `:w`. They are not in the store, so closing loses them.
    dirty: bool = false,
    /// What the background thread renders pages from: the file, without
    /// changes made since. Null when all pages are rendered in the main thread.
    copy: ?*renderer.Copy = null,
    /// Pages with changes that count for `dirty`; `copy` lacks them.
    edited: std.ArrayList(usize) = .empty,
    /// The last update of the store failed, so closing loses changes too.
    store_failed: bool = false,
    /// The store entries of earlier versions still count as current.
    retire_wanted: bool = false,
    /// Panes showing this buffer.
    refs: usize = 0,
    /// SHA-256 (hex) of the file when it was opened or last written: the
    /// store key. Null when the file could not be read.
    hash: ?[64]u8 = null,
    /// Hash of the file as it was opened or last written, to notice when
    /// another program changes it.
    file_hash: ?[64]u8 = null,
    /// Reports writes to the file.
    monitor: ?*c.GFileMonitor = null,
    /// The file was written and has not been looked at since.
    file_touched: bool = false,
    /// The file has other content now, and reloading is left to the user.
    outdated: bool = false,
    /// `store.Base` as JSON: the stored set here and the store file, when
    /// they were last in step.
    base_mine: ?[]u8 = null,
    base_disk: ?[]u8 = null,
    /// Annotations made in zpdf and kept in the store, not yet in the PDF.
    stored: std.ArrayList(Stored) = .empty,
    /// Kept in the store only: `:w` does not write them into the file.
    bookmarks: bmarks.List = .empty,
    /// Top of the view that scrolled last, and what the position file holds.
    pos: ?L.Anchor = null,
    pos_saved: ?L.Anchor = null,
    /// Page thumbnails, shared by the grid and the strip.
    thumbs: []?Cached = &.{},
    /// Height of a thumbnail box for this document's page shapes.
    /// For upright pages and for those turned to the side.
    thumb_box_h: [2]f64 = .{ 0, 0 },

    const Stored = struct { id: [store.id_len]u8, page: usize, obj: *c.PopplerAnnot };

    /// Whether closing the buffer loses changes.
    fn unsaved(b: *const Buffer) bool {
        return b.dirty or b.store_failed;
    }

    /// Whether changes to `obj` are saved to the store.
    fn isStored(self: *const Buffer, obj: *c.PopplerAnnot) bool {
        if (self.hash == null) return false;
        const core = Document.annotCore(obj);
        for (self.stored.items) |o| if (Document.annotCore(o.obj) == core) return true;
        return false;
    }

    /// Drops `obj` from the stored set. True when it was there.
    fn unstore(self: *Buffer, obj: *c.PopplerAnnot) bool {
        const core = Document.annotCore(obj);
        for (self.stored.items, 0..) |o, k| if (Document.annotCore(o.obj) == core) {
            _ = self.stored.orderedRemove(k);
            c.g_object_unref(o.obj);
            return true;
        };
        return false;
    }

    fn clearStored(self: *Buffer, gpa: std.mem.Allocator) void {
        for (self.stored.items) |o| c.g_object_unref(o.obj);
        self.stored.clearAndFree(gpa);
    }

    fn clearBase(self: *Buffer, gpa: std.mem.Allocator) void {
        if (self.base_mine) |s| gpa.free(s);
        if (self.base_disk) |s| gpa.free(s);
        self.base_mine = null;
        self.base_disk = null;
    }

    fn posPath(self: *Buffer, buf: []u8) ?[:0]u8 {
        const hex = if (self.hash) |*h| h else return null;
        return store.positionPath(buf, std.mem.span(c.g_get_user_state_dir()), hex) catch null;
    }

    fn loadPos(self: *Buffer, gpa: std.mem.Allocator) void {
        var pbuf: [4096]u8 = undefined;
        const pages = self.doc.pages.len;
        if (self.posPath(&pbuf)) |path| if (readPos(gpa, path)) |p| if (p.page < pages) {
            self.pos = p;
            self.pos_saved = p;
            // The file may have been moved here since the position was saved.
            return self.writePathPos();
        };
        const path = self.pathPosPath(&pbuf) orelse return;
        // `pos_saved` stays null, so this version gets its own file.
        if (readPos(gpa, path)) |p| self.pos = p.within(pages);
    }

    fn readPos(gpa: std.mem.Allocator, path: [:0]const u8) ?L.Anchor {
        var raw: [*c]u8 = null;
        var len: c.gsize = 0;
        if (c.g_file_get_contents(path.ptr, &raw, &len, null) == 0) return null;
        defer c.g_free(raw);
        const p = store.decodePosition(gpa, raw[0..len], std.math.maxInt(usize)) orelse return null;
        return .{ .page = p.page, .offset_pt = p.offset };
    }

    fn pathPosPath(self: *Buffer, buf: []u8) ?[:0]u8 {
        return store.pathPositionPath(buf, std.mem.span(c.g_get_user_state_dir()), self.doc.path) catch null;
    }

    fn removePos(self: *Buffer) void {
        self.pos_saved = null;
        var pbuf: [4096]u8 = undefined;
        const path = self.posPath(&pbuf) orelse return;
        const f = c.g_file_new_for_path(path.ptr);
        defer c.g_object_unref(f);
        _ = c.g_file_delete(f, null, null);
    }

    /// Losing a position is no reason to interrupt, so failures are only logged.
    fn savePos(self: *Buffer) void {
        const p = self.pos orelse return;
        if (std.meta.eql(self.pos, self.pos_saved)) return;
        var pbuf: [4096]u8 = undefined;
        const dir = store.positionDir(&pbuf, std.mem.span(c.g_get_user_state_dir())) catch return;
        _ = c.g_mkdir_with_parents(dir.ptr, 0o700);
        self.writePathPos();
        const path = self.posPath(&pbuf) orelse return;
        if (writePos(path, p)) self.pos_saved = p;
    }

    fn writePathPos(self: *Buffer) void {
        const p = self.pos orelse return;
        var pbuf: [4096]u8 = undefined;
        _ = writePos(self.pathPosPath(&pbuf) orelse return, p);
    }

    fn writePos(path: [:0]const u8, p: L.Anchor) bool {
        var tbuf: [128]u8 = undefined;
        const text = store.encodePosition(&tbuf, .{ .page = @intCast(p.page), .offset = p.offset_pt }) catch return false;
        if (c.g_file_set_contents(path.ptr, text.ptr, @intCast(text.len), null) != 0) return true;
        std.log.warn("cannot save the reading position to {s}", .{path});
        return false;
    }

    fn destroy(self: *Buffer, gpa: std.mem.Allocator) void {
        self.savePos();
        if (self.copy) |x| x.release();
        self.edited.deinit(gpa);
        if (self.monitor) |m| {
            _ = c.g_file_monitor_cancel(m);
            c.g_object_unref(m);
        }
        self.clearStored(gpa);
        self.clearBase(gpa);
        bmarks.deinit(&self.bookmarks, gpa);
        for (self.thumbs) |e| if (e) |x| x.free();
        gpa.free(self.thumbs);
        for (self.texts) |*t| if (t.*) |*x| x.deinit(gpa);
        gpa.free(self.texts);
        self.places.deinit(gpa);
        for (self.annots) |*a| if (a.*) |*list| {
            for (list.items) |x| x.deinit(gpa);
            list.deinit(gpa);
        };
        gpa.free(self.annots);
        self.doc.deinit();
        gpa.destroy(self);
    }
};

/// A pane's view of a buffer: its own layout and page surfaces.
const Loaded = struct {
    buf: *Buffer,
    lay: L.Layout,
    cache: []?Cached,

    fn deinit(self: *Loaded, gpa: std.mem.Allocator) void {
        for (self.cache) |e| if (e) |x| x.free();
        gpa.free(self.cache);
        self.lay.deinit(gpa);
        self.buf.refs -= 1;
        if (self.buf.refs == 0) self.buf.destroy(gpa);
    }
};

/// A print job, from the dialog until the printer has the pages.
const Printing = struct {
    op: *c.GtkPrintOperation,
    /// Holds a reference, so that a reload or a closed pane does not matter.
    buf: *Buffer,
    /// The file when the dialog opened. Poppler reads pages from it as they
    /// are drawn, so they would be wrong after a change.
    file: ?renderer.FileId,
    /// All pages are drawn.
    drawn: bool = false,
};

/// One view into a document. Tabs hold trees of panes.
const Pane = struct {
    loaded: ?Loaded = null,
    zoom_mode: ZoomMode = .fit_width,
    zoom_pct: f64 = 100,
    /// Quarter turns clockwise.
    rot: u2 = 0,
    spread: L.Spread = .single,
    /// Where column zoom is, and the width in points that it fits.
    column: ?Stop = null,
    column_w: f64 = 0,
    sx: f64 = 0,
    sy: f64 = 0,
    tx: f64 = 0,
    ty: f64 = 0,
    /// Size the layout was computed for.
    vw: f64 = 0,
    vh: f64 = 0,
    layout_dirty: bool = true,
    pending_anchor: ?L.Anchor = null,
    matches: std.ArrayList(docmod.Match) = .empty,
    match_idx: ?usize = null,
    /// The search still going through the pages.
    search: ?Search = null,
    /// The search found `match_idx` after the user had moved on, so it is not shown yet.
    match_unseen: bool = false,
    jumps: Jumps = .{},
    hover: ?AnnotRef = null,
    /// Canvas rectangle from the last tab layout.
    x: f64 = 0,
    y: f64 = 0,
    w: f64 = 0,
    h: f64 = 0,
    node: *Node = undefined,
    tab: *Tab = undefined,
    /// Scratch flag for `wouldLose`.
    closing: bool = false,

    fn settle(p: *Pane) void {
        p.sx = p.tx;
        p.sy = p.ty;
    }

    fn clearSearch(p: *Pane) void {
        p.matches.clearRetainingCapacity();
        p.match_idx = null;
        p.search = null;
        p.match_unseen = false;
    }
};

const Search = struct {
    scan: search_mod.Scan,
    query: [256:0]u8 = @splat(0),
    case_sensitive: bool,
    /// Scroll target when the search started.
    tx: f64,
    ty: f64,
};

const Split = struct { cols: bool, ratio: f64 = 0.5, a: *Node, b: *Node };

const Node = struct {
    parent: ?*Node = null,
    kind: union(enum) { leaf: *Pane, split: Split },
};

const Tab = struct { root: *Node, focus: *Pane };

const tab_h: f64 = 34;

const ThumbWant = struct { buf: ?*Buffer = null, turned: bool = false, lo: usize = 0, hi: usize = 0 };
/// Space between split panes, in pixels.
const pane_gap: f64 = 8;

pub const Viewer = struct {
    gpa: std.mem.Allocator,
    window: [*c]c.GtkWidget,
    area: [*c]c.GtkWidget,
    title_label: [*c]c.GtkWidget,
    /// Tab bar inside the title bar (`tabs-in-titlebar`); hidden otherwise.
    tab_area: [*c]c.GtkWidget,
    /// Minimize, maximize and close (`window-buttons`); hidden otherwise.
    win_controls: [*c]c.GtkWidget,
    running: bool = true,

    /// The pane commands act on: the focused pane, except while drawing,
    /// rendering or handling the pointer over another pane.
    p: *Pane = undefined,
    panes: std.ArrayList(*Pane) = .empty,
    tabs: std.ArrayList(*Tab) = .empty,
    tab_idx: usize = 0,
    ptr_x: f64 = -1,
    ptr_y: f64 = -1,
    /// The press focused another pane, so its click does nothing else.
    focus_click: bool = false,
    drag_pane: ?*Pane = null,
    device_scale: f64 = 1,
    tick_id: c_uint = 0,
    last_frame: i64 = 0,
    idle_id: c_uint = 0,
    /// Renders pages in the background.
    render_thread: *renderer.Renderer,
    /// Pending save of reading positions.
    pos_timer: c_uint = 0,
    drag_x: f64 = 0,
    drag_y: f64 = 0,

    mode: Mode = .normal,
    parser: input.Parser = .{},
    cfg: config.Config = .{},
    line: [2048]u8 = undefined,
    line_len: usize = 0,
    /// Counts the uses of the input line, and the one that a paste is for.
    line_id: u32 = 0,
    paste_id: u32 = 0,
    printing: ?Printing = null,
    /// Documents waiting for a password; the prompt is for the first one.
    locked: std.ArrayList(Locked) = .empty,
    /// The password just typed, while the document is opened with it.
    password: ?[]const u8 = null,
    /// Tab completion on the command line: the candidates (owned by
    /// `comp_arena`), the selected one (null before the first cycle), where
    /// the completed word starts, and the first candidate shown.
    comp_arena: std.heap.ArenaAllocator,
    comp_items: []const []const u8 = &.{},
    comp_idx: ?usize = null,
    comp_start: usize = 0,
    comp_scroll: usize = 0,

    query: [256]u8 = undefined,
    query_len: usize = 0,

    outline_sel: usize = 0,
    outline_top: usize = 0,
    bmark_sel: usize = 0,
    bmark_top: usize = 0,

    /// Recent files list (`O`): paths, last opened first, in `recent_arena`.
    recent_arena: std.heap.ArenaAllocator,
    recents: []const []const u8 = &.{},
    recent_sel: usize = 0,
    recent_top: usize = 0,

    /// Thumbnail grid (`t`): selected page, scroll offset, typed count.
    thumb_sel: usize = 0,
    thumb_scroll: f64 = 0,
    thumb_count: u32 = 0,
    /// Thumbnail strip (`T`) on the left of the window.
    strip: bool = false,
    strip_scroll: f64 = 0,
    /// The page the strip last scrolled to; it follows the focused pane.
    strip_page: ?usize = null,
    /// Thumbnails drawn in the last frame, rendered first when idle.
    thumb_want: [2]ThumbWant = .{ .{}, .{} },

    links: std.ArrayList(docmod.Link) = .empty,
    hint_preview: bool = false,
    preview_timer: c_uint = 0,
    preview: ?LinkPreview = null,
    hint_len: usize = 1,
    hint_buf: [8]u8 = undefined,
    hint_typed: usize = 0,
    /// Word-start targets of `;` hints; empty while link hints are shown.
    word_hints: std.ArrayList(WordHint) = .empty,
    /// The word hints were started from visual mode and move its cursor.
    hint_visual: bool = false,

    sel: Sel = .{},
    vcount: u32 = 0,
    drag_select: bool = false,
    sel_drag: bool = false,
    drag_bx: f64 = 0,
    drag_by: f64 = 0,
    drag_page: usize = 0,
    drag_anchor: usize = 0,
    note: NoteTarget = .none,
    annot_list: std.ArrayList(AnnotRef) = .empty,
    annot_sel: usize = 0,
    annot_top: usize = 0,
    annot_origin: f64 = 0,
    /// The list of figures and tables, and whether all pages were read for it.
    figures: []refs.Place = &.{},
    fig_all: bool = false,
    fig_sel: usize = 0,
    fig_top: usize = 0,
    fig_origin: L.Anchor = .{ .page = 0, .offset_pt = 0 },
    cursor: Cursor = .default,
    text_style: docmod.TextStyle = .{},
    /// Draw mode: tool, pen color and width (points), and shape fill.
    tool: Tool = .pen,
    pen_color: [3]u8 = config.text_colors[0],
    pen_width: f64 = 2,
    pen_fill: bool = false,
    /// The stroke being drawn, in points on `stroke_page`.
    stroke: std.ArrayList(inkgeo.Sample) = .empty,
    stroke_page: usize = 0,
    drawing: bool = false,
    /// Drawings made this session, newest last.
    strokes: std.ArrayList(Stroke) = .empty,
    moving: ?Move = null,
    drag_grab: ?AnnotRef = null,
    quit_armed: i64 = 0,

    dark: bool = false,
    fullscreen: bool = false,

    toast_buf: [256]u8 = undefined,
    toast_len: usize = 0,
    toast_timer: c_uint = 0,
    /// Runs until the changed files are quiet and reloaded.
    watch_timer: c_uint = 0,

    f_ui: ?*c.PangoFontDescription,
    f_bold: ?*c.PangoFontDescription,
    f_title: ?*c.PangoFontDescription,
    f_hero: ?*c.PangoFontDescription,
    f_mono: ?*c.PangoFontDescription,
    /// The interface font with equal-width digits, for page numbers.
    f_num: ?*c.PangoFontDescription,
    /// Styles the title bar with the `ui-font` option.
    font_css: ?*c.GtkCssProvider,

    pub fn create(gpa: std.mem.Allocator) !*Viewer {
        const v = try gpa.create(Viewer);
        errdefer gpa.destroy(v);
        const render_thread = try renderer.Renderer.create(gpa, &onRendered, v);

        const provider = c.gtk_css_provider_new();
        c.gtk_css_provider_load_from_string(provider, theme.css);
        c.gtk_style_context_add_provider_for_display(c.gdk_display_get_default(), @ptrCast(provider), c.GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
        c.g_object_set(c.gtk_settings_get_default(), "gtk-interface-color-scheme", @as(c_int, c.GTK_INTERFACE_COLOR_SCHEME_DARK), @as(?*anyopaque, null));

        const win = c.gtk_window_new();
        c.gtk_window_set_title(@ptrCast(win), "zpdf");
        c.gtk_window_set_default_size(@ptrCast(win), 960, 1080);

        // Custom chrome: a draggable strip with the title; window buttons are optional.
        const handle = c.gtk_window_handle_new();
        c.gtk_widget_add_css_class(handle, "zp-titlebar");
        const label = c.gtk_label_new("zpdf");
        c.gtk_widget_add_css_class(label, "zp-title");
        c.gtk_label_set_ellipsize(@ptrCast(label), c.PANGO_ELLIPSIZE_MIDDLE);
        c.gtk_widget_set_hexpand(label, 1);
        const tab_area = c.gtk_drawing_area_new();
        c.gtk_widget_set_hexpand(tab_area, 1);
        c.gtk_widget_set_visible(tab_area, 0);
        const title_box = c.gtk_box_new(c.GTK_ORIENTATION_HORIZONTAL, 0);
        c.gtk_box_append(@ptrCast(title_box), label);
        c.gtk_box_append(@ptrCast(title_box), tab_area);
        // A fixed layout, not the desktop's gtk-decoration-layout, which may
        // hold only close.
        const win_controls = c.gtk_window_controls_new(c.GTK_PACK_END);
        c.gtk_window_controls_set_decoration_layout(@ptrCast(win_controls), ":minimize,maximize,close");
        c.gtk_widget_set_visible(win_controls, 0);
        c.gtk_box_append(@ptrCast(title_box), win_controls);
        c.gtk_window_handle_set_child(@ptrCast(handle), title_box);
        c.gtk_window_set_titlebar(@ptrCast(win), handle);

        const area: [*c]c.GtkWidget = @ptrCast(@alignCast(c.g_object_new_with_properties(canvasType(), 0, null, null)));
        c.gtk_widget_add_css_class(area, "zp-canvas");
        c.gtk_widget_set_hexpand(area, 1);
        c.gtk_widget_set_vexpand(area, 1);
        c.gtk_widget_set_focusable(area, 1);
        c.gtk_window_set_child(@ptrCast(win), area);

        v.* = .{
            .gpa = gpa,
            .render_thread = render_thread,
            .comp_arena = .init(gpa),
            .recent_arena = .init(gpa),
            .window = win,
            .area = area,
            .title_label = label,
            .tab_area = tab_area,
            .win_controls = win_controls,
            .font_css = c.gtk_css_provider_new(),
            .f_ui = null,
            .f_bold = null,
            .f_title = null,
            .f_hero = null,
            .f_mono = null,
            .f_num = null,
        };
        c.gtk_style_context_add_provider_for_display(c.gdk_display_get_default(), @ptrCast(v.font_css), c.GTK_STYLE_PROVIDER_PRIORITY_APPLICATION + 1);

        c.g_object_set_data(@ptrCast(area), "zp-viewer", v);
        c.gtk_drawing_area_set_draw_func(@ptrCast(tab_area), &onDrawTabs, v, null);
        const tab_click = c.gtk_gesture_click_new();
        connect(tab_click, "pressed", &onTabPress, v);
        c.gtk_widget_add_controller(tab_area, @ptrCast(tab_click));

        const key = c.gtk_event_controller_key_new();
        c.gtk_event_controller_set_propagation_phase(key, c.GTK_PHASE_CAPTURE);
        connect(key, "key-pressed", &onKey, v);
        c.gtk_widget_add_controller(win, key);

        const scroll = c.gtk_event_controller_scroll_new(c.GTK_EVENT_CONTROLLER_SCROLL_BOTH_AXES);
        connect(scroll, "scroll", &onScroll, v);
        c.gtk_widget_add_controller(area, scroll);

        const drag = c.gtk_gesture_drag_new();
        // Any button: the primary one selects text, the others pan.
        c.gtk_gesture_single_set_button(@ptrCast(drag), 0);
        connect(drag, "drag-begin", &onDragBegin, v);
        connect(drag, "drag-update", &onDragUpdate, v);
        connect(drag, "drag-end", &onDragEnd, v);
        c.gtk_widget_add_controller(area, @ptrCast(drag));

        const click = c.gtk_gesture_click_new();
        connect(click, "released", &onClick, v);
        c.gtk_widget_add_controller(area, @ptrCast(click));

        const rclick = c.gtk_gesture_click_new();
        c.gtk_gesture_single_set_button(@ptrCast(rclick), 3);
        connect(rclick, "pressed", &onRightClick, v);
        c.gtk_widget_add_controller(area, @ptrCast(rclick));

        const hover_ctl = c.gtk_event_controller_motion_new();
        connect(hover_ctl, "motion", &onMotion, v);
        connect(hover_ctl, "leave", &onLeave, v);
        c.gtk_widget_add_controller(area, hover_ctl);

        connect(win, "close-request", &onCloseRequest, v);

        connect(win, "destroy", &onDestroy, v);
        v.loadConfig();
        if (!v.newTab(null)) return error.OutOfMemory;
        return v;
    }

    /// Reads $XDG_CONFIG_HOME/zpdf/zpdfrc (or ~/.config/zpdf/zpdfrc) when present.
    fn loadConfig(v: *Viewer) void {
        docmod.settings = &v.cfg.settings;
        defer v.useSettings();
        var buf: [4096]u8 = undefined;
        const xdg = c.g_getenv("XDG_CONFIG_HOME");
        const home = c.g_get_home_dir();
        const path = config.defaultPath(&buf, if (xdg != null) std.mem.span(xdg) else null, if (home != null) std.mem.span(home) else null) orelse return;
        if (c.g_file_test(path.ptr, c.G_FILE_TEST_EXISTS) == 0) return;
        var data: [*c]u8 = null;
        var len: usize = 0;
        var err: ?*c.GError = null;
        if (c.g_file_get_contents(path.ptr, @ptrCast(&data), &len, &err) == 0) {
            v.toast("Cannot read {s}: {s}", .{ path, if (err) |e| std.mem.span(e.message) else "?" });
            if (err) |e| c.g_error_free(e);
            return;
        }
        defer c.g_free(data);
        const r = config.load(&v.cfg, data[0..len]);
        if (r.errors == 1) v.toast("zpdfrc:{d}: {s}", .{ r.first_line, r.first_msg });
        if (r.errors > 1) v.toast("zpdfrc:{d}: {s} (+{d} more)", .{ r.first_line, r.first_msg, r.errors - 1 });
    }

    /// Copies the loaded settings into the live state.
    fn useSettings(v: *Viewer) void {
        const st = &v.cfg.settings;
        v.parser.bindings = v.cfg.bindings();
        v.dark = st.recolor;
        v.text_style = .{ .font = st.text_font, .size = st.text_size, .color = st.text_color };
        v.pen_color = st.draw_color;
        v.pen_width = st.draw_width;
        c.gtk_widget_set_visible(v.win_controls, @intFromBool(st.window_buttons));
        v.makeFonts();
    }

    /// (Re)creates the interface fonts from the `ui-font` and `mono-font`
    /// options, or the system fonts when those are empty.
    fn makeFonts(v: *Viewer) void {
        v.freeFonts();
        const st = &v.cfg.settings;
        const ui = st.uiFont();
        v.f_ui = uiFont(ui, c.PANGO_WEIGHT_NORMAL, theme.size_ui);
        v.f_bold = uiFont(ui, c.PANGO_WEIGHT_SEMIBOLD, theme.size_ui);
        v.f_title = uiFont(ui, c.PANGO_WEIGHT_SEMIBOLD, theme.size_title);
        v.f_hero = uiFont(ui, c.PANGO_WEIGHT_LIGHT, theme.size_hero);
        v.f_num = uiFont(ui, c.PANGO_WEIGHT_NORMAL, theme.size_ui);
        if (v.f_num) |d| c.pango_font_description_set_features(d, "tnum");
        v.f_mono = c.pango_font_description_from_string(theme.font_mono);
        if (v.f_mono) |d| if (st.monoFont().len > 0) setFamily(d, st.monoFont());
        var buf: [256]u8 = undefined;
        const css = if (ui.len > 0)
            std.fmt.bufPrintSentinel(&buf, ".zp-title {{ font-family: \"{s}\"; }}", .{ui}, 0) catch ""
        else
            "";
        c.gtk_css_provider_load_from_string(v.font_css, css.ptr);
    }

    fn freeFonts(v: *Viewer) void {
        for ([_]*?*c.PangoFontDescription{ &v.f_ui, &v.f_bold, &v.f_title, &v.f_hero, &v.f_mono, &v.f_num }) |f| {
            if (f.*) |d| c.pango_font_description_free(d);
            f.* = null;
        }
    }

    /// `:set`, `:map` and `:unmap` typed at the command line.
    fn applyConfig(v: *Viewer, line: []const u8) void {
        const st = &v.cfg.settings;
        switch (v.cfg.apply(line)) {
            .none => {},
            .err => |msg| v.toast("{s}: {s}", .{ msg, line }),
            .bindings => {
                v.parser.bindings = v.cfg.bindings();
                v.toast("Key bindings updated", .{});
            },
            .show => |o| v.showOption(o),
            .set => |o| {
                switch (o) {
                    .text_font => v.text_style.font = st.text_font,
                    .text_size => v.text_style.size = st.text_size,
                    .text_color => v.text_style.color = st.text_color,
                    .recolor => v.dark = st.recolor,
                    .recolor_lightcolor, .recolor_darkcolor, .dark_highlight_opacity => v.queueDraw(),
                    .draw_color => v.pen_color = st.draw_color,
                    .draw_width => v.pen_width = st.draw_width,
                    .ui_font, .mono_font => v.makeFonts(),
                    .window_buttons => c.gtk_widget_set_visible(v.win_controls, @intFromBool(st.window_buttons)),
                    else => {},
                }
                v.showOption(o);
                v.queueDraw();
            },
        }
    }

    fn showOption(v: *Viewer, o: config.Option) void {
        var buf: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        v.cfg.format(o, &w);
        v.toast("{s}", .{w.buffered()});
    }

    pub fn destroy(v: *Viewer) void {
        if (v.idle_id != 0) _ = c.g_source_remove(v.idle_id);
        if (v.pos_timer != 0) _ = c.g_source_remove(v.pos_timer);
        if (v.watch_timer != 0) _ = c.g_source_remove(v.watch_timer);
        v.saveSession();
        v.endPrint();
        v.clearPreview();
        v.clearLinks();
        for (v.tabs.items) |t| {
            v.freeTree(t.root, null);
            v.gpa.destroy(t);
        }
        v.tabs.deinit(v.gpa);
        v.panes.deinit(v.gpa);
        v.render_thread.destroy();
        if (v.toast_timer != 0) _ = c.g_source_remove(v.toast_timer);
        v.links.deinit(v.gpa);
        v.word_hints.deinit(v.gpa);
        v.annot_list.deinit(v.gpa);
        v.gpa.free(v.figures);
        v.stroke.deinit(v.gpa);
        v.strokes.deinit(v.gpa);
        for (v.locked.items) |x| v.gpa.free(x.path);
        v.locked.deinit(v.gpa);
        v.comp_arena.deinit();
        v.recent_arena.deinit();
        v.freeFonts();
        c.g_object_unref(v.font_css);
        v.gpa.destroy(v);
    }

    pub fn present(v: *Viewer) void {
        c.gtk_window_present(@ptrCast(v.window));
    }

    // ── documents ────────────────────────────────────────────────────────

    /// Opens `path` in the focused pane.
    pub fn openPath(v: *Viewer, path: [*:0]const u8) bool {
        if (!v.openInto(v.p, path, .pane)) return false;
        v.resetMode();
        v.updateTitle();
        v.queueDraw();
        return true;
    }

    /// Shows `path` in `p`, sharing the buffer when another pane has it open.
    /// `place` is where to put it once unlocked, if it needs a password.
    fn openInto(v: *Viewer, p: *Pane, path: [*:0]const u8, place: Place) bool {
        const b = v.findBuffer(std.mem.span(path)) orelse v.loadBuffer(path, place, null) orelse return false;
        if (v.attach(p, b)) {
            p.pending_anchor = b.pos;
            addRecent(b);
            return true;
        }
        if (b.refs == 0) b.destroy(v.gpa);
        v.toast("Out of memory", .{});
        return false;
    }

    fn findBuffer(v: *Viewer, path: []const u8) ?*Buffer {
        for (v.panes.items) |q| if (q.loaded) |l| if (std.mem.eql(u8, l.buf.doc.path, path)) return l.buf;
        return null;
    }

    /// `old` is the version that a reload replaces.
    fn loadBuffer(v: *Viewer, path: [*:0]const u8, place: Place, old: ?*const Buffer) ?*Buffer {
        var err = std.mem.zeroes([512]u8);
        const password = v.password orelse if (old) |o| o.doc.password else null;
        const file = renderer.FileId.of(path);
        var opened = Document.open(v.gpa, path, password, &err) catch |e| {
            if (e == error.Encrypted) v.addLocked(std.mem.span(path), place) else v.toast("Cannot open: {s}", .{std.mem.sliceTo(&err, 0)});
            return null;
        };
        const n = opened.pages.len;
        const b = v.gpa.create(Buffer) catch {
            opened.deinit();
            return null;
        };
        const texts = v.gpa.alloc(?pagetext.PageText, n) catch {
            v.gpa.destroy(b);
            opened.deinit();
            return null;
        };
        @memset(texts, null);
        const annots = v.gpa.alloc(?std.ArrayList(docmod.Annot), n) catch {
            v.gpa.free(texts);
            v.gpa.destroy(b);
            opened.deinit();
            return null;
        };
        @memset(annots, null);
        const thumb_cache = v.gpa.alloc(?Cached, n) catch {
            v.gpa.free(annots);
            v.gpa.free(texts);
            v.gpa.destroy(b);
            opened.deinit();
            return null;
        };
        @memset(thumb_cache, null);
        b.* = .{ .doc = opened, .texts = texts, .annots = annots, .thumbs = thumb_cache, .thumb_box_h = .{ thumbs.boxHeight(opened.sizes, false), thumbs.boxHeight(opened.sizes, true) } };
        // A file replaced meanwhile may not be the version that was opened.
        if (std.meta.eql(file, renderer.FileId.of(path))) v.renewCopy(b);
        v.watch(b);
        v.loadStore(b, if (old) |o| o.hash else null);
        b.loadPos(v.gpa);
        return b;
    }

    /// Asks for the password of `path`, again if one was just tried. The
    /// prompt starts in `onIdle`, because callers still reset the mode.
    fn addLocked(v: *Viewer, path: []const u8, place: Place) void {
        const owned = v.gpa.dupeSentinel(u8, path, 0) catch return v.toast("Out of memory", .{});
        const at = if (v.password != null) 0 else v.locked.items.len;
        v.locked.insert(v.gpa, at, .{ .path = owned, .place = place }) catch {
            v.gpa.free(owned);
            return v.toast("Out of memory", .{});
        };
        // The prompt names the document, so drop a message like "Reloaded".
        if (v.password != null) v.toast("Wrong password", .{}) else v.toast_len = 0;
        v.wakeIdle();
    }

    /// Opens the first locked document with the password on the input line.
    fn unlock(v: *Viewer) void {
        const x = v.locked.items[0];
        const password = v.gpa.dupeSentinel(u8, v.line[0..v.line_len], 0) catch return v.toast("Out of memory", .{});
        defer docmod.freePassword(v.gpa, password);
        _ = v.locked.orderedRemove(0);
        defer v.gpa.free(x.path);
        v.endPassword();
        v.password = password;
        defer v.password = null;
        switch (x.place) {
            .pane => _ = v.openPath(x.path.ptr),
            .tab => _ = v.newTab(x.path.ptr),
            .rows, .cols => v.splitPane(x.place == .cols, x.path.ptr),
            .reload => if (v.findBuffer(x.path)) |b| v.reloadBuffer(b),
        }
    }

    /// Gives up on the document that the prompt is for.
    fn skipLocked(v: *Viewer) void {
        v.gpa.free(v.locked.orderedRemove(0).path);
        v.endPassword();
    }

    /// Closes the prompt. `onIdle` opens it for the next locked document.
    fn endPassword(v: *Viewer) void {
        std.crypto.secureZero(u8, &v.line);
        v.line_len = 0;
        v.mode = .normal;
        v.wakeIdle();
    }

    /// Follows changes to `b`'s file. Without a monitor, `R` still works.
    fn watch(v: *Viewer, b: *Buffer) void {
        var buf: [std.c.PATH_MAX]u8 = undefined;
        const f = c.g_file_new_for_path(realPath(b.doc.path, &buf).ptr);
        defer c.g_object_unref(f);
        b.monitor = c.g_file_monitor_file(f, c.G_FILE_MONITOR_NONE, null, null) orelse return;
        connect(b.monitor, "changed", &onFileChanged, v);
    }

    /// Whether a reload now would not interrupt anything.
    fn isQuiet(v: *Viewer) bool {
        return v.mode == .normal and v.preview == null and v.drag_pane == null and v.drag_grab == null;
    }

    /// Reloads `b` when its file has new content and nothing gets lost.
    /// `b` may be gone afterwards.
    fn checkFile(v: *Viewer, b: *Buffer) void {
        b.file_touched = false;
        // Wait for the next event when the writer is not done.
        if (!isComplete(b)) return;
        if (!changedOnDisk(b)) {
            b.outdated = false;
            return;
        }
        if (!b.unsaved()) return v.reloadBuffer(b);
        if (!b.outdated) v.toast("{s} changed on disk \u{2014} R to reload", .{std.fs.path.basename(b.doc.path)});
        b.outdated = true;
    }

    // ── sidecar store ───────────────────────────────────────────────────

    /// Path of the store file for `hash`, or null when there is no hash.
    fn storePath(hash: ?[64]u8, buf: []u8) ?[:0]u8 {
        const hex = hash orelse return null;
        return store.filePath(buf, std.mem.span(c.g_get_user_data_dir()), &hex) catch null;
    }

    /// Hashes the file and adds the annotations and bookmarks stored for that
    /// content, or else those of the version before it. `replaced` is the store
    /// key of the version that a reload replaces.
    fn loadStore(v: *Viewer, b: *Buffer, replaced: ?[64]u8) void {
        b.file_hash = hashFile(b.doc.path.ptr) orelse return;
        b.hash = b.file_hash;
        var arena = std.heap.ArenaAllocator.init(v.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const lock = lockStore();
        defer unlockStore(lock);
        const own = readStore(b.hash, a) catch |e| {
            // Keep the file: autosave must not overwrite what we could not read.
            b.hash = null;
            return v.toast("Cannot read stored annotations: {s}", .{@errorName(e)});
        };
        // An entry without a path was taken over by a later version. When the
        // file is back at this one, the later changes count.
        if (own == null or own.?.path.len == 0) {
            if (previousStore(b, a, replaced)) |old| if (v.takeOver(b, a, old)) return;
        }
        var disk = own orelse return;
        v.applyMerge(b, .{ .file = disk, .incoming = disk.annotations });
        var changed = v.fillAnchors(b, a, &disk) catch false;
        var pbuf: [4096]u8 = undefined;
        const last = std.fmt.bufPrintSentinel(&pbuf, "{s}", .{disk.path}, 0) catch "";
        if (last.len == 0 or c.g_file_test(last.ptr, c.G_FILE_TEST_EXISTS) == 0) {
            disk.path = b.doc.path;
            changed = true;
        }
        if (changed) _ = v.writeStore(b.hash, a, disk);
        v.setBase(b, a, disk);
        const skipped = disk.annotations.len - b.stored.items.len;
        if (skipped > 0) v.toast("Skipped {d} stored annotation{s} that did not fit this document", .{ skipped, if (skipped == 1) "" else "s" });
    }

    const Previous = struct {
        hash: [64]u8,
        file: store.File,
        /// Whether `b` replaces that version on screen, so that it is
        /// certainly the same document.
        live: bool,
    };

    /// The store file of the version of the document before `b`: `replaced`, or
    /// the last one written for a document at the same path.
    fn previousStore(b: *const Buffer, a: std.mem.Allocator, replaced: ?[64]u8) ?Previous {
        if (replaced) |h| if (!std.mem.eql(u8, &h, &b.hash.?)) {
            if (readStore(h, a) catch null) |f| if (f.path.len > 0) return .{ .hash = h, .file = f, .live = true };
        };
        var best: ?Previous = null;
        var best_time: i64 = 0;
        for (otherVersions(b, a) catch return null) |o| {
            const time = storeTime(o.hash);
            if (best != null and time <= best_time) continue;
            best = o;
            best_time = time;
        }
        return best;
    }

    /// The store files written for other contents at the path of `b`.
    fn otherVersions(b: *const Buffer, a: std.mem.Allocator) ![]const Previous {
        var out: std.ArrayList(Previous) = .empty;
        var dbuf: [4096]u8 = undefined;
        const dir = try store.dirPath(&dbuf, std.mem.span(c.g_get_user_data_dir()));
        const d = c.g_dir_open(dir.ptr, 0, null) orelse return out.items;
        defer c.g_dir_close(d);
        while (c.g_dir_read_name(d)) |name_c| {
            const name = std.mem.span(name_c);
            if (name.len != 64 + ".json".len or std.mem.startsWith(u8, name, &b.hash.?)) continue;
            const hash = name[0..64].*;
            const f = (readStore(hash, a) catch continue) orelse continue;
            if (f.path.len == 0 or !samePath(f.path, b.doc.path)) continue;
            try out.append(a, .{ .hash = hash, .file = f, .live = false });
        }
        return out.items;
    }

    /// Clears the path of the other versions of `b`, so that no later version
    /// takes them over again. They keep their contents, for copies.
    fn retireOthers(v: *Viewer, b: *Buffer, a: std.mem.Allocator) void {
        b.retire_wanted = false;
        for (otherVersions(b, a) catch return) |o| {
            var f = o.file;
            f.path = "";
            if (!v.writeStore(o.hash, a, f)) b.retire_wanted = true;
        }
    }

    /// When the store file for `hash` was written, in microseconds.
    fn storeTime(hash: [64]u8) i64 {
        var pbuf: [4096]u8 = undefined;
        const f = c.g_file_new_for_path((storePath(hash, &pbuf) orelse return 0).ptr);
        defer c.g_object_unref(f);
        const info = c.g_file_query_info(f, "time::modified,time::modified-usec", c.G_FILE_QUERY_INFO_NONE, null, null) orelse return 0;
        defer c.g_object_unref(info);
        const s: i64 = @intCast(c.g_file_info_get_attribute_uint64(info, "time::modified"));
        return s * 1_000_000 + c.g_file_info_get_attribute_uint32(info, "time::modified-usec");
    }

    /// Gives `b` the annotations and bookmarks of `old`, each where its text
    /// is now. False when they seem to belong to another document.
    fn takeOver(v: *Viewer, b: *Buffer, a: std.mem.Allocator, old: Previous) bool {
        var f = old.file;
        var lost: std.ArrayList(u32) = .empty;
        const found = v.carryOver(b, a, &f, &lost) catch {
            v.toast("Out of memory", .{});
            return false;
        };
        if (!old.live and found == 0 and lost.items.len > 0) {
            v.toast("The annotations of the last document at this path do not fit this one", .{});
            return false;
        }
        f.path = b.doc.path;
        v.applyMerge(b, .{ .file = f, .incoming = f.annotations });
        _ = v.fillAnchors(b, a, &f) catch false;
        if (lost.items.len > 0) {
            v.toast("{d} of {d} annotations and bookmarks not found in the new version, see p. {s}", .{ lost.items.len, f.annotations.len + f.bookmarks.len, pageList(a, lost.items) });
        } else if (!old.live) v.toast("Took over the annotations and bookmarks of the previous version", .{});
        if (v.writeStore(b.hash, a, f)) {
            v.setBase(b, a, f);
            v.retireOthers(b, a);
        } else {
            b.store_failed = true;
            b.retire_wanted = true;
        }
        return true;
    }

    /// "3, 7, 12" for 0-based pages.
    fn pageList(a: std.mem.Allocator, pages: []u32) []const u8 {
        std.mem.sort(u32, pages, {}, std.sort.asc(u32));
        var out: std.ArrayList(u8) = .empty;
        var n: usize = 0;
        for (pages, 0..) |p, i| {
            if (i > 0 and pages[i - 1] == p) continue;
            if (n == 5) {
                out.appendSlice(a, " \u{2026}") catch {};
                break;
            }
            out.appendSlice(a, std.fmt.allocPrint(a, "{s}{d}", .{ if (n > 0) ", " else "", p + 1 }) catch "") catch {};
            n += 1;
        }
        return out.items;
    }

    /// Moves everything in `f`, made for another version, to where its text is
    /// in `b`. Returns how many items were found. The others stay where they
    /// were and keep their anchor, as a later version can have the text again;
    /// `lost` gets their pages.
    fn carryOver(v: *Viewer, b: *Buffer, a: std.mem.Allocator, f: *store.File, lost: *std.ArrayList(u32)) !usize {
        const n = b.doc.pages.len;
        const pages: FlatPages = .{ .v = v, .b = b, .a = a, .flats = try a.alloc(?carry.Flat, n) };
        @memset(pages.flats, null);
        const last: u32 = @intCast(n - 1);
        var found: usize = 0;

        const entries = try a.dupe(store.Entry, f.annotations);
        var anchors: std.ArrayList(carry.Anchor) = .empty;
        for (entries) |*e| {
            const an = carry.find(f.anchors, e.id);
            if (an) |x| if (try carry.locate(a, pages, n, x)) |hit| if (v.bufText(b, hit.page)) |pt| {
                const size = b.doc.sizes[hit.page];
                try anchors.append(a, try carry.moveAnnot(a, pt.*, size.w, size.h, e, x, hit));
                found += 1;
                continue;
            };
            const gone = e.page > last;
            e.page = @min(e.page, last);
            if (an == null or an.?.text.len > 0 or gone) try lost.append(a, e.page);
            var x = an orelse continue;
            x.page = e.page;
            try anchors.append(a, x);
        }
        f.annotations = entries;
        f.anchors = anchors.items;

        const marks = try a.dupe(bmarks.Bookmark, f.bookmarks);
        var mark_anchors: std.ArrayList(carry.Anchor) = .empty;
        for (marks) |*m| {
            const an = carry.find(f.bookmark_anchors, m.name);
            if (an) |x| if (try carry.locate(a, pages, n, x)) |hit| if (v.bufText(b, hit.page)) |pt| {
                try mark_anchors.append(a, try carry.moveMark(a, pt.*, m, x, hit));
                found += 1;
                continue;
            };
            const gone = m.page > last;
            m.page = @min(m.page, last);
            if (an == null or an.?.text.len > 0 or gone) try lost.append(a, m.page);
            var x = an orelse continue;
            x.page = m.page;
            try mark_anchors.append(a, x);
        }
        f.bookmarks = marks;
        f.bookmark_anchors = mark_anchors.items;
        return found;
    }

    /// The pages of a buffer for `carry.locate`. Their full text is not kept,
    /// as that of a long book takes a lot of memory.
    const FlatPages = struct {
        v: *Viewer,
        b: *Buffer,
        a: std.mem.Allocator,
        flats: []?carry.Flat,

        pub fn flat(self: FlatPages, i: usize) !carry.Flat {
            if (self.flats[i]) |f| return f;
            const f: carry.Flat = if (self.b.texts[i]) |pt| try .init(self.a, pt.chars) else blk: {
                var pt = self.v.readText(self.b, i) catch break :blk .{};
                defer pt.deinit(self.v.gpa);
                break :blk try .init(self.a, pt.chars);
            };
            self.flats[i] = f;
            return f;
        }
    };

    /// Gives every item of `f`, which are in `b`, an anchor. Those in `f` that
    /// still fit are kept. True when there are new ones.
    fn fillAnchors(v: *Viewer, b: *Buffer, a: std.mem.Allocator, f: *store.File) !bool {
        var added = false;
        var anchors: std.ArrayList(carry.Anchor) = .empty;
        for (f.annotations) |e| {
            if (carry.find(f.anchors, e.id)) |an| if (an.fits(e.page, e.rect)) {
                try anchors.append(a, an);
                continue;
            };
            const pt = v.anchorText(b, e.page) orelse continue;
            try anchors.append(a, try carry.ofAnnot(a, pt.*, b.doc.sizes[e.page].h, e));
            added = true;
        }
        var marks: std.ArrayList(carry.Anchor) = .empty;
        for (f.bookmarks) |m| {
            if (carry.find(f.bookmark_anchors, m.name)) |an| if (an.fits(m.page, carry.markRect(m))) {
                try marks.append(a, an);
                continue;
            };
            const pt = v.anchorText(b, m.page) orelse continue;
            try marks.append(a, try carry.ofMark(a, pt.*, m));
            added = true;
        }
        f.anchors = anchors.items;
        f.bookmark_anchors = marks.items;
        return added;
    }

    /// The text of page `i`, or null when it cannot be trusted: Poppler reads
    /// pages from the file, which may have changed.
    fn anchorText(v: *Viewer, b: *Buffer, i: usize) ?*pagetext.PageText {
        if (i >= b.texts.len) return null;
        if ((b.outdated or b.file_touched) and b.texts[i] == null) return null;
        return v.bufText(b, i);
    }

    /// The contents of the store file for `hash`, or null when there is none.
    fn readStore(hash: ?[64]u8, a: std.mem.Allocator) !?store.File {
        var pbuf: [4096]u8 = undefined;
        const path = storePath(hash, &pbuf) orelse return null;
        var raw: [*c]u8 = null;
        var len: usize = 0;
        var gerr: [*c]c.GError = null;
        if (c.g_file_get_contents(path.ptr, &raw, &len, &gerr) == 0) {
            defer c.g_clear_error(&gerr);
            return if (c.g_error_matches(gerr, c.g_file_error_quark(), c.G_FILE_ERROR_NOENT) != 0) null else error.ReadFailed;
        }
        defer c.g_free(raw);
        return (try store.decode(a, raw[0..len])).value;
    }

    fn removeStore(b: *const Buffer) void {
        var pbuf: [4096]u8 = undefined;
        const path = storePath(b.hash, &pbuf) orelse return;
        const f = c.g_file_new_for_path(path.ptr);
        defer c.g_object_unref(f);
        _ = c.g_file_delete(f, null, null);
    }

    /// Keeps other zpdf processes from changing the store until `unlockStore`.
    /// Null when locking does not work here; saving then goes on without it.
    fn lockStore() ?c_int {
        var buf: [4096]u8 = undefined;
        const data = std.mem.span(c.g_get_user_data_dir());
        const dir = store.dirPath(&buf, data) catch return null;
        _ = c.g_mkdir_with_parents(dir.ptr, 0o700);
        const path = store.filePath(&buf, data, "lock") catch return null;
        const fd = std.c.open(path.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, @as(c_uint, 0o600));
        if (fd < 0) return null;
        while (std.c.flock(fd, std.c.LOCK.EX) != 0) {
            if (std.c.errno(-1) == .INTR) continue;
            _ = std.c.close(fd);
            return null;
        }
        return fd;
    }

    fn unlockStore(lock: ?c_int) void {
        if (lock) |fd| _ = std.c.close(fd);
    }

    /// Saves `b`'s stored annotations and bookmarks.
    fn saveStore(v: *Viewer, b: *Buffer) void {
        if (b.hash == null) return;
        const lock = lockStore();
        defer unlockStore(lock);
        _ = v.syncStore(b);
    }

    /// Merges `b` with what other windows stored since the last sync, and
    /// writes the result, or removes the file when nothing is left. The caller
    /// holds the lock. False when the file could not be read; it is then left
    /// alone.
    fn syncStore(v: *Viewer, b: *Buffer) bool {
        var arena = std.heap.ArenaAllocator.init(v.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var merged = v.mergeStore(b, a) catch |e| {
            v.toast("Cannot update the store: {s}", .{@errorName(e)});
            b.store_failed = true;
            return false;
        };
        _ = v.fillAnchors(b, a, &merged) catch false;
        if (merged.annotations.len == 0 and merged.bookmarks.len == 0) removeStore(b) else if (!v.writeStore(b.hash, a, merged)) {
            b.store_failed = true;
            return true;
        }
        b.store_failed = false;
        v.setBase(b, a, merged);
        if (b.retire_wanted) v.retireOthers(b, a);
        return true;
    }

    fn mergeStore(v: *Viewer, b: *Buffer, a: std.mem.Allocator) !store.File {
        const mine = try exportStored(b, a);
        // No file: nothing was stored yet, or a `:w` elsewhere retired it.
        // The latter must not drop what this window shows.
        const disk = try readStore(b.hash, a) orelse return mine;
        const base: store.Base = .{
            .mine = if (b.base_mine) |s| (try store.decode(a, s)).value else .{},
            .disk = if (b.base_disk) |s| (try store.decode(a, s)).value else .{},
        };
        const m = try store.merge(a, base, mine, disk);
        v.applyMerge(b, m);
        var f = m.file;
        f.anchors = disk.anchors;
        f.bookmark_anchors = disk.bookmark_anchors;
        // A new version took this entry over, so it is not the last one.
        if (disk.path.len == 0 and changedOnDisk(b)) f.path = "";
        return f;
    }

    /// Makes `b` show the merged state.
    fn applyMerge(v: *Viewer, b: *Buffer, m: store.Merged) void {
        var changed = false;
        var i = b.stored.items.len;
        while (i > 0) {
            i -= 1;
            const o = b.stored.items[i];
            if (hasId(m.file.annotations, &o.id) and !hasId(m.incoming, &o.id)) continue;
            c.poppler_page_remove_annot(b.doc.pages[o.page], o.obj);
            _ = b.stored.orderedRemove(i);
            c.g_object_unref(o.obj);
            v.pageStale(b, o.page);
            changed = true;
        }
        for (m.incoming) |e| {
            b.stored.ensureUnusedCapacity(v.gpa, 1) catch break;
            const obj = b.doc.importAnnot(e) catch continue;
            b.stored.appendAssumeCapacity(.{ .id = e.id[0..store.id_len].*, .page = e.page, .obj = obj });
            v.pageStale(b, e.page);
            changed = true;
        }
        bmarks.deinit(&b.bookmarks, v.gpa);
        b.bookmarks = .empty;
        for (m.file.bookmarks) |x| {
            if (x.name.len == 0 or x.page >= b.doc.pages.len or !std.math.isFinite(x.offset)) continue;
            _ = bmarks.set(&b.bookmarks, v.gpa, x.name, x.page, x.offset) catch break;
        }
        if (!changed) return;
        if (v.mode == .annots) v.rebuildAnnotList();
        v.scheduleRender();
        v.queueDraw();
    }

    fn hasId(entries: []const store.Entry, id: []const u8) bool {
        for (entries) |e| if (std.mem.eql(u8, e.id, id)) return true;
        return false;
    }

    /// `b`'s stored annotations and bookmarks as a store file, owned by `a`.
    fn exportStored(b: *Buffer, a: std.mem.Allocator) !store.File {
        var entries: std.ArrayList(store.Entry) = .empty;
        for (b.stored.items) |*o| {
            var e = try b.doc.exportAnnot(a, o.page, o.obj) orelse continue;
            e.id = try a.dupe(u8, &o.id);
            try entries.append(a, e);
        }
        const marks = try a.dupe(bmarks.Bookmark, b.bookmarks.items);
        for (marks) |*m| m.name = try a.dupe(u8, m.name);
        return .{ .path = b.doc.path, .annotations = entries.items, .bookmarks = marks };
    }

    /// Records that `b` and the store file, which holds `disk`, are in step.
    fn setBase(v: *Viewer, b: *Buffer, a: std.mem.Allocator, disk: store.File) void {
        b.clearBase(v.gpa);
        const mine = exportStored(b, a) catch return;
        b.base_mine = store.encode(v.gpa, mine) catch return;
        var items = disk;
        items.anchors = &.{};
        items.bookmark_anchors = &.{};
        b.base_disk = store.encode(v.gpa, items) catch return;
    }

    fn writeStore(v: *Viewer, hash: ?[64]u8, a: std.mem.Allocator, f: store.File) bool {
        var pbuf: [4096]u8 = undefined;
        const path = storePath(hash, &pbuf) orelse return false;
        const text = store.encode(a, f) catch {
            v.toast("Out of memory", .{});
            return false;
        };
        var gerr: [*c]c.GError = null;
        if (c.g_file_set_contents(path.ptr, text.ptr, @intCast(text.len), &gerr) != 0) return true;
        const msg: []const u8 = if (gerr) |e| std.mem.span(e.*.message) else "unknown error";
        v.toast("Cannot write the store: {s}", .{msg});
        if (gerr) |e| c.g_error_free(e);
        return false;
    }

    /// Points `p` at `b` with a fresh view. False when out of memory.
    fn attach(v: *Viewer, p: *Pane, b: *Buffer) bool {
        const cache = v.gpa.alloc(?Cached, b.doc.pages.len) catch return false;
        @memset(cache, null);
        const lay = L.Layout.init(v.gpa, b.doc.sizes) catch {
            v.gpa.free(cache);
            return false;
        };
        b.refs += 1;
        if (p.loaded) |*l| l.deinit(v.gpa);
        p.loaded = .{ .buf = b, .lay = lay, .cache = cache };
        p.sx = 0;
        p.sy = 0;
        p.tx = 0;
        p.ty = 0;
        p.jumps = .{};
        p.clearSearch();
        p.hover = null;
        p.pending_anchor = null;
        p.column = null;
        p.rot = 0;
        p.layout_dirty = true;
        return true;
    }

    /// Back to normal mode, dropping mode state tied to the old pane or document.
    fn resetMode(v: *Viewer) void {
        if (v.mode == .password) v.skipLocked();
        v.clearPreview();
        v.endMove(false);
        v.mode = .normal;
        v.clearLinks();
        v.annot_list.clearRetainingCapacity();
        v.note = .none;
    }

    fn updateTitle(v: *Viewer) void {
        const title: [*:0]const u8 = if (v.doc()) |l| l.buf.doc.title.ptr else "zpdf";
        c.gtk_label_set_text(@ptrCast(v.title_label), title);
        c.gtk_window_set_title(@ptrCast(v.window), title);
    }

    /// Re-reads the document of `old` in every pane that shows it.
    fn reloadBuffer(v: *Viewer, old: *Buffer) void {
        // Before loading, so that an error replaces it.
        v.toast("Reloaded", .{});
        const path = v.gpa.dupeSentinel(u8, old.doc.path, 0) catch return;
        defer v.gpa.free(path);
        const b = v.loadBuffer(path.ptr, .reload, old) orelse return;
        const n = b.doc.pages.len;
        if (old.pos) |p| b.pos = p.within(n);
        for (v.panes.items) |q| {
            const ql = if (q.loaded) |*x| x else continue;
            if (ql.buf != old) continue;
            // A pane that was never shown has no layout to read a position from.
            const anchor = if (ql.lay.total_h > 0) ql.lay.anchor(q.sy) else q.pending_anchor;
            const column = q.column;
            const rot = q.rot;
            if (v.attach(q, b)) {
                q.rot = rot;
                q.pending_anchor = if (anchor) |a| a.within(n) else null;
                if (column) |s| if (s.page < n) {
                    q.column = s;
                };
            }
        }
        if (b.refs == 0) b.destroy(v.gpa);
        v.resetMode();
        v.updateTitle();
        v.queueDraw();
    }

    // ── tabs & panes ─────────────────────────────────────────────────────

    fn tab(v: *Viewer) *Tab {
        return v.tabs.items[v.tab_idx];
    }

    fn isFocus(v: *Viewer) bool {
        return v.p == v.tab().focus;
    }

    /// A pane in its own leaf node; copies the zoom of `like`.
    fn newPane(v: *Viewer, like: ?*Pane) ?*Pane {
        const p = v.gpa.create(Pane) catch return null;
        const node = v.gpa.create(Node) catch {
            v.gpa.destroy(p);
            return null;
        };
        v.panes.append(v.gpa, p) catch {
            v.gpa.destroy(node);
            v.gpa.destroy(p);
            return null;
        };
        p.* = .{ .node = node };
        node.* = .{ .kind = .{ .leaf = p } };
        if (like) |o| {
            p.zoom_mode = o.zoom_mode;
            p.zoom_pct = o.zoom_pct;
            p.spread = o.spread;
            p.column_w = o.column_w;
            p.tab = o.tab;
        } else switch (v.cfg.settings.zoom) {
            .width => p.zoom_mode = .fit_width,
            .page => p.zoom_mode = .fit_page,
            .pct => |pct| {
                p.zoom_mode = .custom;
                p.zoom_pct = std.math.clamp(pct, zoom_min, zoom_max);
            },
        }
        return p;
    }

    fn dropPane(v: *Viewer, p: *Pane) void {
        if (std.mem.indexOfScalar(*Pane, v.panes.items, p)) |i| _ = v.panes.orderedRemove(i);
        if (p.loaded) |*l| l.deinit(v.gpa);
        p.matches.deinit(v.gpa);
        v.gpa.destroy(p.node);
        v.gpa.destroy(p);
    }

    /// Frees every pane under `node` except `keep`, and the split nodes.
    fn freeTree(v: *Viewer, node: *Node, keep: ?*Pane) void {
        switch (node.kind) {
            .leaf => |p| if (p != keep) v.dropPane(p),
            .split => |sp| {
                v.freeTree(sp.a, keep);
                v.freeTree(sp.b, keep);
                v.gpa.destroy(node);
            },
        }
    }

    /// Opens a tab after the current one and focuses it.
    pub fn newTab(v: *Viewer, path: ?[*:0]const u8) bool {
        const p = v.newPane(null) orelse return false;
        const t = v.gpa.create(Tab) catch {
            v.dropPane(p);
            return false;
        };
        t.* = .{ .root = p.node, .focus = p };
        p.tab = t;
        if (path) |pa| if (!v.openInto(p, pa, .tab)) {
            v.dropPane(p);
            v.gpa.destroy(t);
            return false;
        };
        const at = if (v.tabs.items.len == 0) 0 else v.tab_idx + 1;
        v.tabs.insert(v.gpa, at, t) catch {
            v.dropPane(p);
            v.gpa.destroy(t);
            return false;
        };
        v.selectTab(at);
        return true;
    }

    pub fn selectTab(v: *Viewer, i: usize) void {
        if (i >= v.tabs.items.len) return;
        // Panes in hidden tabs do not animate; land them first.
        for (v.panes.items) |q| q.settle();
        v.tab_idx = i;
        v.p = v.tab().focus;
        v.resetMode();
        v.updateTitle();
        v.queueDraw();
    }

    fn setFocus(v: *Viewer, p: *Pane) void {
        if (v.p == p and v.tab().focus == p) return;
        v.tab().focus = p;
        v.p = p;
        v.resetMode();
        v.updateTitle();
        v.queueDraw();
    }

    /// Splits the focused pane; the new pane goes right (`cols`) or below.
    fn splitPane(v: *Viewer, cols: bool, path: ?[*:0]const u8) void {
        const old = v.p;
        const p = v.newPane(old) orelse return v.toast("Out of memory", .{});
        const parent = v.gpa.create(Node) catch {
            v.dropPane(p);
            return v.toast("Out of memory", .{});
        };
        if (path) |pa| {
            if (!v.openInto(p, pa, if (cols) .cols else .rows)) {
                v.gpa.destroy(parent);
                return v.dropPane(p);
            }
        } else if (old.loaded) |*l| {
            if (v.attach(p, l.buf)) {
                p.pending_anchor = l.lay.anchor(old.sy);
                p.rot = old.rot;
                p.column = old.column;
            }
        }
        const on = old.node;
        parent.* = .{ .parent = on.parent, .kind = .{ .split = .{ .cols = cols, .a = on, .b = p.node } } };
        v.replaceChild(on, parent);
        on.parent = parent;
        p.node.parent = parent;
        v.setFocus(p);
    }

    /// Puts `new` where `old` hangs in its tab's tree.
    fn replaceChild(v: *Viewer, old: *Node, new: *Node) void {
        if (old.parent) |par| {
            if (par.kind.split.a == old) par.kind.split.a = new else par.kind.split.b = new;
        } else v.tab().root = new;
    }

    /// Unhooks `p`'s leaf from the current tab; its sibling takes the parent's place.
    fn detach(v: *Viewer, p: *Pane) *Node {
        const node = p.node;
        const par = node.parent.?;
        const sib = if (par.kind.split.a == node) par.kind.split.b else par.kind.split.a;
        v.replaceChild(par, sib);
        sib.parent = par.parent;
        node.parent = null;
        v.gpa.destroy(par);
        return sib;
    }

    fn firstLeaf(node: *Node) *Pane {
        var n = node;
        while (true) switch (n.kind) {
            .leaf => |p| return p,
            .split => |sp| n = sp.a,
        };
    }

    /// True when closing the panes flagged `closing` drops the last view of a
    /// buffer with unsaved annotations. Clears the flags.
    fn wouldLose(v: *Viewer) bool {
        var lose = false;
        for (v.panes.items) |q| {
            const l = q.loaded orelse continue;
            if (!q.closing or !l.buf.unsaved()) continue;
            var kept = false;
            for (v.panes.items) |o| if (!o.closing) if (o.loaded) |ol| if (ol.buf == l.buf) {
                kept = true;
            };
            if (!kept) lose = true;
        }
        for (v.panes.items) |q| q.closing = false;
        return lose;
    }

    /// Lets a lossy close through on the second try within 3 s.
    fn confirm(v: *Viewer, lose: bool, force: bool, comptime again: []const u8) bool {
        if (force or !lose) return true;
        const now = c.g_get_monotonic_time();
        if (now - v.quit_armed <= 3_000_000) {
            v.quit_armed = 0;
            return true;
        }
        v.quit_armed = now;
        v.toast("Unsaved changes to the PDF's annotations \u{2014} :w to save, " ++ again ++ " to discard", .{});
        return false;
    }

    /// Closes the focused pane, its tab when it was the last pane, and the
    /// window after the last tab.
    fn closePane(v: *Viewer, force: bool, comptime again: []const u8) void {
        const p = v.p;
        p.closing = true;
        if (!v.confirm(v.wouldLose(), force, again)) return;
        if (p.node.parent == null) return v.closeTab(true);
        const sib = v.detach(p);
        v.dropPane(p);
        v.setFocus(firstLeaf(sib));
    }

    fn closeTab(v: *Viewer, force: bool) void {
        const t = v.tab();
        for (v.panes.items) |q| q.closing = q.tab == t;
        if (!v.confirm(v.wouldLose(), force, ":tabclose!")) return;
        if (v.tabs.items.len == 1) return if (v.mayStopPrint()) c.gtk_window_destroy(@ptrCast(v.window));
        v.freeTree(t.root, null);
        v.gpa.destroy(t);
        _ = v.tabs.orderedRemove(v.tab_idx);
        v.selectTab(@min(v.tab_idx, v.tabs.items.len - 1));
    }

    fn quitAll(v: *Viewer, force: bool) void {
        for (v.panes.items) |q| q.closing = true;
        if (v.confirm(v.wouldLose(), force, ":qa!") and v.mayStopPrint()) c.gtk_window_destroy(@ptrCast(v.window));
    }

    fn onlyPane(v: *Viewer, force: bool) void {
        const t = v.tab();
        if (t.root == v.p.node) return v.toast("Already the only pane", .{});
        for (v.panes.items) |q| q.closing = q.tab == t and q != v.p;
        if (!v.confirm(v.wouldLose(), force, ":only!")) return;
        v.freeTree(t.root, v.p);
        t.root = v.p.node;
        v.p.node.parent = null;
        v.queueDraw();
    }

    fn onlyTab(v: *Viewer, force: bool) void {
        if (v.tabs.items.len == 1) return v.toast("Already the only tab", .{});
        const t = v.tab();
        for (v.panes.items) |q| q.closing = q.tab != t;
        if (!v.confirm(v.wouldLose(), force, ":tabonly!")) return;
        for (v.tabs.items) |o| if (o != t) {
            v.freeTree(o.root, null);
            v.gpa.destroy(o);
        };
        v.tabs.clearRetainingCapacity();
        v.tabs.appendAssumeCapacity(t);
        v.selectTab(0);
    }

    /// Moves the focused pane into a new tab of its own.
    fn paneToTab(v: *Viewer) void {
        const p = v.p;
        if (p.node.parent == null) return v.toast("Already the only pane", .{});
        const t = v.gpa.create(Tab) catch return v.toast("Out of memory", .{});
        v.tabs.insert(v.gpa, v.tab_idx + 1, t) catch {
            v.gpa.destroy(t);
            return v.toast("Out of memory", .{});
        };
        const old = v.tab();
        const sib = v.detach(p);
        old.focus = firstLeaf(sib);
        t.* = .{ .root = p.node, .focus = p };
        p.tab = t;
        v.selectTab(v.tab_idx + 1);
    }

    fn cycleTab(v: *Viewer, forward: bool, n: usize) void {
        const len = v.tabs.items.len;
        if (len == 1) return;
        const k = n % len;
        v.selectTab(if (forward) (v.tab_idx + k) % len else (v.tab_idx + len - k) % len);
    }

    /// Saves the window's tabs and panes for `:restore`. A window with one
    /// document leaves the last session alone, so that opening a single file
    /// does not cost a set of tabs.
    fn saveSession(v: *Viewer) void {
        var arena: std.heap.ArenaAllocator = .init(v.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var s: session.Session = .{};
        var tabs: std.ArrayList(session.Node) = .empty;
        var panes: usize = 0;
        for (v.tabs.items, 0..) |t, i| {
            const n = (saveNode(a, t.root, t.focus) catch return) orelse continue;
            if (i <= v.tab_idx) s.tab = tabs.items.len;
            tabs.append(a, n) catch return;
            panes += session.countPanes(n);
        }
        if (panes < 2) return;
        s.tabs = tabs.items;
        const text = session.encode(a, s) catch return;
        var pbuf: [4096]u8 = undefined;
        const path = session.filePath(&pbuf, std.mem.span(c.g_get_user_state_dir())) catch return;
        const dir = c.g_path_get_dirname(path.ptr);
        defer c.g_free(dir);
        _ = c.g_mkdir_with_parents(dir, 0o700);
        if (c.g_file_set_contents(path.ptr, text.ptr, @intCast(text.len), null) == 0)
            std.log.warn("cannot save the session to {s}", .{path});
    }

    /// Null when no pane under `n` shows a document.
    fn saveNode(a: std.mem.Allocator, n: *Node, focus: *Pane) !?session.Node {
        switch (n.kind) {
            .leaf => |p| {
                const l = if (p.loaded) |*x| x else return null;
                // A pane that was never shown has no layout to read a position from.
                const at: L.Anchor = if (l.lay.total_h > 0) l.lay.anchor(p.ty) else p.pending_anchor orelse .{ .page = 0, .offset_pt = 0 };
                return .{ .pane = .{
                    .path = l.buf.doc.path,
                    .page = at.page,
                    .offset = at.offset_pt,
                    .zoom = p.zoom_mode,
                    .pct = p.zoom_pct,
                    .rot = p.rot,
                    .spread = p.spread,
                    .column = p.column,
                    .column_w = p.column_w,
                    .focus = p == focus,
                } };
            },
            .split => |sp| {
                const x = try saveNode(a, sp.a, focus) orelse return saveNode(a, sp.b, focus);
                const y = try saveNode(a, sp.b, focus) orelse return x;
                const s = try a.create(session.Split);
                s.* = .{ .cols = sp.cols, .ratio = sp.ratio, .a = x, .b = y };
                return .{ .split = s };
            },
        }
    }

    /// Opens the tabs of the last session after the ones that are open.
    fn restoreSession(v: *Viewer) void {
        var pbuf: [4096]u8 = undefined;
        const path = session.filePath(&pbuf, std.mem.span(c.g_get_user_state_dir())) catch return;
        var raw: [*c]u8 = null;
        var len: c.gsize = 0;
        if (c.g_file_get_contents(path.ptr, &raw, &len, null) == 0) return v.toast("No session to restore", .{});
        defer c.g_free(raw);
        const parsed = session.decode(v.gpa, raw[0..len]) catch return v.toast("Cannot read the session file", .{});
        defer parsed.deinit();
        const s = parsed.value;

        const locked = v.locked.items.len;
        const first = v.tabs.items.len;
        var select: usize = first;
        var failed: usize = 0;
        for (s.tabs, 0..) |n, i| {
            const t = v.gpa.create(Tab) catch return v.toast("Out of memory", .{});
            var focus: ?*Pane = null;
            const root = v.restoreNode(n, t, &focus, &failed) orelse {
                v.gpa.destroy(t);
                continue;
            };
            t.* = .{ .root = root, .focus = focus orelse firstLeaf(root) };
            v.tabs.append(v.gpa, t) catch {
                v.freeTree(root, null);
                v.gpa.destroy(t);
                return v.toast("Out of memory", .{});
            };
            if (i <= s.tab) select = v.tabs.items.len - 1;
        }
        if (v.tabs.items.len > first) {
            // The empty tab that zpdf starts with has served its purpose.
            const old = v.tab();
            if (old.root.kind == .leaf and old.focus.loaded == null) {
                v.freeTree(old.root, null);
                v.gpa.destroy(old);
                _ = v.tabs.orderedRemove(v.tab_idx);
                select -= 1;
                v.tab_idx = select;
                v.p = v.tab().focus;
            }
            v.selectTab(select);
        }
        if (failed > 0) v.toast("Could not open {d} of the session's documents", .{failed}) else if (v.locked.items.len == locked) v.toast("Session restored", .{});
    }

    /// Null when no document under `n` could be opened. A document that needs a
    /// password gets its own tab later.
    fn restoreNode(v: *Viewer, n: session.Node, t: *Tab, focus: *?*Pane, failed: *usize) ?*Node {
        switch (n) {
            .pane => |s| {
                for (v.locked.items) |x| if (std.mem.eql(u8, x.path, s.path)) return null;
                const path = v.gpa.dupeSentinel(u8, s.path, 0) catch return null;
                defer v.gpa.free(path);
                const p = v.newPane(null) orelse return null;
                p.tab = t;
                const locked = v.locked.items.len;
                if (!v.openInto(p, path.ptr, .tab)) {
                    if (v.locked.items.len == locked) failed.* += 1;
                    v.dropPane(p);
                    return null;
                }
                const pages = p.loaded.?.buf.doc.pages.len;
                p.pending_anchor = (L.Anchor{ .page = s.page, .offset_pt = s.offset }).within(pages);
                p.zoom_mode = s.zoom;
                p.zoom_pct = std.math.clamp(s.pct, zoom_min, zoom_max);
                p.rot = s.rot;
                p.spread = s.spread;
                if (s.column) |col| if (col.page < pages and s.column_w > 0) {
                    p.column = col;
                    p.column_w = s.column_w;
                };
                if (s.focus) focus.* = p;
                return p.node;
            },
            .split => |sp| {
                const x = v.restoreNode(sp.a, t, focus, failed) orelse return v.restoreNode(sp.b, t, focus, failed);
                const y = v.restoreNode(sp.b, t, focus, failed) orelse return x;
                const node = v.gpa.create(Node) catch {
                    focus.* = null;
                    v.freeTree(y, null);
                    return x;
                };
                node.* = .{ .kind = .{ .split = .{ .cols = sp.cols, .ratio = std.math.clamp(sp.ratio, 0.1, 0.9), .a = x, .b = y } } };
                x.parent = node;
                y.parent = node;
                return node;
            },
        }
    }

    /// Tab `n` (1-based, clamped), or the next tab when null.
    fn gotoTab(v: *Viewer, n: ?u32) void {
        const i = n orelse return v.cycleTab(true, 1);
        v.selectTab(@min(@max(i, 1), v.tabs.items.len) - 1);
    }

    fn leaves(node: *Node, out: []*Pane, n: *usize) void {
        switch (node.kind) {
            .leaf => |p| if (n.* < out.len) {
                out[n.*] = p;
                n.* += 1;
            },
            .split => |sp| {
                leaves(sp.a, out, n);
                leaves(sp.b, out, n);
            },
        }
    }

    /// Next/previous pane in reading order, or pane `count` (1-based).
    fn cyclePane(v: *Viewer, forward: bool, count: ?u32) void {
        var buf: [256]*Pane = undefined;
        var n: usize = 0;
        leaves(v.tab().root, &buf, &n);
        if (n < 2) return;
        if (count) |k| return v.setFocus(buf[@min(@max(k, 1), n) - 1]);
        const i = std.mem.indexOfScalar(*Pane, buf[0..n], v.p) orelse 0;
        v.setFocus(buf[if (forward) (i + 1) % n else (i + n - 1) % n]);
    }

    const Dir = enum { left, down, up, right };

    /// The nearest pane in direction `d` that overlaps the focused one.
    fn focusDir(v: *Viewer, d: Dir, count: u32) void {
        v.layoutTab();
        var k: u32 = 0;
        while (k < @max(count, 1)) : (k += 1) {
            const a = v.p;
            var best: ?*Pane = null;
            var best_d: f64 = std.math.inf(f64);
            for (v.panes.items) |q| {
                if (q.tab != a.tab or q == a) continue;
                const horiz = d == .left or d == .right;
                const overlap = if (horiz)
                    @min(a.y + a.h, q.y + q.h) - @max(a.y, q.y)
                else
                    @min(a.x + a.w, q.x + q.w) - @max(a.x, q.x);
                if (overlap <= 0) continue;
                const gap = switch (d) {
                    .left => a.x - (q.x + q.w),
                    .right => q.x - (a.x + a.w),
                    .up => a.y - (q.y + q.h),
                    .down => q.y - (a.y + a.h),
                };
                if (gap < -0.5) continue;
                // Prefer the closest edge, then the pane aligned with ours.
                const align_ = if (horiz) @abs(q.y - a.y) else @abs(q.x - a.x);
                const score = gap * 1e4 + align_;
                if (score < best_d) {
                    best_d = score;
                    best = q;
                }
            }
            v.setFocus(best orelse break);
        }
    }

    fn equalize(node: *Node) void {
        switch (node.kind) {
            .leaf => {},
            .split => |*sp| {
                sp.ratio = 0.5;
                equalize(sp.a);
                equalize(sp.b);
            },
        }
    }

    /// Grows the focused pane along the nearest split of the given axis.
    fn resizePane(v: *Viewer, cols: bool, delta: f64) void {
        var child = v.p.node;
        while (child.parent) |par| : (child = par) {
            const sp = &par.kind.split;
            if (sp.cols != cols) continue;
            const d = if (sp.a == child) delta else -delta;
            sp.ratio = std.math.clamp(sp.ratio + d, 0.1, 0.9);
            return v.queueDraw();
        }
    }

    /// Assigns canvas rectangles to the current tab's panes.
    fn layoutTab(v: *Viewer) void {
        const w: f64 = @floatFromInt(c.gtk_widget_get_width(v.area));
        const h: f64 = @floatFromInt(c.gtk_widget_get_height(v.area));
        const top = v.tabBarH();
        const left: f64 = if (v.strip) thumbs.strip_w else 0;
        layoutNode(v.tab().root, left, top, @max(0, w - left), @max(0, h - bar_h - top));
    }

    fn layoutNode(node: *Node, x: f64, y: f64, w: f64, h: f64) void {
        switch (node.kind) {
            .leaf => |p| {
                p.x = x;
                p.y = y;
                p.w = w;
                p.h = h;
            },
            .split => |sp| if (sp.cols) {
                const wa = @round(@max(0, w - pane_gap) * sp.ratio);
                layoutNode(sp.a, x, y, wa, h);
                layoutNode(sp.b, x + wa + pane_gap, y, @max(0, w - wa - pane_gap), h);
            } else {
                const ha = @round(@max(0, h - pane_gap) * sp.ratio);
                layoutNode(sp.a, x, y, w, ha);
                layoutNode(sp.b, x, y + ha + pane_gap, w, @max(0, h - ha - pane_gap));
            },
        }
    }

    /// The pane of the current tab under canvas point (x, y).
    fn paneAt(v: *Viewer, x: f64, y: f64) ?*Pane {
        for (v.panes.items) |q| {
            if (q.tab != v.tab()) continue;
            if (x >= q.x and x < q.x + q.w and y >= q.y and y < q.y + q.h) return q;
        }
        return null;
    }

    fn splitCount(v: *Viewer) bool {
        return v.tab().root.kind == .split;
    }

    fn openDialog(v: *Viewer) void {
        const dialog = c.gtk_file_dialog_new();
        c.gtk_file_dialog_set_title(dialog, "Open document");
        const filter = c.gtk_file_filter_new();
        c.gtk_file_filter_set_name(filter, "PDF and DjVu documents");
        c.gtk_file_filter_add_mime_type(filter, "application/pdf");
        c.gtk_file_filter_add_suffix(filter, "pdf");
        c.gtk_file_filter_add_mime_type(filter, "image/vnd.djvu");
        c.gtk_file_filter_add_suffix(filter, "djvu");
        c.gtk_file_filter_add_suffix(filter, "djv");
        c.gtk_file_dialog_set_default_filter(dialog, filter);
        c.g_object_unref(filter);
        c.gtk_file_dialog_open(dialog, @ptrCast(v.window), null, &onOpenDone, v);
    }

    // ── printing ────────────────────────────────────────────────────────

    /// Opens the print dialog for the focused pane's document.
    fn print(v: *Viewer) void {
        const l = v.doc() orelse return v.toast("No document", .{});
        if (v.printing != null) return v.toast("Still printing", .{});
        if (l.buf.outdated or l.buf.file_touched) return v.toast("The file changed on disk \u{2014} R to reload it before printing", .{});
        const op = c.gtk_print_operation_new() orelse return;
        l.buf.refs += 1;
        v.printing = .{ .op = op, .buf = l.buf, .file = renderer.FileId.of(l.buf.doc.path.ptr) };
        c.gtk_print_operation_set_job_name(op, l.buf.doc.title.ptr);
        c.gtk_print_operation_set_n_pages(op, @intCast(l.buf.doc.pages.len));
        c.gtk_print_operation_set_current_page(op, @intCast(v.currentPage()));
        c.gtk_print_operation_set_embed_page_setup(op, 1);
        c.gtk_print_operation_set_unit(op, c.GTK_UNIT_POINTS);
        c.gtk_print_operation_set_show_progress(op, 1);
        c.gtk_print_operation_set_allow_async(op, 1);
        connect(op, "begin-print", &onPrintBegin, v);
        connect(op, "request-page-setup", &onPrintSetup, v);
        connect(op, "draw-page", &onPrintPage, v);
        connect(op, "status-changed", &onPrintStatus, v);
        connect(op, "done", &onPrintDone, v);
        // An error is reported by "done" too.
        _ = c.gtk_print_operation_run(op, c.GTK_PRINT_OPERATION_ACTION_PRINT_DIALOG, @ptrCast(v.window), null);
    }

    /// Cancels the job when its file changed. A dialog says so, because the
    /// message of the automatic reload would replace one in the status bar.
    fn checkPrintFile(v: *Viewer) void {
        const p = v.printing orelse return;
        if (std.meta.eql(p.file, renderer.FileId.of(p.buf.doc.path.ptr))) return;
        c.gtk_print_operation_cancel(p.op);
        const alert = c.gtk_alert_dialog_new("The file changed on disk, so it was not printed. Print it again.") orelse return;
        defer c.g_object_unref(alert);
        c.gtk_alert_dialog_show(alert, @ptrCast(v.window));
    }

    /// Ends the job once its pages are drawn and sent.
    fn checkPrint(v: *Viewer) void {
        const p = v.printing orelse return;
        const status = c.gtk_print_operation_get_status(p.op);
        if (!p.drawn or status < c.GTK_PRINT_STATUS_PENDING) return;
        if (status == c.GTK_PRINT_STATUS_FINISHED_ABORTED) v.toast("Printing failed", .{}) else v.toast("Printed {s}", .{p.buf.doc.title});
        v.endPrint();
    }

    fn endPrint(v: *Viewer) void {
        const p = v.printing orelse return;
        v.printing = null;
        _ = c.g_signal_handlers_disconnect_matched(p.op, c.G_SIGNAL_MATCH_DATA, 0, 0, null, null, v);
        c.g_object_unref(p.op);
        p.buf.refs -= 1;
        if (p.buf.refs == 0) p.buf.destroy(v.gpa);
    }

    /// Lets the window close while it prints on the second try within 3 s.
    fn mayStopPrint(v: *Viewer) bool {
        if (v.printing == null) return true;
        const now = c.g_get_monotonic_time();
        if (now - v.quit_armed <= 3_000_000) return true;
        v.quit_armed = now;
        v.toast("Still printing \u{2014} close again to cancel it", .{});
        return false;
    }

    fn doc(v: *Viewer) ?*Loaded {
        return if (v.p.loaded) |*l| l else null;
    }

    // ── layout & scrolling ───────────────────────────────────────────────

    fn targetPpu(v: *Viewer, l: *Loaded) f64 {
        return switch (v.p.zoom_mode) {
            .fit_width => L.fitWidth(l.lay.maxSize().w, v.p.vw - l.lay.spineW()),
            .fit_page => L.fitPage(l.lay.maxSize(), v.p.vw - l.lay.spineW(), v.p.vh),
            .fit_column => @min(L.fitWidth(v.p.column_w, v.p.vw), zoom_max / 100 * L.ppu_100),
            .custom => v.p.zoom_pct / 100 * L.ppu_100,
        };
    }

    /// Recomputes the layout while keeping the viewport center in place.
    fn relayout(v: *Viewer) void {
        v.clearPreview();
        const l = v.doc() orelse return;
        if (v.p.vw <= 0 or v.p.vh <= 0) return;
        // Another document was opened in the pane.
        if (v.p.zoom_mode == .fit_column and v.p.column == null) v.p.zoom_mode = .fit_width;
        const had = l.lay.total_h > 0;
        var anchor: ?L.Anchor = null;
        var fx: f64 = 0.5;
        if (had) {
            anchor = l.lay.anchor(v.p.sy + v.p.vh / 2);
            fx = (v.p.sx + v.p.vw / 2) / l.lay.docWidth();
        }
        l.lay.rot = v.p.rot;
        l.lay.spread = v.p.spread;
        l.lay.update(v.targetPpu(l), v.p.vw);
        v.p.zoom_pct = l.lay.ppu / L.ppu_100 * 100;
        if (anchor) |a| {
            // A view resting at the top stays there; otherwise keep the centre.
            v.p.sy = if (v.p.sy <= 0.5) 0 else l.lay.resolve(a) - v.p.vh / 2;
            v.p.sx = fx * l.lay.docWidth() - v.p.vw / 2;
        } else {
            v.p.sy = if (v.p.pending_anchor) |a| l.lay.resolve(a) else 0;
            v.p.sx = (l.lay.docWidth() - v.p.vw) / 2;
            v.p.pending_anchor = null;
        }
        if (v.p.zoom_mode == .fit_column) v.p.sx = v.stopX(l, v.p.column.?);
        const m = v.maxScroll();
        v.p.sx = std.math.clamp(v.p.sx, 0, m[0]);
        v.p.sy = std.math.clamp(v.p.sy, 0, m[1]);
        v.p.tx = v.p.sx;
        v.p.ty = v.p.sy;
    }

    /// Turns the pages or puts them side by side, and keeps the page in the
    /// middle of the view there, or the part of it if it is larger than the view.
    fn setView(v: *Viewer, rot: u2, spread: L.Spread) void {
        const l = v.doc() orelse return;
        const p = v.p;
        const lay = &l.lay;
        if (lay.total_h <= 0) return;
        const at_top = p.ty <= 0.5;
        var cy = p.ty + p.vh / 2;
        var cx = p.tx + p.vw / 2;
        var i = lay.pageAtPoint(cx, cy);
        if (lay.docWidth() <= p.vw) {
            // The whole row is in view: take the middle of its first page.
            i = lay.rowFirst(i);
            const r = lay.pageRect(i);
            cx = r.x + r.w / 2;
        }
        const page = lay.pageRect(i);
        if (page.h <= p.vh) cy = page.y + page.h / 2;
        const from_top = cy - p.ty;
        const at = lay.toPage(i, cx, cy);
        const s = lay.sizes[i];
        const mid: L.Rect = .{ .x = std.math.clamp(at[0], 0, s.w), .y = std.math.clamp(at[1], 0, s.h), .w = 0, .h = 0 };
        p.rot = rot;
        p.spread = spread;
        p.hover = null;
        if (p.zoom_mode == .fit_column) {
            lay.rot = rot;
            const stop = v.stopNear(l, i, mid.x, mid.y);
            p.column = stop;
            p.column_w = stopW(l, stop);
        }
        v.relayout();
        const r = lay.toView(i, mid);
        v.scrollTo(if (p.zoom_mode == .fit_column) p.tx else r.x - p.vw / 2, if (at_top) 0 else r.y - from_top, false);
    }

    fn rotate(v: *Viewer, turns: u32) void {
        if (v.doc() == null) return v.toast("No document", .{});
        v.setView(v.p.rot +% @as(u2, @intCast(turns % 4)), v.p.spread);
        v.toast("Rotated {d}\u{b0}", .{@as(u32, v.p.rot) * 90});
    }

    /// One page, two pages, two pages after a cover.
    fn cycleSpread(v: *Viewer) void {
        if (v.doc() == null) return v.toast("No document", .{});
        v.setView(v.p.rot, switch (v.p.spread) {
            .single => .double,
            .double => .cover,
            .cover => .single,
        });
        v.toast("{s}", .{switch (v.p.spread) {
            .single => "One page",
            .double => "Two pages",
            .cover => "Two pages, first page alone",
        }});
    }

    fn maxScroll(v: *Viewer) [2]f64 {
        const l = v.doc() orelse return .{ 0, 0 };
        return .{ @max(0, l.lay.docWidth() - v.p.vw), @max(0, l.lay.total_h - v.p.vh) };
    }

    fn scrollTo(v: *Viewer, x: f64, y: f64, animate: bool) void {
        v.clearPreview();
        const m = v.maxScroll();
        v.p.tx = std.math.clamp(x, 0, m[0]);
        v.p.ty = std.math.clamp(y, 0, m[1]);
        if (v.doc()) |l| if (l.lay.total_h > 0) {
            l.buf.pos = l.lay.upright(l.lay.anchor(v.p.ty));
            if (v.pos_timer == 0) v.pos_timer = c.g_timeout_add_seconds(5, &onSavePos, v);
        };
        // Long jumps are instant; easing across many pages only blurs.
        if (animate and v.cfg.settings.smooth_scroll and @abs(v.p.ty - v.p.sy) < v.p.vh * 2) {
            if (v.tick_id == 0) {
                v.last_frame = 0;
                v.tick_id = c.gtk_widget_add_tick_callback(v.area, &onTick, v, null);
            }
        } else v.p.settle();
        v.queueDraw();
    }

    fn scrollBy(v: *Viewer, dx: f64, dy: f64, animate: bool) void {
        v.scrollTo(v.p.tx + dx, v.p.ty + dy, animate);
    }

    /// The first page of the current row, except at the end of the document.
    fn currentPage(v: *Viewer) usize {
        const l = v.doc() orelse return 0;
        const m = v.maxScroll();
        if (m[1] > 0 and v.p.ty >= m[1] - 0.5) return l.lay.sizes.len - 1;
        return l.lay.pageAt(v.p.ty + v.p.vh * 0.4);
    }

    /// The number of the current page, or "3-4" for two side by side.
    fn pageNumbers(v: *Viewer, l: *Loaded, buf: []u8) []const u8 {
        const cur = v.currentPage();
        const first = l.lay.rowFirst(cur);
        const last = l.lay.rowLast(cur);
        if (first == last) return std.fmt.bufPrint(buf, "{d}", .{cur + 1}) catch "";
        return std.fmt.bufPrint(buf, "{d}-{d}", .{ first + 1, last + 1 }) catch "";
    }

    fn isCurrent(v: *Viewer, l: *Loaded, i: usize) bool {
        const cur = v.currentPage();
        return i >= l.lay.rowFirst(cur) and i <= l.lay.rowLast(cur);
    }

    /// Horizontal scroll position that shows page `i` when it is beside another.
    fn pageX(v: *Viewer, l: *Loaded, i: usize) f64 {
        const p = v.p;
        if (l.lay.rowFirst(i) == l.lay.rowLast(i) or p.zoom_mode == .fit_column) return p.tx;
        const r = l.lay.pageRect(i);
        if (r.w <= p.vw) return if (r.x >= p.tx and r.x + r.w <= p.tx + p.vw) p.tx else r.x + (r.w - p.vw) / 2;
        const cx = p.tx + p.vw / 2;
        return if (cx > r.x and cx < r.x + r.w) p.tx else r.x - L.pad;
    }

    fn gotoPage(v: *Viewer, idx: usize, top: ?f64, push: bool) void {
        const l = v.doc() orelse return;
        const i = @min(idx, l.lay.sizes.len - 1);
        if (push) v.pushJump();
        // Without a position on the page, reading starts at its first column.
        if (v.p.zoom_mode == .fit_column and top == null) v.fitStop(v.stopNear(l, i, null, 0));
        const y = if (top) |t| l.lay.offsets[i] + t * l.lay.ppu - 12 else l.lay.offsets[i] - L.gap;
        v.scrollTo(v.pageX(l, i), y, true);
    }

    fn pushJump(v: *Viewer) void {
        v.pushJumpAt(v.p.ty);
    }

    fn pushJumpAt(v: *Viewer, y: f64) void {
        const l = v.doc() orelse return;
        v.p.jumps.push(v.jumpAnchor(l, y));
    }

    /// `''`: goes to the position before the last jump and puts this one in
    /// its place, so that a second `''` returns.
    fn jumpSwap(v: *Viewer) void {
        const l = v.doc() orelse return;
        v.jumpTo(l, v.p.jumps.swap(v.jumpAnchor(l, v.p.ty)), "No earlier position");
    }

    fn jumpBack(v: *Viewer) void {
        const l = v.doc() orelse return;
        v.jumpTo(l, v.p.jumps.back(v.jumpAnchor(l, v.p.ty)), "No earlier position");
    }

    fn jumpForward(v: *Viewer) void {
        const l = v.doc() orelse return;
        v.jumpTo(l, v.p.jumps.forward(v.jumpAnchor(l, v.p.ty)), "No later position");
    }

    /// Shows a position from the jump list, or says why there is none.
    fn jumpTo(v: *Viewer, l: *Loaded, to: ?L.Anchor, comptime none: []const u8) void {
        const a = l.lay.fromUpright(to orelse return v.toast("{s}", .{if (v.p.jumps.len == 0) "Jump list is empty" else none}));
        if (v.p.zoom_mode == .fit_column) {
            v.fitStop(v.stopNear(l, a.page, a.x_pt, a.offset_pt + v.p.vh / 4 / l.lay.ppu));
        }
        v.scrollTo(v.p.tx, l.lay.resolve(a), true);
    }

    /// The position for the jump list. In column zoom it includes the column.
    fn jumpAnchor(v: *Viewer, l: *Loaded, y: f64) L.Anchor {
        var a = l.lay.anchor(y);
        if (v.p.zoom_mode == .fit_column) {
            const cx = v.p.tx + v.p.vw / 2;
            a.page = l.lay.pageAtPoint(cx, y);
            a.x_pt = (cx - l.lay.pageRect(a.page).x) / l.lay.ppu;
        }
        return l.lay.upright(a);
    }

    fn setZoom(v: *Viewer, pct: f64) void {
        if (v.doc() == null) return;
        v.p.zoom_mode = .custom;
        v.p.zoom_pct = std.math.clamp(pct, zoom_min, zoom_max);
        v.relayout();
        v.queueDraw();
        v.toast("{d:.0}%", .{v.p.zoom_pct});
    }

    fn setFit(v: *Viewer, m: ZoomMode) void {
        if (v.doc() == null) return;
        v.p.zoom_mode = m;
        v.relayout();
        v.queueDraw();
        v.toast("{s}", .{if (m == .fit_width) "Fit width" else "Fit page"});
    }

    // ── column zoom ─────────────────────────────────────────────────────

    /// Fits the column in view to the pane and keeps the reading position.
    fn setFitColumn(v: *Viewer) void {
        const l = v.doc() orelse return;
        const s = v.currentStop(l);
        const top = l.lay.anchor(v.p.ty);
        v.p.zoom_mode = .fit_column;
        v.p.column = s;
        v.p.column_w = stopW(l, s);
        v.relayout();
        const r = stopRect(l, s);
        const lo = r.y - 12;
        v.scrollTo(v.p.tx, std.math.clamp(l.lay.resolve(top), lo, @max(lo, r.y + r.h + 12 - v.p.vh)), false);
        v.toast("Fit column", .{});
    }

    /// The parts of page `i` in reading order; the whole page when it has no
    /// text or is turned.
    fn pageStops(v: *Viewer, l: *Loaded, i: usize) []L.Rect {
        if (l.lay.rot != 0) return &.{};
        const pt = v.pageText(l, i) orelse return &.{};
        return columns.stops(v.gpa, pt.*) catch &.{};
    }

    fn wholePage(l: *Loaded, i: usize) Stop {
        const s = l.lay.sizes[i];
        return .{ .page = i, .idx = 0, .rect = .{ .x = 0, .y = 0, .w = s.w, .h = s.h } };
    }

    /// The part of page `i` nearest to a point on it, in points. Without `x`,
    /// the first of the parts at the same height.
    fn stopNear(v: *Viewer, l: *Loaded, i: usize, x: ?f64, y: f64) Stop {
        const all = v.pageStops(l, i);
        defer v.gpa.free(all);
        var best = wholePage(l, i);
        var best_d = std.math.inf(f64);
        for (all, 0..) |r, k| {
            const dx = if (x) |px| @max(0, r.x - px, px - r.x - r.w) else 0;
            const d = dx + @max(0, r.y - y, y - r.y - r.h);
            if (d < best_d) {
                best_d = d;
                best = .{ .page = i, .idx = k, .rect = r };
            }
        }
        return best;
    }

    /// The part being read: the last one shown while it is in view, else the
    /// one nearest to the upper part of the view.
    fn currentStop(v: *Viewer, l: *Loaded) Stop {
        const p = v.p;
        const cx = p.tx + p.vw / 2;
        if (p.zoom_mode == .fit_column) if (p.column) |s| {
            const r = stopRect(l, s);
            if (cx > r.x and cx < r.x + r.w and r.y < p.ty + p.vh and r.y + r.h > p.ty) return s;
        };
        const y = p.ty + p.vh / 4;
        const i = if (l.lay.docWidth() <= p.vw) l.lay.pageAt(y) else l.lay.pageAtPoint(cx, y);
        const o = l.lay.pageRect(i);
        const x: ?f64 = if (o.w > p.vw) (cx - o.x) / l.lay.ppu else null;
        return v.stopNear(l, i, x, (y - o.y) / l.lay.ppu);
    }

    /// `s` in document pixels.
    fn stopRect(l: *Loaded, s: Stop) L.Rect {
        return l.lay.toView(s.page, s.rect);
    }

    /// Width of `s` as shown, in points.
    fn stopW(l: *Loaded, s: Stop) f64 {
        return if (l.lay.turned()) s.rect.h else s.rect.w;
    }

    /// Horizontal scroll position that centres `s`.
    fn stopX(v: *Viewer, l: *Loaded, s: Stop) f64 {
        const r = stopRect(l, s);
        return std.math.clamp(r.x + (r.w - v.p.vw) / 2, 0, v.maxScroll()[0]);
    }

    /// Centres `s` horizontally. Changes the zoom only when the width of `s`
    /// differs clearly, so that similar columns keep the same text size.
    fn fitStop(v: *Viewer, s: Stop) void {
        const l = v.doc() orelse return;
        v.p.column = s;
        const w = stopW(l, s) * l.lay.ppu;
        if (w > v.p.vw - 16 or w < 0.85 * (v.p.vw - 2 * L.pad)) {
            v.p.column_w = stopW(l, s);
            v.relayout();
        }
        v.p.tx = v.stopX(l, s);
        v.p.sx = v.p.tx;
    }

    /// Scrolls a screen along the column, then goes on to the next or the
    /// previous one. Returns false at the end of the document.
    fn columnStep(v: *Viewer, forward: bool) bool {
        const l = v.doc() orelse return false;
        const p = v.p;
        const s = v.currentStop(l);
        const r = stopRect(l, s);
        const step = p.vh - 48;
        if (if (forward) r.y + r.h > p.ty + p.vh + 4 else r.y < p.ty - 4) {
            v.fitStop(s);
            v.scrollTo(p.tx, if (forward) p.ty + step else @max(p.ty - step, stopRect(l, s).y - 12), true);
            return true;
        }
        const to = v.neighbour(l, s, forward) orelse return false;
        v.fitStop(to);
        const q = stopRect(l, to);
        const top = q.y - 12;
        v.scrollTo(p.tx, if (forward) top else @max(top, q.y + q.h + 12 - p.vh), false);
        return true;
    }

    /// The part read after or before `s`, on the same page or the next one.
    fn neighbour(v: *Viewer, l: *Loaded, s: Stop, forward: bool) ?Stop {
        var i = s.page;
        var all = v.pageStops(l, i);
        defer v.gpa.free(all);
        var k = s.idx;
        if (forward and k + 1 < all.len) {
            k += 1;
        } else if (!forward and k > 0 and k <= all.len) {
            k -= 1;
        } else {
            if (if (forward) i + 1 >= l.lay.sizes.len else i == 0) return null;
            i = if (forward) i + 1 else i - 1;
            v.gpa.free(all);
            all = v.pageStops(l, i);
            k = if (forward) 0 else all.len -| 1;
        }
        return if (k < all.len) .{ .page = i, .idx = k, .rect = all[k] } else wholePage(l, i);
    }

    fn scrollScreens(v: *Viewer, forward: bool, n: u32) void {
        if (v.p.zoom_mode == .fit_column) {
            var i: u32 = 0;
            while (i < n and v.columnStep(forward)) i += 1;
            return;
        }
        const d = (v.p.vh - 48) * @as(f64, @floatFromInt(n));
        v.scrollBy(0, if (forward) d else -d, true);
    }

    fn queueDraw(v: *Viewer) void {
        c.gtk_widget_queue_draw(v.area);
        const in_title = v.tabsInTitlebar();
        if ((c.gtk_widget_get_visible(v.tab_area) != 0) != in_title) {
            c.gtk_widget_set_visible(v.tab_area, @intFromBool(in_title));
            c.gtk_widget_set_visible(v.title_label, @intFromBool(!in_title));
        }
        if (in_title) c.gtk_widget_queue_draw(v.tab_area);
    }

    // ── rendering cache ─────────────────────────────────────────────────

    fn renderScale(v: *Viewer, l: *Loaded, i: usize) f64 {
        const s = l.lay.sizes[i];
        const scale = l.lay.ppu * v.device_scale;
        const px = s.w * s.h * scale * scale;
        return if (px > max_render_px) @sqrt(max_render_px / (s.w * s.h)) else scale;
    }

    fn stale(v: *Viewer, l: *Loaded, i: usize) bool {
        const e = l.cache[i] orelse return true;
        return e.outdated or @abs(e.scale - v.renderScale(l, i)) > 1e-6;
    }

    fn scheduleRender(v: *Viewer) void {
        v.wakeIdle();
    }

    /// Gives `b` a background copy of its file as it is now, which must have
    /// the same content as `b.doc`.
    fn renewCopy(v: *Viewer, b: *Buffer) void {
        dropCopy(b);
        b.edited.clearRetainingCapacity();
        const file = renderer.FileId.of(b.doc.path.ptr) orelse return;
        b.copy = v.render_thread.copyOf(&b.doc, file) catch null;
    }

    fn dropCopy(b: *Buffer) void {
        if (b.copy) |x| x.release();
        b.copy = null;
    }

    /// The copy to render page `i` of `b` from in the background. Null when
    /// it would come out different from `b.doc`. Highlights do not count:
    /// they are not part of the rendered page.
    fn copyFor(v: *Viewer, b: *Buffer, i: usize) ?*renderer.Copy {
        if (std.mem.indexOfScalar(usize, b.edited.items, i) != null) return null;
        for (b.stored.items) |o| if (o.page == i and c.poppler_annot_get_annot_type(o.obj) != c.POPPLER_ANNOT_HIGHLIGHT) return null;
        // An annotation being moved is hidden on its page.
        if (v.moving) |m| if (m.buf == b and m.page == i) return null;
        return b.copy;
    }

    /// The pages in view in `v.p`, and those with the ones next to them.
    fn nearPages(v: *Viewer, l: *Loaded) struct { first: usize, last: usize, lo: usize, hi: usize } {
        const first = l.lay.pageAt(v.p.sy);
        const most: usize = if (v.p.spread == .single) 8 else 17;
        const last = @min(l.lay.rowLast(l.lay.pageAt(v.p.sy + v.p.vh)), first + most);
        return .{ .first = first, .last = last, .lo = l.lay.rowFirst(first -| 1), .hi = l.lay.rowLast(@min(l.cache.len - 1, last + 1)) };
    }

    /// Starts rendering a stale page in view, or next to the view if `ahead`,
    /// in the background. A page that needs the main thread is rendered here;
    /// returns true then.
    fn renderOne(v: *Viewer, ahead: bool) bool {
        const l = v.doc() orelse return false;
        const near = v.nearPages(l);
        if (!ahead) {
            for (near.first..near.last + 1) |i| if (v.renderPage(l, i)) return true;
            return false;
        }
        for (near.last + 1..near.hi + 1) |i| if (v.renderPage(l, i)) return true;
        for (near.lo..near.first) |i| if (v.renderPage(l, i)) return true;
        for (l.cache, 0..) |*e, j| if (e.*) |x| if (j + 3 < near.lo or j > near.hi + 3) {
            x.free();
            e.* = null;
        };
        return false;
    }

    fn renderPage(v: *Viewer, l: *Loaded, i: usize) bool {
        if (!v.stale(l, i)) return false;
        const surf = v.renderFrom(l.buf, i, v.renderScale(l, i), false) orelse return false;
        setImage(&l.cache[i], surf, v.renderScale(l, i));
        v.queueDraw();
        return true;
    }

    /// Renders page `i` here if the background copy cannot. Otherwise starts
    /// a job for it, unless one is running, and returns null.
    fn renderFrom(v: *Viewer, b: *Buffer, i: usize, scale: f64, thumb: bool) ?*c.cairo_surface_t {
        const copy = v.copyFor(b, i) orelse return b.doc.render(i, scale, false);
        if (!v.render_thread.busy) v.render_thread.start(copy, i, scale, thumb);
        return null;
    }

    fn setImage(e: *?Cached, surf: *c.cairo_surface_t, scale: f64) void {
        if (e.*) |old| old.free();
        e.* = .{ .surface = surf, .scale = scale };
    }

    /// Takes the page that the background thread rendered.
    fn pageRendered(v: *Viewer) void {
        const job = v.render_thread.take();
        defer if (job.surface) |s| c.cairo_surface_destroy(s);
        v.wakeIdle();
        const b = for (v.panes.items) |q| {
            const l = q.loaded orelse continue;
            if (l.buf.copy) |x| if (x.serial == job.serial) break l.buf;
        } else return;
        const surf = job.surface orelse return dropCopy(b);
        // Changed since the job started.
        if (v.copyFor(b, job.page) == null) return;
        if (job.thumb) {
            if (thumbStale(b, job.page, job.scale)) setImage(&b.thumbs[job.page], c.cairo_surface_reference(surf).?, job.scale);
            return v.queueDraw();
        }
        const saved = v.p;
        defer v.p = saved;
        for (v.panes.items) |q| {
            const l = if (q.loaded) |*x| x else continue;
            if (l.buf != b or q.tab != v.tab()) continue;
            v.p = q;
            const near = v.nearPages(l);
            if (job.page < near.lo or job.page > near.hi or !v.stale(l, job.page)) continue;
            setImage(&l.cache[job.page], c.cairo_surface_reference(surf).?, job.scale);
        }
        v.queueDraw();
    }

    fn thumbScale(v: *Viewer, b: *Buffer, i: usize, turned: bool) f64 {
        const s = b.doc.sizes[i];
        const box_h = b.thumb_box_h[@intFromBool(turned)];
        return thumbs.fitScale(if (turned) .{ .w = s.h, .h = s.w } else s, thumbs.box_w, box_h) * v.device_scale;
    }

    /// Whether a thumbnail must be rendered again to be shown at `scale`. One
    /// that is larger will do: panes can show a document upright and turned.
    fn thumbStale(b: *Buffer, i: usize, scale: f64) bool {
        const e = b.thumbs[i] orelse return true;
        return e.outdated or e.scale < scale - 1e-6;
    }

    /// Height of the thumbnail boxes for the pages as shown.
    fn thumbBoxH(l: *const Loaded) f64 {
        return l.buf.thumb_box_h[@intFromBool(l.lay.turned())];
    }

    /// Like `renderOne`, for a stale thumbnail drawn in the last frame.
    fn renderThumb(v: *Viewer) bool {
        for (v.thumb_want) |want| {
            const b = want.buf orelse continue;
            if (want.lo >= b.thumbs.len) continue;
            for (want.lo..@min(want.hi, b.thumbs.len - 1) + 1) |i| {
                const scale = v.thumbScale(b, i, want.turned);
                if (!thumbStale(b, i, scale)) continue;
                const surf = v.renderFrom(b, i, scale, true) orelse continue;
                setImage(&b.thumbs[i], surf, scale);
                v.queueDraw();
                return true;
            }
        }
        return false;
    }

    // ── thumbnails ──────────────────────────────────────────────────────

    /// The grid for the focused pane's document.
    fn thumbGrid(v: *Viewer) ?thumbs.Grid {
        const l = v.doc() orelse return null;
        return thumbs.Grid.init(l.lay.sizes.len, v.p.w, thumbBoxH(l));
    }

    fn openThumbs(v: *Viewer) void {
        if (v.doc() == null) return v.toast("No document", .{});
        const g = v.thumbGrid().?;
        v.thumb_sel = v.currentPage();
        v.thumb_count = 0;
        // Open centered on the current page.
        const y = g.cell(v.thumb_sel)[1] - (v.p.h - g.box_h - thumbs.label_h) / 2;
        v.thumb_scroll = std.math.clamp(y, 0, @max(0, g.height() - v.p.h));
        v.mode = .thumbs;
    }

    fn thumbKey(v: *Viewer, key: input.Key) void {
        const g = v.thumbGrid() orelse {
            v.mode = .normal;
            return;
        };
        if (key.special == null and !key.ctrl and key.char >= '0' and key.char <= '9') {
            v.thumb_count = v.thumb_count *| 10 +| @as(u32, @intCast(key.char - '0'));
            return;
        }
        const count = v.thumb_count;
        v.thumb_count = 0;
        const n: usize = @max(1, count);
        const rows_per_screen: usize = @intFromFloat(@max(1, @floor(v.p.h / g.cellH())));
        const sel = v.thumb_sel;
        const dir: ?thumbs.Dir = if (key.special) |sp| switch (sp) {
            .left => .left,
            .right => .right,
            .up => .up,
            .down => .down,
            else => null,
        } else if (key.ctrl) null else switch (key.char) {
            'h' => .left,
            'l' => .right,
            'k' => .up,
            'j' => .down,
            else => null,
        };
        if (dir) |d| {
            v.thumb_sel = thumbs.step(sel, g.n, g.cols, d, n);
        } else if (key.special) |sp| switch (sp) {
            .escape => v.mode = .normal,
            .enter => return v.pickThumb(sel),
            .page_down => v.thumb_sel = thumbs.step(sel, g.n, g.cols, .down, rows_per_screen * n),
            .page_up => v.thumb_sel = thumbs.step(sel, g.n, g.cols, .up, rows_per_screen * n),
            .home => v.thumb_sel = 0,
            .end => v.thumb_sel = g.n - 1,
            else => {},
        } else if (key.ctrl) switch (key.char) {
            'd' => v.thumb_sel = thumbs.step(sel, g.n, g.cols, .down, @max(1, rows_per_screen / 2) * n),
            'u' => v.thumb_sel = thumbs.step(sel, g.n, g.cols, .up, @max(1, rows_per_screen / 2) * n),
            'f' => v.thumb_sel = thumbs.step(sel, g.n, g.cols, .down, rows_per_screen * n),
            'b' => v.thumb_sel = thumbs.step(sel, g.n, g.cols, .up, rows_per_screen * n),
            'c' => v.mode = .normal,
            else => {},
        } else switch (key.char) {
            ' ', 'o' => return v.pickThumb(sel),
            'g' => v.thumb_sel = if (count > 0) @min(g.n, count) - 1 else 0,
            'G' => v.thumb_sel = if (count > 0) @min(g.n, count) - 1 else g.n - 1,
            'q', 't' => v.mode = .normal,
            else => {},
        }
        v.thumb_scroll = g.reveal(v.thumb_sel, v.thumb_scroll, v.p.h);
    }

    /// Jumps the focused pane to page `i` and closes the grid.
    fn pickThumb(v: *Viewer, i: usize) void {
        v.mode = .normal;
        if (i != v.currentPage()) v.gotoPage(i, null, true);
    }

    fn toggleStrip(v: *Viewer) void {
        v.strip = !v.strip;
        v.strip_page = null;
        v.queueDraw();
    }

    /// The page of the strip cell under canvas point (x, y).
    fn stripAt(v: *Viewer, x: f64, y: f64) ?usize {
        if (!v.strip or x >= thumbs.strip_w) return null;
        const l = v.doc() orelse return null;
        const top = v.stripTop();
        const cell = thumbBoxH(l) + thumbs.label_h;
        const cy = y - top + v.strip_scroll - thumbs.strip_pad;
        if (cy < 0) return null;
        const i: usize = @intFromFloat(@floor(cy / cell));
        return if (i < l.lay.sizes.len) i else null;
    }

    fn stripTop(v: *Viewer) f64 {
        return v.tabBarH();
    }

    /// Tabs go into the title bar instead of a row of their own.
    fn tabsInTitlebar(v: *Viewer) bool {
        return v.cfg.settings.tabs_in_titlebar and v.tabs.items.len > 1;
    }

    /// Height of the tab row on the canvas.
    fn tabBarH(v: *Viewer) f64 {
        return if (v.tabs.items.len > 1 and !v.cfg.settings.tabs_in_titlebar) tab_h else 0;
    }

    // ── keyboard ────────────────────────────────────────────────────────

    fn handleKey(v: *Viewer, keyval: c_uint, state: c_uint) bool {
        const special: ?input.Special = switch (keyval) {
            c.GDK_KEY_Escape => .escape,
            c.GDK_KEY_Return, c.GDK_KEY_KP_Enter => .enter,
            c.GDK_KEY_Tab => .tab,
            c.GDK_KEY_ISO_Left_Tab => if (v.mode == .command) .backtab else .tab,
            c.GDK_KEY_BackSpace => .backspace,
            c.GDK_KEY_Up, c.GDK_KEY_KP_Up => .up,
            c.GDK_KEY_Down, c.GDK_KEY_KP_Down => .down,
            c.GDK_KEY_Left, c.GDK_KEY_KP_Left => .left,
            c.GDK_KEY_Right, c.GDK_KEY_KP_Right => .right,
            c.GDK_KEY_Page_Up, c.GDK_KEY_KP_Page_Up => .page_up,
            c.GDK_KEY_Page_Down, c.GDK_KEY_KP_Page_Down => .page_down,
            c.GDK_KEY_Home, c.GDK_KEY_KP_Home => .home,
            c.GDK_KEY_End, c.GDK_KEY_KP_End => .end,
            c.GDK_KEY_F1 => .f1,
            c.GDK_KEY_F11 => .f11,
            else => null,
        };
        const ch: u21 = if (special == null) std.math.cast(u21, c.gdk_keyval_to_unicode(keyval)) orelse 0 else 0;
        if (special == null and ch == 0) return false;
        const key: input.Key = .{ .char = ch, .special = special, .ctrl = (state & c.GDK_CONTROL_MASK) != 0 };
        if (v.preview) |preview| {
            if (preview.keyboard and preview.surface != null and !key.ctrl) {
                const step = v.cfg.settings.scroll_step;
                switch (ch) {
                    'h' => return v.scrollPreview(-step, 0),
                    'l' => return v.scrollPreview(step, 0),
                    'j' => return v.scrollPreview(0, step),
                    'k' => return v.scrollPreview(0, -step),
                    else => {},
                }
            }
        }
        const follow_link = v.preview != null and v.preview.?.keyboard and special == .enter;
        const dismiss = v.preview != null and special == .escape;
        if (follow_link) v.follow(v.preview.?.target);
        v.clearPreview();
        if (follow_link or dismiss) {
            v.queueDraw();
            return true;
        }
        switch (v.mode) {
            .normal => v.normalKey(key),
            .command, .search, .password, .note => v.lineKey(key),
            .outline => v.outlineKey(key),
            .visual => v.visualKey(key),
            .annots => v.annotsKey(key),
            .figures => v.figuresKey(key),
            .bookmarks => v.bookmarksKey(key),
            .recent => v.recentKey(key),
            .move => v.moveKey(key),
            .thumbs => v.thumbKey(key),
            .draw => v.drawKey(key),
            .hints => v.hintKey(key),
            .help => v.mode = .normal,
        }
        v.queueDraw();
        return true;
    }

    fn normalKey(v: *Viewer, key: input.Key) void {
        const r = v.parser.feed(key);
        const n = r.count orelse 1;
        const nf: f64 = @floatFromInt(n);
        switch (r.action) {
            .none, .pending => {},
            .cancel => v.p.clearSearch(),
            .scroll_down => v.scrollBy(0, v.cfg.settings.scroll_step * nf, true),
            .scroll_up => v.scrollBy(0, -v.cfg.settings.scroll_step * nf, true),
            .scroll_left => v.scrollBy(-v.cfg.settings.scroll_step * nf, 0, true),
            .scroll_right => v.scrollBy(v.cfg.settings.scroll_step * nf, 0, true),
            .half_down => v.scrollBy(0, v.p.vh / 2 * nf, true),
            .half_up => v.scrollBy(0, -v.p.vh / 2 * nf, true),
            .screen_down => v.scrollScreens(true, n),
            .screen_up => v.scrollScreens(false, n),
            .next_page => {
                const l = v.doc() orelse return;
                var i = v.currentPage();
                for (0..n) |_| i = @min(l.lay.rowLast(i) + 1, l.lay.sizes.len - 1);
                v.gotoPage(i, null, false);
            },
            .prev_page => {
                const l = v.doc() orelse return;
                const cur = v.currentPage();
                // A partially scrolled page counts as the first step back.
                const partly = l.lay.offsets[cur] - L.gap < v.p.ty - 2;
                var i = l.lay.rowFirst(cur);
                for (0..if (partly) n - 1 else n) |_| i = l.lay.rowFirst(i -| 1);
                v.gotoPage(i, null, false);
            },
            .goto_first => {
                v.pushJump();
                v.scrollTo(v.p.tx, 0, true);
            },
            .goto_last => {
                v.pushJump();
                v.scrollTo(v.p.tx, v.maxScroll()[1], true);
            },
            .goto_page => v.gotoPage(n -| 1, null, true),
            .zoom_in => v.setZoom(v.p.zoom_pct * std.math.pow(f64, 1.15, nf)),
            .zoom_out => v.setZoom(v.p.zoom_pct / std.math.pow(f64, 1.15, nf)),
            .zoom_reset => v.setZoom(100),
            .fit_width => v.setFit(.fit_width),
            .fit_page => v.setFit(.fit_page),
            .fit_column => v.setFitColumn(),
            .rotate => v.rotate(n),
            .two_pages => v.cycleSpread(),
            .search => v.beginLine(.search),
            .command => v.beginLine(.command),
            .search_next => v.nextMatch(true, n),
            .search_prev => v.nextMatch(false, n),
            .recolor => {
                v.dark = !v.dark;
                v.toast("Dark pages {s}", .{if (v.dark) "on" else "off"});
            },
            .fullscreen => v.toggleFullscreen(),
            .outline => v.openOutline(),
            .help => v.mode = .help,
            .hints, .preview_hints => v.startHints(r.action == .preview_hints),
            .word_hints => v.startWordHints(false),
            .visual => v.startVisual(),
            .annots => v.openAnnots(),
            .figures => v.openFigures(),
            .bookmarks => v.openBookmarks(),
            .set_mark => v.setBookmark(&.{r.mark}),
            .goto_mark => if (r.mark == '\'') v.jumpSwap() else v.gotoBookmark(&.{r.mark}),
            .thumbnails => v.openThumbs(),
            .thumb_strip => v.toggleStrip(),
            .draw => v.enterDraw(),
            .jump_back => v.jumpBack(),
            .jump_forward => v.jumpForward(),
            .reload => if (v.allowDiscard(v.reloadLoses(), false, ":reload!")) if (v.doc()) |l| v.reloadBuffer(l.buf),
            .print => v.print(),
            .open => if (v.allowDiscard(v.openLoses(), false, ":open! <path>")) v.openDialog(),
            .recent => v.openRecent(),
            .quit => v.closePane(false, "q again"),
            .tab_next => if (r.count) |k| v.gotoTab(k) else v.cycleTab(true, 1),
            .tab_prev => v.cycleTab(false, n),
            .split_rows => v.splitPane(false, null),
            .split_cols => v.splitPane(true, null),
            .focus_left => v.focusDir(.left, n),
            .focus_down => v.focusDir(.down, n),
            .focus_up => v.focusDir(.up, n),
            .focus_right => v.focusDir(.right, n),
            .focus_next => v.cyclePane(true, r.count),
            .focus_prev => v.cyclePane(false, r.count),
            .close_pane => v.closePane(false, "^w q again"),
            .only_pane => v.onlyPane(false),
            .equalize => {
                equalize(v.tab().root);
                v.queueDraw();
            },
            .grow_h => v.resizePane(false, 0.05 * nf),
            .shrink_h => v.resizePane(false, -0.05 * nf),
            .grow_w => v.resizePane(true, 0.05 * nf),
            .shrink_w => v.resizePane(true, -0.05 * nf),
            .pane_to_tab => v.paneToTab(),
        }
    }

    fn toggleFullscreen(v: *Viewer) void {
        v.fullscreen = !v.fullscreen;
        if (v.fullscreen) c.gtk_window_fullscreen(@ptrCast(v.window)) else c.gtk_window_unfullscreen(@ptrCast(v.window));
    }

    fn beginLine(v: *Viewer, m: Mode) void {
        v.clearPreview();
        v.endCompletion();
        v.mode = m;
        v.line_len = 0;
        v.line_id +%= 1;
    }

    fn lineKey(v: *Viewer, key: input.Key) void {
        if (key.special) |ks| if (ks == .tab or ks == .backtab) {
            if (v.mode == .command) v.complete(ks == .tab);
            return;
        };
        v.endCompletion();
        if (key.special) |s| switch (s) {
            .escape => switch (v.mode) {
                .note => v.cancelNote(),
                .password => v.skipLocked(),
                else => v.mode = .normal,
            },
            .enter => {
                const m = v.mode;
                if (m == .password) return if (v.line_len > 0) v.unlock();
                v.mode = .normal;
                const text_ = v.line[0..v.line_len];
                switch (m) {
                    .search => v.runSearch(text_),
                    .note => v.finishNote(text_),
                    else => v.runCommand(text_),
                }
            },
            .up, .down => if (v.mode == .note and v.isTextNote()) v.textSize(if (s == .up) 1 else -1),
            .backspace => {
                if (v.line_len == 0) {
                    if (v.mode != .note and v.mode != .password) v.mode = .normal;
                    return;
                }
                var i = v.line_len - 1;
                while (i > 0 and (v.line[i] & 0xC0) == 0x80) i -= 1;
                v.line_len = i;
            },
            else => {},
        } else if (key.ctrl) {
            if (key.char == 'u') {
                v.line_len = 0;
            } else if (key.char == 'v' or key.char == 'V') {
                v.paste_id = v.line_id;
                c.gdk_clipboard_read_text_async(c.gtk_widget_get_clipboard(v.area), null, &onPaste, v);
            } else if (v.mode == .note and v.isTextNote()) switch (key.char) {
                'f' => v.text_style.font = (v.text_style.font + 1) % docmod.text_fonts.len,
                'k' => {
                    var k: usize = 0;
                    for (docmod.text_colors, 0..) |col, j| if (std.mem.eql(u8, &col, &v.text_style.color)) {
                        k = j + 1;
                    };
                    v.text_style.color = docmod.text_colors[k % docmod.text_colors.len];
                },
                '=', '+' => v.textSize(1),
                '-', '_' => v.textSize(-1),
                else => {},
            };
        } else {
            var buf: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(key.char, &buf) catch return;
            if (v.line_len + len > v.line.len) return;
            @memcpy(v.line[v.line_len..][0..len], buf[0..len]);
            v.line_len += len;
        }
    }

    fn pasteText(v: *Viewer, text_: []const u8) void {
        switch (v.mode) {
            .command, .search, .password, .note => {},
            else => return,
        }
        // The clipboard answers later, maybe after another prompt has opened.
        if (v.paste_id != v.line_id) return;
        v.endCompletion();
        v.line_len = input.paste(&v.line, v.line_len, text_) orelse return v.toast("The clipboard text is too long", .{});
        v.queueDraw();
    }

    fn endCompletion(v: *Viewer) void {
        v.comp_items = &.{};
        v.comp_idx = null;
        v.comp_scroll = 0;
        _ = v.comp_arena.reset(.retain_capacity);
    }

    /// Tab / Shift+Tab on the command line: completes the last word to the
    /// longest prefix its candidates share, then cycles through them.
    fn complete(v: *Viewer, forward: bool) void {
        const n = v.comp_items.len;
        if (n > 1) {
            const i: usize = if (v.comp_idx) |i|
                (if (forward) (i + 1) % n else (i + n - 1) % n)
            else if (forward) 0 else n - 1;
            v.comp_idx = i;
            return v.setWord(v.comp_items[i]);
        }
        v.endCompletion();
        const ctx = completion.context(v.line[0..v.line_len]);
        const a = v.comp_arena.allocator();
        const items: []const []const u8 = switch (ctx.source) {
            .none => &.{},
            .list => |list| completion.filter(a, list, ctx.word) catch &.{},
            .path => listFiles(a, ctx.word) catch &.{},
            .bookmark => v.listBookmarks(a, ctx.word) catch &.{},
            .font => |f| listFonts(a, ctx.word, f.mono) catch &.{},
        };
        v.comp_start = ctx.start;
        if (items.len == 0) return v.toast("No completions", .{});
        if (items.len == 1) {
            v.setWord(items[0]);
            return v.endCompletion();
        }
        v.comp_items = items;
        const common = completion.commonPrefix(items);
        if (common.len > ctx.word.len) return v.setWord(common);
        v.comp_idx = 0;
        v.setWord(items[0]);
    }

    /// The names of the document's bookmarks that start with `word`, sorted.
    fn listBookmarks(v: *Viewer, a: std.mem.Allocator, word: []const u8) ![]const []const u8 {
        const l = v.doc() orelse return &.{};
        var out: std.ArrayList([]const u8) = .empty;
        for (l.buf.bookmarks.items) |m| {
            if (std.mem.startsWith(u8, m.name, word)) try out.append(a, try a.dupe(u8, m.name));
        }
        std.mem.sort([]const u8, out.items, {}, lessStr);
        return out.items;
    }

    /// Replaces the word being completed with `word`.
    fn setWord(v: *Viewer, word: []const u8) void {
        const n = @min(word.len, v.line.len - v.comp_start);
        @memcpy(v.line[v.comp_start..][0..n], word[0..n]);
        v.line_len = v.comp_start + n;
        v.queueDraw();
    }

    fn runCommand(v: *Viewer, text: []const u8) void {
        switch (input.parseCommand(text)) {
            .empty => {},
            .unknown => v.toast("Unknown command: {s}", .{text}),
            .quit => |force| v.closePane(force, ":q again"),
            .quit_all => |force| v.quitAll(force),
            .write => |w| _ = v.write(w.path, w.force),
            .export_notes => |e| v.exportNotes(e.path, e.force),
            .write_quit => |force| if (v.write("", force)) v.closePane(true, ""),
            .open => |o| {
                if (!v.allowDiscard(v.openLoses(), o.force, ":open! <path>")) return;
                var buf: [4096]u8 = undefined;
                _ = v.openPath((expandPath(o.path, &buf) orelse return v.toast("Path too long", .{})).ptr);
            },
            .split => |sp| {
                var buf: [4096]u8 = undefined;
                if (sp.path.len == 0) return v.splitPane(sp.cols, null);
                v.splitPane(sp.cols, (expandPath(sp.path, &buf) orelse return v.toast("Path too long", .{})).ptr);
            },
            .close => |force| if (v.p.node.parent == null) v.toast("Cannot close the last pane of a tab", .{}) else v.closePane(force, ":close!"),
            .only => |force| v.onlyPane(force),
            .tab_new => |p| {
                var buf: [4096]u8 = undefined;
                if (p.len == 0) {
                    _ = v.newTab(null);
                    return;
                }
                _ = v.newTab((expandPath(p, &buf) orelse return v.toast("Path too long", .{})).ptr);
            },
            .tab_close => |force| if (v.tabs.items.len == 1) v.toast("Cannot close the last tab", .{}) else v.closeTab(force),
            .tab_only => |force| v.onlyTab(force),
            .tab_next => |k| v.gotoTab(k),
            .tab_prev => |k| v.cycleTab(false, k),
            .annots => v.openAnnots(),
            .figures => v.openFigures(),
            .bookmarks => v.openBookmarks(),
            .bmark => |name| v.setBookmark(name),
            .bdelete => |name| v.deleteBookmark(name),
            .bjump => |name| v.gotoBookmark(name),
            .page => |n| v.gotoPage(n -| 1, null, true),
            .zoom => |z| v.setZoom(z),
            .fit_width => v.setFit(.fit_width),
            .fit_page => v.setFit(.fit_page),
            .fit_column => v.setFitColumn(),
            .rotate => v.rotate(1),
            .two_pages => v.cycleSpread(),
            .recolor => v.dark = !v.dark,
            .help => v.mode = .help,
            .outline => v.openOutline(),
            .fullscreen => v.toggleFullscreen(),
            .reload => |force| if (v.allowDiscard(v.reloadLoses(), force, ":reload!")) if (v.doc()) |l| v.reloadBuffer(l.buf),
            .restore => v.restoreSession(),
            .print => v.print(),
            .config => |line| v.applyConfig(line),
        }
    }

    /// Replacing the focused pane's document drops its last view.
    fn openLoses(v: *Viewer) bool {
        v.p.closing = true;
        return v.wouldLose();
    }

    /// Reloading replaces the buffer in every pane that shows it.
    fn reloadLoses(v: *Viewer) bool {
        return if (v.doc()) |l| l.buf.unsaved() else false;
    }

    /// False (with a hint naming `force_cmd`) when unsaved annotations would be lost.
    fn allowDiscard(v: *Viewer, lose: bool, force: bool, comptime force_cmd: []const u8) bool {
        if (force or !lose) return true;
        v.toast("Unsaved changes to the PDF's annotations \u{2014} :w first, or " ++ force_cmd, .{});
        return false;
    }

    /// Saves to `arg`, or to the open file when empty. Unless `force`, the open
    /// file is not overwritten when another program changed it. Returns true
    /// on success.
    fn write(v: *Viewer, arg: []const u8, force: bool) bool {
        const l = v.doc() orelse {
            v.toast("No document", .{});
            return false;
        };
        var buf: [4096]u8 = undefined;
        const target = expandPath(if (arg.len > 0) arg else l.buf.doc.path, &buf) orelse {
            v.toast("Path too long", .{});
            return false;
        };
        const b = l.buf;
        // Write to the file behind a symlink; replacing the link itself would
        // leave that file without the annotations.
        var real_buf: [std.c.PATH_MAX]u8 = undefined;
        var open_buf: [std.c.PATH_MAX]u8 = undefined;
        const real = realPath(target, &real_buf);
        const own = std.mem.eql(u8, real, realPath(b.doc.path, &open_buf));
        if (own and !force and changedOnDisk(b)) {
            v.toast("The file changed on disk \u{2014} :w! to overwrite it, :w <path> to save a copy", .{});
            return false;
        }
        const lock = if (own) lockStore() else null;
        defer unlockStore(lock);
        // The store file is removed below, so take in what other windows added to it.
        const synced = own and b.hash != null and v.syncStore(b);
        var err = std.mem.zeroes([512]u8);
        b.doc.save(real.ptr, &err) catch {
            v.toast("Cannot save: {s}", .{std.mem.sliceTo(&err, 0)});
            return false;
        };
        v.toast("Saved {s}", .{std.fs.path.basename(target)});
        if (own) {
            // The stored annotations are now part of the file, whose content
            // (and so its store key) changed: retire the old entry. Bookmarks
            // and the reading position are not in the file, so they move to
            // the new key.
            b.dirty = false;
            b.store_failed = false;
            b.outdated = false;
            b.clearStored(v.gpa);
            b.clearBase(v.gpa);
            if (synced) removeStore(b);
            b.removePos();
            b.file_hash = hashFile(b.doc.path.ptr);
            b.hash = b.file_hash;
            v.renewCopy(b);
            b.savePos();
            if (b.hash != null and b.bookmarks.items.len > 0) _ = v.syncStore(b);
        }
        return true;
    }

    // ── search ──────────────────────────────────────────────────────────

    fn runSearch(v: *Viewer, text: []const u8) void {
        const l = v.doc() orelse return;
        if (text.len > 0) {
            const n = @min(text.len, v.query.len - 1);
            @memcpy(v.query[0..n], text[0..n]);
            v.query_len = n;
        }
        if (v.query_len == 0) return;
        v.query[v.query_len] = 0;
        const q = v.query[0..v.query_len :0];
        var case_sensitive = false;
        for (q) |ch| if (std.ascii.isUpper(ch)) {
            case_sensitive = true;
        };
        v.p.clearSearch();
        v.p.search = .{
            .scan = .{ .from = l.lay.readingFrom(v.p.ty), .pages = l.buf.doc.pages.len },
            .case_sensitive = case_sensitive,
            .tx = v.p.tx,
            .ty = v.p.ty,
        };
        @memcpy(v.p.search.?.query[0..q.len], q);
        // Short documents are done before the next frame.
        if (!v.searchPages(l, 100)) return;
        if (v.p.match_idx) |i| v.toast("{d} of {d} matches", .{ i + 1, v.p.matches.items.len });
    }

    /// Continues the pane's search for up to `ms` and shows its first match.
    /// Returns whether all pages are done.
    fn searchPages(v: *Viewer, l: *Loaded, ms: i64) bool {
        const p = v.p;
        const s = if (p.search) |*x| x else return true;
        const until = c.g_get_monotonic_time() + ms * 1000;
        const shown = s.scan.percent();
        while (s.scan.page()) |i| {
            l.buf.doc.search(i, &s.query, s.case_sensitive, &p.matches) catch {};
            s.scan.done += 1;
            if (p.match_idx == null) if (s.scan.first(p.matches.items)) |k| {
                p.match_idx = k;
                p.match_unseen = !(v.isFocus() and v.mode == .normal and p.tx == s.tx and p.ty == s.ty);
                if (!p.match_unseen) {
                    v.pushJump();
                    v.showMatch();
                }
            };
            if (c.g_get_monotonic_time() > until) break;
        }
        if (s.scan.page() != null) {
            if (s.scan.percent() != shown) v.queueDraw();
            v.wakeIdle();
            return false;
        }
        p.match_idx = s.scan.sort(p.matches.items, p.match_idx);
        if (p.matches.items.len == 0 and v.isFocus()) v.toast("No matches for \u{201c}{s}\u{201d}", .{std.mem.sliceTo(&s.query, 0)});
        p.search = null;
        v.queueDraw();
        return true;
    }

    /// Whether the search has got as far as the match `count` further on.
    fn matchFound(v: *Viewer, forward: bool, count: u32) bool {
        if (v.p.search == null) return true;
        const cur = v.p.match_idx orelse return false;
        return if (forward) cur + count < v.p.matches.items.len else count <= cur;
    }

    fn nextMatch(v: *Viewer, forward: bool, count: u32) void {
        const l = v.doc() orelse return;
        if (v.p.search != null and !v.p.match_unseen) {
            const until = c.g_get_monotonic_time() + 300 * 1000;
            const first = v.p.match_idx == null;
            while (!v.matchFound(forward, count) and c.g_get_monotonic_time() < until) {
                _ = v.searchPages(l, 10);
                if (first and v.p.match_idx != null) break;
            }
            if (first and v.p.match_idx != null) {
                if (!v.p.match_unseen) return;
            } else if (first and v.p.search == null) {
                return; // It said that there are no matches.
            } else if (!v.matchFound(forward, count)) return v.toast("Still searching", .{});
        }
        if (v.p.match_unseen) {
            v.p.match_unseen = false;
            v.pushJump();
            return v.showMatch();
        }
        const total = v.p.matches.items.len;
        if (total == 0) {
            if (v.query_len > 0) return v.runSearch("");
            return v.toast("No active search", .{});
        }
        const cur = v.p.match_idx orelse 0;
        const step = count % total;
        const next = if (forward) (cur + step) % total else (cur + total - step) % total;
        const wrapped = if (forward) next < cur else next > cur;
        v.p.match_idx = next;
        v.showMatch();
        // The numbers are not final before the search is done.
        if (v.p.search == null) v.toast("{d} of {d}{s}", .{ next + 1, total, if (wrapped) "  \u{00b7}  wrapped" else "" });
    }

    fn showMatch(v: *Viewer) void {
        const l = v.doc() orelse return;
        const m = v.p.matches.items[v.p.match_idx orelse return];
        const r = l.lay.toView(m.page, m.rect);
        const y = r.y;
        const x = r.x;
        var ty = v.p.ty;
        var tx = v.p.tx;
        if (y < ty + v.p.vh * 0.1 or y > ty + v.p.vh * 0.8) ty = y - v.p.vh * 0.3;
        if (x < tx or x > tx + v.p.vw - 60) tx = x - v.p.vw * 0.3;
        v.scrollTo(tx, ty, true);
    }

    // ── outline ─────────────────────────────────────────────────────────

    fn openOutline(v: *Viewer) void {
        const l = v.doc() orelse return v.toast("No document", .{});
        if (l.buf.doc.outline.len == 0) return v.toast("This document has no outline", .{});
        const cur = v.currentPage();
        v.outline_sel = 0;
        for (l.buf.doc.outline, 0..) |e, i| {
            const t = e.target orelse continue;
            if (t == .page and t.page.index <= cur) v.outline_sel = i;
        }
        v.outline_top = v.outline_sel -| 6;
        v.mode = .outline;
    }

    fn outlineKey(v: *Viewer, key: input.Key) void {
        const l = v.doc() orelse return;
        const n = l.buf.doc.outline.len;
        const sel = v.outline_sel;
        var next: usize = sel;
        if (key.special) |s| switch (s) {
            .escape, .tab => v.mode = .normal,
            .enter, .right => return v.followOutline(),
            .up => next = sel -| 1,
            .down => next = sel + 1,
            .page_up => next = sel -| 10,
            .page_down => next = sel + 10,
            .home => next = 0,
            .end => next = n - 1,
            else => {},
        } else if (key.ctrl) switch (key.char) {
            'd', 'f' => next = sel + 10,
            'u', 'b' => next = sel -| 10,
            else => {},
        } else switch (key.char) {
            'j' => next = sel + 1,
            'k' => next = sel -| 1,
            'g' => next = 0,
            'G' => next = n - 1,
            'l', 'o', ' ' => return v.followOutline(),
            'q' => v.mode = .normal,
            else => {},
        }
        v.outline_sel = @min(next, n - 1);
    }

    fn followOutline(v: *Viewer) void {
        const l = v.doc() orelse return;
        v.mode = .normal;
        if (l.buf.doc.outline[v.outline_sel].target) |t| v.follow(t);
    }

    // ── bookmarks ───────────────────────────────────────────────────────

    /// Puts the bookmark `name` at the current position, moving it when it exists.
    fn setBookmark(v: *Viewer, name: []const u8) void {
        const l = v.doc() orelse return v.toast("No document", .{});
        if (name.len == 0) return v.toast("Missing bookmark name", .{});
        const page = v.currentPage();
        const offset = l.lay.upright(.{ .page = page, .offset_pt = (v.p.ty - l.lay.offsets[page]) / l.lay.ppu }).offset_pt;
        _ = bmarks.set(&l.buf.bookmarks, v.gpa, name, @intCast(page), offset) catch return v.toast("Out of memory", .{});
        if (l.buf.hash == null) return v.toast("Bookmark {s} set for this session only: the store is unavailable", .{name});
        // Before saving, so that an error from the store replaces it.
        v.toast("Bookmark {s} set on page {d}", .{ name, page + 1 });
        v.saveStore(l.buf);
    }

    /// Index of the bookmark `name`; reports when there is none.
    fn findBookmark(v: *Viewer, l: *Loaded, name: []const u8) ?usize {
        if (bmarks.find(l.buf.bookmarks.items, name)) |i| return i;
        if (name.len == 0) v.toast("Missing bookmark name", .{}) else v.toast("No bookmark {s}", .{name});
        return null;
    }

    fn gotoBookmark(v: *Viewer, name: []const u8) void {
        const l = v.doc() orelse return v.toast("No document", .{});
        v.jumpToBookmark(l, v.findBookmark(l, name) orelse return);
    }

    fn jumpToBookmark(v: *Viewer, l: *Loaded, i: usize) void {
        const m = l.buf.bookmarks.items[i];
        v.pushJump();
        v.scrollTo(v.p.tx, l.lay.resolve(l.lay.fromUpright(.{ .page = m.page, .offset_pt = m.offset })), true);
    }

    fn deleteBookmark(v: *Viewer, name: []const u8) void {
        const l = v.doc() orelse return v.toast("No document", .{});
        const i = v.findBookmark(l, name) orelse return;
        bmarks.remove(&l.buf.bookmarks, v.gpa, i);
        v.toast("Bookmark {s} deleted", .{name});
        v.saveStore(l.buf);
    }

    fn openBookmarks(v: *Viewer) void {
        const l = v.doc() orelse return v.toast("No document", .{});
        const items = l.buf.bookmarks.items;
        if (items.len == 0) return v.toast("No bookmarks \u{2014} :bmark NAME or ma adds one", .{});
        const cur = v.currentPage();
        v.bmark_sel = 0;
        for (items, 0..) |m, i| {
            if (m.page <= cur) v.bmark_sel = i;
        }
        v.bmark_top = v.bmark_sel -| 6;
        v.mode = .bookmarks;
    }

    fn bookmarksKey(v: *Viewer, key: input.Key) void {
        const l = v.doc() orelse return;
        const n = l.buf.bookmarks.items.len;
        if (n == 0) {
            v.mode = .normal;
            return;
        }
        const sel = @min(v.bmark_sel, n - 1);
        var next: usize = sel;
        if (key.special) |s| switch (s) {
            .escape => v.mode = .normal,
            .enter, .right => return v.followBookmark(l, sel),
            .up => next = sel -| 1,
            .down => next = sel + 1,
            .page_up => next = sel -| 10,
            .page_down => next = sel + 10,
            .home => next = 0,
            .end => next = n - 1,
            else => {},
        } else if (key.ctrl) switch (key.char) {
            'd', 'f' => next = sel + 10,
            'u', 'b' => next = sel -| 10,
            else => {},
        } else switch (key.char) {
            'j' => next = sel + 1,
            'k' => next = sel -| 1,
            'g' => next = 0,
            'G' => next = n - 1,
            'l', 'o', ' ' => return v.followBookmark(l, sel),
            'd' => {
                bmarks.remove(&l.buf.bookmarks, v.gpa, sel);
                v.saveStore(l.buf);
                // Saving can bring in or drop other windows' bookmarks.
                const left = l.buf.bookmarks.items.len;
                if (left == 0) v.mode = .normal else v.bmark_sel = @min(sel, left - 1);
                return;
            },
            'q', 'B' => v.mode = .normal,
            else => {},
        }
        v.bmark_sel = @min(next, n - 1);
    }

    fn followBookmark(v: *Viewer, l: *Loaded, i: usize) void {
        v.mode = .normal;
        v.jumpToBookmark(l, i);
    }

    // ── recent files ────────────────────────────────────────────────────

    /// Adds `b`'s file to the desktop's recent files, or moves it to the front.
    fn addRecent(b: *const Buffer) void {
        const file = c.g_file_new_for_path(b.doc.path.ptr);
        defer c.g_object_unref(file);
        const uri = c.g_file_get_uri(file);
        defer c.g_free(uri);
        const mime: [*:0]const u8 = if (b.doc.djvu != null) "image/vnd.djvu" else "application/pdf";
        var data = std.mem.zeroes(c.GtkRecentData);
        data.mime_type = @constCast(mime);
        data.app_name = @constCast(recent_app);
        data.app_exec = @constCast("zpdf %f");
        _ = c.gtk_recent_manager_add_full(c.gtk_recent_manager_get_default(), uri, &data);
    }

    /// Fills `recents` with the existing files zpdf has opened, last opened first.
    fn loadRecents(v: *Viewer) !void {
        v.recents = &.{};
        _ = v.recent_arena.reset(.retain_capacity);
        const a = v.recent_arena.allocator();
        const Item = struct {
            path: []const u8,
            time: i64,
            fn newer(_: void, x: @This(), y: @This()) bool {
                return x.time > y.time;
            }
        };
        var items: std.ArrayList(Item) = .empty;
        const infos = c.gtk_recent_manager_get_items(c.gtk_recent_manager_get_default());
        defer c.g_list_free_full(infos, @ptrCast(&c.gtk_recent_info_unref));
        var node = infos;
        while (node != null) : (node = node.*.next) {
            const info: *c.GtkRecentInfo = @ptrCast(@alignCast(node.*.data));
            var stamp: ?*c.GDateTime = null;
            if (c.gtk_recent_info_get_application_info(info, recent_app, null, null, @ptrCast(&stamp)) == 0) continue;
            if (c.gtk_recent_info_exists(info) == 0) continue;
            const path = c.g_filename_from_uri(c.gtk_recent_info_get_uri(info), null, null) orelse continue;
            defer c.g_free(path);
            const time = if (stamp) |s| c.g_date_time_to_unix_usec(s) else 0;
            try items.append(a, .{ .path = try a.dupe(u8, std.mem.span(path)), .time = time });
        }
        std.mem.sort(Item, items.items, {}, Item.newer);
        const paths = try a.alloc([]const u8, items.items.len);
        for (paths, items.items) |*p, it| p.* = it.path;
        v.recents = paths;
    }

    fn openRecent(v: *Viewer) void {
        v.loadRecents() catch return v.toast("Out of memory", .{});
        if (v.recents.len == 0) return v.toast("No recent files", .{});
        v.recent_sel = 0;
        v.recent_top = 0;
        v.mode = .recent;
    }

    fn recentKey(v: *Viewer, key: input.Key) void {
        const n = v.recents.len;
        const sel = v.recent_sel;
        var next: usize = sel;
        if (key.special) |s| switch (s) {
            .escape => v.mode = .normal,
            .enter, .right => return v.pickRecent(sel),
            .up => next = sel -| 1,
            .down => next = sel + 1,
            .page_up => next = sel -| 10,
            .page_down => next = sel + 10,
            .home => next = 0,
            .end => next = n - 1,
            else => {},
        } else if (key.ctrl) switch (key.char) {
            'd', 'f' => next = sel + 10,
            'u', 'b' => next = sel -| 10,
            else => {},
        } else switch (key.char) {
            'j' => next = sel + 1,
            'k' => next = sel -| 1,
            'g' => next = 0,
            'G' => next = n - 1,
            'l', 'o', ' ' => return v.pickRecent(sel),
            'q', 'O' => v.mode = .normal,
            else => {},
        }
        v.recent_sel = @min(next, n - 1);
    }

    /// Opens the recent file `i` in the focused pane.
    fn pickRecent(v: *Viewer, i: usize) void {
        v.mode = .normal;
        if (!v.allowDiscard(v.openLoses(), false, ":open! <path>")) return;
        var buf: [4096]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&buf, "{s}", .{v.recents[i]}, 0) catch return v.toast("Path too long", .{});
        _ = v.openPath(path.ptr);
    }

    // ── link hints ──────────────────────────────────────────────────────

    fn clearLinks(v: *Viewer) void {
        for (v.links.items) |lk| lk.target.deinit(v.gpa);
        v.links.clearRetainingCapacity();
        v.word_hints.clearRetainingCapacity();
        v.hint_preview = false;
    }

    /// Labels every visible word. From normal mode a label starts visual mode
    /// there; from visual mode it moves the cursor (same page only).
    fn startWordHints(v: *Viewer, from_visual: bool) void {
        const l = v.doc() orelse return;
        v.clearLinks();
        const first = if (from_visual) v.sel.page else l.lay.pageAt(v.p.sy);
        const last = if (from_visual) v.sel.page else l.lay.rowLast(l.lay.pageAt(v.p.sy + v.p.vh));
        for (first..last + 1) |i| {
            const pt = v.pageText(l, i) orelse continue;
            for (0..pt.chars.len) |k| {
                if (!pt.wordStart(k)) continue;
                const r = l.lay.toView(i, pt.chars[k].rect);
                const x = r.x - v.p.sx;
                const y = r.y - v.p.sy;
                if (y < 0 or y + r.h > v.p.vh or x < 0 or x > v.p.vw) continue;
                v.word_hints.append(v.gpa, .{ .page = i, .idx = k }) catch return;
            }
        }
        if (v.word_hints.items.len == 0) return v.toast("No words on screen", .{});
        v.hint_visual = from_visual;
        v.hint_len = hints.labelLen(v.word_hints.items.len);
        v.hint_typed = 0;
        v.mode = .hints;
    }

    /// Number of labels shown by the current hint mode.
    fn hintCount(v: *Viewer) usize {
        return if (v.word_hints.items.len > 0) v.word_hints.items.len else v.links.items.len;
    }

    fn endHints(v: *Viewer) void {
        v.mode = if (v.word_hints.items.len > 0 and v.hint_visual) .visual else .normal;
        v.clearLinks();
    }

    fn pickWord(v: *Viewer, h: WordHint) void {
        if (v.hint_visual) {
            // Forward of the anchor, take the whole word.
            const l = v.doc() orelse return;
            const pt = v.pageText(l, h.page) orelse return;
            v.sel.cursor = if (h.idx > v.sel.anchor) pt.runEnd(h.idx) else h.idx;
        } else {
            v.sel = .{ .page = h.page, .anchor = h.idx, .cursor = h.idx };
            v.vcount = 0;
        }
        v.clearLinks();
        v.mode = .visual;
        v.revealCursor();
    }

    fn linkRect(v: *Viewer, l: *Loaded, link: docmod.Link) L.Rect {
        var r = l.lay.toView(link.page, link.rect);
        r.x -= v.p.sx;
        r.y -= v.p.sy;
        return r;
    }

    fn startHints(v: *Viewer, preview: bool) void {
        const l = v.doc() orelse return;
        v.clearLinks();
        v.hint_preview = preview;
        const first = l.lay.pageAt(v.p.sy);
        const last = l.lay.rowLast(l.lay.pageAt(v.p.sy + v.p.vh));
        var all_read = true;
        for (first..last + 1) |i| {
            l.buf.doc.links(i, &v.links) catch {};
            if (!v.textLinks(l, i, 300, &v.links)) all_read = false;
        }
        // Keep only links that are on screen.
        var keep: usize = 0;
        for (v.links.items) |lk| {
            const r = v.linkRect(l, lk);
            if (r.y + r.h < 0 or r.y > v.p.vh or r.x + r.w < 0 or r.x > v.p.vw) {
                lk.target.deinit(v.gpa);
            } else {
                v.links.items[keep] = lk;
                keep += 1;
            }
        }
        v.links.shrinkRetainingCapacity(keep);
        if (!all_read) v.toast(places_busy, .{});
        if (keep == 0) return if (all_read) v.toast("No links on screen", .{});
        v.hint_len = hints.labelLen(keep);
        v.hint_typed = 0;
        v.mode = .hints;
    }

    /// Appends links for the references in the text of page `i` that the
    /// document has no link for. Returns false when it takes longer than `ms`
    /// to find where they go; the rest is then read when idle.
    fn textLinks(v: *Viewer, l: *Loaded, i: usize, ms: i64, out: *std.ArrayList(docmod.Link)) bool {
        const pt = v.pageText(l, i) orelse return true;
        var found: std.ArrayList(refs.Ref) = .empty;
        defer found.deinit(v.gpa);
        refs.find(v.gpa, pt.*, &found) catch return true;
        if (found.items.len == 0) return true;
        var real: std.ArrayList(docmod.Link) = .empty;
        defer {
            for (real.items) |lk| lk.target.deinit(v.gpa);
            real.deinit(v.gpa);
        }
        l.buf.doc.links(i, &real) catch {};
        for (found.items) |ref| {
            const linked = for (real.items) |lk| {
                if (overlaps(lk.rect, ref.rect)) break true;
            } else false;
            if (linked) continue;
            if (!v.readPlaces(l, ms)) return false;
            const p = l.buf.places.lookup(ref, i) orelse continue;
            // A caption is not a reference to itself.
            if (p.page == i and overlaps(p.rect, ref.rect)) continue;
            out.append(v.gpa, .{ .page = i, .rect = ref.rect, .target = v.placeTarget(l, p) }) catch return true;
        }
        return true;
    }

    /// The link at a point of a page, else the reference in its text there.
    /// Null as an error when the places are still being read.
    fn linkAt(v: *Viewer, l: *Loaded, pt: PagePoint, ms: i64) error{Busy}!?docmod.Link {
        if (l.buf.doc.linkAt(pt.page, pt.x, pt.y)) |lk| return lk;
        var list: std.ArrayList(docmod.Link) = .empty;
        defer list.deinit(v.gpa);
        const all_read = v.textLinks(l, pt.page, ms, &list);
        for (list.items) |lk| {
            const r = lk.rect;
            // Include the brackets around a number.
            if (pt.x >= r.x - 3 and pt.x <= r.x + r.w + 3 and pt.y >= r.y and pt.y <= r.y + r.h) return lk;
        }
        return if (all_read) null else error.Busy;
    }

    /// Reads places for up to `ms`. Returns whether all pages are done.
    fn readPlaces(v: *Viewer, l: *Loaded, ms: i64) bool {
        const b = l.buf;
        const until = c.g_get_monotonic_time() + ms * 1000;
        while (b.places.pages < b.texts.len) {
            if (c.g_get_monotonic_time() > until) {
                b.places_wanted = true;
                v.wakeIdle();
                return false;
            }
            const i = b.places.pages;
            if (b.texts[i]) |pt| {
                b.places.add(v.gpa, pt) catch {};
                continue;
            }
            // Not kept, as the text of a long book takes a lot of memory.
            var raw = b.doc.pageText(i) catch {
                b.places.pages += 1;
                continue;
            };
            defer raw.deinit(v.gpa);
            var pt = columns.readingOrder(v.gpa, raw) catch {
                b.places.pages += 1;
                continue;
            };
            defer pt.deinit(v.gpa);
            b.places.add(v.gpa, pt) catch {};
        }
        return true;
    }

    fn wakeIdle(v: *Viewer) void {
        if (v.idle_id == 0) v.idle_id = c.g_idle_add(&onIdle, v);
    }

    fn hintKey(v: *Viewer, key: input.Key) void {
        if (key.special) |s| {
            if (s == .backspace and v.hint_typed > 0) {
                v.hint_typed -= 1;
            } else if (s == .escape or s == .backspace) {
                v.endHints();
            }
            return;
        }
        if (key.char > 127 or v.hint_typed >= v.hint_buf.len) return;
        v.hint_buf[v.hint_typed] = @intCast(key.char);
        v.hint_typed += 1;
        const typed = v.hint_buf[0..v.hint_typed];
        var any = false;
        var buf: [8]u8 = undefined;
        for (0..v.hintCount()) |i| {
            const lab = hints.label(i, v.hint_len, &buf);
            if (!std.mem.startsWith(u8, lab, typed)) continue;
            any = true;
            if (lab.len != typed.len) continue;
            if (v.word_hints.items.len > 0) return v.pickWord(v.word_hints.items[i]);
            v.mode = .normal;
            if (v.hint_preview) {
                // Transfer ownership of the chosen target before clearing the other hints.
                v.showPreview(v.links.swapRemove(i), true);
            } else v.follow(v.links.items[i].target);
            v.clearLinks();
            return;
        }
        if (!any) {
            v.endHints();
            v.toast("No such hint", .{});
        }
    }

    fn placeTarget(v: *Viewer, l: *Loaded, p: refs.Place) docmod.Target {
        // The caption of a table can be on either side of it.
        const above = p.kind == .figure or (p.kind == .table and blk: {
            const pt = v.pageText(l, p.page) orelse break :blk false;
            const caption = pt.previewCaption(p.rect.y) orelse break :blk false;
            break :blk caption.body_above;
        });
        return .{ .page = .{ .index = p.page, .top = p.rect.y, .left = p.left, .above = above } };
    }

    fn showPlace(v: *Viewer, p: @FieldType(docmod.Target, "page")) void {
        const l = v.doc() orelse return;
        if (v.p.zoom_mode == .fit_column) if (p.top) |y| {
            v.fitStop(v.stopNear(l, @min(p.index, l.lay.sizes.len - 1), p.left, y));
        };
        if (v.p.rot != 0) if (p.top) |y| {
            const i = @min(p.index, l.lay.sizes.len - 1);
            const r = l.lay.toView(i, .{ .x = p.left orelse 0, .y = y, .w = 0, .h = 0 });
            return v.scrollTo(r.x - v.p.vw / 2, r.y - v.p.vh / 2, true);
        };
        var top = p.top;
        if (p.above) top = @max(0, p.top.? - 0.6 * v.p.vh / l.lay.ppu);
        v.gotoPage(p.index, top, false);
    }

    fn follow(v: *Viewer, t: docmod.Target) void {
        switch (t) {
            .page => |p| {
                v.pushJump();
                v.showPlace(p);
            },
            .uri => |u| {
                const launcher = c.gtk_uri_launcher_new(u.ptr);
                c.gtk_uri_launcher_launch(launcher, @ptrCast(v.window), null, null, null);
                c.g_object_unref(launcher);
                v.toast("Opening {s}", .{u});
            },
        }
    }

    // ── text selection (visual mode) ────────────────────────────────────

    fn pageText(v: *Viewer, l: *Loaded, i: usize) ?*pagetext.PageText {
        return v.bufText(l.buf, i);
    }

    fn bufText(v: *Viewer, b: *Buffer, i: usize) ?*pagetext.PageText {
        if (b.texts[i] == null) b.texts[i] = v.readText(b, i) catch return null;
        return &b.texts[i].?;
    }

    /// The text of page `i` in reading order, owned by the caller.
    fn readText(v: *Viewer, b: *Buffer, i: usize) !pagetext.PageText {
        var pt = try b.doc.pageText(i);
        defer pt.deinit(v.gpa);
        return columns.readingOrder(v.gpa, pt);
    }

    fn startVisual(v: *Viewer) void {
        const l = v.doc() orelse return v.toast("No document", .{});
        const cur = v.currentPage();
        // Of two pages side by side, the first one in view that has text.
        const i = for (l.lay.rowFirst(cur)..l.lay.rowLast(cur) + 1) |k| {
            const mid = l.lay.pageRect(k).x + l.lay.pageRect(k).w / 2 - v.p.tx;
            if (mid < 0 or mid > v.p.vw) continue;
            const pt = v.pageText(l, k) orelse continue;
            if (pt.chars.len > 0) break k;
        } else cur;
        const pt = v.pageText(l, i) orelse return v.toast("Cannot read the page text", .{});
        if (pt.chars.len == 0) return v.toast("No selectable text on page {d}", .{i + 1});
        const r = l.lay.pageRect(i);
        const k = pt.firstBelow(if (v.p.rot == 0) @max(0, (v.p.ty - r.y) / l.lay.ppu) else 0);
        v.sel = .{ .page = i, .anchor = k, .cursor = k };
        v.vcount = 0;
        v.mode = .visual;
        v.revealCursor();
    }

    fn motion(pt: *const pagetext.PageText, i: usize, ch: u21) usize {
        return switch (ch) {
            'h' => pt.left(i),
            'l' => pt.right(i),
            'j' => pt.lineMove(i, 1),
            'k' => pt.lineMove(i, -1),
            'w' => pt.wordForward(i),
            'b' => pt.wordBackward(i),
            'e' => pt.wordEnd(i),
            '0', '^' => pt.lineStart(i),
            '$' => pt.lineEnd(i),
            'g' => 0,
            'G' => pt.chars.len - 1,
            else => i,
        };
    }

    fn visualKey(v: *Viewer, key: input.Key) void {
        const l = v.doc() orelse return;
        const pt = v.pageText(l, v.sel.page) orelse return;
        var ch: u21 = key.char;
        if (key.special) |s| ch = switch (s) {
            .escape => 'q',
            .enter => 'm',
            .left => 'h',
            .right => 'l',
            .down => 'j',
            .up => 'k',
            .home => '0',
            .end => '$',
            else => return,
        } else if (key.ctrl) {
            if (key.char == 'c') v.copySelection();
            return;
        }
        if (ch >= '0' and ch <= '9' and (ch != '0' or v.vcount > 0)) {
            v.vcount = @min(v.vcount * 10 + (ch - '0'), 9999);
            return;
        }
        const count = v.vcount;
        const n = @max(1, count);
        v.vcount = 0;
        switch (ch) {
            'm', 'u', 's', 'c' => {
                // A count picks a palette color: 2m is a highlight in color 2.
                const color = v.paletteColor(count) orelse return;
                switch (ch) {
                    'm' => v.createMarkup(v.sel, .highlight, color, ""),
                    'u' => v.createMarkup(v.sel, .underline, color, ""),
                    's' => v.createMarkup(v.sel, .strikeout, color, ""),
                    else => {
                        v.note = .{ .markup = .{ .sel = v.sel, .kind = .highlight, .color = color } };
                        v.beginLine(.note);
                    },
                }
            },
            'h', 'l', 'j', 'k', 'w', 'b', 'e', '0', '^', '$', 'g', 'G' => {
                for (0..n) |_| v.sel.cursor = motion(pt, v.sel.cursor, ch);
                v.revealCursor();
            },
            'o' => std.mem.swap(usize, &v.sel.anchor, &v.sel.cursor),
            't' => {
                const r = pt.chars[v.sel.cursor].rect;
                v.note = .{ .sticky = .{ .page = v.sel.page, .x = r.x + r.w, .y = r.y - 16 } };
                v.beginLine(.note);
            },
            'T' => {
                const r = pt.chars[v.sel.cursor].rect;
                v.note = .{ .free_text = .{ .page = v.sel.page, .x = r.x, .y = r.y + r.h + 2 } };
                v.beginLine(.note);
            },
            'y' => v.copySelection(),
            ';' => v.startWordHints(true),
            'v', 'q' => v.mode = .normal,
            else => {},
        }
    }

    /// Scrolls so the visual cursor stays comfortably on screen.
    fn revealCursor(v: *Viewer) void {
        const l = v.doc() orelse return;
        const pt = v.pageText(l, v.sel.page) orelse return;
        if (pt.chars.len == 0) return;
        const r = l.lay.toView(v.sel.page, pt.chars[@min(v.sel.cursor, pt.chars.len - 1)].rect);
        const y = r.y;
        const x = r.x;
        var tx = v.p.tx;
        var ty = v.p.ty;
        if (y < ty + 24) ty = y - v.p.vh * 0.25 else if (y + r.h > ty + v.p.vh - 24) ty = y + r.h - v.p.vh * 0.75;
        if (x < tx + 16 or x > tx + v.p.vw - 32) tx = x - v.p.vw * 0.3;
        if (tx != v.p.tx or ty != v.p.ty) v.scrollTo(tx, ty, true);
    }

    fn copySelection(v: *Viewer) void {
        const l = v.doc() orelse return;
        const pt = v.pageText(l, v.sel.page) orelse return;
        if (pt.chars.len == 0) return;
        const lo = @min(v.sel.anchor, v.sel.cursor);
        const hi = @min(@max(v.sel.anchor, v.sel.cursor), pt.chars.len - 1);
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(v.gpa);
        for (pt.chars[lo .. hi + 1]) |ch| {
            var enc: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(ch.cp, &enc) catch continue;
            buf.appendSlice(v.gpa, enc[0..n]) catch return;
        }
        buf.append(v.gpa, 0) catch return;
        c.gdk_clipboard_set_text(c.gtk_widget_get_clipboard(v.area), buf.items.ptr);
        v.mode = .normal;
        v.toast("Copied {d} characters", .{pt.countWordChars(lo, hi)});
    }

    // ── annotations ─────────────────────────────────────────────────────

    /// Writes the annotations with text to a Markdown file.
    fn exportNotes(v: *Viewer, to: []const u8, force: bool) void {
        const l = v.doc() orelse return;
        const b = l.buf;
        var arena: std.heap.ArenaAllocator = .init(v.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var pbuf: [4096]u8 = undefined;
        const path = (if (to.len > 0) expandPath(to, &pbuf) else blk: {
            const stem = b.doc.path[0 .. b.doc.path.len - std.fs.path.extension(b.doc.path).len];
            break :blk std.fmt.bufPrintSentinel(&pbuf, "{s}-notes.md", .{stem}, 0) catch null;
        }) orelse return v.toast("Path too long", .{});
        if (isDocName(path)) return v.toast("Notes are Markdown; choose a name such as notes.md", .{});
        if (!force and c.g_file_test(path.ptr, c.G_FILE_TEST_EXISTS) != 0)
            return v.toast("{s} exists; use :export! to replace it", .{std.fs.path.basename(path)});
        var items: std.ArrayList(notes.Item) = .empty;
        for (0..b.annots.len) |i| for (bufAnnots(b, i)) |an| {
            if (an.hidden or (an.text.len == 0 and an.contents.len == 0)) continue;
            items.append(a, .{ .page = i, .kind = an.kind.label(), .quote = an.text, .comment = an.contents }) catch
                return v.toast("Out of memory", .{});
        };
        if (items.items.len == 0) return v.toast("No notes to export", .{});
        var out: std.ArrayList(u8) = .empty;
        notes.write(a, &out, b.doc.title, b.doc.path, items.items) catch return v.toast("Out of memory", .{});
        var gerr: [*c]c.GError = null;
        if (c.g_file_set_contents(path.ptr, out.items.ptr, @intCast(out.items.len), &gerr) == 0) {
            const msg: []const u8 = if (gerr) |e| std.mem.span(e.*.message) else "unknown error";
            v.toast("Export failed: {s}", .{msg});
            if (gerr) |e| c.g_error_free(e);
            return;
        }
        v.toast("{d} note{s} exported to {s}", .{ items.items.len, if (items.items.len == 1) "" else "s", std.fs.path.basename(path) });
    }

    fn pageAnnots(v: *Viewer, l: *Loaded, i: usize) []docmod.Annot {
        _ = v;
        return bufAnnots(l.buf, i);
    }

    fn annotAt(v: *Viewer, l: *Loaded, ref: AnnotRef) ?*docmod.Annot {
        const list = v.pageAnnots(l, ref.page);
        return if (ref.idx < list.len) &list[ref.idx] else null;
    }

    /// Drops page `i`'s cached annotations and re-renders it after an edit.
    fn annotChanged(v: *Viewer, l: *Loaded, i: usize, stored: bool) void {
        v.bufChanged(l.buf, i, stored);
    }

    /// Re-renders page `i` in every pane showing `buf`. A change to a stored
    /// annotation is saved to the store at once; any other change marks the
    /// PDF dirty.
    fn bufChanged(v: *Viewer, buf: *Buffer, i: usize, stored: bool) void {
        v.pageStale(buf, i);
        if (stored) {
            v.saveStore(buf);
        } else {
            buf.dirty = true;
            buf.edited.append(v.gpa, i) catch dropCopy(buf);
        }
        v.scheduleRender();
        v.queueDraw();
    }

    /// Drops page `i`'s annotation list and marks its surfaces outdated.
    fn pageStale(v: *Viewer, buf: *Buffer, i: usize) void {
        if (buf.annots[i]) |*list| {
            for (list.items) |a| a.deinit(v.gpa);
            list.deinit(v.gpa);
        }
        buf.annots[i] = null;
        if (buf.thumbs[i]) |*e| e.outdated = true;
        for (v.panes.items) |q| if (q.loaded) |ql| if (ql.buf == buf) {
            if (ql.cache[i]) |*e| e.outdated = true;
            q.hover = null;
        };
    }

    /// Palette color `count` (1-based); null for no count, which means the
    /// kind's default. `?[3]u8` wrapped: the outer null is an error (toasted).
    fn paletteColor(v: *Viewer, count: usize) ??[3]u8 {
        if (count == 0) return @as(?[3]u8, null);
        const pal = v.cfg.settings.palette();
        if (count > pal.len) {
            v.toast("No color {d}: the palette has {d}", .{ count, pal.len });
            return null;
        }
        return @as(?[3]u8, pal[count - 1]);
    }

    /// Panel digits: recolors the selected annotation with palette color `k`.
    fn recolorAnnot(v: *Viewer, l: *Loaded, ref: AnnotRef, k: usize) void {
        const pal = v.cfg.settings.palette();
        if (k == 0 or k > pal.len) return v.toast("No color {d}: the palette has {d}", .{ k, pal.len });
        const a = v.annotAt(l, ref) orelse return;
        const rgb = pal[k - 1];
        if (a.kind == .free_text) {
            var st = a.style orelse docmod.TextStyle{};
            st.color = rgb;
            l.buf.doc.updateFreeText(a.*, st, a.contents);
        } else l.buf.doc.setAnnotColor(a.*, rgb);
        v.toast("Color {d}", .{k});
        v.annotChanged(l, ref.page, l.buf.isStored(a.obj));
    }

    fn createMarkup(v: *Viewer, sel: Sel, kind: docmod.MarkupKind, color: ?[3]u8, contents: []const u8) void {
        const l = v.doc() orelse return;
        v.mode = .normal;
        const pt = v.pageText(l, sel.page) orelse return;
        var rects: std.ArrayList(L.Rect) = .empty;
        defer rects.deinit(v.gpa);
        pt.selectionRects(v.gpa, sel.anchor, sel.cursor, &rects) catch return;
        const obj = l.buf.doc.addMarkup(sel.page, kind, rects.items, color, contents) catch return v.toast("Nothing to mark: the selection is blank", .{});
        const word: []const u8 = switch (kind) {
            .highlight => if (contents.len > 0) "Comment" else "Highlight",
            .underline => "Underline",
            .strikeout => "Strikeout",
        };
        v.toast("{s} added", .{word});
        v.annotChanged(l, sel.page, v.storeNew(l.buf, sel.page, obj));
    }

    /// Adds a new annotation to the store. False when it cannot be stored.
    fn storeNew(v: *Viewer, b: *Buffer, page: usize, obj: *c.PopplerAnnot) bool {
        if (b.hash == null) {
            c.g_object_unref(obj);
            return false;
        }
        b.stored.append(v.gpa, .{ .id = newId(), .page = page, .obj = obj }) catch {
            c.g_object_unref(obj);
            return false;
        };
        return true;
    }

    fn cancelNote(v: *Viewer) void {
        v.mode = switch (v.note) {
            .edit => |e| if (e.panel) .annots else .normal,
            .markup => .visual,
            else => .normal,
        };
        v.note = .none;
    }

    /// Whether the note prompt writes free text (new or edited).
    fn isTextNote(v: *Viewer) bool {
        return switch (v.note) {
            .free_text => true,
            .edit => |e| if (v.doc()) |l| (if (v.annotAt(l, e.ref)) |a| a.kind == .free_text else false) else false,
            else => false,
        };
    }

    fn textSize(v: *Viewer, delta: f64) void {
        v.text_style.size = std.math.clamp(@round(v.text_style.size) + delta, docmod.text_size_min, docmod.text_size_max);
    }

    fn finishNote(v: *Viewer, raw: []const u8) void {
        const target = v.note;
        v.note = .none;
        const l = v.doc() orelse return;
        const s = std.mem.trim(u8, raw, " \t");
        switch (target) {
            .none => {},
            .markup => |m| v.createMarkup(m.sel, m.kind, m.color, s),
            .sticky => |p| {
                if (s.len == 0) return v.toast("Empty note discarded", .{});
                const obj = l.buf.doc.addNote(p.page, p.x, p.y, s) catch return v.toast("Cannot add the note", .{});
                v.toast("Note added", .{});
                v.annotChanged(l, p.page, v.storeNew(l.buf, p.page, obj));
            },
            .free_text => |p| {
                if (s.len == 0) return v.toast("Empty text discarded", .{});
                const obj = l.buf.doc.addFreeText(p.page, p.x, p.y, v.text_style, s) catch return v.toast("Cannot add the text", .{});
                v.toast("Text added", .{});
                v.annotChanged(l, p.page, v.storeNew(l.buf, p.page, obj));
            },
            .edit => |e| {
                const ref = e.ref;
                v.mode = if (e.panel) .annots else .normal;
                const a = v.annotAt(l, ref) orelse return;
                if (a.kind == .free_text) {
                    if (s.len == 0) return v.removeAnnot(l, ref);
                    l.buf.doc.updateFreeText(a.*, v.text_style, s);
                    v.toast("Text updated", .{});
                    v.annotChanged(l, ref.page, l.buf.isStored(a.obj));
                    if (e.panel) v.rebuildAnnotList();
                    return;
                }
                l.buf.doc.setContents(a.*, s);
                v.toast("{s}", .{if (s.len > 0) "Comment updated" else "Comment removed"});
                v.annotChanged(l, ref.page, l.buf.isStored(a.obj));
                if (e.panel) v.rebuildAnnotList();
            },
        }
    }

    fn rebuildAnnotList(v: *Viewer) void {
        const l = v.doc() orelse return;
        v.annot_list.clearRetainingCapacity();
        for (0..l.buf.doc.pages.len) |i| {
            for (0..v.pageAnnots(l, i).len) |k| v.annot_list.append(v.gpa, .{ .page = i, .idx = k }) catch return;
        }
        if (v.annot_sel >= v.annot_list.items.len) v.annot_sel = v.annot_list.items.len -| 1;
    }

    fn openAnnots(v: *Viewer) void {
        if (v.doc() == null) return v.toast("No document", .{});
        v.rebuildAnnotList();
        const items = v.annot_list.items;
        if (items.len == 0) return v.toast("No annotations \u{2014} press v to select text", .{});
        const cur = v.currentPage();
        v.annot_sel = items.len - 1;
        for (items, 0..) |a, i| if (a.page >= cur) {
            v.annot_sel = i;
            break;
        };
        v.annot_top = v.annot_sel -| 4;
        v.annot_origin = v.p.ty;
        v.mode = .annots;
    }

    fn showAnnot(v: *Viewer, ref: AnnotRef) void {
        const l = v.doc() orelse return;
        const a = v.annotAt(l, ref) orelse return;
        const r = l.lay.toView(ref.page, a.rect);
        const y = r.y;
        const aside = r.x + r.w < v.p.tx or r.x > v.p.tx + v.p.vw;
        const tx = if (aside) r.x - v.p.vw * 0.3 else v.p.tx;
        if (aside or y < v.p.ty + v.p.vh * 0.1 or y > v.p.ty + v.p.vh * 0.8) v.scrollTo(tx, y - v.p.vh * 0.3, true);
    }

    fn annotsKey(v: *Viewer, key: input.Key) void {
        const l = v.doc() orelse return;
        const n = v.annot_list.items.len;
        if (n == 0) {
            v.mode = .normal;
            return;
        }
        const sel = v.annot_sel;
        var next = sel;
        if (key.special) |s| switch (s) {
            .escape, .tab => return v.closeAnnots(),
            .enter, .right => return v.followAnnot(),
            .up => next = sel -| 1,
            .down => next = sel + 1,
            .page_up => next = sel -| 8,
            .page_down => next = sel + 8,
            .home => next = 0,
            .end => next = n - 1,
            .backspace => return v.deleteAnnot(l),
            else => {},
        } else if (key.ctrl) switch (key.char) {
            'd', 'f' => next = sel + 8,
            'u', 'b' => next = sel -| 8,
            else => {},
        } else switch (key.char) {
            'j' => next = sel + 1,
            'k' => next = sel -| 1,
            'g' => next = 0,
            'G' => next = n - 1,
            'l', 'o', ' ' => return v.followAnnot(),
            'e', 'c' => return v.editAnnot(l, v.annot_list.items[sel], true),
            'd', 'x' => return v.deleteAnnot(l),
            'm' => {
                const ref = v.annot_list.items[sel];
                const a = v.annotAt(l, ref) orelse return;
                if (v.beginMove(l, a.*, true)) v.mode = .move;
                return;
            },
            'q', 'A' => return v.closeAnnots(),
            '1'...'9' => return v.recolorAnnot(l, v.annot_list.items[sel], key.char - '0'),
            else => {},
        }
        v.annot_sel = @min(next, n - 1);
        if (v.annot_sel != sel) v.showAnnot(v.annot_list.items[v.annot_sel]);
    }

    /// Leaves the panel and returns to where it was opened.
    fn closeAnnots(v: *Viewer) void {
        v.mode = .normal;
        v.scrollTo(v.p.tx, v.annot_origin, true);
    }

    fn followAnnot(v: *Viewer) void {
        v.mode = .normal;
        v.pushJumpAt(v.annot_origin);
        v.showAnnot(v.annot_list.items[v.annot_sel]);
    }

    fn openFigures(v: *Viewer) void {
        const l = v.doc() orelse return v.toast("No document", .{});
        v.loadFigures(v.readPlaces(l, 300));
        const items = v.figures;
        if (items.len == 0) return v.toast("{s}", .{if (v.fig_all) "No figures or tables found" else places_busy});
        const cur = v.currentPage();
        v.fig_sel = for (items, 0..) |p, i| {
            if (p.page >= cur) break i;
        } else items.len - 1;
        v.fig_top = v.fig_sel -| 4;
        v.fig_origin = v.jumpAnchor(l, v.p.ty);
        v.mode = .figures;
    }

    /// Lists the figures and tables found so far. The selected one stays.
    fn loadFigures(v: *Viewer, all: bool) void {
        const l = v.doc() orelse return;
        const new = l.buf.places.list(v.gpa) catch return;
        if (v.fig_sel < v.figures.len) {
            const old = v.figures[v.fig_sel];
            for (new, 0..) |p, i| {
                if (p.kind == old.kind and std.mem.eql(u8, &p.label, &old.label)) v.fig_sel = i;
            }
        }
        v.gpa.free(v.figures);
        v.figures = new;
        v.fig_all = all;
        v.queueDraw();
    }

    fn figuresKey(v: *Viewer, key: input.Key) void {
        const l = v.doc() orelse return;
        const n = v.figures.len;
        const sel = v.fig_sel;
        var next = sel;
        if (key.special) |s| switch (s) {
            .escape, .tab => return v.closeFigures(l),
            .enter, .right => return v.followFigure(),
            .up => next = sel -| 1,
            .down => next = sel + 1,
            .page_up => next = sel -| 8,
            .page_down => next = sel + 8,
            .home => next = 0,
            .end => next = n - 1,
            else => {},
        } else if (key.ctrl) switch (key.char) {
            'd', 'f' => next = sel + 8,
            'u', 'b' => next = sel -| 8,
            else => {},
        } else switch (key.char) {
            'j' => next = sel + 1,
            'k' => next = sel -| 1,
            'g' => next = 0,
            'G' => next = n - 1,
            'l', 'o', ' ' => return v.followFigure(),
            'q', 'L' => return v.closeFigures(l),
            else => {},
        }
        v.fig_sel = @min(next, n - 1);
        if (v.fig_sel != sel) v.showFigure();
    }

    fn showFigure(v: *Viewer) void {
        const l = v.doc() orelse return;
        v.showPlace(v.placeTarget(l, v.figures[v.fig_sel]).page);
    }

    /// Closes the list and returns to the position from before it.
    fn closeFigures(v: *Viewer, l: *Loaded) void {
        v.mode = .normal;
        v.jumpTo(l, v.fig_origin, "");
    }

    fn followFigure(v: *Viewer) void {
        v.mode = .normal;
        v.p.jumps.push(v.fig_origin);
        v.showFigure();
    }

    fn deleteAnnot(v: *Viewer, l: *Loaded) void {
        v.removeAnnot(l, v.annot_list.items[v.annot_sel]);
        v.rebuildAnnotList();
        if (v.annot_list.items.len == 0) v.mode = .normal;
    }

    fn removeAnnot(v: *Viewer, l: *Loaded, ref: AnnotRef) void {
        const a = v.annotAt(l, ref) orelse return;
        v.toast("{s} deleted", .{a.kind.label()});
        v.dropAnnot(l, ref);
    }

    /// Removes an annotation. A message about it comes before the call, so
    /// that an error from the store replaces it.
    fn dropAnnot(v: *Viewer, l: *Loaded, ref: AnnotRef) void {
        const a = v.annotAt(l, ref) orelse return;
        const stored = l.buf.isStored(a.obj);
        l.buf.doc.removeAnnot(a.*);
        if (stored) _ = l.buf.unstore(a.obj);
        v.annotChanged(l, ref.page, stored);
    }

    /// Opens the prompt on the comment (or text, for free text) of `ref`.
    fn editAnnot(v: *Viewer, l: *Loaded, ref: AnnotRef, panel: bool) void {
        const a = v.annotAt(l, ref) orelse return;
        if (a.style) |st| v.text_style = st;
        v.note = .{ .edit = .{ .ref = ref, .panel = panel } };
        v.beginLine(.note);
        var len = @min(a.contents.len, v.line.len);
        while (len > 0 and !std.unicode.utf8ValidateSlice(a.contents[0..len])) len -= 1;
        @memcpy(v.line[0..len], a.contents[0..len]);
        v.line_len = len;
        v.queueDraw();
    }

    // ── drawing ─────────────────────────────────────────────────────────

    fn enterDraw(v: *Viewer) void {
        if (v.doc() == null) return;
        v.mode = .draw;
        v.setCursor(.crosshair);
    }

    fn leaveDraw(v: *Viewer) void {
        v.mode = .normal;
        v.drawing = false;
        v.stroke.clearRetainingCapacity();
        v.setCursor(.default);
    }

    fn drawKey(v: *Viewer, key: input.Key) void {
        if (key.special) |sp| if (sp == .escape) return v.leaveDraw();
        if (key.ctrl and key.char == 'z') return v.undoStroke();
        var pbuf: [24]u8 = undefined;
        if (!key.ctrl and key.special == null and v.parser.pendingText(&pbuf).len == 0) {
            const tool: ?Tool = switch (key.char) {
                'p' => .pen,
                'l' => .line,
                'a' => .arrow,
                'r' => .rect,
                'e' => .ellipse,
                'x' => .eraser,
                else => null,
            };
            if (tool) |t| {
                v.tool = t;
                return;
            }
            switch (key.char) {
                'c', 'C' => {
                    const pal = &config.text_colors;
                    var i: usize = 0;
                    while (i < pal.len and !std.mem.eql(u8, &pal[i], &v.pen_color)) i += 1;
                    const next = if (i == pal.len) 0 else if (key.char == 'c') (i + 1) % pal.len else (i + pal.len - 1) % pal.len;
                    v.pen_color = pal[next];
                    return;
                },
                '+', '=' => {
                    v.pen_width = @min(config.draw_width_max, v.pen_width * 1.25);
                    return;
                },
                '-' => {
                    v.pen_width = @max(config.draw_width_min, v.pen_width / 1.25);
                    return;
                },
                'f' => {
                    v.pen_fill = !v.pen_fill;
                    return v.toast("Shape fill {s}", .{if (v.pen_fill) "on" else "off"});
                },
                'u' => return v.undoStroke(),
                'q', 'D' => return v.leaveDraw(),
                else => {},
            }
        }
        // Everything else navigates as in normal mode.
        v.normalKey(key);
    }

    /// Starts a stroke at the pane point (x, y); false when not on a page.
    fn beginStroke(v: *Viewer, x: f64, y: f64, pressure: ?f64) bool {
        const pp = v.pagePoint(x, y) orelse return false;
        v.stroke.clearRetainingCapacity();
        v.stroke_page = pp.page;
        v.drawing = true;
        if (v.tool == .eraser) {
            v.eraseAt(pp.page, pp.x, pp.y);
        } else v.stroke.append(v.gpa, .{ .x = pp.x, .y = pp.y, .p = pressure }) catch {};
        v.queueDraw();
        return true;
    }

    fn extendStroke(v: *Viewer, x: f64, y: f64, pressure: ?f64) void {
        const l = v.doc() orelse return;
        const s = l.lay.sizes[v.stroke_page];
        const at = l.lay.toPage(v.stroke_page, x + v.p.sx, y + v.p.sy);
        const px = std.math.clamp(at[0], 0, s.w);
        const py = std.math.clamp(at[1], 0, s.h);
        if (v.tool == .eraser) return v.eraseAt(v.stroke_page, px, py);
        v.stroke.append(v.gpa, .{ .x = px, .y = py, .p = pressure }) catch {};
        v.queueDraw();
    }

    /// Turns the finished stroke into an annotation.
    fn finishStroke(v: *Viewer) void {
        v.drawing = false;
        defer v.stroke.clearRetainingCapacity();
        const l = v.doc() orelse return;
        const pts = v.stroke.items;
        if (pts.len == 0 or v.tool == .eraser) return v.queueDraw();
        const page = v.stroke_page;
        const a: [2]f64 = .{ pts[0].x, pts[0].y };
        const b: [2]f64 = .{ pts[pts.len - 1].x, pts[pts.len - 1].y };
        const doc_ = &l.buf.doc;
        const w = v.pen_width;
        const obj: *c.PopplerAnnot = switch (v.tool) {
            .eraser => unreachable,
            .pen => blk: {
                const sm = inkgeo.smooth(v.gpa, pts, 0.75 / l.lay.ppu) catch return;
                defer v.gpa.free(sm);
                var dot: [2]inkgeo.Sample = undefined;
                const use: []const inkgeo.Sample = if (sm.len >= 2) sm else dot: {
                    dot = .{ sm[0], .{ .x = sm[0].x + 0.01, .y = sm[0].y, .p = sm[0].p } };
                    break :dot &dot;
                };
                const paths = inkgeo.strokePaths(v.gpa, use, w) catch return;
                defer paths.deinit(v.gpa);
                break :blk doc_.addInk(page, paths.paths, paths.line_width, v.pen_color) catch return v.toast("Cannot add the drawing", .{});
            },
            .line, .arrow => blk: {
                if (std.math.hypot(b[0] - a[0], b[1] - a[1]) < 1) return v.queueDraw();
                if (v.tool == .line) {
                    const seg = [_][2]f64{ a, b };
                    const paths = [_][]const [2]f64{&seg};
                    break :blk doc_.addInk(page, &paths, w, v.pen_color) catch return v.toast("Cannot add the drawing", .{});
                }
                const paths = inkgeo.arrowPaths(v.gpa, a, b, w) catch return;
                defer paths.deinit(v.gpa);
                break :blk doc_.addInk(page, paths.paths, w, v.pen_color) catch return v.toast("Cannot add the drawing", .{});
            },
            .rect, .ellipse => blk: {
                const r: L.Rect = .{ .x = @min(a[0], b[0]), .y = @min(a[1], b[1]), .w = @abs(b[0] - a[0]), .h = @abs(b[1] - a[1]) };
                if (r.w < 1 or r.h < 1) return v.queueDraw();
                const fill_rgb: ?[3]u8 = if (v.pen_fill) tint(v.pen_color) else null;
                break :blk doc_.addShape(page, if (v.tool == .rect) .rect else .ellipse, r, w, v.pen_color, fill_rgb) catch return v.toast("Cannot add the drawing", .{});
            },
        };
        const core = docmod.Document.annotCore(obj);
        v.annotChanged(l, page, v.storeNew(l.buf, page, obj));
        v.strokes.append(v.gpa, .{ .buf = l.buf, .page = page, .core = core }) catch {};
    }

    /// Deletes the drawings (ink and shapes) touching (x, y) on `page`.
    fn eraseAt(v: *Viewer, page: usize, x: f64, y: f64) void {
        const l = v.doc() orelse return;
        const radius = 6 / l.lay.ppu;
        var erased = false;
        outer: while (true) {
            for (v.pageAnnots(l, page), 0..) |a, k| {
                if (a.kind != .ink and a.kind != .shape) continue;
                if (!l.buf.doc.hitsDrawing(page, a.obj, .{ x, y }, radius)) continue;
                v.removeAnnot(l, .{ .page = page, .idx = k });
                erased = true;
                continue :outer;
            }
            break;
        }
        if (erased) v.queueDraw();
    }

    /// Removes the newest drawing made this session that still exists.
    fn undoStroke(v: *Viewer) void {
        while (v.strokes.pop()) |st| {
            const l = v.loadedFor(st.buf) orelse continue;
            for (v.pageAnnots(l, st.page), 0..) |a, k| {
                if (docmod.Document.annotCore(a.obj) != st.core) continue;
                v.toast("Undone", .{});
                return v.dropAnnot(l, .{ .page = st.page, .idx = k });
            }
        }
        v.toast("Nothing to undo", .{});
    }

    /// A pane's view of `buf`, if any pane still shows it.
    fn loadedFor(v: *Viewer, buf: *Buffer) ?*Loaded {
        for (v.panes.items) |q| if (q.loaded) |*ql| if (ql.buf == buf) return ql;
        return null;
    }

    /// The stroke in progress, drawn over page `i` at (x, y).
    fn drawStroke(v: *Viewer, cr: *c.cairo_t, l: *Loaded, x: f64, y: f64) void {
        const ppu = l.lay.ppu;
        const pts = v.stroke.items;
        if (pts.len == 0) return;
        c.cairo_save(cr);
        defer c.cairo_restore(cr);
        c.cairo_translate(cr, x, y);
        c.cairo_scale(cr, ppu, ppu);
        c.cairo_set_line_cap(cr, c.CAIRO_LINE_CAP_ROUND);
        c.cairo_set_line_join(cr, c.CAIRO_LINE_JOIN_ROUND);
        setRgb8(cr, v.pen_color);
        const w = v.pen_width;
        const a = pts[0];
        const b = pts[pts.len - 1];
        switch (v.tool) {
            .eraser => {},
            .pen => {
                if (pts.len == 1) {
                    c.cairo_arc(cr, a.x, a.y, inkgeo.widthAt(w, a.p) / 2, 0, 2 * pi);
                    return c.cairo_fill(cr);
                }
                for (pts[0 .. pts.len - 1], pts[1..]) |p, q| {
                    c.cairo_set_line_width(cr, inkgeo.widthAt(w, q.p));
                    c.cairo_move_to(cr, p.x, p.y);
                    c.cairo_line_to(cr, q.x, q.y);
                    c.cairo_stroke(cr);
                }
            },
            .line => {
                c.cairo_set_line_width(cr, w);
                c.cairo_move_to(cr, a.x, a.y);
                c.cairo_line_to(cr, b.x, b.y);
                c.cairo_stroke(cr);
            },
            .arrow => {
                const paths = inkgeo.arrowPaths(v.gpa, .{ a.x, a.y }, .{ b.x, b.y }, w) catch return;
                defer paths.deinit(v.gpa);
                c.cairo_set_line_width(cr, w);
                for (paths.paths) |path| {
                    c.cairo_move_to(cr, path[0][0], path[0][1]);
                    for (path[1..]) |q| c.cairo_line_to(cr, q[0], q[1]);
                    c.cairo_stroke(cr);
                }
            },
            .rect, .ellipse => {
                const rx = @min(a.x, b.x) + w / 2;
                const ry = @min(a.y, b.y) + w / 2;
                const rw = @max(0.01, @abs(b.x - a.x) - w);
                const rh = @max(0.01, @abs(b.y - a.y) - w);
                if (v.tool == .rect) {
                    c.cairo_rectangle(cr, rx, ry, rw, rh);
                } else {
                    c.cairo_save(cr);
                    c.cairo_translate(cr, rx + rw / 2, ry + rh / 2);
                    c.cairo_scale(cr, rw / 2, rh / 2);
                    c.cairo_arc(cr, 0, 0, 1, 0, 2 * pi);
                    c.cairo_restore(cr);
                }
                if (v.pen_fill) {
                    setRgb8(cr, tint(v.pen_color));
                    c.cairo_fill_preserve(cr);
                    setRgb8(cr, v.pen_color);
                }
                c.cairo_set_line_width(cr, w);
                c.cairo_stroke(cr);
            },
        }
    }

    /// Page coordinates (points) under the widget point (x, y), if on a page.
    fn pagePoint(v: *Viewer, x: f64, y: f64) ?PagePoint {
        if (y > v.p.vh) return null;
        const l = v.doc() orelse return null;
        const dx = x + v.p.sx;
        const dy = y + v.p.sy;
        const i = l.lay.pageAtPoint(dx, dy);
        if (!l.lay.pageRect(i).contains(dx, dy)) return null;
        const at = l.lay.toPage(i, dx, dy);
        return .{ .page = i, .x = at[0], .y = at[1] };
    }

    /// Starts moving `a` (free text or sticky note); false when it cannot move.
    fn beginMove(v: *Viewer, l: *Loaded, a: docmod.Annot, panel: bool) bool {
        if (a.kind != .free_text and a.kind != .note) {
            v.toast("Only text boxes and notes can be moved", .{});
            return false;
        }
        v.endMove(false);
        v.moving = .{
            .buf = l.buf,
            .obj = @ptrCast(c.g_object_ref(a.obj)),
            .page = a.page,
            .x = a.rect.x,
            .y = a.rect.y,
            .w = a.rect.w,
            .h = a.rect.h,
            .ox = a.rect.x,
            .oy = a.rect.y,
            .panel = panel,
            .flags = c.poppler_annot_get_flags(a.obj),
        };
        const m = &v.moving.?;
        v.makeSprite(l, m);
        v.renderNow(m.buf, m.page);
        return true;
    }

    /// Hides the annotation and keeps its pixels as a transparent sprite: the
    /// difference between page renders with and without it.
    fn makeSprite(v: *Viewer, l: *Loaded, m: *Move) void {
        const scale = v.renderScale(l, m.page);
        const x0 = @floor(m.x * scale) - 2;
        const y0 = @floor(m.y * scale) - 2;
        const w: c_int = @intFromFloat(@ceil(m.w * scale) + 4);
        const h: c_int = @intFromFloat(@ceil(m.h * scale) + 4);
        const with = v.renderCrop(l, m.page, scale, x0, y0, w, h);
        c.poppler_annot_set_flags(m.obj, m.flags | c.POPPLER_ANNOT_FLAG_HIDDEN);
        const without = v.renderCrop(l, m.page, scale, x0, y0, w, h);
        defer for ([_]?*c.cairo_surface_t{ with, without }) |x| if (x) |sf| c.cairo_surface_destroy(sf);
        const fg = with orelse return;
        const bg = without orelse return;
        const stride: usize = @intCast(c.cairo_image_surface_get_stride(fg));
        const n = stride * @as(usize, @intCast(h));
        const a = c.cairo_image_surface_get_data(fg)[0..n];
        const b = c.cairo_image_surface_get_data(bg)[0..n];
        // Alpha follows how far each pixel is from the background, relative
        // to the strongest difference (the annotation's solid color).
        var peak: u32 = 1;
        var k: usize = 0;
        while (k < n) : (k += 4) peak = @max(peak, pixelDiff(a[k..][0..4], b[k..][0..4]));
        k = 0;
        while (k < n) : (k += 4) {
            const alpha = @min(255, pixelDiff(a[k..][0..4], b[k..][0..4]) * 255 / peak);
            for (0..3) |ch| a[k + ch] = @intCast(@as(u32, a[k + ch]) * alpha / 255);
            a[k + 3] = @intCast(alpha);
        }
        c.cairo_surface_mark_dirty(fg);
        m.sprite = c.cairo_surface_reference(fg);
        m.sprite_scale = scale;
        m.sprite_dx = x0 / scale - m.x;
        m.sprite_dy = y0 / scale - m.y;
    }

    /// Part of page `i` rendered at `scale`, starting at pixel (x0, y0).
    fn renderCrop(v: *Viewer, l: *Loaded, i: usize, scale: f64, x0: f64, y0: f64, w: c_int, h: c_int) ?*c.cairo_surface_t {
        const page = l.buf.doc.render(i, scale, false) orelse return null;
        defer c.cairo_surface_destroy(page);
        const out = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, w, h) orelse return null;
        const cr = c.cairo_create(out);
        c.cairo_set_source_surface(cr, page, -x0, -y0);
        c.cairo_paint(cr);
        c.cairo_destroy(cr);
        c.cairo_surface_flush(out);
        v.recolorOverlay(out);
        return out;
    }

    // Sprites and link previews are drawn outside the GPU recolor.
    fn recolorOverlay(v: *Viewer, out: *c.cairo_surface_t) void {
        if (!v.dark) return;
        const st = &v.cfg.settings;
        const stride: usize = @intCast(c.cairo_image_surface_get_stride(out));
        const w: usize = @intCast(c.cairo_image_surface_get_width(out));
        const h: usize = @intCast(c.cairo_image_surface_get_height(out));
        recolor.apply(c.cairo_image_surface_get_data(out)[0 .. stride * h], stride, w, h, st.recolor_lightcolor, st.recolor_darkcolor);
        c.cairo_surface_mark_dirty(out);
    }

    /// Re-renders page `i` right away in every pane of `buf` that has it
    /// cached, so the old image is never shown after a change.
    fn renderNow(v: *Viewer, buf: *Buffer, i: usize) void {
        for (v.panes.items) |q| if (q.loaded) |*ql| if (ql.buf == buf) if (ql.cache[i]) |*e| {
            const scale = v.renderScale(ql, i);
            const surf = buf.doc.render(i, scale, false) orelse continue;
            e.free();
            e.* = .{ .surface = surf, .scale = scale };
        };
        v.queueDraw();
    }

    fn moveTo(v: *Viewer, x: f64, y: f64) void {
        const m = &(v.moving orelse return);
        const s = m.buf.doc.sizes[m.page];
        const nx = std.math.clamp(x, 0, @max(0, s.w - m.w));
        const ny = std.math.clamp(y, 0, @max(0, s.h - m.h));
        if (nx == m.x and ny == m.y) return;
        m.x = nx;
        m.y = ny;
        v.queueDraw();
    }

    /// Ends a move, keeping the new position or restoring the old one.
    fn endMove(v: *Viewer, keep: bool) void {
        const m = v.moving orelse return;
        v.moving = null;
        defer c.g_object_unref(m.obj);
        if (m.sprite) |sp| c.cairo_surface_destroy(sp);
        const moved = m.x != m.ox or m.y != m.oy;
        c.poppler_annot_set_flags(m.obj, m.flags);
        if (keep and moved) {
            m.buf.doc.moveAnnot(m.page, m.obj, m.x, m.y);
            v.toast("Moved", .{});
            v.bufChanged(m.buf, m.page, m.buf.isStored(m.obj));
        }
        v.renderNow(m.buf, m.page);
        if (v.mode != .move) return;
        if (!m.panel) {
            v.mode = .normal;
        } else {
            v.mode = .annots;
            v.rebuildAnnotList();
            // Re-select the moved annotation; the list is sorted by position.
            const l = v.doc() orelse return;
            const x = if (keep) m.x else m.ox;
            const y = if (keep) m.y else m.oy;
            for (v.annot_list.items, 0..) |ref, k| if (ref.page == m.page) {
                const a = v.annotAt(l, ref) orelse continue;
                if (@abs(a.rect.x - x) < 1.5 and @abs(a.rect.y - y) < 1.5) {
                    v.annot_sel = k;
                    break;
                }
            };
        }
    }

    fn moveKey(v: *Viewer, key: input.Key) void {
        const m = v.moving orelse {
            v.mode = .normal;
            return;
        };
        var ch: u21 = key.char;
        if (key.special) |s| ch = switch (s) {
            .escape => return v.endMove(false),
            .enter => return v.endMove(true),
            .left => 'h',
            .right => 'l',
            .down => 'j',
            .up => 'k',
            else => return,
        } else if (key.ctrl) return;
        if (ch >= '0' and ch <= '9' and (ch != '0' or v.vcount > 0)) {
            v.vcount = @min(v.vcount * 10 + (ch - '0'), 9999);
            return;
        }
        const n: f64 = @floatFromInt(@max(1, v.vcount));
        v.vcount = 0;
        const step: f64 = if (ch >= 'A' and ch <= 'Z') 20 else 2;
        const d = n * step;
        const by: [2]f64 = switch (ch) {
            'h', 'H' => .{ -d, 0 },
            'l', 'L' => .{ d, 0 },
            'j', 'J' => .{ 0, d },
            'k', 'K' => .{ 0, -d },
            'q' => return v.endMove(false),
            else => return,
        };
        const step_ = L.turnBack(v.p.rot, by[0], by[1]);
        v.moveTo(m.x + step_[0], m.y + step_[1]);
    }

    /// The free text or note at (x, y) in pane coordinates.
    fn movableAt(v: *Viewer, x: f64, y: f64) ?AnnotRef {
        const p = v.pagePoint(x, y) orelse return null;
        const l = v.doc() orelse return null;
        const list = v.pageAnnots(l, p.page);
        var k = list.len;
        while (k > 0) {
            k -= 1;
            const a = list[k];
            const r = a.rect;
            if ((a.kind == .free_text or a.kind == .note) and p.x >= r.x and p.x <= r.x + r.w and p.y >= r.y and p.y <= r.y + r.h)
                return .{ .page = p.page, .idx = k };
        }
        return null;
    }

    fn setCursor(v: *Viewer, cur: Cursor) void {
        if (cur == v.cursor) return;
        v.cursor = cur;
        c.gtk_widget_set_cursor_from_name(v.area, switch (cur) {
            .default => null,
            .text => "text",
            .move => "move",
            .crosshair => "crosshair",
        });
    }

    fn clearPreview(v: *Viewer) void {
        if (v.preview_timer != 0) {
            _ = c.g_source_remove(v.preview_timer);
            v.preview_timer = 0;
        }
        if (v.preview) |preview| {
            preview.target.deinit(v.gpa);
            if (preview.surface) |sf| c.cairo_surface_destroy(sf);
            v.preview = null;
        }
    }

    // Pane margins plus the card's 12 px padding on each side.
    const preview_inset = L.preview_margin + 12;

    /// Takes ownership of the target. Only following a link changes jump history.
    fn showPreview(v: *Viewer, link: docmod.Link, keyboard: bool) void {
        const l = v.doc() orelse return link.target.deinit(v.gpa);
        v.preview = .{
            .pane = v.p,
            .anchor = v.linkRect(l, link),
            .target = link.target,
            .keyboard = keyboard,
        };
        const anchor = v.preview.?.anchor;
        const space = @max(anchor.y, v.p.vh - anchor.y - anchor.h);
        const max_w = v.p.vw - 2 * preview_inset;
        const max_h = space - L.preview_margin - 60; // Link gap, header and padding.
        if (link.target == .page and max_w > 0 and max_h > 0) {
            const dest = link.target.page;
            const size = l.lay.viewSize(dest.index);
            var caption: ?L.PreviewCaption = null;
            if (dest.top) |top| {
                if (v.pageText(l, dest.index)) |pt| caption = pt.previewCaption(top);
            }
            const scale = l.lay.ppu;
            const room: L.Size = .{ .w = max_w, .h = max_h };
            var crop = L.previewCrop(size, scale, dest.left, dest.top, caption, room);
            if (l.lay.rot != 0) {
                // The text can go on to any side, so show all around it.
                crop = L.previewCrop(size, scale, null, null, null, room);
                if (dest.top) |top| {
                    const on = l.lay.rectOn(dest.index, .{ .x = dest.left orelse 0, .y = top, .w = 0, .h = 0 });
                    crop.scrollBy(on.x - crop.w / 2 - crop.x, on.y - crop.h / 2 - crop.y);
                }
            }
            const render_scale = v.renderScale(l, dest.index);
            const density = render_scale / scale;
            // Keep the page so scrolling only changes which pixels we paint.
            if (turnSurface(l.buf.doc.render(dest.index, render_scale, false), l.lay.rot)) |sf| {
                v.recolorOverlay(sf);
                c.cairo_surface_set_device_scale(sf, density, density);
                v.preview.?.surface = sf;
                v.preview.?.crop = crop;
            }
        }
        v.queueDraw();
    }

    fn overPreview(v: *Viewer, x: f64, y: f64) bool {
        const preview = v.preview orelse return false;
        const card = preview.card orelse return false;
        return card.contains(x - preview.pane.x, y - preview.pane.y);
    }

    fn scrollPreview(v: *Viewer, dx: f64, dy: f64) bool {
        v.preview.?.crop.scrollBy(dx, dy);
        v.queueDraw();
        return true;
    }

    fn hoverPreview(v: *Viewer, pane: ?*Pane) void {
        if (v.preview) |preview| {
            if (preview.keyboard) return;
            if (pane == preview.pane and L.previewContains(preview.anchor, preview.card, v.ptr_x - preview.pane.x, v.ptr_y - preview.pane.y)) return;
            v.queueDraw();
        }
        v.clearPreview();
        const p = pane orelse return;
        if (v.mode == .normal and v.drag_pane == null and p.hover == null and p.loaded != null)
            v.preview_timer = c.g_timeout_add(350, &onPreview, v);
    }

    fn updateHover(v: *Viewer, x: f64, y: f64) void {
        var found: ?AnnotRef = null;
        const pp = v.pagePoint(x, y);
        if (pp) |p| if (v.doc()) |l| {
            const ppu = l.lay.ppu;
            const pr = l.lay.pageRect(p.page);
            for (v.pageAnnots(l, p.page), 0..) |a, k| {
                const r = a.rect;
                const on_badge = hasBadge(a) and blk: {
                    const b = badgeCenter(l.lay.rectOn(p.page, r), ppu, pr.w, pr.h);
                    const half = (badge_w / 2 + 2) * badgeScale(ppu);
                    break :blk @abs(x + v.p.sx - pr.x - b[0]) <= half and @abs(y + v.p.sy - pr.y - b[1]) <= half;
                };
                if (on_badge or (a.contents.len > 0 and a.kind != .free_text and p.x >= r.x - 2 and p.x <= r.x + r.w + 2 and p.y >= r.y - 2 and p.y <= r.y + r.h + 2)) {
                    found = .{ .page = p.page, .idx = k };
                    break;
                }
            }
        };
        v.setCursor(if (pp == null) .default else switch (v.mode) {
            .normal => if (v.movableAt(x, y) != null) .move else .text,
            .visual => .text,
            .move => .move,
            .draw => .crosshair,
            else => .default,
        });
        const same = if (found) |f| (if (v.p.hover) |h| f.page == h.page and f.idx == h.idx else false) else v.p.hover == null;
        if (!same) {
            v.p.hover = found;
            v.queueDraw();
        }
    }

    // ── toast ───────────────────────────────────────────────────────────

    fn toast(v: *Viewer, comptime fmt: []const u8, args: anytype) void {
        var w: std.Io.Writer = .fixed(&v.toast_buf);
        w.print(fmt, args) catch {};
        var s = w.buffered();
        while (s.len > 0 and !std.unicode.utf8ValidateSlice(s)) s = s[0 .. s.len - 1];
        v.toast_len = s.len;
        if (v.toast_timer != 0) _ = c.g_source_remove(v.toast_timer);
        v.toast_timer = c.g_timeout_add(1800, &onToastDone, v);
        v.queueDraw();
    }

    // ── drawing ─────────────────────────────────────────────────────────

    /// Builds the frame as GTK render nodes. Pages and thumbnails are GPU
    /// textures and plain fills are color nodes, so scrolling only moves
    /// textures. Text and vector chrome go into cairo nodes kept to the
    /// smallest bounds that hold them, since GTK rasterizes those on the CPU.
    fn frame(v: *Viewer, s: *c.GtkSnapshot, w: f64, h: f64) void {
        v.updateDeviceScale();
        const vh = @max(0, h - bar_h);
        v.layoutTab();
        // Panes paint over this; the gaps between them stay as dividers.
        fill(s, theme.gutter, 1, 0, 0, w, h);
        if (v.tabBarH() > 0) {
            const cr = cairoNode(s, 0, 0, w, tab_h);
            defer c.cairo_destroy(cr);
            v.drawTabs(cr, w, tab_h, true);
        }
        v.thumb_want = .{ .{}, .{} };
        if (v.strip) v.snapStrip(s, v.stripTop(), vh - v.stripTop());
        v.snapNode(s, v.tab().root);
        if (v.mode == .help) {
            const cr = cairoNode(s, 0, 0, w, vh);
            defer c.cairo_destroy(cr);
            v.drawHelp(cr, w, vh);
        }
        {
            const cr = cairoNode(s, 0, vh, w, h - vh);
            defer c.cairo_destroy(cr);
            v.drawBar(cr, w, h);
        }
        if (v.toast_len > 0) {
            const cr = cairoNode(s, 0, @max(0, vh - 60), w, @min(vh, 60));
            defer c.cairo_destroy(cr);
            v.drawToast(cr, w, vh);
        }
        if (v.mode == .command and v.comp_items.len > 1 and vh > bar_h) {
            const cr = cairoNode(s, 0, vh - bar_h, w, bar_h);
            defer c.cairo_destroy(cr);
            v.drawCompletions(cr, w, vh - bar_h);
        }
    }

    fn snapNode(v: *Viewer, s: *c.GtkSnapshot, node: *Node) void {
        switch (node.kind) {
            .leaf => |p| v.snapPane(s, p),
            .split => |sp| {
                v.snapNode(s, sp.a);
                v.snapNode(s, sp.b);
            },
        }
    }

    fn snapPane(v: *Viewer, s: *c.GtkSnapshot, p: *Pane) void {
        const saved = v.p;
        v.p = p;
        defer v.p = saved;
        const focused = p == v.tab().focus;
        if (p.w != p.vw or p.h != p.vh or p.layout_dirty) {
            p.vw = p.w;
            p.vh = p.h;
            p.layout_dirty = false;
            v.relayout();
        }
        c.gtk_snapshot_save(s);
        defer c.gtk_snapshot_restore(s);
        c.gtk_snapshot_translate(s, &point(p.x, p.y));
        c.gtk_snapshot_push_clip(s, &rect(0, 0, p.w, p.h));
        defer c.gtk_snapshot_pop(s);
        fill(s, theme.canvas, 1, 0, 0, p.w, p.h);
        if (v.doc()) |l| {
            v.snapPages(s, l);
            {
                const cr = cairoNode(s, p.w - 10, 0, 10, p.h);
                defer c.cairo_destroy(cr);
                v.drawScrollbar(cr, l, p.w, p.h);
            }
            if (v.preview != null and v.preview.?.pane == p) {
                const cr = cairoNode(s, 0, 0, p.w, p.h);
                defer c.cairo_destroy(cr);
                v.drawLinkPreview(cr, &v.preview.?);
            } else if (p.hover != null and (v.mode == .normal or v.mode == .visual)) {
                const cr = cairoNode(s, 0, 0, p.w, p.h);
                defer c.cairo_destroy(cr);
                v.drawHover(cr, l, p.w);
            }
        } else {
            const cr = cairoNode(s, 0, 0, p.w, p.h);
            defer c.cairo_destroy(cr);
            v.drawEmpty(cr, p.w, p.h);
        }
        const panel = focused and (v.mode == .outline or v.mode == .annots or v.mode == .figures or v.mode == .bookmarks or v.mode == .recent or v.mode == .thumbs);
        if (focused) switch (v.mode) {
            .outline, .annots, .figures, .bookmarks, .recent => {
                const cr = cairoNode(s, 0, 0, p.w, p.h);
                defer c.cairo_destroy(cr);
                switch (v.mode) {
                    .outline => v.drawOutline(cr, p.w, p.h),
                    .annots => v.drawAnnots(cr, p.w, p.h),
                    .figures => v.drawFigures(cr, p.w, p.h),
                    .recent => v.drawRecent(cr, p.w, p.h),
                    else => v.drawBookmarks(cr, p.w, p.h),
                }
            },
            .thumbs => v.snapGrid(s, p.w, p.h),
            else => {},
        };
        if (!v.splitCount()) return;
        if (!focused) fillRgba(s, 0, 0, 0, 0.22, 0, 0, p.w, p.h);
        if (!panel) {
            const cr = cairoNode(s, 0, 0, p.w, 42);
            defer c.cairo_destroy(cr);
            v.drawPaneLabel(cr, focused);
        }
    }

    /// File name and page in the corner of each pane of a split tab.
    fn drawPaneLabel(v: *Viewer, cr: *c.cairo_t, focused: bool) void {
        const p = v.p;
        var buf: [320]u8 = undefined;
        var nbuf: [48]u8 = undefined;
        const txt = if (v.doc()) |l|
            std.fmt.bufPrint(&buf, "{s}  {s}/{d}", .{ std.fs.path.basename(l.buf.doc.path), v.pageNumbers(l, &nbuf), l.lay.sizes.len }) catch "?"
        else
            "Empty";
        const tw = @min(measure(cr, txt, v.f_ui), @max(20, p.w - 80));
        const bw = tw + 22;
        const bx = p.w - bw - 16;
        const by: f64 = 10;
        roundRect(cr, bx, by, bw, 22, 11);
        setColor(cr, theme.panel, 0.88);
        c.cairo_fill_preserve(cr);
        setColor(cr, if (focused) theme.accent else theme.border, if (focused) 0.8 else 1);
        c.cairo_set_line_width(cr, 1);
        c.cairo_stroke(cr);
        _ = drawText(cr, txt, v.f_ui, bx + 11, by + 11, if (focused) theme.fg else theme.muted, 1, tw);
    }

    /// Tabs share the row equally.
    fn tabWidth(v: *Viewer, w: f64) f64 {
        return (w - 12) / @as(f64, @floatFromInt(v.tabs.items.len));
    }

    fn tabAt(v: *Viewer, x: f64, w: f64) ?usize {
        if (x < 6) return null;
        const i: usize = @intFromFloat((x - 6) / v.tabWidth(w));
        return if (i < v.tabs.items.len) i else null;
    }

    /// Tabs in a row of height `h`; `own_row` paints the row background (the
    /// title bar paints its own).
    fn drawTabs(v: *Viewer, cr: *c.cairo_t, w: f64, h: f64, own_row: bool) void {
        if (own_row) {
            setColor(cr, theme.panel, 1);
            c.cairo_rectangle(cr, 0, 0, w, h - 1);
            c.cairo_fill(cr);
            setColor(cr, theme.border, 1);
            c.cairo_rectangle(cr, 0, h - 1, w, 1);
            c.cairo_fill(cr);
        }
        const tw = v.tabWidth(w);
        const mid = h / 2 - 0.5;
        for (v.tabs.items, 0..) |t, i| {
            const x = 6 + @as(f64, @floatFromInt(i)) * tw;
            const active = i == v.tab_idx;
            if (active) {
                roundRect(cr, x + 2, 5, tw - 4, h - 11, 7);
                setColor(cr, theme.panel_hi, 1);
                c.cairo_fill_preserve(cr);
                // Accent bar along the shade's bottom edge, clipped to its corners.
                c.cairo_save(cr);
                c.cairo_clip(cr);
                c.cairo_rectangle(cr, x + 2, h - 8, tw - 4, 2);
                setColor(cr, theme.accent, 1);
                c.cairo_fill(cr);
                c.cairo_restore(cr);
            }
            var dirty = false;
            var count: usize = 0;
            for (v.panes.items) |q| if (q.tab == t) {
                count += 1;
                if (q.loaded) |l| dirty = dirty or l.buf.unsaved();
            };
            var nbuf: [16]u8 = undefined;
            const num = std.fmt.bufPrint(&nbuf, "{d}", .{i + 1}) catch "";
            var mbuf: [16]u8 = undefined;
            const more = if (count > 1) std.fmt.bufPrint(&mbuf, "+{d}", .{count - 1}) catch "" else "";
            const name = if (t.focus.loaded) |l| std.fs.path.basename(l.buf.doc.path) else "Empty";

            // Number, name, pane count and dirty dot, centered as one group.
            const num_w = measure(cr, num, v.f_mono) + 8;
            const more_w = if (more.len > 0) measure(cr, more, v.f_mono) + 8 else 0;
            const dot_w: f64 = if (dirty) 13 else 0;
            const name_max = @max(10, tw - 28 - num_w - more_w - dot_w);
            const name_w = @min(measure(cr, name, v.f_ui), name_max);
            var gx = x + @max(14, (tw - num_w - name_w - more_w - dot_w) / 2);
            _ = drawText(cr, num, v.f_mono, gx, mid, if (active) theme.accent else theme.muted, 1, null);
            gx += num_w;
            _ = drawText(cr, name, v.f_ui, gx, mid, theme.fg, if (active) 1 else 0.6, name_max);
            gx += name_w;
            if (more.len > 0) _ = drawText(cr, more, v.f_mono, gx + 8, mid, theme.muted, 1, null);
            gx += more_w;
            if (dirty) {
                c.cairo_new_path(cr);
                c.cairo_arc(cr, gx + 9.5, mid, 3.5, 0, 2 * pi);
                setColor(cr, theme.match, 1);
                c.cairo_fill(cr);
            }
        }
    }

    fn updateDeviceScale(v: *Viewer) void {
        if (c.gtk_widget_get_native(v.area)) |native| {
            if (c.gtk_native_get_surface(native)) |surf| {
                v.device_scale = c.gdk_surface_get_scale(surf);
                return;
            }
        }
        v.device_scale = @floatFromInt(c.gtk_widget_get_scale_factor(v.area));
    }

    fn snap(v: *Viewer, x: f64) f64 {
        return @round(x * v.device_scale) / v.device_scale;
    }

    fn snapPages(v: *Viewer, s: *c.GtkSnapshot, l: *Loaded) void {
        const bottom = v.p.sy + v.p.vh;
        const ppu = l.lay.ppu;
        var i = l.lay.pageAt(v.p.sy);
        while (i < l.lay.sizes.len) : (i += 1) {
            const r = l.lay.pageRect(i);
            if (r.y > bottom) break;
            const x = v.snap(r.x - v.p.sx);
            const y = v.snap(r.y - v.p.sy);
            const page = rect(x, y, r.w, r.h);

            // Soft shadow.
            var rr: c.GskRoundedRect = undefined;
            _ = c.gsk_rounded_rect_init_from_rect(&rr, &page, 1);
            c.gtk_snapshot_append_outset_shadow(s, &rr, &rgba(0, 0, 0, 0.3), 0, 2, 0, 6);

            const tex = if (l.cache[i]) |*e| e.texture() else null;
            if (tex) |t| {
                // A page cached at another zoom is stretched until re-rendered.
                const e = l.cache[i].?;
                const f = ppu / e.scale;
                const tw: f64 = @floatFromInt(c.cairo_image_surface_get_width(e.surface));
                const th: f64 = @floatFromInt(c.cairo_image_surface_get_height(e.surface));
                const size = l.lay.sizes[i];
                const o = v.pushTurn(s, .{ .x = x, .y = y, .w = r.w, .h = r.h }, l.lay.rot);
                defer if (l.lay.rot != 0) c.gtk_snapshot_restore(s);
                v.snapPage(s, l.buf, i, t, rect(o[0], o[1], size.w * ppu, size.h * ppu), rect(o[0], o[1], tw * f, th * f), c.GSK_SCALING_FILTER_LINEAR, ppu);
            } else {
                if (v.dark) fillRgb8(s, v.cfg.settings.recolor_lightcolor, x, y, r.w, r.h) else fillRgba(s, 1, 1, 1, 1, x, y, r.w, r.h);
            }

            if (v.pageOverlay(l, i)) {
                // Marks can reach a little past the page edge.
                const x0 = @max(0, x - 8);
                const y0 = @max(0, y - 8);
                const x1 = @min(v.p.w, x + r.w + 8);
                const y1 = @min(v.p.h, y + r.h + 8);
                if (x1 > x0 and y1 > y0) {
                    const cr = cairoNode(s, x0, y0, x1 - x0, y1 - y0);
                    defer c.cairo_destroy(cr);
                    v.drawPageMarks(cr, l, i, x, y);
                }
            }
        }
        const near = v.nearPages(l);
        for (near.lo..near.hi + 1) |j| if (v.stale(l, j)) return v.scheduleRender();
    }

    /// Lets a page that is shown in `r` after `rot` quarter turns be drawn as if
    /// it were upright, with its corner at the returned point. The caller
    /// restores `s` if `rot` is not 0.
    fn pushTurn(v: *Viewer, s: *c.GtkSnapshot, r: L.Rect, rot: u2) [2]f64 {
        if (rot == 0) return .{ r.x, r.y };
        const o = L.turnOrigin(r, rot);
        c.gtk_snapshot_save(s);
        // On whole pixels, so that the image stays sharp.
        c.gtk_snapshot_translate(s, &point(v.snap(o[0]), v.snap(o[1])));
        c.gtk_snapshot_rotate(s, 90 * @as(f32, rot));
        return .{ 0, 0 };
    }

    /// The same for cairo, for page `i` at (x, y). The caller always restores `cr`.
    fn turnCairo(cr: *c.cairo_t, l: *Loaded, i: usize, x: f64, y: f64) [2]f64 {
        c.cairo_save(cr);
        if (l.lay.rot == 0) return .{ x, y };
        const r = l.lay.pageRect(i);
        const o = L.turnOrigin(.{ .x = x, .y = y, .w = r.w, .h = r.h }, l.lay.rot);
        c.cairo_translate(cr, o[0], o[1]);
        c.cairo_rotate(cr, @as(f64, l.lay.rot) * pi / 2);
        return .{ 0, 0 };
    }

    /// Page `i` of `b`, its image `t` drawn at `img` and clipped to `clip`
    /// (the page; `k` pixels per point), then its highlights. On light pages
    /// highlights multiply with the page so text stays dark; on dark pages
    /// the image is recolored on the GPU and highlights are laid over it,
    /// translucent, in their own colors.
    fn snapPage(v: *Viewer, s: *c.GtkSnapshot, b: *Buffer, i: usize, t: *c.GdkTexture, clip: c.graphene_rect_t, img: c.graphene_rect_t, filter: c.GskScalingFilter, k: f64) void {
        const anns = bufAnnots(b, i);
        const marked = for (anns) |a| {
            if (isHighlight(a)) break true;
        } else false;
        const st = &v.cfg.settings;
        const x: f64 = clip.origin.x;
        const y: f64 = clip.origin.y;
        c.gtk_snapshot_push_clip(s, &clip);
        defer c.gtk_snapshot_pop(s);
        if (v.dark) {
            pushNight(s, st.recolor_lightcolor, st.recolor_darkcolor);
            c.gtk_snapshot_append_scaled_texture(s, t, filter, &img);
            popNight(s);
            if (marked) snapHighlights(s, anns, x, y, k, st.dark_highlight_opacity);
        } else if (marked) {
            c.gtk_snapshot_push_blend(s, c.GSK_BLEND_MODE_MULTIPLY);
            c.gtk_snapshot_append_scaled_texture(s, t, filter, &img);
            c.gtk_snapshot_pop(s);
            snapHighlights(s, anns, x, y, k, 1);
            c.gtk_snapshot_pop(s);
        } else c.gtk_snapshot_append_scaled_texture(s, t, filter, &img);
    }

    /// Whether page `i` has anything drawn over it this frame.
    fn pageOverlay(v: *Viewer, l: *Loaded, i: usize) bool {
        if (v.isFocus() and v.mode != .normal) return true;
        if (v.moving) |m| if (m.buf == l.buf and m.page == i) return true;
        for (v.p.matches.items) |m| if (m.page == i) return true;
        for (v.pageAnnots(l, i)) |a| if (hasBadge(a)) return true;
        return false;
    }

    /// Comment badges on the highlights, underlines and strikeouts of page
    /// `i` that carry a comment (zpdf-only; the PDF is unchanged).
    fn drawBadges(v: *Viewer, cr: *c.cairo_t, l: *Loaded, i: usize, x: f64, y: f64) void {
        const ppu = l.lay.ppu;
        const r = l.lay.pageRect(i);
        for (v.pageAnnots(l, i)) |a| {
            if (!hasBadge(a)) continue;
            const b = badgeCenter(l.lay.rectOn(i, a.rect), ppu, r.w, r.h);
            // Drawn at its 100%-zoom size around (0, 0), scaled with the page.
            c.cairo_save(cr);
            defer c.cairo_restore(cr);
            c.cairo_translate(cr, x + b[0], y + b[1]);
            // The shape below is designed 14 units wide; scale it to badge_w.
            const k = badgeScale(ppu) * badge_w / 14;
            c.cairo_scale(cr, k, k);
            const bx: f64 = 0;
            const by: f64 = 0;
            const bw: f64 = 14;
            const bh: f64 = 14 * 0.78;
            // Bubble with a tail at the lower left.
            c.cairo_new_path(cr);
            roundRect(cr, bx - bw / 2, by - bh / 2 - 1.5, bw, bh, 3.5);
            c.cairo_move_to(cr, bx - bw / 2 + 3, by + bh / 2 - 2);
            c.cairo_line_to(cr, bx - bw / 2 + 2, by + bh / 2 + 3.5);
            c.cairo_line_to(cr, bx - bw / 2 + 8, by + bh / 2 - 2);
            c.cairo_close_path(cr);
            // On dark pages, match the highlight: its color blended over the
            // paper as `Document.render` does, and lines in the ink color.
            const st = &v.cfg.settings;
            const col = a.color orelse docmod.settings.highlight_color;
            setRgb8(cr, if (v.dark) blendRgb(col, st.recolor_lightcolor, st.dark_highlight_opacity) else col);
            c.cairo_fill_preserve(cr);
            if (v.dark) {
                const ink = st.recolor_darkcolor;
                c.cairo_set_source_rgba(cr, @as(f64, @floatFromInt(ink[0])) / 255, @as(f64, @floatFromInt(ink[1])) / 255, @as(f64, @floatFromInt(ink[2])) / 255, 0.9);
            } else c.cairo_set_source_rgba(cr, 0.1, 0.1, 0.13, 0.9);
            c.cairo_set_line_width(cr, 1.6);
            c.cairo_set_line_join(cr, c.CAIRO_LINE_JOIN_ROUND);
            c.cairo_stroke(cr);
            // Two text lines inside.
            c.cairo_set_line_width(cr, 1.7);
            c.cairo_set_line_cap(cr, c.CAIRO_LINE_CAP_ROUND);
            c.cairo_move_to(cr, bx - 3.5, by - 3.5);
            c.cairo_line_to(cr, bx + 3.5, by - 3.5);
            c.cairo_move_to(cr, bx - 3.5, by - 0.5);
            c.cairo_line_to(cr, bx + 1.5, by - 0.5);
            c.cairo_stroke(cr);
        }
    }

    /// The dragged annotation, search matches, hints and selection marks.
    /// Labels and badges stay upright on turned pages; the rest turns with them.
    fn drawPageMarks(v: *Viewer, cr: *c.cairo_t, l: *Loaded, i: usize, x: f64, y: f64) void {
        {
            const o = turnCairo(cr, l, i, x, y);
            defer c.cairo_restore(cr);
            v.drawMatches(cr, l, i, o[0], o[1]);
        }
        v.drawBadges(cr, l, i, x, y);
        if (!v.isFocus()) return;
        if (v.mode == .hints) v.drawHints(cr, l, i, x, y);
        const o = turnCairo(cr, l, i, x, y);
        defer c.cairo_restore(cr);
        if (v.mode == .draw and v.drawing and v.stroke_page == i) v.drawStroke(cr, l, o[0], o[1]);
        v.drawAnnotMarks(cr, l, i, o[0], o[1]);
    }

    /// The dragged annotation and the search matches.
    fn drawMatches(v: *Viewer, cr: *c.cairo_t, l: *Loaded, i: usize, x: f64, y: f64) void {
        const ppu = l.lay.ppu;
        const s = l.lay.sizes[i];
        if (v.moving) |m| if (m.buf == l.buf and m.page == i) if (m.sprite) |sp| {
            c.cairo_save(cr);
            c.cairo_rectangle(cr, x, y, s.w * ppu, s.h * ppu);
            c.cairo_clip(cr);
            c.cairo_translate(cr, x + (m.x + m.sprite_dx) * ppu, y + (m.y + m.sprite_dy) * ppu);
            const f = ppu / m.sprite_scale;
            c.cairo_scale(cr, f, f);
            c.cairo_set_source_surface(cr, sp, 0, 0);
            c.cairo_paint(cr);
            c.cairo_restore(cr);
        };

        for (v.p.matches.items, 0..) |m, mi| {
            if (m.page != i) continue;
            const current = v.p.match_idx == mi;
            for ([_]?L.Rect{ m.rect, m.rest }) |part| if (part) |b|
                roundRect(cr, x + b.x * ppu - 1.5, y + b.y * ppu - 1.5, b.w * ppu + 3, b.h * ppu + 3, 3);
            if (current) {
                setColor(cr, theme.accent, 0.35);
                c.cairo_fill_preserve(cr);
                setColor(cr, theme.accent, 0.95);
                c.cairo_set_line_width(cr, 1.5);
                c.cairo_stroke(cr);
            } else {
                setColor(cr, theme.match, 0.38);
                c.cairo_fill(cr);
            }
        }
    }

    /// Selection, note placement and panel focus drawn over page `i` at (x, y).
    fn drawAnnotMarks(v: *Viewer, cr: *c.cairo_t, l: *Loaded, i: usize, x: f64, y: f64) void {
        const ppu = l.lay.ppu;
        const sel: ?Sel = switch (v.mode) {
            .visual => v.sel,
            .hints => if (v.hint_visual and v.word_hints.items.len > 0) v.sel else null,
            .note => if (v.note == .markup) v.note.markup.sel else null,
            else => null,
        };
        if (sel) |s| if (s.page == i) {
            const pt = v.pageText(l, i) orelse return;
            if (pt.chars.len == 0) return;
            var rects: std.ArrayList(L.Rect) = .empty;
            defer rects.deinit(v.gpa);
            pt.selectionRects(v.gpa, s.anchor, s.cursor, &rects) catch {};
            for (rects.items) |r| roundRect(cr, x + r.x * ppu - 1, y + r.y * ppu - 1, r.w * ppu + 2, r.h * ppu + 2, 2);
            setColor(cr, theme.accent, 0.3);
            c.cairo_fill(cr);
            if (v.mode == .visual) {
                const cr_ = pt.chars[@min(s.cursor, pt.chars.len - 1)].rect;
                c.cairo_rectangle(cr, x + cr_.x * ppu - 0.5, y + cr_.y * ppu - 0.5, @max(2, cr_.w * ppu) + 1, cr_.h * ppu + 1);
                setColor(cr, theme.accent, 1);
                c.cairo_set_line_width(cr, 1.5);
                c.cairo_stroke(cr);
            }
        };
        if (v.mode == .note and v.note == .sticky and v.note.sticky.page == i) {
            const p = v.note.sticky;
            roundRect(cr, x + p.x * ppu, y + p.y * ppu, 20 * ppu, 20 * ppu, 4);
            setColor(cr, theme.match, 0.5);
            c.cairo_fill_preserve(cr);
            setColor(cr, theme.match, 1);
            c.cairo_set_line_width(cr, 1.5);
            c.cairo_stroke(cr);
        }
        if (v.mode == .note) if (v.textTarget(l)) |tp| if (tp.page == i) v.drawTextPreview(cr, l, tp, x, y);
        if (v.mode == .move) if (v.moving) |m| if (m.page == i and m.buf == l.buf) {
            dashed(cr, x + m.x * ppu - 3, y + m.y * ppu - 3, m.w * ppu + 6, m.h * ppu + 6, theme.accent);
        };
        if (v.mode == .annots and v.annot_sel < v.annot_list.items.len) {
            const ref = v.annot_list.items[v.annot_sel];
            if (ref.page != i) return;
            const a = v.annotAt(l, ref) orelse return;
            roundRect(cr, x + a.rect.x * ppu - 4, y + a.rect.y * ppu - 4, a.rect.w * ppu + 8, a.rect.h * ppu + 8, 5);
            setColor(cr, theme.accent, 0.95);
            c.cairo_set_line_width(cr, 2);
            c.cairo_stroke(cr);
        }
    }

    const TextTarget = struct { page: usize, x: f64, y: f64, old: ?L.Rect };

    /// Where the free-text prompt places its text.
    fn textTarget(v: *Viewer, l: *Loaded) ?TextTarget {
        return switch (v.note) {
            .free_text => |p| .{ .page = p.page, .x = p.x, .y = p.y, .old = null },
            .edit => |e| {
                const ref = e.ref;
                const a = v.annotAt(l, ref) orelse return null;
                if (a.kind != .free_text) return null;
                return .{ .page = ref.page, .x = a.rect.x, .y = a.rect.y, .old = a.rect };
            },
            else => null,
        };
    }

    /// Live preview of the free text being typed, in its style.
    fn drawTextPreview(v: *Viewer, cr: *c.cairo_t, l: *Loaded, tp: TextTarget, x: f64, y: f64) void {
        const ppu = l.lay.ppu;
        const st = v.text_style;
        const empty = v.line_len == 0;
        const s: []const u8 = if (empty) "Type text" else v.line[0..v.line_len];
        const box = docmod.textBox(st, s);
        // Same clamping as Document.addFreeText, so the preview shows the final spot.
        const ps = l.buf.doc.sizes[tp.page];
        const bx = x + std.math.clamp(tp.x, 0, @max(0, ps.w - box.w)) * ppu;
        const by = y + std.math.clamp(tp.y, 0, @max(0, ps.h - box.h)) * ppu;
        if (tp.old) |o| {
            // Hide the saved version while it is being edited.
            c.cairo_rectangle(cr, x + o.x * ppu, y + o.y * ppu, o.w * ppu, o.h * ppu);
            if (v.dark) setRgb8(cr, v.cfg.settings.recolor_lightcolor) else c.cairo_set_source_rgb(cr, 1, 1, 1);
            c.cairo_fill(cr);
        }
        const fd = st.pangoFont(ppu) orelse return;
        defer c.pango_font_description_free(fd);
        const lay = makeLayout(cr, s, fd, null) orelse return;
        defer c.g_object_unref(lay);
        c.pango_layout_set_width(lay, @intFromFloat((docmod.free_text_max_w - 6) * ppu * c.PANGO_SCALE));
        c.pango_layout_set_wrap(lay, c.PANGO_WRAP_WORD_CHAR);
        c.cairo_set_source_rgba(cr, @as(f64, @floatFromInt(st.color[0])) / 255, @as(f64, @floatFromInt(st.color[1])) / 255, @as(f64, @floatFromInt(st.color[2])) / 255, if (empty) 0.35 else 1);
        // Poppler puts baseline k one font size below baseline k - 1, the
        // first one a font size below the top, whatever the font's metrics.
        const iter = c.pango_layout_get_iter(lay) orelse return;
        defer c.pango_layout_iter_free(iter);
        var k: f64 = 1;
        while (true) : (k += 1) {
            var lr: c.PangoRectangle = undefined;
            c.pango_layout_iter_get_line_extents(iter, null, &lr);
            c.cairo_move_to(cr, bx + @as(f64, @floatFromInt(lr.x)) / c.PANGO_SCALE, by + k * st.size * ppu);
            c.pango_cairo_show_layout_line(cr, c.pango_layout_iter_get_line_readonly(iter));
            if (c.pango_layout_iter_next_line(iter) == 0) break;
        }
        dashed(cr, bx - 3, by - 3, box.w * ppu + 6, box.h * ppu + 6, theme.accent);
    }

    fn drawLinkPreview(v: *Viewer, cr: *c.cairo_t, preview: *LinkPreview) void {
        const w = v.p.vw;
        const h = v.p.vh;
        var buf: [48]u8 = undefined;
        const title = switch (preview.target) {
            .page => |p| std.fmt.bufPrint(&buf, "Page {d}", .{p.index + 1}) catch return,
            .uri => |u| u,
        };
        const lay = wrapLayout(cr, title, v.f_ui, @min(456, w - 2 * preview_inset), 3) orelse return;
        defer c.g_object_unref(lay);
        var tw: c_int = 0;
        var th: c_int = 0;
        c.pango_layout_get_pixel_size(lay, &tw, &th);
        const header = @as(f64, @floatFromInt(th)) + 20;
        const card = L.previewRect(preview.anchor, .{
            .w = @max(preview.crop.w, @as(f64, @floatFromInt(tw))) + 24,
            .h = if (preview.surface != null) header + preview.crop.h + 8 else header,
        }, w, h);
        preview.card = card;
        cardBg(cr, card.x, card.y, card.w, card.h, 10, .soft);
        setColor(cr, theme.fg, 1);
        c.cairo_move_to(cr, card.x + 12, card.y + 10);
        c.pango_cairo_show_layout(cr, lay);
        if (preview.surface) |sf| {
            const x = v.snap(card.x + 12);
            const y = v.snap(card.y + header - 4);
            c.cairo_set_source_surface(cr, sf, x - v.snap(preview.crop.x), y - v.snap(preview.crop.y));
            c.cairo_rectangle(cr, x, y, preview.crop.w, preview.crop.h);
            c.cairo_fill(cr);
        }
    }

    /// Popup with the comment of the annotation under the pointer.
    fn drawHover(v: *Viewer, cr: *c.cairo_t, l: *Loaded, w: f64) void {
        const ref = v.p.hover orelse return;
        const a = v.annotAt(l, ref) orelse return;
        const r = l.lay.toView(ref.page, a.rect);
        const ax = r.x - v.p.sx;
        const ay = r.y - v.p.sy;
        const cw = @min(340, w - 24);
        const lay = wrapLayout(cr, a.contents, v.f_ui, cw - 28, 10) orelse return;
        defer c.g_object_unref(lay);
        var tw: c_int = 0;
        var th: c_int = 0;
        c.pango_layout_get_pixel_size(lay, &tw, &th);
        const ch = @as(f64, @floatFromInt(th)) + 50;
        const cx = std.math.clamp(ax, 12, @max(12, w - cw - 12));
        var cy = ay + r.h + 8;
        if (cy + ch > v.p.vh - 8) cy = ay - ch - 8;
        cy = @max(8, cy);
        cardBg(cr, cx, cy, cw, ch, 10, .hard);
        c.cairo_arc(cr, cx + 20, cy + 22, 4.5, 0, 2 * pi);
        setRgb8(cr, a.color orelse docmod.settings.note_color);
        c.cairo_fill(cr);
        _ = drawText(cr, a.kind.label(), v.f_bold, cx + 32, cy + 22, theme.fg, 1, null);
        var pbuf: [24]u8 = undefined;
        const pg = std.fmt.bufPrint(&pbuf, "p. {d}", .{ref.page + 1}) catch "";
        _ = drawRight(cr, pg, v.f_num, cx + cw - 14, cy + 22, theme.muted);
        setColor(cr, theme.fg, 0.9);
        c.cairo_move_to(cr, cx + 14, cy + 38);
        c.pango_cairo_show_layout(cr, lay);
    }

    fn drawAnnots(v: *Viewer, cr: *c.cairo_t, w: f64, h: f64) void {
        const l = v.doc() orelse return;
        const items = v.annot_list.items;
        const pw = sidePanelWidth(w, 0.38, 420);
        const x0 = w - pw;
        var k: f64 = 1;
        while (k <= 8) : (k += 1) {
            c.cairo_set_source_rgba(cr, 0, 0, 0, 0.04);
            c.cairo_rectangle(cr, x0 - k, 0, k, h);
            c.cairo_fill(cr);
        }
        setColor(cr, theme.panel, 1);
        c.cairo_rectangle(cr, x0, 0, pw, h);
        c.cairo_fill(cr);
        setColor(cr, theme.border, 1);
        c.cairo_rectangle(cr, x0, 0, 1, h);
        c.cairo_fill(cr);

        _ = drawText(cr, "Annotations", v.f_title, x0 + 22, 30, theme.fg, 1, null);
        var cbuf: [32]u8 = undefined;
        const count = std.fmt.bufPrint(&cbuf, "{d}", .{items.len}) catch "";
        _ = drawRight(cr, count, v.f_mono, w - 22, 30, theme.muted);

        const row_h: f64 = 58;
        const y0: f64 = 56;
        const rows: usize = @intFromFloat(@max(1, @floor((h - y0 - 8) / row_h)));
        if (v.annot_sel < v.annot_top) v.annot_top = v.annot_sel;
        if (v.annot_sel >= v.annot_top + rows) v.annot_top = v.annot_sel + 1 - rows;

        var i = v.annot_top;
        var ry = y0;
        while (i < items.len and i < v.annot_top + rows) : ({
            i += 1;
            ry += row_h;
        }) {
            const a = v.annotAt(l, items[i]) orelse continue;
            const selected = i == v.annot_sel;
            if (selected) {
                roundRect(cr, x0 + 10, ry + 2, pw - 20, row_h - 4, 8);
                setColor(cr, theme.panel_hi, 1);
                c.cairo_fill(cr);
                roundRect(cr, x0 + 10, ry + 12, 3, row_h - 24, 1.5);
                setColor(cr, theme.accent, 1);
                c.cairo_fill(cr);
            }
            c.cairo_arc(cr, x0 + 30, ry + 20, 4.5, 0, 2 * pi);
            setRgb8(cr, a.color orelse docmod.settings.note_color);
            c.cairo_fill(cr);
            _ = drawText(cr, a.kind.label(), v.f_bold, x0 + 42, ry + 20, theme.fg, if (selected) 1 else 0.85, null);
            var pbuf: [24]u8 = undefined;
            const pg = std.fmt.bufPrint(&pbuf, "p. {d}", .{items[i].page + 1}) catch "";
            _ = drawRight(cr, pg, v.f_num, w - 22, ry + 20, if (selected) theme.accent else theme.muted);
            var qbuf: [512]u8 = undefined;
            const body: []const u8, const dim = if (a.contents.len > 0)
                .{ a.contents, false }
            else if (a.text.len > 0)
                .{ std.fmt.bufPrint(&qbuf, "\u{201c}{s}\u{201d}", .{a.text[0..@min(a.text.len, 400)]}) catch a.text, true }
            else
                .{ "No comment", true };
            _ = drawText(cr, oneLine(body, &qbuf), v.f_ui, x0 + 42, ry + 40, if (dim) theme.muted else theme.fg, if (dim) 1 else 0.9, pw - 66);
        }
    }

    fn drawFigures(v: *Viewer, cr: *c.cairo_t, w: f64, h: f64) void {
        const l = v.doc() orelse return;
        const items = v.figures;
        const pw = sidePanelWidth(w, 0.38, 420);
        const x0 = w - pw;
        var k: f64 = 1;
        while (k <= 8) : (k += 1) {
            c.cairo_set_source_rgba(cr, 0, 0, 0, 0.04);
            c.cairo_rectangle(cr, x0 - k, 0, k, h);
            c.cairo_fill(cr);
        }
        setColor(cr, theme.panel, 1);
        c.cairo_rectangle(cr, x0, 0, pw, h);
        c.cairo_fill(cr);
        setColor(cr, theme.border, 1);
        c.cairo_rectangle(cr, x0, 0, 1, h);
        c.cairo_fill(cr);

        _ = drawText(cr, "Figures and tables", v.f_title, x0 + 22, 30, theme.fg, 1, null);
        var cbuf: [32]u8 = undefined;
        const count = std.fmt.bufPrint(&cbuf, "{d}{s}", .{ items.len, if (v.fig_all) "" else "\u{2026}" }) catch "";
        _ = drawRight(cr, count, v.f_mono, w - 22, 30, theme.muted);

        const row_h: f64 = 58;
        const y0: f64 = 56;
        const rows: usize = @intFromFloat(@max(1, @floor((h - y0 - 8) / row_h)));
        if (v.fig_sel < v.fig_top) v.fig_top = v.fig_sel;
        if (v.fig_sel >= v.fig_top + rows) v.fig_top = v.fig_sel + 1 - rows;

        var i = v.fig_top;
        var ry = y0;
        while (i < items.len and i < v.fig_top + rows) : ({
            i += 1;
            ry += row_h;
        }) {
            const p = items[i];
            const selected = i == v.fig_sel;
            if (selected) {
                roundRect(cr, x0 + 10, ry + 2, pw - 20, row_h - 4, 8);
                setColor(cr, theme.panel_hi, 1);
                c.cairo_fill(cr);
                roundRect(cr, x0 + 10, ry + 12, 3, row_h - 24, 1.5);
                setColor(cr, theme.accent, 1);
                c.cairo_fill(cr);
            }
            var nbuf: [48]u8 = undefined;
            const name = std.fmt.bufPrint(&nbuf, "{s} {s}", .{ if (p.kind == .table) "Table" else "Figure", std.mem.sliceTo(&p.label, 0) }) catch "";
            _ = drawText(cr, name, v.f_bold, x0 + 24, ry + 20, theme.fg, if (selected) 1 else 0.85, null);
            var pbuf: [24]u8 = undefined;
            const pg = std.fmt.bufPrint(&pbuf, "p. {d}", .{p.page + 1}) catch "";
            _ = drawRight(cr, pg, v.f_num, w - 22, ry + 20, if (selected) theme.accent else theme.muted);
            const caption = l.buf.places.captions.items[p.caption.start..p.caption.end];
            _ = drawText(cr, caption, v.f_ui, x0 + 24, ry + 40, theme.fg, 0.9, pw - 48);
        }
    }

    fn drawHints(v: *Viewer, cr: *c.cairo_t, l: *Loaded, page: usize, x: f64, y: f64) void {
        const ppu = l.lay.ppu;
        const typed = v.hint_buf[0..v.hint_typed];
        var buf: [8]u8 = undefined;
        if (v.word_hints.items.len > 0) return v.drawWordHints(cr, l, page, x, y);
        for (v.links.items, 0..) |lk, i| {
            if (lk.page != page) continue;
            const lab = hints.label(i, v.hint_len, &buf);
            if (!std.mem.startsWith(u8, lab, typed)) continue;
            const r = l.lay.rectOn(page, lk.rect);
            const lx = x + r.x;
            const ly = y + r.y;
            roundRect(cr, lx - 1, ly - 1, r.w + 2, r.h + 2, 3);
            setColor(cr, theme.hint, 0.18);
            c.cairo_fill(cr);

            // Drawn at its 100%-zoom size around (0, 0), scaled with the page.
            c.cairo_save(cr);
            defer c.cairo_restore(cr);
            c.cairo_translate(cr, lx, ly);
            c.cairo_scale(cr, badgeScale(ppu), badgeScale(ppu));
            const tw = measure(cr, lab, v.f_mono);
            const bw = tw + 10;
            const bh: f64 = 18;
            const bx: f64 = -4;
            const by = -bh + 4;
            c.cairo_set_source_rgba(cr, 0, 0, 0, 0.35);
            roundRect(cr, bx, by + 1.5, bw, bh, 5);
            c.cairo_fill(cr);
            setColor(cr, theme.hint, 1);
            roundRect(cr, bx, by, bw, bh, 5);
            c.cairo_fill(cr);
            const dx = drawText(cr, lab[0..typed.len], v.f_mono, bx + 5, by + bh / 2, theme.hint_fg, 0.45, null);
            _ = drawText(cr, lab[typed.len..], v.f_mono, bx + 5 + dx, by + bh / 2, theme.hint_fg, 1, null);
        }
    }

    /// Labels over the first character of each word.
    fn drawWordHints(v: *Viewer, cr: *c.cairo_t, l: *Loaded, page: usize, x: f64, y: f64) void {
        const ppu = l.lay.ppu;
        const pt = v.pageText(l, page) orelse return;
        const typed = v.hint_buf[0..v.hint_typed];
        var buf: [8]u8 = undefined;
        for (v.word_hints.items, 0..) |h, i| {
            if (h.page != page) continue;
            const lab = hints.label(i, v.hint_len, &buf);
            if (!std.mem.startsWith(u8, lab, typed)) continue;
            const ch = l.lay.rectOn(page, pt.chars[h.idx].rect);
            // Drawn at its 100%-zoom size around (0, 0), scaled with the page.
            c.cairo_save(cr);
            defer c.cairo_restore(cr);
            c.cairo_translate(cr, x + ch.x, y + ch.y + ch.h / 2);
            c.cairo_scale(cr, badgeScale(ppu), badgeScale(ppu));
            const tw = measure(cr, lab, v.f_mono);
            const bw = tw + 6;
            const bh: f64 = 15;
            const bx: f64 = -2;
            const by = -bh / 2;
            c.cairo_set_source_rgba(cr, 0, 0, 0, 0.35);
            roundRect(cr, bx, by + 1.5, bw, bh, 5);
            c.cairo_fill(cr);
            setColor(cr, theme.hint, 1);
            roundRect(cr, bx, by, bw, bh, 5);
            c.cairo_fill(cr);
            const dx = drawText(cr, lab[0..typed.len], v.f_mono, bx + 3, by + bh / 2, theme.hint_fg, 0.45, null);
            _ = drawText(cr, lab[typed.len..], v.f_mono, bx + 3 + dx, by + bh / 2, theme.hint_fg, 1, null);
        }
    }

    fn drawScrollbar(v: *Viewer, cr: *c.cairo_t, l: *Loaded, w: f64, vh: f64) void {
        if (l.lay.total_h <= vh or (v.isFocus() and (v.mode == .outline or v.mode == .annots or v.mode == .figures or v.mode == .bookmarks or v.mode == .recent))) return;
        const track = vh - 12;
        const th = @max(32, track * vh / l.lay.total_h);
        const frac = v.p.sy / v.maxScroll()[1];
        roundRect(cr, w - 8, 6 + (track - th) * frac, 4, th, 2);
        setColor(cr, theme.fg, 0.16);
        c.cairo_fill(cr);
    }

    fn drawEmpty(v: *Viewer, cr: *c.cairo_t, w: f64, h: f64) void {
        const cx = w / 2;
        const cy = h / 2 - 20;
        // A small page glyph with a folded corner.
        const px = cx - 26;
        const py = cy - 120;
        c.cairo_new_path(cr);
        c.cairo_move_to(cr, px, py + 6);
        c.cairo_arc(cr, px + 6, py + 6, 6, pi, 1.5 * pi);
        c.cairo_line_to(cr, px + 36, py);
        c.cairo_line_to(cr, px + 52, py + 16);
        c.cairo_line_to(cr, px + 52, py + 62);
        c.cairo_arc(cr, px + 46, py + 62, 6, 0, 0.5 * pi);
        c.cairo_line_to(cr, px + 6, py + 68);
        c.cairo_arc(cr, px + 6, py + 62, 6, 0.5 * pi, pi);
        c.cairo_close_path(cr);
        setColor(cr, theme.muted, 0.7);
        c.cairo_set_line_width(cr, 1.5);
        c.cairo_stroke(cr);
        c.cairo_move_to(cr, px + 36, py);
        c.cairo_line_to(cr, px + 36, py + 16);
        c.cairo_line_to(cr, px + 52, py + 16);
        c.cairo_stroke(cr);

        const title = "zpdf";
        _ = drawText(cr, title, v.f_hero, cx - measure(cr, title, v.f_hero) / 2, cy - 16, theme.fg, 0.92, null);

        const segs = [_]Seg{ .{ .text = "Press " }, .{ .text = "o", .cap = true }, .{ .text = " to open a document     " }, .{ .text = "O", .cap = true }, .{ .text = " for recent files     " }, .{ .text = "?", .cap = true }, .{ .text = " for shortcuts" } };
        const total = v.drawSegs(cr, &segs, 0, 0, false);
        _ = v.drawSegs(cr, &segs, cx - total / 2, cy + 28, true);

        var pbuf: [4096]u8 = undefined;
        const path = session.filePath(&pbuf, std.mem.span(c.g_get_user_state_dir())) catch return;
        if (c.g_file_test(path.ptr, c.G_FILE_TEST_EXISTS) == 0) return;
        const last = [_]Seg{ .{ .text = ":restore", .cap = true }, .{ .text = " to reopen the last session" } };
        _ = v.drawSegs(cr, &last, cx - v.drawSegs(cr, &last, 0, 0, false) / 2, cy + 62, true);
    }

    const Seg = struct { text: []const u8, cap: bool = false };

    fn drawSegs(v: *Viewer, cr: *c.cairo_t, segs: []const Seg, x0: f64, y: f64, paint: bool) f64 {
        var x = x0;
        for (segs) |s| {
            if (s.cap) {
                const tw = measure(cr, s.text, v.f_mono);
                const bw = @max(22, tw + 12);
                if (paint) {
                    roundRect(cr, x, y - 11, bw, 22, 6);
                    setColor(cr, theme.panel_hi, 1);
                    c.cairo_fill_preserve(cr);
                    setColor(cr, theme.border, 1);
                    c.cairo_set_line_width(cr, 1);
                    c.cairo_stroke(cr);
                    _ = drawText(cr, s.text, v.f_mono, x + (bw - tw) / 2, y, theme.fg, 1, null);
                }
                x += bw;
            } else {
                x += if (paint) drawText(cr, s.text, v.f_ui, x, y, theme.muted, 1, null) else measure(cr, s.text, v.f_ui);
            }
        }
        return x - x0;
    }

    /// One thumbnail in its box at (x, y): page image, frame and number.
    fn drawThumb(v: *Viewer, cr: *c.cairo_t, l: *Loaded, i: usize, x: f64, y: f64, selected: bool, out: *Images) void {
        const b = l.buf;
        const box_h = thumbBoxH(l);
        const current = v.isCurrent(l, i);
        const r = thumbs.pageRect(l.lay.viewSize(i), x, y, box_h);
        // Shadow, then the page or a placeholder until it is rendered.
        roundRect(cr, r.x - 1, r.y + 1, r.w + 2, r.h + 3, 3);
        c.cairo_set_source_rgba(cr, 0, 0, 0, 0.35);
        c.cairo_fill(cr);
        const tex = if (b.thumbs[i]) |*e| e.texture() else null;
        if (tex) |t| {
            const e = b.thumbs[i].?;
            const k = (if (l.lay.turned()) r.h else r.w) / @as(f64, @floatFromInt(c.cairo_image_surface_get_width(e.surface)));
            const th: f64 = @floatFromInt(c.cairo_image_surface_get_height(e.surface));
            out.add(t, r, th * k, b, i, l.lay.rot);
        } else {
            c.cairo_rectangle(cr, r.x, r.y, r.w, r.h);
            if (v.dark) setRgb8(cr, v.cfg.settings.recolor_lightcolor) else c.cairo_set_source_rgb(cr, 1, 1, 1);
            c.cairo_fill(cr);
        }
        if (selected or current) {
            roundRect(cr, r.x - 3.5, r.y - 3.5, r.w + 7, r.h + 7, 4);
            setColor(cr, theme.accent, if (selected) 1 else 0.55);
            c.cairo_set_line_width(cr, if (selected) 2.5 else 1.5);
            c.cairo_stroke(cr);
        }
        var nbuf: [16]u8 = undefined;
        const num = std.fmt.bufPrint(&nbuf, "{d}", .{i + 1}) catch "";
        const nw = measure(cr, num, v.f_mono);
        const ly = y + box_h + thumbs.label_h / 2 + 2;
        if (selected) {
            roundRect(cr, x + (thumbs.box_w - nw) / 2 - 7, ly - 9, nw + 14, 18, 9);
            setColor(cr, theme.accent, 1);
            c.cairo_fill(cr);
        }
        _ = drawText(cr, num, v.f_mono, x + (thumbs.box_w - nw) / 2, ly, if (selected) theme.canvas else if (current) theme.accent else theme.muted, 1, null);
    }

    /// The page grid over the focused pane.
    fn snapGrid(v: *Viewer, s: *c.GtkSnapshot, w: f64, h: f64) void {
        var images: Images = .{};
        {
            const cr = cairoNode(s, 0, 0, w, h);
            defer c.cairo_destroy(cr);
            v.drawGrid(cr, w, h, &images);
        }
        images.snap(v, s);
    }

    fn drawGrid(v: *Viewer, cr: *c.cairo_t, w: f64, h: f64, out: *Images) void {
        const l = v.doc() orelse return;
        const b = l.buf;
        const g = thumbs.Grid.init(l.lay.sizes.len, w, thumbBoxH(l));
        v.thumb_scroll = std.math.clamp(v.thumb_scroll, 0, @max(0, g.height() - h));
        setColor(cr, theme.canvas, 1);
        c.cairo_paint(cr);
        const vis = g.visible(v.thumb_scroll, h);
        for (vis[0]..vis[1] + 1) |i| {
            const o = g.cell(i);
            v.drawThumb(cr, l, i, o[0], o[1] - v.thumb_scroll, i == v.thumb_sel, out);
        }
        // Render a row beyond each edge so short scrolls find pages ready.
        v.thumb_want[0] = .{ .buf = b, .turned = l.lay.turned(), .lo = vis[0] -| g.cols, .hi = @min(g.n - 1, vis[1] + g.cols) };
        if (v.thumbsMissing(v.thumb_want[0])) v.scheduleRender();
        if (g.height() > h) {
            const track = h - 12;
            const th = @max(32, track * h / g.height());
            roundRect(cr, w - 8, 6 + (track - th) * v.thumb_scroll / (g.height() - h), 4, th, 2);
            setColor(cr, theme.fg, 0.16);
            c.cairo_fill(cr);
        }
    }

    /// The strip of thumbnails on the left; it follows the focused pane.
    fn snapStrip(v: *Viewer, s: *c.GtkSnapshot, top: f64, h: f64) void {
        var images: Images = .{};
        {
            const cr = cairoNode(s, 0, top, thumbs.strip_w, h);
            defer c.cairo_destroy(cr);
            v.drawStrip(cr, top, h, &images);
        }
        c.gtk_snapshot_push_clip(s, &rect(0, top, thumbs.strip_w, h));
        defer c.gtk_snapshot_pop(s);
        images.snap(v, s);
    }

    fn drawStrip(v: *Viewer, cr: *c.cairo_t, top: f64, h: f64, out: *Images) void {
        c.cairo_save(cr);
        defer c.cairo_restore(cr);
        c.cairo_rectangle(cr, 0, top, thumbs.strip_w, h);
        c.cairo_clip(cr);
        setColor(cr, theme.panel, 1);
        c.cairo_paint(cr);
        const l = v.doc() orelse return;
        const b = l.buf;
        const n = l.lay.sizes.len;
        const cell = thumbBoxH(l) + thumbs.label_h;
        const total = 2 * thumbs.strip_pad + @as(f64, @floatFromInt(n)) * cell;
        const cur = v.currentPage();
        if (v.strip_page != cur) {
            // Keep the current page in view, with a cell of context around it.
            v.strip_page = cur;
            const cy = thumbs.strip_pad + @as(f64, @floatFromInt(cur)) * cell;
            if (cy - cell / 2 < v.strip_scroll) v.strip_scroll = cy - cell / 2;
            if (cy + cell * 1.5 > v.strip_scroll + h) v.strip_scroll = cy + cell * 1.5 - h;
        }
        v.strip_scroll = std.math.clamp(v.strip_scroll, 0, @max(0, total - h));
        const first: usize = @intFromFloat(@max(0, @floor((v.strip_scroll - thumbs.strip_pad) / cell)));
        var i = @min(first, n - 1);
        var last = i;
        while (i < n) : (i += 1) {
            const y = top + thumbs.strip_pad + @as(f64, @floatFromInt(i)) * cell - v.strip_scroll;
            if (y > top + h) break;
            v.drawThumb(cr, l, i, thumbs.strip_pad, y, false, out);
            last = i;
        }
        v.thumb_want[1] = .{ .buf = b, .turned = l.lay.turned(), .lo = first -| 2, .hi = @min(n - 1, last + 2) };
        if (v.thumbsMissing(v.thumb_want[1])) v.scheduleRender();
        setColor(cr, theme.border, 1);
        c.cairo_rectangle(cr, thumbs.strip_w - 1, top, 1, h);
        c.cairo_fill(cr);
    }

    fn thumbsMissing(v: *Viewer, want: ThumbWant) bool {
        const b = want.buf orelse return false;
        for (want.lo..want.hi + 1) |i| if (thumbStale(b, i, v.thumbScale(b, i, want.turned))) return true;
        return false;
    }

    fn drawOutline(v: *Viewer, cr: *c.cairo_t, w: f64, h: f64) void {
        const l = v.doc() orelse return;
        const entries = l.buf.doc.outline;
        c.cairo_set_source_rgba(cr, 0, 0, 0, 0.35);
        c.cairo_paint(cr);

        const pw = sidePanelWidth(w, 0.42, 460);
        setColor(cr, theme.panel, 1);
        c.cairo_rectangle(cr, 0, 0, pw, h);
        c.cairo_fill(cr);
        setColor(cr, theme.border, 1);
        c.cairo_rectangle(cr, pw - 1, 0, 1, h);
        c.cairo_fill(cr);

        _ = drawText(cr, "Contents", v.f_title, 22, 30, theme.fg, 1, null);
        var cbuf: [32]u8 = undefined;
        const count = std.fmt.bufPrint(&cbuf, "{d}", .{entries.len}) catch "";
        _ = drawText(cr, count, v.f_mono, pw - 22 - measure(cr, count, v.f_mono), 30, theme.muted, 1, null);

        const row_h: f64 = 30;
        const y0: f64 = 56;
        const rows: usize = @intFromFloat(@max(1, @floor((h - y0 - 8) / row_h)));
        if (v.outline_sel < v.outline_top) v.outline_top = v.outline_sel;
        if (v.outline_sel >= v.outline_top + rows) v.outline_top = v.outline_sel + 1 - rows;

        var i = v.outline_top;
        var ry = y0;
        while (i < entries.len and i < v.outline_top + rows) : ({
            i += 1;
            ry += row_h;
        }) {
            const e = entries[i];
            const selected = i == v.outline_sel;
            const indent = 22 + @as(f64, @floatFromInt(@min(e.depth, 8))) * 16;
            if (selected) {
                roundRect(cr, 10, ry + 2, pw - 20, row_h - 4, 7);
                setColor(cr, theme.panel_hi, 1);
                c.cairo_fill(cr);
                roundRect(cr, 10, ry + 8, 3, row_h - 16, 1.5);
                setColor(cr, theme.accent, 1);
                c.cairo_fill(cr);
            }
            var pbuf: [16]u8 = undefined;
            const page_txt: []const u8 = if (e.target) |t| switch (t) {
                .page => |p| std.fmt.bufPrint(&pbuf, "{d}", .{p.index + 1}) catch "",
                .uri => "\u{2197}",
            } else "";
            const pwid = measure(cr, page_txt, v.f_mono);
            const font = if (e.depth == 0) v.f_bold else v.f_ui;
            const alpha: f64 = if (selected) 1 else if (e.depth == 0) 0.9 else 0.7;
            _ = drawText(cr, e.title, font, indent, ry + row_h / 2, theme.fg, alpha, pw - indent - pwid - 40);
            _ = drawText(cr, page_txt, v.f_mono, pw - 22 - pwid, ry + row_h / 2, if (selected) theme.accent else theme.muted, 1, null);
        }
    }

    fn drawBookmarks(v: *Viewer, cr: *c.cairo_t, w: f64, h: f64) void {
        const l = v.doc() orelse return;
        const items = l.buf.bookmarks.items;
        c.cairo_set_source_rgba(cr, 0, 0, 0, 0.35);
        c.cairo_paint(cr);

        const pw = sidePanelWidth(w, 0.42, 460);
        setColor(cr, theme.panel, 1);
        c.cairo_rectangle(cr, 0, 0, pw, h);
        c.cairo_fill(cr);
        setColor(cr, theme.border, 1);
        c.cairo_rectangle(cr, pw - 1, 0, 1, h);
        c.cairo_fill(cr);

        _ = drawText(cr, "Bookmarks", v.f_title, 22, 30, theme.fg, 1, null);
        var cbuf: [32]u8 = undefined;
        const count = std.fmt.bufPrint(&cbuf, "{d}", .{items.len}) catch "";
        _ = drawText(cr, count, v.f_mono, pw - 22 - measure(cr, count, v.f_mono), 30, theme.muted, 1, null);

        const row_h: f64 = 30;
        const y0: f64 = 56;
        const rows: usize = @intFromFloat(@max(1, @floor((h - y0 - 8) / row_h)));
        if (v.bmark_sel < v.bmark_top) v.bmark_top = v.bmark_sel;
        if (v.bmark_sel >= v.bmark_top + rows) v.bmark_top = v.bmark_sel + 1 - rows;

        var i = v.bmark_top;
        var ry = y0;
        while (i < items.len and i < v.bmark_top + rows) : ({
            i += 1;
            ry += row_h;
        }) {
            const m = items[i];
            const selected = i == v.bmark_sel;
            if (selected) {
                roundRect(cr, 10, ry + 2, pw - 20, row_h - 4, 7);
                setColor(cr, theme.panel_hi, 1);
                c.cairo_fill(cr);
                roundRect(cr, 10, ry + 8, 3, row_h - 16, 1.5);
                setColor(cr, theme.accent, 1);
                c.cairo_fill(cr);
            }
            var pbuf: [16]u8 = undefined;
            const page_txt = std.fmt.bufPrint(&pbuf, "{d}", .{m.page + 1}) catch "";
            const pwid = measure(cr, page_txt, v.f_mono);
            _ = drawText(cr, m.name, v.f_ui, 22, ry + row_h / 2, theme.fg, if (selected) 1 else 0.8, pw - pwid - 62);
            _ = drawText(cr, page_txt, v.f_mono, pw - 22 - pwid, ry + row_h / 2, if (selected) theme.accent else theme.muted, 1, null);
        }
    }

    fn drawRecent(v: *Viewer, cr: *c.cairo_t, w: f64, h: f64) void {
        c.cairo_set_source_rgba(cr, 0, 0, 0, 0.35);
        c.cairo_paint(cr);

        const pw = sidePanelWidth(w, 0.6, 640);
        setColor(cr, theme.panel, 1);
        c.cairo_rectangle(cr, 0, 0, pw, h);
        c.cairo_fill(cr);
        setColor(cr, theme.border, 1);
        c.cairo_rectangle(cr, pw - 1, 0, 1, h);
        c.cairo_fill(cr);

        _ = drawText(cr, "Recent files", v.f_title, 22, 30, theme.fg, 1, null);

        const row_h: f64 = 30;
        const y0: f64 = 56;
        const rows: usize = @intFromFloat(@max(1, @floor((h - y0 - 8) / row_h)));
        if (v.recent_sel < v.recent_top) v.recent_top = v.recent_sel;
        if (v.recent_sel >= v.recent_top + rows) v.recent_top = v.recent_sel + 1 - rows;

        const home = std.mem.span(c.g_get_home_dir());
        var i = v.recent_top;
        var ry = y0;
        while (i < v.recents.len and i < v.recent_top + rows) : ({
            i += 1;
            ry += row_h;
        }) {
            const selected = i == v.recent_sel;
            if (selected) {
                roundRect(cr, 10, ry + 2, pw - 20, row_h - 4, 7);
                setColor(cr, theme.panel_hi, 1);
                c.cairo_fill(cr);
                roundRect(cr, 10, ry + 8, 3, row_h - 16, 1.5);
                setColor(cr, theme.accent, 1);
                c.cairo_fill(cr);
            }
            const path = v.recents[i];
            const mid = ry + row_h / 2;
            const nw = drawText(cr, std.fs.path.basename(path), v.f_ui, 22, mid, theme.fg, if (selected) 1 else 0.8, (pw - 44) * 0.65);
            // The folder, with the home directory shortened to ~.
            const dir = std.fs.path.dirname(path) orelse "/";
            const in_home = std.mem.startsWith(u8, dir, home) and (dir.len == home.len or dir[home.len] == '/');
            var dbuf: [4096]u8 = undefined;
            const shown = if (in_home) std.fmt.bufPrint(&dbuf, "~{s}", .{dir[home.len..]}) catch dir else dir;
            _ = drawText(cr, shown, v.f_ui, 22 + nw + 14, mid, theme.muted, 1, pw - 44 - nw - 14);
        }
    }

    const help_rows = [_][2][]const u8{
        .{ "j  k", "scroll down / up" },
        .{ "h  l", "scroll left / right" },
        .{ "^d  ^u", "half screen down / up" },
        .{ "space  ^b", "screen down / up" },
        .{ "J  K", "next / previous page" },
        .{ "gg  G", "first / last page" },
        .{ "n G", "go to page n" },
        .{ "^o  \u{232b}  ^i", "jump back / forward" },
        .{ "Tab", "table of contents" },
        .{ "B", "bookmarks: d delete" },
        .{ "ma  'a  ''", "set / go to mark a / go back" },
        .{ "t  T", "page grid / thumbnail strip" },
        .{ "f  p", "follow / preview a link by hint" },
        .{ "v", "select text (or drag)" },
        .{ ";", "select from a word by hint" },
        .{ "m  u  s", "highlight / underline / strike" },
        .{ "2m  3u  4s", "… in palette color 2, 3, 4" },
        .{ "c  t  T  y", "comment / note / text / copy" },
        .{ "A", "annotations: e edit, m move" },
        .{ "L", "list of figures and tables" },
        .{ "D", "draw: pen, line, arrow, shapes" },
        .{ "+  -  z", "zoom in / out / 100%" },
        .{ "s  a  c", "fit width / page / column" },
        .{ "d", "one page / two side by side" },
        .{ "r", "rotate the pages" },
        .{ "/", "search (smart case)" },
        .{ "n  N", "next / previous match" },
        .{ "i  ^r", "dark pages" },
        .{ "F", "fullscreen" },
        .{ ":", "command line" },
        .{ "^v", "paste into a prompt" },
        .{ "o  O", "open a file / a recent file" },
        .{ "^p", "print" },
        .{ "R", "reload" },
        .{ "gt  gT", "next / previous tab" },
        .{ "^w v  ^w s", "split right / below" },
        .{ "^w h j k l  ^w w", "move between panes" },
        .{ "^w q  ^w o", "close pane / keep only this" },
        .{ "q", "close pane, quit after the last" },
    };

    fn drawHelp(v: *Viewer, cr: *c.cairo_t, w: f64, h: f64) void {
        c.cairo_set_source_rgba(cr, 0, 0, 0, 0.5);
        c.cairo_paint(cr);
        const half = (help_rows.len + 1) / 2;
        const row_h: f64 = 28;
        const cw = @min(720, w - 40);
        const ch = 96 + @as(f64, @floatFromInt(half)) * row_h + 44;
        const x0 = (w - cw) / 2;
        const y0 = @max(10, (h - ch) / 2);
        c.cairo_set_source_rgba(cr, 0, 0, 0, 0.4);
        roundRect(cr, x0, y0 + 6, cw, ch, 16);
        c.cairo_fill(cr);
        roundRect(cr, x0, y0, cw, ch, 16);
        setColor(cr, theme.panel, 1);
        c.cairo_fill_preserve(cr);
        setColor(cr, theme.border, 1);
        c.cairo_set_line_width(cr, 1);
        c.cairo_stroke(cr);

        _ = drawText(cr, "Keyboard", v.f_title, x0 + 28, y0 + 34, theme.fg, 1, null);
        _ = drawText(cr, "any key to close", v.f_ui, x0 + cw - 28 - measure(cr, "any key to close", v.f_ui), y0 + 34, theme.muted, 1, null);

        const col_w = (cw - 56) / 2;
        // The key column of each half is as wide as its widest key.
        var key_w = [2]f64{ 96, 96 };
        for (help_rows, 0..) |row, i| {
            const k = &key_w[i / half];
            k.* = @max(k.*, @min(col_w * 0.55, measure(cr, row[0], v.f_mono) + 16));
        }
        for (help_rows, 0..) |row, i| {
            const kw = key_w[i / half];
            const col: f64 = @floatFromInt(i / half);
            const r: f64 = @floatFromInt(i % half);
            const x = x0 + 28 + col * col_w;
            const y = y0 + 76 + r * row_h;
            _ = drawText(cr, row[0], v.f_mono, x, y, theme.accent, 1, kw - 12);
            _ = drawText(cr, row[1], v.f_ui, x + kw, y, theme.fg, 0.85, col_w - kw - 4);
        }
        const foot = ":w [path]   :export [path]   :open <path>   :tabnew [path]   :vs|:sp [path]   :zoom <pct>   :qa!";
        _ = drawText(cr, foot, v.f_mono, x0 + 28, y0 + ch - 30, theme.muted, 1, cw - 56);
    }

    /// The completion candidates in a row above the status bar.
    fn drawCompletions(v: *Viewer, cr: *c.cairo_t, w: f64, y: f64) void {
        const items = v.comp_items;
        setColor(cr, theme.panel, 1);
        c.cairo_rectangle(cr, 0, y, w, bar_h);
        c.cairo_fill(cr);
        setColor(cr, theme.border, 1);
        c.cairo_rectangle(cr, 0, y, w, 1);
        c.cairo_fill(cr);
        const mid = y + bar_h / 2 + 0.5;
        const pad: f64 = 14;
        const gap: f64 = 18;
        var cbuf: [32]u8 = undefined;
        const count = if (v.comp_idx) |i|
            std.fmt.bufPrint(&cbuf, "{d}/{d}", .{ i + 1, items.len }) catch ""
        else
            std.fmt.bufPrint(&cbuf, "{d}", .{items.len}) catch "";
        const right = w - pad - drawRight(cr, count, v.f_mono, w - pad, mid, theme.muted) - gap;

        // Scroll so the selection fits.
        const cur = v.comp_idx orelse 0;
        if (cur < v.comp_scroll) v.comp_scroll = cur;
        while (v.comp_scroll < cur) : (v.comp_scroll += 1) {
            var x = pad;
            for (items[v.comp_scroll .. cur + 1]) |it| x += measure(cr, completionLabel(it), v.f_mono) + gap;
            if (x - gap <= right) break;
        }
        var x = pad;
        for (items[v.comp_scroll..], v.comp_scroll..) |it, i| {
            const label = completionLabel(it);
            const tw = @min(measure(cr, label, v.f_mono), right - pad);
            if (x + tw > right) break;
            const selected = v.comp_idx == i;
            if (selected) {
                roundRect(cr, x - 6, mid - 10, tw + 12, 20, 6);
                setColor(cr, theme.panel_hi, 1);
                c.cairo_fill(cr);
            }
            _ = drawText(cr, label, v.f_mono, x, mid, if (selected) theme.accent else theme.fg, if (selected) 1 else 0.75, tw);
            x += tw + gap;
        }
    }

    fn drawBar(v: *Viewer, cr: *c.cairo_t, w: f64, h: f64) void {
        const y = h - bar_h;
        const mid = y + bar_h / 2 + 0.5;
        setColor(cr, theme.panel, 1);
        c.cairo_rectangle(cr, 0, y, w, bar_h);
        c.cairo_fill(cr);
        setColor(cr, theme.border, 1);
        c.cairo_rectangle(cr, 0, y, w, 1);
        c.cairo_fill(cr);

        const l = v.doc();
        if (l != null) {
            const m = v.maxScroll()[1];
            const frac = if (m > 0) v.p.sy / m else 1;
            setColor(cr, theme.accent, 0.8);
            c.cairo_rectangle(cr, 0, y, w * frac, 1.5);
            c.cairo_fill(cr);
        }

        const pad: f64 = 14;
        switch (v.mode) {
            .password => {
                const tip = "\u{21b5} open   esc cancel";
                const tip_w = measure(cr, tip, v.f_ui);
                var lbuf: [512]u8 = undefined;
                const name = std.fs.path.basename(v.locked.items[0].path);
                const label = std.fmt.bufPrint(&lbuf, "Password for {s}", .{name}) catch "Password";
                const px = pad + drawText(cr, label, v.f_bold, pad, mid, theme.match, 1, @max(40, w * 0.5)) + 10;
                const dots: [32][3]u8 = @splat("\u{2022}".*);
                const n = std.unicode.utf8CountCodepoints(v.line[0..v.line_len]) catch v.line_len;
                const tw = drawText(cr, std.mem.sliceAsBytes(dots[0..@min(n, dots.len)]), v.f_mono, px, mid, theme.fg, 1, null);
                setColor(cr, theme.accent, 0.9);
                c.cairo_rectangle(cr, px + tw + 1, mid - 8, 2, 16);
                c.cairo_fill(cr);
                _ = drawText(cr, tip, v.f_ui, w - pad - tip_w, mid, theme.muted, 1, null);
                return;
            },
            .command, .search, .note => {
                const text_note = v.mode == .note and v.isTextNote();
                var tbuf: [128]u8 = undefined;
                const tip: []const u8 = if (text_note)
                    std.fmt.bufPrint(&tbuf, "{s}  {d}pt     ^f font   ^k color   ^+ ^- size   \u{21b5} save   esc", .{ v.text_style.face().label, v.text_style.size }) catch ""
                else if (v.mode == .note) "\u{21b5} save   esc cancel" else "\u{21b5} run   esc cancel";
                const tip_w = measure(cr, tip, v.f_ui);
                const px = if (v.mode == .note)
                    pad + drawText(cr, if (text_note) "Text" else "Comment", v.f_bold, pad, mid, theme.match, 1, null) + 10
                else
                    pad + drawText(cr, if (v.mode == .command) ":" else "/", v.f_mono, pad, mid, theme.accent, 1, null) + 2;
                const tw = drawText(cr, v.line[0..v.line_len], v.f_mono, px, mid, theme.fg, 1, @max(40, w - px - tip_w - 60));
                setColor(cr, theme.accent, 0.9);
                c.cairo_rectangle(cr, px + tw + 1, mid - 8, 2, 16);
                c.cairo_fill(cr);
                _ = drawText(cr, tip, v.f_ui, w - pad - tip_w, mid, theme.muted, 1, null);
                if (text_note) {
                    c.cairo_arc(cr, w - pad - tip_w - 12, mid, 4.5, 0, 2 * pi);
                    setRgb8(cr, v.text_style.color);
                    c.cairo_fill_preserve(cr);
                    setColor(cr, theme.fg, 0.6);
                    c.cairo_set_line_width(cr, 1);
                    c.cairo_stroke(cr);
                }
                return;
            },
            else => {},
        }

        // Right side: built from the right edge leftwards.
        var rx = w - pad;
        var buf: [96]u8 = undefined;
        if (v.mode == .thumbs) if (l) |ld| {
            const tip = "h j k l move   ↵ open   esc close";
            rx -= drawRight(cr, tip, v.f_ui, rx, mid, theme.muted) + 18;
            var pbuf: [48]u8 = undefined;
            const p = std.fmt.bufPrint(&pbuf, "{d} / {d}", .{ v.thumb_sel + 1, ld.lay.sizes.len }) catch "";
            rx -= drawRight(cr, p, v.f_mono, rx, mid, theme.accent) + 18;
            if (v.thumb_count > 0) {
                var cbuf: [16]u8 = undefined;
                rx -= drawRight(cr, std.fmt.bufPrint(&cbuf, "{d}", .{v.thumb_count}) catch "", v.f_mono, rx, mid, theme.accent) + 18;
            }
        };
        if (v.mode == .thumbs) {} else if (v.mode == .outline or v.mode == .hints or v.mode == .visual or v.mode == .annots or v.mode == .figures or v.mode == .bookmarks or v.mode == .recent or v.mode == .move or v.mode == .draw) {
            const tip: []const u8 = switch (v.mode) {
                .outline, .recent => "j k move   \u{21b5} open   esc close",
                .visual => "; word   [n]m highlight   u underline   s strike   c comment   t note   T text   y copy   esc",
                .annots => "j k select   \u{21b5} go   e edit   m move   1-9 color   d delete   esc back",
                .figures => "j k select   \u{21b5} go   esc back",
                .bookmarks => "j k move   \u{21b5} go   d delete   esc close",
                .move => "h j k l nudge   H J K L faster   \u{21b5} done   esc cancel",
                .draw => "p l a r e x tool   c color   + - width   f fill   u undo   esc",
                else => "type a label   esc cancel",
            };
            rx -= drawRight(cr, tip, v.f_ui, rx, mid, theme.muted) + 18;
        } else if (v.preview != null and v.preview.?.keyboard) {
            const tip = if (v.preview.?.surface != null) "h j k l scroll   \u{21b5} follow   esc close" else "\u{21b5} follow   esc close";
            rx -= drawRight(cr, tip, v.f_ui, rx, mid, theme.muted) + 18;
        } else if (l) |ld| {
            const zoom_word: []const u8 = switch (v.p.zoom_mode) {
                .fit_width => "  fit width",
                .fit_page => "  fit page",
                .fit_column => "  fit column",
                .custom => "",
            };
            const z = std.fmt.bufPrint(&buf, "{d:.0}%{s}", .{ v.p.zoom_pct, zoom_word }) catch "";
            rx -= drawRight(cr, z, v.f_ui, rx, mid, theme.muted) + 18;
            var pbuf: [48]u8 = undefined;
            var nbuf: [48]u8 = undefined;
            const p = std.fmt.bufPrint(&pbuf, "{s} / {d}", .{ v.pageNumbers(ld, &nbuf), ld.lay.sizes.len }) catch "";
            rx -= drawRight(cr, p, v.f_mono, rx, mid, theme.fg) + 18;
            const total = v.p.matches.items.len;
            if (total > 0 or v.p.search != null) {
                var mbuf: [48]u8 = undefined;
                const s = (if (v.p.search) |f|
                    std.fmt.bufPrint(&mbuf, "{d} found  {d}%", .{ total, f.scan.percent() })
                else
                    std.fmt.bufPrint(&mbuf, "{d} / {d}", .{ (v.p.match_idx orelse 0) + 1, total })) catch "";
                rx -= drawRight(cr, s, v.f_mono, rx, mid, theme.match) + 7;
                // Magnifier icon, drawn so it sits on the text's center line.
                c.cairo_new_path(cr);
                c.cairo_arc(cr, rx - 6.5, mid - 1, 4, 0, 2 * pi);
                c.cairo_move_to(cr, rx - 3.7, mid + 1.8);
                c.cairo_line_to(cr, rx - 0.5, mid + 5);
                setColor(cr, theme.match, 1);
                c.cairo_set_line_width(cr, 1.5);
                c.cairo_set_line_cap(cr, c.CAIRO_LINE_CAP_ROUND);
                c.cairo_stroke(cr);
                rx -= 11 + 18;
            }
            if (v.dark) rx -= drawRight(cr, "dark", v.f_ui, rx, mid, theme.accent) + 18;
        }
        var kbuf: [24]u8 = undefined;
        const pending = v.parser.pendingText(&kbuf);
        if (pending.len > 0) rx -= drawRight(cr, pending, v.f_mono, rx, mid, theme.accent) + 18;

        // Left side: file name, or hint progress.
        if (v.mode == .hints) {
            const verb: []const u8 = if (v.word_hints.items.len > 0)
                (if (v.hint_visual) "extend to " else "select from ")
            else if (v.hint_preview) "preview " else "follow ";
            const lx = pad + drawText(cr, verb, v.f_ui, pad, mid, theme.muted, 1, null);
            _ = drawText(cr, v.hint_buf[0..v.hint_typed], v.f_mono, lx, mid, theme.hint, 1, null);
        } else if (v.mode == .move) {
            const pill = "MOVE";
            const pw = measure(cr, pill, v.f_mono) + 14;
            roundRect(cr, pad - 2, mid - 9.5, pw, 19, 9.5);
            setColor(cr, theme.match, 0.2);
            c.cairo_fill(cr);
            _ = drawText(cr, pill, v.f_mono, pad + 5, mid, theme.match, 1, null);
            if (v.moving) |m| {
                var sbuf: [64]u8 = undefined;
                const info = std.fmt.bufPrint(&sbuf, "{d:.0}, {d:.0} pt  \u{00b7}  p. {d}", .{ m.x, m.y, m.page + 1 }) catch "";
                _ = drawText(cr, info, v.f_ui, pad + pw + 10, mid, theme.muted, 1, null);
            }
        } else if (v.mode == .draw) {
            const pill = "DRAW";
            const pw = measure(cr, pill, v.f_mono) + 14;
            roundRect(cr, pad - 2, mid - 9.5, pw, 19, 9.5);
            setColor(cr, theme.accent, 0.2);
            c.cairo_fill(cr);
            _ = drawText(cr, pill, v.f_mono, pad + 5, mid, theme.accent, 1, null);
            var lx = pad + pw + 10;
            lx += drawText(cr, v.tool.label(), v.f_bold, lx, mid, theme.fg, 0.9, null) + 12;
            if (v.tool != .eraser) {
                c.cairo_new_path(cr);
                c.cairo_arc(cr, lx + 4.5, mid, 4.5, 0, 2 * pi);
                setRgb8(cr, v.pen_color);
                c.cairo_fill_preserve(cr);
                setColor(cr, theme.fg, 0.6);
                c.cairo_set_line_width(cr, 1);
                c.cairo_stroke(cr);
                lx += 16;
                var wbuf: [48]u8 = undefined;
                const fill_word: []const u8 = if (v.pen_fill and (v.tool == .rect or v.tool == .ellipse)) "  \u{00b7}  filled" else "";
                const info = std.fmt.bufPrint(&wbuf, "{d:.1} pt{s}", .{ v.pen_width, fill_word }) catch "";
                _ = drawText(cr, info, v.f_ui, lx, mid, theme.muted, 1, null);
            }
        } else if (v.mode == .visual) {
            const pill = "VISUAL";
            const pw = measure(cr, pill, v.f_mono) + 14;
            roundRect(cr, pad - 2, mid - 9.5, pw, 19, 9.5);
            setColor(cr, theme.accent, 0.2);
            c.cairo_fill(cr);
            _ = drawText(cr, pill, v.f_mono, pad + 5, mid, theme.accent, 1, null);
            var sbuf: [64]u8 = undefined;
            const n = if (l) |ld| (if (v.pageText(ld, v.sel.page)) |pt| pt.countWordChars(v.sel.anchor, v.sel.cursor) else 0) else 0;
            const info = std.fmt.bufPrint(&sbuf, "{d} chars  \u{00b7}  p. {d}", .{ n, v.sel.page + 1 }) catch "";
            _ = drawText(cr, info, v.f_ui, pad + pw + 10, mid, theme.muted, 1, null);
        } else if (l) |ld| {
            const nw = drawText(cr, std.fs.path.basename(ld.buf.doc.path), v.f_bold, pad, mid, theme.fg, 0.9, @max(40, rx - pad - 30));
            c.cairo_new_path(cr);
            if (ld.buf.unsaved()) {
                c.cairo_arc(cr, pad + nw + 10, mid, 3.5, 0, 2 * pi);
                setColor(cr, theme.match, 1);
                c.cairo_fill(cr);
            } else if (ld.buf.stored.items.len > 0) {
                // Kept in the store but not yet written into the PDF.
                c.cairo_arc(cr, pad + nw + 10, mid, 3, 0, 2 * pi);
                setColor(cr, theme.match, 0.8);
                c.cairo_set_line_width(cr, 1.2);
                c.cairo_stroke(cr);
            }
            if (ld.buf.outdated) _ = drawText(cr, "changed on disk", v.f_ui, pad + nw + 22, mid, theme.match, 1, @max(1, rx - pad - nw - 40));
        } else {
            _ = drawText(cr, "no document", v.f_ui, pad, mid, theme.muted, 1, null);
        }
    }

    fn drawToast(v: *Viewer, cr: *c.cairo_t, w: f64, vh: f64) void {
        if (v.toast_len == 0) return;
        const s = v.toast_buf[0..v.toast_len];
        const tw = @min(measure(cr, s, v.f_ui), w - 80);
        const bw = tw + 32;
        const bh: f64 = 34;
        const x = (w - bw) / 2;
        const y = vh - bh - 18;
        c.cairo_set_source_rgba(cr, 0, 0, 0, 0.35);
        roundRect(cr, x, y + 3, bw, bh, bh / 2);
        c.cairo_fill(cr);
        roundRect(cr, x, y, bw, bh, bh / 2);
        setColor(cr, theme.panel_hi, 0.97);
        c.cairo_fill_preserve(cr);
        setColor(cr, theme.border, 1);
        c.cairo_set_line_width(cr, 1);
        c.cairo_stroke(cr);
        _ = drawText(cr, s, v.f_ui, x + 16, y + bh / 2, theme.fg, 1, tw);
    }
};

/// Thumbnail textures collected while their chrome is drawn in cairo, then
/// added on top as texture nodes.
const Images = struct {
    items: [256]struct { tex: *c.GdkTexture, r: L.Rect, h: f64, buf: *Buffer, page: usize, rot: u2 } = undefined,
    n: usize = 0,

    /// Texture `t` of page `page` clipped to `r`, drawn `h` tall from r's top
    /// before turning.
    fn add(self: *Images, t: *c.GdkTexture, r: L.Rect, h: f64, b: *Buffer, page: usize, rot: u2) void {
        if (self.n == self.items.len) return;
        self.items[self.n] = .{ .tex = t, .r = r, .h = h, .buf = b, .page = page, .rot = rot };
        self.n += 1;
    }

    fn snap(self: *const Images, v: *Viewer, s: *c.GtkSnapshot) void {
        for (self.items[0..self.n]) |it| {
            const w = if (it.rot % 2 == 1) it.r.h else it.r.w;
            const h = if (it.rot % 2 == 1) it.r.w else it.r.h;
            const k = w / it.buf.doc.sizes[it.page].w;
            const o = v.pushTurn(s, it.r, it.rot);
            defer if (it.rot != 0) c.gtk_snapshot_restore(s);
            v.snapPage(s, it.buf, it.page, it.tex, rect(o[0], o[1], w, h), rect(o[0], o[1], w, it.h), c.GSK_SCALING_FILTER_TRILINEAR, k);
        }
    }
};

/// Page `i`'s annotations, read from poppler on first use.
fn bufAnnots(b: *Buffer, i: usize) []docmod.Annot {
    if (b.annots[i] == null) {
        var list: std.ArrayList(docmod.Annot) = .empty;
        b.doc.annots(i, &list) catch {};
        b.annots[i] = list;
    }
    return b.annots[i].?.items;
}

fn isHighlight(a: docmod.Annot) bool {
    return a.kind == .highlight and !a.hidden and a.quads.len > 0;
}

/// The highlights in `anns` as rectangles on a page at (x, y), `k` pixels
/// per point, each annotation at its own opacity times `alpha`.
fn snapHighlights(s: *c.GtkSnapshot, anns: []const docmod.Annot, x: f64, y: f64, k: f64, alpha: f64) void {
    for (anns) |a| if (isHighlight(a)) {
        const rgb = a.color orelse docmod.settings.highlight_color;
        const col = rgba(@as(f64, @floatFromInt(rgb[0])) / 255, @as(f64, @floatFromInt(rgb[1])) / 255, @as(f64, @floatFromInt(rgb[2])) / 255, 1);
        // One opacity per annotation, so its overlapping rectangles don't
        // add up.
        c.gtk_snapshot_push_opacity(s, a.opacity * alpha);
        for (a.quads) |q| c.gtk_snapshot_append_color(s, &col, &rect(x + q.x * k, y + q.y * k, q.w * k, q.h * k));
        c.gtk_snapshot_pop(s);
    };
}

// graphene's matrix and vector hold SIMD fields that translate-c cannot put
// in extern structs, so the color-matrix call is declared here with types of
// the same size and alignment.
const GMatrix = extern struct { v: [16]f32 align(16) };
const GVec4 = extern struct { v: [4]f32 align(16) };
extern fn graphene_matrix_init_from_float(m: *GMatrix, v: *const [16]f32) *GMatrix;
extern fn graphene_vec4_init(v: *GVec4, x: f32, y: f32, z: f32, w: f32) *GVec4;
extern fn gtk_snapshot_push_color_matrix(snap: *c.GtkSnapshot, m: *const GMatrix, offset: *const GVec4) void;

fn pushMatrix(s: *c.GtkSnapshot, cm: recolor.ColorMatrix) void {
    var m: GMatrix = undefined;
    _ = graphene_matrix_init_from_float(&m, &cm.m);
    var o: GVec4 = undefined;
    _ = graphene_vec4_init(&o, cm.offset[0], cm.offset[1], cm.offset[2], cm.offset[3]);
    gtk_snapshot_push_color_matrix(s, &m, &o);
}

/// Draws what follows in dark-mode colors, until `popNight`.
fn pushNight(s: *c.GtkSnapshot, paper: [3]u8, ink: [3]u8) void {
    const ms = recolor.matrices(paper, ink);
    // The node pushed first applies last.
    pushMatrix(s, ms[1]);
    pushMatrix(s, ms[0]);
}

fn popNight(s: *c.GtkSnapshot) void {
    c.gtk_snapshot_pop(s);
    c.gtk_snapshot_pop(s);
}

// ── render node helpers ─────────────────────────────────────────────────

fn rect(x: f64, y: f64, w: f64, h: f64) c.graphene_rect_t {
    return .{ .origin = .{ .x = @floatCast(x), .y = @floatCast(y) }, .size = .{ .width = @floatCast(w), .height = @floatCast(h) } };
}

fn point(x: f64, y: f64) c.graphene_point_t {
    return .{ .x = @floatCast(x), .y = @floatCast(y) };
}

fn rgba(r: f64, g: f64, b: f64, a: f64) c.GdkRGBA {
    return .{ .red = @floatCast(r), .green = @floatCast(g), .blue = @floatCast(b), .alpha = @floatCast(a) };
}

fn fillRgba(s: *c.GtkSnapshot, r: f64, g: f64, b: f64, a: f64, x: f64, y: f64, w: f64, h: f64) void {
    c.gtk_snapshot_append_color(s, &rgba(r, g, b, a), &rect(x, y, w, h));
}

fn fill(s: *c.GtkSnapshot, col: theme.Rgb, a: f64, x: f64, y: f64, w: f64, h: f64) void {
    fillRgba(s, col.r, col.g, col.b, a, x, y, w, h);
}

fn fillRgb8(s: *c.GtkSnapshot, rgb: [3]u8, x: f64, y: f64, w: f64, h: f64) void {
    const k = 1.0 / 255.0;
    fillRgba(s, @as(f64, @floatFromInt(rgb[0])) * k, @as(f64, @floatFromInt(rgb[1])) * k, @as(f64, @floatFromInt(rgb[2])) * k, 1, x, y, w, h);
}

/// A cairo node over the given bounds. GTK rasterizes it on the CPU, so keep
/// the bounds small. The caller destroys the context.
fn cairoNode(s: *c.GtkSnapshot, x: f64, y: f64, w: f64, h: f64) *c.cairo_t {
    return c.gtk_snapshot_append_cairo(s, &rect(x, y, @max(0, w), @max(0, h))).?;
}

// ── the canvas widget ───────────────────────────────────────────────────

var canvas_type: c.GType = 0;

/// A plain GtkWidget subclass whose snapshot builds the frame.
fn canvasType() c.GType {
    if (canvas_type == 0) canvas_type = c.g_type_register_static_simple(
        c.gtk_widget_get_type(),
        "ZpCanvas",
        @sizeOf(c.GtkWidgetClass),
        &canvasClassInit,
        @sizeOf(c.GtkWidget),
        null,
        0,
    );
    return canvas_type;
}

fn canvasClassInit(klass: c.gpointer, _: c.gpointer) callconv(.c) void {
    const wc: *c.GtkWidgetClass = @ptrCast(@alignCast(klass));
    wc.snapshot = &onSnapshot;
}

fn onSnapshot(widget: [*c]c.GtkWidget, s: ?*c.GtkSnapshot) callconv(.c) void {
    const data = c.g_object_get_data(@ptrCast(widget), "zp-viewer") orelse return;
    from(data).frame(s.?, @floatFromInt(c.gtk_widget_get_width(widget)), @floatFromInt(c.gtk_widget_get_height(widget)));
}

// ── cairo / pango helpers ───────────────────────────────────────────────

/// Width of a comment badge in pixels at 100% zoom; it scales with the page.
const badge_w: f64 = 9;

/// Scale of comment badges and hint labels at `ppu` pixels per point.
fn badgeScale(ppu: f64) f64 {
    return ppu / L.ppu_100;
}

fn hasBadge(a: docmod.Annot) bool {
    return a.kind.isMarkup() and a.contents.len > 0;
}

/// Where the comment badge of `a` goes, in pixels from the page's top-left:
/// just outside the top-right corner of the annotation, kept on the page
/// (`pw`, `ph` are the page size in pixels, `a` is on the page as shown).
fn badgeCenter(a: L.Rect, ppu: f64, pw: f64, ph: f64) [2]f64 {
    const k = badgeScale(ppu);
    const half = (badge_w / 2 + 2) * k;
    return .{
        std.math.clamp(a.x + a.w + 3 * k, half, @max(half, pw - half)),
        std.math.clamp(a.y + 1 * k, half, @max(half, ph - half)),
    };
}

/// `surf` after `rot` quarter turns. Takes ownership of it.
fn turnSurface(surf: ?*c.cairo_surface_t, rot: u2) ?*c.cairo_surface_t {
    const from_ = surf orelse return null;
    if (rot == 0) return from_;
    defer c.cairo_surface_destroy(from_);
    const w = c.cairo_image_surface_get_width(from_);
    const h = c.cairo_image_surface_get_height(from_);
    const side = rot % 2 == 1;
    const out = c.cairo_image_surface_create(c.cairo_image_surface_get_format(from_), if (side) h else w, if (side) w else h) orelse return null;
    const cr = c.cairo_create(out);
    defer c.cairo_destroy(cr);
    const o = L.turnOrigin(.{ .x = 0, .y = 0, .w = @floatFromInt(if (side) h else w), .h = @floatFromInt(if (side) w else h) }, rot);
    c.cairo_translate(cr, o[0], o[1]);
    c.cairo_rotate(cr, @as(f64, rot) * pi / 2);
    c.cairo_set_source_surface(cr, from_, 0, 0);
    c.cairo_paint(cr);
    return out;
}

/// Pen pressure (0..1) of the gesture's current event, when the device reports it.
fn pressureOf(gesture: ?*anyopaque) ?f64 {
    const ev = c.gtk_event_controller_get_current_event(@ptrCast(gesture)) orelse return null;
    // Mice report a pressure axis too (always 0 on X11); trust only pens.
    if (c.gdk_event_get_device_tool(ev) == null) return null;
    var p: f64 = 0;
    if (c.gdk_event_get_axis(ev, @intCast(c.GDK_AXIS_PRESSURE), &p) == 0) return null;
    return p;
}

/// `top` blended over `bottom` at opacity `alpha`.
fn blendRgb(top: [3]u8, bottom: [3]u8, alpha: f64) [3]u8 {
    var out: [3]u8 = undefined;
    for (top, bottom, &out) |t, u, *o| {
        const f = @as(f64, @floatFromInt(t)) * alpha + @as(f64, @floatFromInt(u)) * (1 - alpha);
        o.* = @intFromFloat(@round(std.math.clamp(f, 0, 255)));
    }
    return out;
}

/// A light tint of `rgb` for shape fills.
fn tint(rgb: [3]u8) [3]u8 {
    var out: [3]u8 = undefined;
    for (rgb, &out) |ch, *o| o.* = ch + @as(u8, @intFromFloat(@as(f64, @floatFromInt(255 - ch)) * 0.7));
    return out;
}

fn setColor(cr: *c.cairo_t, col: theme.Rgb, a: f64) void {
    c.cairo_set_source_rgba(cr, col.r, col.g, col.b, a);
}

fn setRgb8(cr: *c.cairo_t, rgb: [3]u8) void {
    c.cairo_set_source_rgb(cr, @as(f64, @floatFromInt(rgb[0])) / 255, @as(f64, @floatFromInt(rgb[1])) / 255, @as(f64, @floatFromInt(rgb[2])) / 255);
}

fn roundRect(cr: *c.cairo_t, x: f64, y: f64, w: f64, h: f64, r0: f64) void {
    const r = @min(r0, @min(w, h) / 2);
    c.cairo_new_sub_path(cr);
    c.cairo_arc(cr, x + w - r, y + r, r, -pi / 2.0, 0);
    c.cairo_arc(cr, x + w - r, y + h - r, r, 0, pi / 2.0);
    c.cairo_arc(cr, x + r, y + h - r, r, pi / 2.0, pi);
    c.cairo_arc(cr, x + r, y + r, r, pi, 1.5 * pi);
    c.cairo_close_path(cr);
}

/// Dashed outline used for boxes being placed or moved.
fn dashed(cr: *c.cairo_t, x: f64, y: f64, w: f64, h: f64, col: theme.Rgb) void {
    const dash = [_]f64{ 4, 3 };
    c.cairo_set_dash(cr, &dash, dash.len, 0);
    c.cairo_rectangle(cr, x, y, w, h);
    setColor(cr, col, 0.95);
    c.cairo_set_line_width(cr, 1.5);
    c.cairo_stroke(cr);
    c.cairo_set_dash(cr, null, 0, 0);
}

fn pixelDiff(a: *const [4]u8, b: *const [4]u8) u32 {
    var d: u32 = 0;
    for (0..3) |ch| d = @max(d, @as(u32, @abs(@as(i32, a[ch]) - @as(i32, b[ch]))));
    return d;
}

/// The name zpdf registers under in the desktop's recent files.
const recent_app: [*:0]const u8 = "zpdf";

/// Width of a side panel over a pane `w` wide: `frac` of the pane, at most
/// `max`, and at least 220 px (or the whole pane when it is narrower).
fn sidePanelWidth(w: f64, frac: f64, max: f64) f64 {
    return @min(max, @max(@min(220, w), w * frac));
}

/// Card background: shadow, fill and hairline border.
fn cardBg(cr: *c.cairo_t, x: f64, y: f64, w: f64, h: f64, r: f64, shadow: enum { soft, hard }) void {
    if (shadow == .soft) {
        // Fade out toward the pane edge within the preview's 16 px margin.
        for (0..14) |i| {
            const spread: f64 = @floatFromInt(i + 1);
            c.cairo_set_source_rgba(cr, 0, 0, 0, 0.10 * (15 - spread) / 14);
            roundRect(cr, x - spread, y + 2 - spread, w + 2 * spread, h + 2 * spread, r + spread);
            c.cairo_fill(cr);
        }
    } else {
        c.cairo_set_source_rgba(cr, 0, 0, 0, 0.4);
        roundRect(cr, x, y + 4, w, h, r);
        c.cairo_fill(cr);
    }
    roundRect(cr, x, y, w, h, r);
    setColor(cr, theme.panel_hi, 0.98);
    c.cairo_fill_preserve(cr);
    setColor(cr, theme.border, 1);
    c.cairo_set_line_width(cr, 1);
    c.cairo_stroke(cr);
}

/// Copy of `s` with line breaks turned into spaces (truncated to `buf`).
fn oneLine(s: []const u8, buf: []u8) []const u8 {
    if (std.mem.indexOfAny(u8, s, "\r\n") == null) return s;
    if (s.ptr == buf.ptr) {
        for (buf[0..s.len]) |*ch| if (ch.* == '\n' or ch.* == '\r') {
            ch.* = ' ';
        };
        return s;
    }
    var n = @min(s.len, buf.len);
    while (n > 0 and !std.unicode.utf8ValidateSlice(s[0..n])) n -= 1;
    for (s[0..n], 0..) |ch, j| buf[j] = if (ch == '\n' or ch == '\r') ' ' else ch;
    return buf[0..n];
}

/// Store key of the file at `path`: the hex SHA-256 of its bytes.
/// Reads instead of mapping the file: another program may truncate it
/// meanwhile, and touching a mapped page past the end is a crash.
fn hashFile(path: [*:0]const u8) ?[64]u8 {
    const fd = std.c.open(path, .{ .CLOEXEC = true });
    if (fd < 0) return null;
    defer _ = std.c.close(fd);
    var h: std.crypto.hash.sha2.Sha256 = .init(.{});
    var buf: [256 * 1024]u8 = undefined;
    while (true) {
        const n = std.c.read(fd, &buf, buf.len);
        if (n < 0) {
            if (std.c.errno(n) == .INTR) continue;
            return null;
        }
        if (n == 0) return std.fmt.bytesToHex(h.finalResult(), .lower);
        h.update(buf[0..@intCast(n)]);
    }
}

/// Whether `b`'s file has its end. LaTeX writes a PDF piece by piece, and
/// poppler would open the first pieces as a shorter document.
fn isComplete(b: *const Buffer) bool {
    if (b.doc.djvu != null) return true;
    const fd = std.c.open(b.doc.path.ptr, .{ .CLOEXEC = true });
    if (fd < 0) return false;
    defer _ = std.c.close(fd);
    var buf: [1024]u8 = undefined;
    const end = std.c.lseek(fd, 0, std.c.SEEK.END);
    const n = std.c.pread(fd, &buf, buf.len, @max(0, end - buf.len));
    return n > 0 and std.mem.indexOf(u8, buf[0..@intCast(n)], "%%EOF") != null;
}

/// Whether the file no longer has the content `b` was opened with. A deleted
/// file does not count: writing it again loses nothing.
fn changedOnDisk(b: *const Buffer) bool {
    if (c.g_file_test(b.doc.path.ptr, c.G_FILE_TEST_EXISTS) == 0) return false;
    const now = hashFile(b.doc.path.ptr) orelse return true;
    return !std.mem.eql(u8, &now, &(b.file_hash orelse return true));
}

/// `path` with symlinks resolved, or `path` itself when it does not exist.
fn realPath(path: [:0]const u8, buf: *[std.c.PATH_MAX]u8) [:0]const u8 {
    return std.mem.span(std.c.realpath(path.ptr, buf) orelse return path);
}

/// Whether both paths lead to the same file, or would if it existed.
fn samePath(x: []const u8, y: []const u8) bool {
    var xz: [4096]u8 = undefined;
    var yz: [4096]u8 = undefined;
    var xr: [std.c.PATH_MAX]u8 = undefined;
    var yr: [std.c.PATH_MAX]u8 = undefined;
    const xs = std.fmt.bufPrintSentinel(&xz, "{s}", .{x}, 0) catch return false;
    const ys = std.fmt.bufPrintSentinel(&yz, "{s}", .{y}, 0) catch return false;
    return std.mem.eql(u8, realPath(xs, &xr), realPath(ys, &yr));
}

/// A random id for a new stored annotation.
fn newId() [store.id_len]u8 {
    var id: [store.id_len]u8 = undefined;
    _ = std.fmt.bufPrint(&id, "{x:0>8}{x:0>8}", .{ c.g_random_int(), c.g_random_int() }) catch unreachable;
    return id;
}

/// Expands a leading `~/` and adds the sentinel.
/// Directories and PDF and DjVu files whose names complete `word`: `word`'s
/// directory part plus the name, with a trailing '/' on directories.
fn listFiles(a: std.mem.Allocator, word: []const u8) ![]const []const u8 {
    const slash = if (std.mem.lastIndexOfScalar(u8, word, '/')) |i| i + 1 else 0;
    const dir_part = word[0..slash];
    const base = word[slash..];
    var pbuf: [4096]u8 = undefined;
    const dir = expandPath(if (dir_part.len == 0) "." else dir_part, &pbuf) orelse return &.{};
    const d = c.g_dir_open(dir.ptr, 0, null) orelse return &.{};
    defer c.g_dir_close(d);
    var out: std.ArrayList([]const u8) = .empty;
    while (true) {
        const name_c = c.g_dir_read_name(d);
        if (name_c == null) break;
        const name = std.mem.span(name_c);
        if (!std.mem.startsWith(u8, name, base)) continue;
        if (name[0] == '.' and (base.len == 0 or base[0] != '.')) continue;
        const full = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dir, name }, 0);
        const is_dir = c.g_file_test(full.ptr, c.G_FILE_TEST_IS_DIR) != 0;
        if (!is_dir and !isDocName(name)) continue;
        try out.append(a, try std.fmt.allocPrint(a, "{s}{s}{s}", .{ dir_part, name, if (is_dir) "/" else "" }));
        if (out.items.len >= 1000) break;
    }
    std.mem.sort([]const u8, out.items, {}, lessStr);
    return out.items;
}

fn isDocName(name: []const u8) bool {
    for ([_][]const u8{ ".pdf", ".djvu", ".djv" }) |ext| if (std.ascii.endsWithIgnoreCase(name, ext)) return true;
    return false;
}

/// `system` and the installed font families (only monospace ones when
/// `mono`) that start with `word`, ignoring case.
fn listFonts(a: std.mem.Allocator, word: []const u8, mono: bool) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (std.ascii.startsWithIgnoreCase("system", word)) try out.append(a, "system");
    const map = c.pango_cairo_font_map_get_default() orelse return out.items;
    var fams: [*c]?*c.PangoFontFamily = null;
    var n: c_int = 0;
    c.pango_font_map_list_families(map, @ptrCast(&fams), &n);
    defer c.g_free(@ptrCast(fams));
    var names: std.ArrayList([]const u8) = .empty;
    for (0..@intCast(n)) |i| {
        const fam = fams[i] orelse continue;
        if (mono and c.pango_font_family_is_monospace(fam) == 0) continue;
        const name = std.mem.span(c.pango_font_family_get_name(fam) orelse continue);
        if (!std.ascii.startsWithIgnoreCase(name, word)) continue;
        try names.append(a, try a.dupe(u8, name));
    }
    std.mem.sort([]const u8, names.items, {}, lessStr);
    for (names.items, 0..) |name, i| if (i == 0 or !std.mem.eql(u8, name, names.items[i - 1])) try out.append(a, name);
    return out.items;
}

fn lessStr(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

/// What the completion row shows: the last path component.
fn completionLabel(s: []const u8) []const u8 {
    const body = if (std.mem.endsWith(u8, s, "/")) s[0 .. s.len - 1] else s;
    const i = if (std.mem.lastIndexOfScalar(u8, body, '/')) |k| k + 1 else 0;
    return s[i..];
}

fn expandPath(p: []const u8, buf: []u8) ?[:0]u8 {
    return (if (std.mem.startsWith(u8, p, "~/"))
        std.fmt.bufPrintSentinel(buf, "{s}/{s}", .{ std.mem.span(c.g_get_home_dir()), p[2..] }, 0)
    else
        std.fmt.bufPrintSentinel(buf, "{s}", .{p}, 0)) catch null;
}

/// A word-wrapped layout of at most `max_lines` lines.
fn wrapLayout(cr: *c.cairo_t, s: []const u8, font: ?*c.PangoFontDescription, w: f64, max_lines: c_int) ?*c.PangoLayout {
    const lay = makeLayout(cr, s, font, null) orelse return null;
    c.pango_layout_set_width(lay, @intFromFloat(@max(1, w) * c.PANGO_SCALE));
    c.pango_layout_set_wrap(lay, c.PANGO_WRAP_WORD_CHAR);
    c.pango_layout_set_ellipsize(lay, c.PANGO_ELLIPSIZE_END);
    c.pango_layout_set_height(lay, -max_lines);
    return lay;
}

/// Sets `d`'s family to `family` (not NUL-terminated).
fn setFamily(d: *c.PangoFontDescription, family: []const u8) void {
    var buf: [129]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{family}, 0) catch return;
    c.pango_font_description_set_family(d, z.ptr);
}

/// The interface font at `weight` and `size` points: `family`, or when
/// it is empty the desktop's interface font. GTK's gtk-font-name follows
/// the desktop setting (GNOME's font-name); without one, fontconfig's
/// sans-serif is used.
fn uiFont(family_opt: []const u8, weight: c.PangoWeight, size: f64) ?*c.PangoFontDescription {
    const d = c.pango_font_description_new() orelse return null;
    c.pango_font_description_set_weight(d, weight);
    c.pango_font_description_set_size(d, @intFromFloat(size * c.PANGO_SCALE));
    if (family_opt.len > 0) {
        setFamily(d, family_opt);
        return d;
    }
    var name: [*c]u8 = null;
    if (c.gtk_settings_get_default()) |st| c.g_object_get(@ptrCast(st), "gtk-font-name", &name, @as(?*anyopaque, null));
    defer c.g_free(name);
    const sys = if (name != null) c.pango_font_description_from_string(name) else null;
    defer if (sys) |f| c.pango_font_description_free(f);
    const family: [*c]const u8 = if (sys) |f| (c.pango_font_description_get_family(f) orelse "sans-serif") else "sans-serif";
    c.pango_font_description_set_family(d, family);
    return d;
}

fn makeLayout(cr: *c.cairo_t, s: []const u8, font: ?*c.PangoFontDescription, max_w: ?f64) ?*c.PangoLayout {
    const lay = c.pango_cairo_create_layout(cr) orelse return null;
    c.pango_layout_set_font_description(lay, font);
    c.pango_layout_set_text(lay, s.ptr, @intCast(s.len));
    if (max_w) |mw| {
        c.pango_layout_set_width(lay, @intFromFloat(@max(1, mw) * c.PANGO_SCALE));
        c.pango_layout_set_ellipsize(lay, c.PANGO_ELLIPSIZE_END);
    }
    return lay;
}

fn measure(cr: *c.cairo_t, s: []const u8, font: ?*c.PangoFontDescription) f64 {
    if (s.len == 0) return 0;
    const lay = makeLayout(cr, s, font, null) orelse return 0;
    defer c.g_object_unref(lay);
    var w: c_int = 0;
    var h: c_int = 0;
    c.pango_layout_get_pixel_size(lay, &w, &h);
    return @floatFromInt(w);
}

/// Draws \`s\` vertically centered on \`y_mid\`; returns the drawn width.
fn drawText(cr: *c.cairo_t, s: []const u8, font: ?*c.PangoFontDescription, x: f64, y_mid: f64, col: theme.Rgb, a: f64, max_w: ?f64) f64 {
    if (s.len == 0) return 0;
    const lay = makeLayout(cr, s, font, max_w) orelse return 0;
    defer c.g_object_unref(lay);
    var w: c_int = 0;
    var h: c_int = 0;
    c.pango_layout_get_pixel_size(lay, &w, &h);
    setColor(cr, col, a);
    c.cairo_move_to(cr, x, @round(y_mid - @as(f64, @floatFromInt(h)) / 2));
    c.pango_cairo_show_layout(cr, lay);
    return @floatFromInt(w);
}

fn drawRight(cr: *c.cairo_t, s: []const u8, font: ?*c.PangoFontDescription, right: f64, y_mid: f64, col: theme.Rgb) f64 {
    const tw = measure(cr, s, font);
    _ = drawText(cr, s, font, right - tw, y_mid, col, 1, null);
    return tw;
}

// ── GTK callbacks ───────────────────────────────────────────────────────

fn connect(obj: anytype, sig: [*:0]const u8, cb: anytype, v: *Viewer) void {
    _ = c.g_signal_connect_data(@ptrCast(obj), sig, @ptrCast(cb), v, null, 0);
}

fn from(data: ?*anyopaque) *Viewer {
    return @ptrCast(@alignCast(data));
}

fn onDrawTabs(_: [*c]c.GtkDrawingArea, cr: ?*c.cairo_t, w: c_int, h: c_int, data: c.gpointer) callconv(.c) void {
    from(data).drawTabs(cr.?, @floatFromInt(w), @floatFromInt(h), false);
}

/// A press on a tab in the title bar selects it; elsewhere the title bar
/// keeps dragging the window.
fn onTabPress(gesture: ?*anyopaque, _: c_int, x: f64, _: f64, data: c.gpointer) callconv(.c) void {
    const v = from(data);
    const i = v.tabAt(x, @floatFromInt(c.gtk_widget_get_width(v.tab_area))) orelse return;
    _ = c.gtk_gesture_set_state(@ptrCast(gesture), c.GTK_EVENT_SEQUENCE_CLAIMED);
    v.selectTab(i);
}

fn onPaste(source: [*c]c.GObject, res: ?*c.GAsyncResult, data: c.gpointer) callconv(.c) void {
    const v = from(data);
    const text = c.gdk_clipboard_read_text_finish(@ptrCast(source), res, null) orelse return v.toast("No text to paste", .{});
    defer c.g_free(text);
    v.pasteText(std.mem.span(text));
}

fn onKey(_: ?*anyopaque, keyval: c.guint, _: c.guint, state: c.GdkModifierType, data: c.gpointer) callconv(.c) c.gboolean {
    return @intFromBool(from(data).handleKey(keyval, state));
}

fn onScroll(ctrl: ?*anyopaque, dx: f64, dy: f64, data: c.gpointer) callconv(.c) c.gboolean {
    const v = from(data);
    const state = c.gtk_event_controller_get_current_event_state(@ptrCast(ctrl));
    const wheel = c.gtk_event_controller_scroll_get_unit(@ptrCast(ctrl)) == c.GDK_SCROLL_UNIT_WHEEL;
    const factor = if (wheel) v.cfg.settings.scroll_step * 1.25 else 1;
    const step_px = dy * factor;
    if (v.overPreview(v.ptr_x, v.ptr_y)) {
        return @intFromBool(v.scrollPreview(dx * factor, step_px));
    }
    v.clearPreview();
    // The pane under the pointer scrolls, focused or not.
    const saved = v.p;
    v.p = v.paneAt(v.ptr_x, v.ptr_y) orelse v.p;
    defer v.p = saved;
    if (v.strip and v.ptr_x >= 0 and v.ptr_x < thumbs.strip_w) {
        v.p = saved;
        v.strip_scroll += step_px;
        v.queueDraw();
        return 1;
    }
    if (v.mode == .thumbs and v.p == saved) {
        v.thumb_scroll += step_px;
        v.queueDraw();
        return 1;
    }
    if ((state & c.GDK_CONTROL_MASK) != 0) {
        v.setZoom(v.p.zoom_pct * @exp(-dy * @as(f64, if (wheel) 0.1 else 0.01)));
    } else if (wheel) {
        v.scrollBy(dx * v.cfg.settings.scroll_step * 1.25, dy * v.cfg.settings.scroll_step * 1.25, true);
    } else {
        v.scrollBy(dx, dy, false);
    }
    return 1;
}

fn onDragBegin(gesture: ?*anyopaque, x: f64, y: f64, data: c.gpointer) callconv(.c) void {
    const v = from(data);
    v.sel_drag = false;
    v.drag_select = false;
    v.drag_grab = null;
    v.focus_click = false;
    if (v.overPreview(x, y)) {
        v.sel_drag = true; // Suppress the matching click even if released outside.
        return;
    }
    if (v.preview != null) v.queueDraw();
    v.clearPreview();
    v.drag_pane = v.paneAt(x, y);
    const p = v.drag_pane orelse return;
    if (p != v.p) {
        v.focus_click = true;
        v.setFocus(p);
    }
    // Grabbing the page stops any scroll animation where it is.
    p.tx = p.sx;
    p.ty = p.sy;
    v.drag_x = p.sx;
    v.drag_y = p.sy;
    v.drag_bx = x - p.x;
    v.drag_by = y - p.y;
    if (v.mode == .thumbs) {
        v.drag_pane = null;
        return;
    }
    const button = c.gtk_gesture_single_get_current_button(@ptrCast(gesture));
    // Draw mode: the left button draws on a page; other buttons pan.
    if (v.mode == .draw) {
        if (button == 1) _ = v.beginStroke(v.drag_bx, v.drag_by, pressureOf(gesture));
        return;
    }
    if (button != 1 or (v.mode != .normal and v.mode != .visual)) return;
    if (v.mode == .normal and !v.focus_click) {
        if (v.movableAt(v.drag_bx, v.drag_by)) |ref| {
            v.drag_grab = ref;
            return;
        }
    }
    const pp = v.pagePoint(v.drag_bx, v.drag_by) orelse return;
    const l = v.doc() orelse return;
    const pt = v.pageText(l, pp.page) orelse return;
    v.drag_page = pp.page;
    v.drag_anchor = pt.nearest(pp.x, pp.y) orelse return;
    v.drag_select = true;
}

fn onDragUpdate(gesture: ?*anyopaque, ox: f64, oy: f64, data: c.gpointer) callconv(.c) void {
    const v = from(data);
    if (v.drag_pane != v.p) return;
    if (v.drawing) return v.extendStroke(v.drag_bx + ox, v.drag_by + oy, pressureOf(gesture));
    if (v.drag_grab) |ref| {
        if (!v.sel_drag) {
            if (ox * ox + oy * oy < 16) return;
            const l = v.doc() orelse return;
            const a = v.annotAt(l, ref) orelse return;
            if (!v.beginMove(l, a.*, false)) return;
            v.mode = .move;
            v.sel_drag = true;
        }
        const m = v.moving orelse return;
        const ppu = (v.doc() orelse return).lay.ppu;
        const by = L.turnBack(v.p.rot, ox / ppu, oy / ppu);
        return v.moveTo(m.ox + by[0], m.oy + by[1]);
    }
    if (!v.drag_select) return v.scrollTo(v.drag_x - ox, v.drag_y - oy, false);
    if (!v.sel_drag and ox * ox + oy * oy < 16) return;
    const l = v.doc() orelse return;
    const pt = v.pageText(l, v.drag_page) orelse return;
    const at = l.lay.toPage(v.drag_page, v.drag_bx + ox + v.p.sx, v.drag_by + oy + v.p.sy);
    v.sel = .{ .page = v.drag_page, .anchor = v.drag_anchor, .cursor = pt.nearest(at[0], at[1]) orelse return };
    v.sel_drag = true;
    v.mode = .visual;
    v.queueDraw();
}

fn onDragEnd(_: ?*anyopaque, _: f64, _: f64, data: c.gpointer) callconv(.c) void {
    const v = from(data);
    v.drag_pane = null;
    v.drag_grab = null;
    if (v.drawing) v.finishStroke();
    if (v.mode == .move) if (v.moving) |m| if (!m.panel) v.endMove(true);
}

fn onRightClick(gesture: ?*anyopaque, _: c_int, x: f64, y: f64, data: c.gpointer) callconv(.c) void {
    const v = from(data);
    if (v.overPreview(x, y)) return;
    if (v.mode != .normal and v.mode != .visual) return;
    const p = v.paneAt(x, y) orelse return;
    v.setFocus(p);
    const pp = v.pagePoint(x - p.x, y - p.y) orelse return;
    const state = c.gtk_event_controller_get_current_event_state(@ptrCast(gesture));
    if (state & @as(c_uint, @intCast(c.GDK_SHIFT_MASK)) != 0) {
        v.note = .{ .free_text = .{ .page = pp.page, .x = pp.x, .y = pp.y } };
    } else v.note = .{ .sticky = .{ .page = pp.page, .x = pp.x - 10, .y = pp.y - 10 } };
    v.beginLine(.note);
    v.queueDraw();
}

fn onPreview(data: c.gpointer) callconv(.c) c.gboolean {
    const v = from(data);
    const timer = v.preview_timer;
    v.preview_timer = 0;
    if (v.mode != .normal or v.drag_pane != null) return 0;
    const saved = v.p;
    v.p = v.paneAt(v.ptr_x, v.ptr_y) orelse return 0;
    defer v.p = saved;
    const p = v.p;
    if (p.hover != null or p.sx != p.tx or p.sy != p.ty) return 0;
    const pt = v.pagePoint(v.ptr_x - p.x, v.ptr_y - p.y) orelse return 0;
    const l = v.doc() orelse return 0;
    const link = v.linkAt(l, pt, 30) catch {
        // Look again when more places have been read.
        v.preview_timer = timer;
        return 1;
    };
    if (link) |lk| v.showPreview(lk, false);
    return 0;
}

fn onMotion(_: ?*anyopaque, x: f64, y: f64, data: c.gpointer) callconv(.c) void {
    const v = from(data);
    v.ptr_x = x;
    v.ptr_y = y;
    const p = v.paneAt(x, y);
    for (v.panes.items) |q| if (q != p and q.hover != null) {
        q.hover = null;
        v.queueDraw();
    };
    if (v.overPreview(x, y)) return v.setCursor(.default);
    const target = p orelse {
        v.hoverPreview(null);
        v.setCursor(.default);
        return;
    };
    const saved = v.p;
    v.p = target;
    defer v.p = saved;
    v.updateHover(x - target.x, y - target.y);
    v.hoverPreview(target);
}

fn onLeave(_: ?*anyopaque, data: c.gpointer) callconv(.c) void {
    const v = from(data);
    v.ptr_x = -1;
    v.ptr_y = -1;
    v.hoverPreview(null);
    for (v.panes.items) |q| if (q.hover != null) {
        q.hover = null;
        v.queueDraw();
    };
}

/// Window-manager close: asks once when annotations are unsaved.
fn onCloseRequest(_: ?*anyopaque, data: c.gpointer) callconv(.c) c.gboolean {
    const v = from(data);
    for (v.panes.items) |q| q.closing = true;
    return @intFromBool(!(v.confirm(v.wouldLose(), false, "close again") and v.mayStopPrint()));
}

fn onClick(_: ?*anyopaque, n_press: c_int, x: f64, y: f64, data: c.gpointer) callconv(.c) void {
    const v = from(data);
    if (v.sel_drag or v.overPreview(x, y)) return;
    if (y < v.tabBarH()) {
        if (v.tabAt(x, @floatFromInt(c.gtk_widget_get_width(v.area)))) |i| v.selectTab(i);
        return;
    }
    if (v.stripAt(x, y)) |i| {
        if (v.mode == .thumbs) v.mode = .normal;
        if (v.mode == .normal) v.gotoPage(i, null, true);
        return;
    }
    if (v.focus_click) return;
    if (v.mode == .thumbs) {
        const p = v.paneAt(x, y) orelse return;
        if (p != v.p) return;
        const g = v.thumbGrid() orelse return;
        if (g.at(x - p.x, y - p.y + v.thumb_scroll)) |i| v.pickThumb(i);
        return;
    }
    if (v.mode == .visual) {
        v.mode = .normal;
        return v.queueDraw();
    }
    const p = v.paneAt(x, y) orelse return;
    if (v.mode != .normal or p != v.p) return;
    const l = v.doc() orelse return;
    if (n_press == 2) if (v.movableAt(x - p.x, y - p.y)) |ref| return v.editAnnot(l, ref, false);
    const pt = v.pagePoint(x - p.x, y - p.y) orelse return;
    if (v.linkAt(l, pt, 300) catch return v.toast(places_busy, .{})) |link| {
        defer link.target.deinit(v.gpa);
        v.follow(link.target);
    }
}

fn onTick(_: [*c]c.GtkWidget, clock: ?*c.GdkFrameClock, data: c.gpointer) callconv(.c) c.gboolean {
    const v = from(data);
    const now = c.gdk_frame_clock_get_frame_time(clock);
    const dt: f64 = if (v.last_frame == 0) 1.0 / 60.0 else @min(0.05, @as(f64, @floatFromInt(now - v.last_frame)) / 1e6);
    v.last_frame = now;
    const k = 1 - @exp(-dt * 20);
    var busy = false;
    for (v.panes.items) |q| {
        if (q.tab != v.tab()) continue;
        if (@abs(q.tx - q.sx) < 0.5 and @abs(q.ty - q.sy) < 0.5) {
            q.settle();
            continue;
        }
        q.sx += (q.tx - q.sx) * k;
        q.sy += (q.ty - q.sy) * k;
        busy = true;
    }
    v.queueDraw();
    if (busy) return 1;
    v.tick_id = 0;
    return 0;
}

fn onIdle(data: c.gpointer) callconv(.c) c.gboolean {
    const v = from(data);
    if (v.locked.items.len > 0 and v.mode != .password) {
        v.resetMode();
        v.beginLine(.password);
        v.queueDraw();
    }
    const saved = v.p;
    defer v.p = saved;
    for ([_]bool{ false, true }) |ahead| for (v.panes.items) |q| {
        if (q.tab != v.tab()) continue;
        v.p = q;
        if (v.renderOne(ahead)) return 1;
    };
    v.p = saved;
    if (v.renderThumb()) return 1;
    for (v.panes.items) |q| {
        const l = if (q.loaded) |*x| x else continue;
        v.p = q;
        if (!v.searchPages(l, 10)) return 1;
    }
    v.p = saved;
    for (v.panes.items) |q| {
        const l = if (q.loaded) |*x| x else continue;
        if (l.buf.places_wanted and !v.readPlaces(l, 10)) return 1;
    }
    if (v.mode == .figures and !v.fig_all) v.loadFigures(true);
    v.idle_id = 0;
    return 0;
}

fn onRendered(data: c.gpointer) callconv(.c) c.gboolean {
    from(data).pageRendered();
    return 0;
}

fn onSavePos(data: c.gpointer) callconv(.c) c.gboolean {
    const v = from(data);
    v.pos_timer = 0;
    for (v.panes.items) |q| if (q.loaded) |l| l.buf.savePos();
    return 0;
}

fn onFileChanged(m: *c.GFileMonitor, _: ?*c.GFile, _: ?*c.GFile, _: c.GFileMonitorEvent, data: c.gpointer) callconv(.c) void {
    const v = from(data);
    for (v.panes.items) |q| if (q.loaded) |l| if (l.buf.monitor == m) {
        l.buf.file_touched = true;
        // Every write starts the wait again.
        if (v.watch_timer != 0) _ = c.g_source_remove(v.watch_timer);
        v.watch_timer = c.g_timeout_add(500, &onFilesQuiet, v);
        return;
    };
}

fn onFilesQuiet(data: c.gpointer) callconv(.c) c.gboolean {
    const v = from(data);
    if (!v.isQuiet()) return 1;
    v.watch_timer = 0;
    // A reload replaces the buffer in all its panes, so look it up each time.
    for (v.panes.items) |q| if (q.loaded) |l| {
        if (l.buf.file_touched) v.checkFile(l.buf);
    };
    v.queueDraw();
    return 0;
}

fn onToastDone(data: c.gpointer) callconv(.c) c.gboolean {
    const v = from(data);
    v.toast_len = 0;
    v.toast_timer = 0;
    v.queueDraw();
    return 0;
}

fn onOpenDone(source: [*c]c.GObject, res: ?*c.GAsyncResult, data: c.gpointer) callconv(.c) void {
    const v = from(data);
    const dialog: ?*c.GtkFileDialog = @ptrCast(source);
    defer c.g_object_unref(source);
    const file = c.gtk_file_dialog_open_finish(dialog, res, null) orelse return;
    defer c.g_object_unref(file);
    const path = c.g_file_get_path(file) orelse return;
    defer c.g_free(path);
    _ = v.openPath(path);
}

fn onPrintBegin(_: ?*anyopaque, _: ?*c.GtkPrintContext, data: c.gpointer) callconv(.c) void {
    from(data).checkPrintFile();
}

/// Turns the paper for wide pages.
fn onPrintSetup(_: ?*anyopaque, _: ?*c.GtkPrintContext, nr: c_int, setup: ?*c.GtkPageSetup, data: c.gpointer) callconv(.c) void {
    const p = from(data).printing orelse return;
    const s = p.buf.doc.sizes[@intCast(nr)];
    if (s.w > s.h) c.gtk_page_setup_set_orientation(setup, c.GTK_PAGE_ORIENTATION_LANDSCAPE);
}

/// Centers the page in the printable area and shrinks it when it is larger.
fn onPrintPage(_: ?*anyopaque, ctx: ?*c.GtkPrintContext, nr: c_int, data: c.gpointer) callconv(.c) void {
    const v = from(data);
    const p = v.printing orelse return;
    const i: usize = @intCast(nr);
    const cr = c.gtk_print_context_get_cairo_context(ctx) orelse return;
    const w = c.gtk_print_context_get_width(ctx);
    const h = c.gtk_print_context_get_height(ctx);
    const s = p.buf.doc.sizes[i];
    const scale = @min(1, w / s.w, h / s.h);
    c.cairo_translate(cr, (w - s.w * scale) / 2, (h - s.h * scale) / 2);
    c.cairo_scale(cr, scale, scale);
    p.buf.doc.print(i, cr);
    v.checkPrintFile();
}

fn onPrintStatus(_: ?*anyopaque, data: c.gpointer) callconv(.c) void {
    from(data).checkPrint();
}

fn onPrintDone(op: ?*c.GtkPrintOperation, result: c.GtkPrintOperationResult, data: c.gpointer) callconv(.c) void {
    const v = from(data);
    if (v.printing) |*p| p.drawn = true;
    if (result == c.GTK_PRINT_OPERATION_RESULT_APPLY) return v.checkPrint();
    if (result == c.GTK_PRINT_OPERATION_RESULT_ERROR) {
        var err: [*c]c.GError = null;
        c.gtk_print_operation_get_error(op, &err);
        v.toast("Cannot print: {s}", .{if (err != null) std.mem.span(err.*.message) else "unknown error"});
        c.g_clear_error(&err);
    }
    v.endPrint();
}

fn onDestroy(_: ?*anyopaque, data: c.gpointer) callconv(.c) void {
    from(data).running = false;
}
