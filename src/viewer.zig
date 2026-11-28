//! The viewer window: custom chrome, cairo drawing, keyboard modes.

const std = @import("std");
const c = @import("c");
const theme = @import("theme.zig");
const L = @import("layout.zig");
const input = @import("input.zig");
const hints = @import("hints.zig");
const docmod = @import("document.zig");
const pagetext = @import("text.zig");
const Document = docmod.Document;

const pi = std.math.pi;
const bar_h: f64 = 30;
const step_px: f64 = 64;
/// Largest page surface we render, in device pixels; beyond it pages are upscaled.
const max_render_px: f64 = 40e6;
const zoom_min: f64 = 10;
const zoom_max: f64 = 800;

const Mode = enum { normal, command, search, outline, hints, help, visual, note, annots };
const ZoomMode = enum { fit_width, fit_page, custom };

const Cached = struct { surface: *c.cairo_surface_t, scale: f64, dark: bool };

/// A text selection on one page: char indices, both ends inclusive.
const Sel = struct { page: usize = 0, anchor: usize = 0, cursor: usize = 0 };
const AnnotRef = struct { page: usize, idx: usize };
const PagePoint = struct { page: usize, x: f64, y: f64 };

/// What the note prompt writes to when it is submitted.
const NoteTarget = union(enum) {
    none,
    markup: struct { sel: Sel, kind: docmod.MarkupKind },
    sticky: PagePoint,
    edit: AnnotRef,
};

const Loaded = struct {
    doc: Document,
    lay: L.Layout,
    cache: []?Cached,
    /// Loaded on demand per page.
    texts: []?pagetext.PageText,
    annots: []?std.ArrayList(docmod.Annot),
    /// Annotations changed since the last save.
    dirty: bool = false,

    fn deinit(self: *Loaded, gpa: std.mem.Allocator) void {
        for (self.cache) |e| if (e) |x| c.cairo_surface_destroy(x.surface);
        gpa.free(self.cache);
        for (self.texts) |*t| if (t.*) |*x| x.deinit(gpa);
        gpa.free(self.texts);
        for (self.annots) |*a| if (a.*) |*list| {
            for (list.items) |x| x.deinit(gpa);
            list.deinit(gpa);
        };
        gpa.free(self.annots);
        self.lay.deinit(gpa);
        self.doc.deinit();
    }
};

pub const Viewer = struct {
    gpa: std.mem.Allocator,
    window: [*c]c.GtkWidget,
    area: [*c]c.GtkWidget,
    title_label: [*c]c.GtkWidget,
    loaded: ?Loaded = null,
    running: bool = true,

    zoom_mode: ZoomMode = .fit_width,
    zoom_pct: f64 = 100,
    sx: f64 = 0,
    sy: f64 = 0,
    tx: f64 = 0,
    ty: f64 = 0,
    vw: f64 = 0,
    vh: f64 = 0,
    layout_dirty: bool = true,
    pending_anchor: ?L.Anchor = null,
    device_scale: f64 = 1,
    tick_id: c_uint = 0,
    last_frame: i64 = 0,
    idle_id: c_uint = 0,
    drag_x: f64 = 0,
    drag_y: f64 = 0,

    mode: Mode = .normal,
    parser: input.Parser = .{},
    line: [2048]u8 = undefined,
    line_len: usize = 0,

    query: [256]u8 = undefined,
    query_len: usize = 0,
    matches: std.ArrayList(docmod.Match) = .empty,
    match_idx: ?usize = null,

    outline_sel: usize = 0,
    outline_top: usize = 0,

    links: std.ArrayList(docmod.Link) = .empty,
    hint_len: usize = 1,
    hint_buf: [8]u8 = undefined,
    hint_typed: usize = 0,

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
    hover: ?AnnotRef = null,
    text_cursor: bool = false,
    quit_armed: i64 = 0,

    dark: bool = false,
    fullscreen: bool = false,

    toast_buf: [256]u8 = undefined,
    toast_len: usize = 0,
    toast_timer: c_uint = 0,

    jumps: [64]L.Anchor = undefined,
    jumps_len: usize = 0,

    f_ui: ?*c.PangoFontDescription,
    f_bold: ?*c.PangoFontDescription,
    f_title: ?*c.PangoFontDescription,
    f_hero: ?*c.PangoFontDescription,
    f_mono: ?*c.PangoFontDescription,

    pub fn create(gpa: std.mem.Allocator) !*Viewer {
        const v = try gpa.create(Viewer);
        errdefer gpa.destroy(v);

        const provider = c.gtk_css_provider_new();
        c.gtk_css_provider_load_from_string(provider, theme.css);
        c.gtk_style_context_add_provider_for_display(c.gdk_display_get_default(), @ptrCast(provider), c.GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
        c.g_object_set(c.gtk_settings_get_default(), "gtk-interface-color-scheme", @as(c_int, c.GTK_INTERFACE_COLOR_SCHEME_DARK), @as(?*anyopaque, null));

        const win = c.gtk_window_new();
        c.gtk_window_set_title(@ptrCast(win), "zpdf");
        c.gtk_window_set_default_size(@ptrCast(win), 960, 1080);

        // Custom chrome: a draggable strip with the title, no buttons.
        const handle = c.gtk_window_handle_new();
        c.gtk_widget_add_css_class(handle, "zp-titlebar");
        const label = c.gtk_label_new("zpdf");
        c.gtk_widget_add_css_class(label, "zp-title");
        c.gtk_label_set_ellipsize(@ptrCast(label), c.PANGO_ELLIPSIZE_MIDDLE);
        c.gtk_window_handle_set_child(@ptrCast(handle), label);
        c.gtk_window_set_titlebar(@ptrCast(win), handle);

        const area = c.gtk_drawing_area_new();
        c.gtk_widget_add_css_class(area, "zp-canvas");
        c.gtk_widget_set_hexpand(area, 1);
        c.gtk_widget_set_vexpand(area, 1);
        c.gtk_widget_set_focusable(area, 1);
        c.gtk_window_set_child(@ptrCast(win), area);

        v.* = .{
            .gpa = gpa,
            .window = win,
            .area = area,
            .title_label = label,
            .f_ui = c.pango_font_description_from_string(theme.font_ui),
            .f_bold = c.pango_font_description_from_string(theme.font_ui_bold),
            .f_title = c.pango_font_description_from_string(theme.font_title),
            .f_hero = c.pango_font_description_from_string(theme.font_hero),
            .f_mono = c.pango_font_description_from_string(theme.font_mono),
        };

        c.gtk_drawing_area_set_draw_func(@ptrCast(area), &onDraw, v, null);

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
        return v;
    }

    pub fn destroy(v: *Viewer) void {
        v.closeDoc();
        if (v.toast_timer != 0) _ = c.g_source_remove(v.toast_timer);
        v.matches.deinit(v.gpa);
        v.links.deinit(v.gpa);
        v.annot_list.deinit(v.gpa);
        for ([_]?*c.PangoFontDescription{ v.f_ui, v.f_bold, v.f_title, v.f_hero, v.f_mono }) |f| c.pango_font_description_free(f);
        v.gpa.destroy(v);
    }

    pub fn present(v: *Viewer) void {
        c.gtk_window_present(@ptrCast(v.window));
    }

    // ── documents ────────────────────────────────────────────────────────

    pub fn openPath(v: *Viewer, path: [*:0]const u8) bool {
        var err = std.mem.zeroes([512]u8);
        var opened = Document.open(v.gpa, path, &err) catch {
            v.toast("Cannot open: {s}", .{std.mem.sliceTo(&err, 0)});
            return false;
        };
        const cache = v.gpa.alloc(?Cached, opened.pages.len) catch {
            opened.deinit();
            return false;
        };
        @memset(cache, null);
        const texts = v.gpa.alloc(?pagetext.PageText, opened.pages.len) catch {
            v.gpa.free(cache);
            opened.deinit();
            return false;
        };
        @memset(texts, null);
        const annots = v.gpa.alloc(?std.ArrayList(docmod.Annot), opened.pages.len) catch {
            v.gpa.free(texts);
            v.gpa.free(cache);
            opened.deinit();
            return false;
        };
        @memset(annots, null);
        const lay = L.Layout.init(v.gpa, opened.sizes) catch {
            v.gpa.free(annots);
            v.gpa.free(texts);
            v.gpa.free(cache);
            opened.deinit();
            return false;
        };
        v.closeDoc();
        v.loaded = .{ .doc = opened, .lay = lay, .cache = cache, .texts = texts, .annots = annots };
        v.sx = 0;
        v.sy = 0;
        v.tx = 0;
        v.ty = 0;
        v.jumps_len = 0;
        v.mode = .normal;
        v.layout_dirty = true;
        c.gtk_label_set_text(@ptrCast(v.title_label), opened.title.ptr);
        c.gtk_window_set_title(@ptrCast(v.window), opened.title.ptr);
        v.queueDraw();
        return true;
    }

    fn closeDoc(v: *Viewer) void {
        if (v.idle_id != 0) _ = c.g_source_remove(v.idle_id);
        v.idle_id = 0;
        v.clearLinks();
        v.matches.clearRetainingCapacity();
        v.match_idx = null;
        v.annot_list.clearRetainingCapacity();
        v.hover = null;
        v.note = .none;
        if (v.loaded) |*l| l.deinit(v.gpa);
        v.loaded = null;
    }

    fn reload(v: *Viewer) void {
        const l = v.doc() orelse return;
        const anchor = l.lay.anchor(v.sy);
        const path = v.gpa.dupeSentinel(u8, l.doc.path, 0) catch return;
        defer v.gpa.free(path);
        if (v.openPath(path.ptr)) {
            v.pending_anchor = anchor;
            v.toast("Reloaded", .{});
        }
    }

    fn openDialog(v: *Viewer) void {
        const dialog = c.gtk_file_dialog_new();
        c.gtk_file_dialog_set_title(dialog, "Open document");
        const filter = c.gtk_file_filter_new();
        c.gtk_file_filter_set_name(filter, "PDF documents");
        c.gtk_file_filter_add_mime_type(filter, "application/pdf");
        c.gtk_file_filter_add_suffix(filter, "pdf");
        c.gtk_file_dialog_set_default_filter(dialog, filter);
        c.g_object_unref(filter);
        c.gtk_file_dialog_open(dialog, @ptrCast(v.window), null, &onOpenDone, v);
    }

    fn doc(v: *Viewer) ?*Loaded {
        return if (v.loaded) |*l| l else null;
    }

    // ── layout & scrolling ───────────────────────────────────────────────

    fn targetPpu(v: *Viewer, l: *Loaded) f64 {
        return switch (v.zoom_mode) {
            .fit_width => L.fitWidth(l.lay.maxSize().w, v.vw),
            .fit_page => L.fitPage(l.lay.maxSize(), v.vw, v.vh),
            .custom => v.zoom_pct / 100 * L.ppu_100,
        };
    }

    /// Recomputes the layout while keeping the viewport center in place.
    fn relayout(v: *Viewer) void {
        const l = v.doc() orelse return;
        if (v.vw <= 0 or v.vh <= 0) return;
        const had = l.lay.total_h > 0;
        var anchor: ?L.Anchor = null;
        var fx: f64 = 0.5;
        if (had) {
            anchor = l.lay.anchor(v.sy + v.vh / 2);
            fx = (v.sx + v.vw / 2) / l.lay.docWidth();
        }
        l.lay.update(v.targetPpu(l), v.vw);
        v.zoom_pct = l.lay.ppu / L.ppu_100 * 100;
        if (anchor) |a| {
            v.sy = l.lay.resolve(a) - v.vh / 2;
            v.sx = fx * l.lay.docWidth() - v.vw / 2;
        } else {
            v.sy = if (v.pending_anchor) |a| l.lay.resolve(a) else 0;
            v.sx = (l.lay.docWidth() - v.vw) / 2;
            v.pending_anchor = null;
        }
        v.stopTick();
        const m = v.maxScroll();
        v.sx = std.math.clamp(v.sx, 0, m[0]);
        v.sy = std.math.clamp(v.sy, 0, m[1]);
        v.tx = v.sx;
        v.ty = v.sy;
    }

    fn maxScroll(v: *Viewer) [2]f64 {
        const l = v.doc() orelse return .{ 0, 0 };
        return .{ @max(0, l.lay.docWidth() - v.vw), @max(0, l.lay.total_h - v.vh) };
    }

    fn scrollTo(v: *Viewer, x: f64, y: f64, animate: bool) void {
        const m = v.maxScroll();
        v.tx = std.math.clamp(x, 0, m[0]);
        v.ty = std.math.clamp(y, 0, m[1]);
        // Long jumps are instant; easing across many pages only blurs.
        if (animate and @abs(v.ty - v.sy) < v.vh * 2) {
            if (v.tick_id == 0) {
                v.last_frame = 0;
                v.tick_id = c.gtk_widget_add_tick_callback(v.area, &onTick, v, null);
            }
        } else {
            v.stopTick();
            v.sx = v.tx;
            v.sy = v.ty;
        }
        v.queueDraw();
    }

    fn scrollBy(v: *Viewer, dx: f64, dy: f64, animate: bool) void {
        v.scrollTo(v.tx + dx, v.ty + dy, animate);
    }

    fn stopTick(v: *Viewer) void {
        if (v.tick_id != 0) c.gtk_widget_remove_tick_callback(v.area, v.tick_id);
        v.tick_id = 0;
    }

    fn currentPage(v: *Viewer) usize {
        const l = v.doc() orelse return 0;
        const m = v.maxScroll();
        if (m[1] > 0 and v.ty >= m[1] - 0.5) return l.lay.sizes.len - 1;
        return l.lay.pageAt(v.ty + v.vh * 0.4);
    }

    fn gotoPage(v: *Viewer, idx: usize, top: ?f64, push: bool) void {
        const l = v.doc() orelse return;
        const i = @min(idx, l.lay.sizes.len - 1);
        if (push) v.pushJump();
        const y = if (top) |t| l.lay.offsets[i] + t * l.lay.ppu - 12 else l.lay.offsets[i] - L.gap;
        v.scrollTo(v.tx, y, true);
    }

    fn pushJump(v: *Viewer) void {
        v.pushJumpAt(v.ty);
    }

    fn pushJumpAt(v: *Viewer, y: f64) void {
        const l = v.doc() orelse return;
        if (v.jumps_len == v.jumps.len) {
            std.mem.copyForwards(L.Anchor, v.jumps[0 .. v.jumps.len - 1], v.jumps[1..]);
            v.jumps_len -= 1;
        }
        v.jumps[v.jumps_len] = l.lay.anchor(y);
        v.jumps_len += 1;
    }

    fn jumpBack(v: *Viewer) void {
        const l = v.doc() orelse return;
        if (v.jumps_len == 0) return v.toast("Jump list is empty", .{});
        v.jumps_len -= 1;
        v.scrollTo(v.tx, l.lay.resolve(v.jumps[v.jumps_len]), true);
    }

    fn setZoom(v: *Viewer, pct: f64) void {
        if (v.doc() == null) return;
        v.zoom_mode = .custom;
        v.zoom_pct = std.math.clamp(pct, zoom_min, zoom_max);
        v.relayout();
        v.queueDraw();
        v.toast("{d:.0}%", .{v.zoom_pct});
    }

    fn setFit(v: *Viewer, m: ZoomMode) void {
        if (v.doc() == null) return;
        v.zoom_mode = m;
        v.relayout();
        v.queueDraw();
        v.toast("{s}", .{if (m == .fit_width) "Fit width" else "Fit page"});
    }

    fn queueDraw(v: *Viewer) void {
        c.gtk_widget_queue_draw(v.area);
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
        return @abs(e.scale - v.renderScale(l, i)) > 1e-6 or e.dark != v.dark;
    }

    fn scheduleRender(v: *Viewer) void {
        if (v.idle_id == 0) v.idle_id = c.g_idle_add(&onIdle, v);
    }

    /// Renders one stale page near the viewport. Returns false when idle.
    fn renderOne(v: *Viewer) bool {
        const l = v.doc() orelse return false;
        const n = l.cache.len;
        const first = l.lay.pageAt(v.sy);
        const last = @min(l.lay.pageAt(v.sy + v.vh), first + 8);
        const lo = first -| 1;
        const hi = @min(n - 1, last + 1);
        var pick: ?usize = null;
        for (first..last + 1) |i| if (v.stale(l, i)) {
            pick = i;
            break;
        };
        if (pick == null and v.stale(l, hi)) pick = hi;
        if (pick == null and v.stale(l, lo)) pick = lo;
        if (pick) |p| {
            const scale = v.renderScale(l, p);
            const surf = l.doc.render(p, scale, v.dark) orelse return false;
            if (l.cache[p]) |old| c.cairo_surface_destroy(old.surface);
            l.cache[p] = .{ .surface = surf, .scale = scale, .dark = v.dark };
            v.queueDraw();
            return true;
        }
        for (l.cache, 0..) |*e, j| if (e.*) |x| if (j + 3 < lo or j > hi + 3) {
            c.cairo_surface_destroy(x.surface);
            e.* = null;
        };
        return false;
    }

    // ── keyboard ────────────────────────────────────────────────────────

    fn handleKey(v: *Viewer, keyval: c_uint, state: c_uint) bool {
        const special: ?input.Special = switch (keyval) {
            c.GDK_KEY_Escape => .escape,
            c.GDK_KEY_Return, c.GDK_KEY_KP_Enter => .enter,
            c.GDK_KEY_Tab, c.GDK_KEY_ISO_Left_Tab => .tab,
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
        switch (v.mode) {
            .normal => v.normalKey(key),
            .command, .search, .note => v.lineKey(key),
            .outline => v.outlineKey(key),
            .visual => v.visualKey(key),
            .annots => v.annotsKey(key),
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
            .cancel => {
                v.matches.clearRetainingCapacity();
                v.match_idx = null;
            },
            .scroll_down => v.scrollBy(0, step_px * nf, true),
            .scroll_up => v.scrollBy(0, -step_px * nf, true),
            .scroll_left => v.scrollBy(-step_px * nf, 0, true),
            .scroll_right => v.scrollBy(step_px * nf, 0, true),
            .half_down => v.scrollBy(0, v.vh / 2 * nf, true),
            .half_up => v.scrollBy(0, -v.vh / 2 * nf, true),
            .screen_down => v.scrollBy(0, (v.vh - 48) * nf, true),
            .screen_up => v.scrollBy(0, -(v.vh - 48) * nf, true),
            .next_page => v.gotoPage(v.currentPage() + n, null, false),
            .prev_page => {
                const l = v.doc() orelse return;
                const cur = v.currentPage();
                // A partially scrolled page counts as the first step back.
                const base = if (l.lay.offsets[cur] - L.gap < v.ty - 2) cur + 1 else cur;
                v.gotoPage(base -| n, null, false);
            },
            .goto_first => {
                v.pushJump();
                v.scrollTo(v.tx, 0, true);
            },
            .goto_last => {
                v.pushJump();
                v.scrollTo(v.tx, v.maxScroll()[1], true);
            },
            .goto_page => v.gotoPage(n -| 1, null, true),
            .zoom_in => v.setZoom(v.zoom_pct * std.math.pow(f64, 1.15, nf)),
            .zoom_out => v.setZoom(v.zoom_pct / std.math.pow(f64, 1.15, nf)),
            .zoom_reset => v.setZoom(100),
            .fit_width => v.setFit(.fit_width),
            .fit_page => v.setFit(.fit_page),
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
            .hints => v.startHints(),
            .visual => v.startVisual(),
            .annots => v.openAnnots(),
            .jump_back => v.jumpBack(),
            .reload => if (v.allowDiscard(false, ":reload!")) v.reload(),
            .open => if (v.allowDiscard(false, ":open! <path>")) v.openDialog(),
            .quit => v.quit(false),
        }
    }

    fn toggleFullscreen(v: *Viewer) void {
        v.fullscreen = !v.fullscreen;
        if (v.fullscreen) c.gtk_window_fullscreen(@ptrCast(v.window)) else c.gtk_window_unfullscreen(@ptrCast(v.window));
    }

    fn beginLine(v: *Viewer, m: Mode) void {
        v.mode = m;
        v.line_len = 0;
    }

    fn lineKey(v: *Viewer, key: input.Key) void {
        if (key.special) |s| switch (s) {
            .escape => if (v.mode == .note) v.cancelNote() else {
                v.mode = .normal;
            },
            .enter => {
                const m = v.mode;
                v.mode = .normal;
                const text_ = v.line[0..v.line_len];
                switch (m) {
                    .search => v.runSearch(text_),
                    .note => v.finishNote(text_),
                    else => v.runCommand(text_),
                }
            },
            .backspace => {
                if (v.line_len == 0) {
                    if (v.mode != .note) v.mode = .normal;
                    return;
                }
                var i = v.line_len - 1;
                while (i > 0 and (v.line[i] & 0xC0) == 0x80) i -= 1;
                v.line_len = i;
            },
            else => {},
        } else if (key.ctrl) {
            if (key.char == 'u') v.line_len = 0;
        } else {
            var buf: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(key.char, &buf) catch return;
            if (v.line_len + len > v.line.len) return;
            @memcpy(v.line[v.line_len..][0..len], buf[0..len]);
            v.line_len += len;
        }
    }

    fn runCommand(v: *Viewer, text: []const u8) void {
        switch (input.parseCommand(text)) {
            .empty => {},
            .unknown => v.toast("Unknown command: {s}", .{text}),
            .quit => |force| v.quit(force),
            .write => |p| _ = v.write(p),
            .write_quit => if (v.write("")) c.gtk_window_destroy(@ptrCast(v.window)),
            .open => |o| {
                if (!v.allowDiscard(o.force, ":open! <path>")) return;
                var buf: [4096]u8 = undefined;
                _ = v.openPath((expandPath(o.path, &buf) orelse return v.toast("Path too long", .{})).ptr);
            },
            .annots => v.openAnnots(),
            .page => |n| v.gotoPage(n -| 1, null, true),
            .zoom => |z| v.setZoom(z),
            .fit_width => v.setFit(.fit_width),
            .fit_page => v.setFit(.fit_page),
            .recolor => v.dark = !v.dark,
            .help => v.mode = .help,
            .outline => v.openOutline(),
            .fullscreen => v.toggleFullscreen(),
            .reload => |force| if (v.allowDiscard(force, ":reload!")) v.reload(),
        }
    }

    fn quit(v: *Viewer, force: bool) void {
        if (!force and v.unsaved()) {
            const now = c.g_get_monotonic_time();
            if (now - v.quit_armed > 3_000_000) {
                v.quit_armed = now;
                return v.toast("Unsaved annotations \u{2014} :w to save, q again to discard", .{});
            }
        }
        c.gtk_window_destroy(@ptrCast(v.window));
    }

    fn unsaved(v: *Viewer) bool {
        return if (v.doc()) |l| l.dirty else false;
    }

    /// False (with a hint naming `force_cmd`) when unsaved annotations would be lost.
    fn allowDiscard(v: *Viewer, force: bool, comptime force_cmd: []const u8) bool {
        if (force or !v.unsaved()) return true;
        v.toast("Unsaved annotations \u{2014} :w first, or " ++ force_cmd, .{});
        return false;
    }

    /// Saves to `arg`, or to the open file when empty. Returns true on success.
    fn write(v: *Viewer, arg: []const u8) bool {
        const l = v.doc() orelse {
            v.toast("No document", .{});
            return false;
        };
        var buf: [4096]u8 = undefined;
        const target = expandPath(if (arg.len > 0) arg else l.doc.path, &buf) orelse {
            v.toast("Path too long", .{});
            return false;
        };
        var err = std.mem.zeroes([512]u8);
        l.doc.save(target.ptr, &err) catch {
            v.toast("Cannot save: {s}", .{std.mem.sliceTo(&err, 0)});
            return false;
        };
        if (std.mem.eql(u8, target, l.doc.path)) l.dirty = false;
        v.toast("Saved {s}", .{std.fs.path.basename(target)});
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
        v.matches.clearRetainingCapacity();
        v.match_idx = null;
        for (0..l.doc.pages.len) |i| l.doc.search(i, q.ptr, case_sensitive, &v.matches) catch break;
        if (v.matches.items.len == 0) return v.toast("No matches for \u{201c}{s}\u{201d}", .{q});
        var idx: usize = 0;
        for (v.matches.items, 0..) |m, i| {
            if (l.lay.offsets[m.page] + m.rect.y * l.lay.ppu >= v.ty) {
                idx = i;
                break;
            }
        }
        v.match_idx = idx;
        v.pushJump();
        v.showMatch();
        v.toast("{d} of {d} matches", .{ idx + 1, v.matches.items.len });
    }

    fn nextMatch(v: *Viewer, forward: bool, count: u32) void {
        const total = v.matches.items.len;
        if (total == 0) {
            if (v.query_len > 0) return v.runSearch("");
            return v.toast("No active search", .{});
        }
        const cur = v.match_idx orelse 0;
        const step = count % total;
        const next = if (forward) (cur + step) % total else (cur + total - step) % total;
        const wrapped = if (forward) next < cur else next > cur;
        v.match_idx = next;
        v.showMatch();
        v.toast("{d} of {d}{s}", .{ next + 1, total, if (wrapped) "  \u{00b7}  wrapped" else "" });
    }

    fn showMatch(v: *Viewer) void {
        const l = v.doc() orelse return;
        const m = v.matches.items[v.match_idx orelse return];
        const r = l.lay.pageRect(m.page);
        const y = r.y + m.rect.y * l.lay.ppu;
        const x = r.x + m.rect.x * l.lay.ppu;
        var ty = v.ty;
        var tx = v.tx;
        if (y < ty + v.vh * 0.1 or y > ty + v.vh * 0.8) ty = y - v.vh * 0.3;
        if (x < tx or x > tx + v.vw - 60) tx = x - v.vw * 0.3;
        v.scrollTo(tx, ty, true);
    }

    // ── outline ─────────────────────────────────────────────────────────

    fn openOutline(v: *Viewer) void {
        const l = v.doc() orelse return v.toast("No document", .{});
        if (l.doc.outline.len == 0) return v.toast("This document has no outline", .{});
        const cur = v.currentPage();
        v.outline_sel = 0;
        for (l.doc.outline, 0..) |e, i| {
            const t = e.target orelse continue;
            if (t == .page and t.page.index <= cur) v.outline_sel = i;
        }
        v.outline_top = v.outline_sel -| 6;
        v.mode = .outline;
    }

    fn outlineKey(v: *Viewer, key: input.Key) void {
        const l = v.doc() orelse return;
        const n = l.doc.outline.len;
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
        if (l.doc.outline[v.outline_sel].target) |t| v.follow(t);
    }

    // ── link hints ──────────────────────────────────────────────────────

    fn clearLinks(v: *Viewer) void {
        for (v.links.items) |lk| lk.target.deinit(v.gpa);
        v.links.clearRetainingCapacity();
    }

    fn startHints(v: *Viewer) void {
        const l = v.doc() orelse return;
        v.clearLinks();
        const first = l.lay.pageAt(v.sy);
        const last = l.lay.pageAt(v.sy + v.vh);
        for (first..last + 1) |i| l.doc.links(i, &v.links) catch {};
        // Keep only links that are on screen.
        var keep: usize = 0;
        for (v.links.items) |lk| {
            const r = l.lay.pageRect(lk.page);
            const x = r.x + lk.rect.x * l.lay.ppu - v.sx;
            const y = r.y + lk.rect.y * l.lay.ppu - v.sy;
            if (y + lk.rect.h * l.lay.ppu < 0 or y > v.vh or x + lk.rect.w * l.lay.ppu < 0 or x > v.vw) {
                lk.target.deinit(v.gpa);
            } else {
                v.links.items[keep] = lk;
                keep += 1;
            }
        }
        v.links.shrinkRetainingCapacity(keep);
        if (keep == 0) return v.toast("No links on screen", .{});
        v.hint_len = hints.labelLen(keep);
        v.hint_typed = 0;
        v.mode = .hints;
    }

    fn hintKey(v: *Viewer, key: input.Key) void {
        if (key.special) |s| {
            if (s == .backspace and v.hint_typed > 0) {
                v.hint_typed -= 1;
            } else if (s == .escape or s == .backspace) {
                v.mode = .normal;
                v.clearLinks();
            }
            return;
        }
        if (key.char > 127 or v.hint_typed >= v.hint_buf.len) return;
        v.hint_buf[v.hint_typed] = @intCast(key.char);
        v.hint_typed += 1;
        const typed = v.hint_buf[0..v.hint_typed];
        var any = false;
        var buf: [8]u8 = undefined;
        for (v.links.items, 0..) |lk, i| {
            const lab = hints.label(i, v.hint_len, &buf);
            if (!std.mem.startsWith(u8, lab, typed)) continue;
            any = true;
            if (lab.len == typed.len) {
                v.mode = .normal;
                v.follow(lk.target);
                v.clearLinks();
                return;
            }
        }
        if (!any) {
            v.mode = .normal;
            v.clearLinks();
            v.toast("No such hint", .{});
        }
    }

    fn follow(v: *Viewer, t: docmod.Target) void {
        switch (t) {
            .page => |p| {
                v.pushJump();
                v.gotoPage(p.index, p.top, false);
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
        _ = v;
        if (l.texts[i] == null) l.texts[i] = l.doc.pageText(i) catch return null;
        return &l.texts[i].?;
    }

    fn startVisual(v: *Viewer) void {
        const l = v.doc() orelse return v.toast("No document", .{});
        const i = v.currentPage();
        const pt = v.pageText(l, i) orelse return v.toast("Cannot read the page text", .{});
        if (pt.chars.len == 0) return v.toast("No selectable text on page {d}", .{i + 1});
        const r = l.lay.pageRect(i);
        const k = pt.firstBelow(@max(0, (v.ty - r.y) / l.lay.ppu));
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
        const n = @max(1, v.vcount);
        v.vcount = 0;
        switch (ch) {
            'h', 'l', 'j', 'k', 'w', 'b', 'e', '0', '^', '$', 'g', 'G' => {
                for (0..n) |_| v.sel.cursor = motion(pt, v.sel.cursor, ch);
                v.revealCursor();
            },
            'o' => std.mem.swap(usize, &v.sel.anchor, &v.sel.cursor),
            'm' => v.createMarkup(v.sel, .highlight, ""),
            'u' => v.createMarkup(v.sel, .underline, ""),
            's' => v.createMarkup(v.sel, .strikeout, ""),
            'c' => {
                v.note = .{ .markup = .{ .sel = v.sel, .kind = .highlight } };
                v.beginLine(.note);
            },
            't' => {
                const r = pt.chars[v.sel.cursor].rect;
                v.note = .{ .sticky = .{ .page = v.sel.page, .x = r.x + r.w, .y = r.y - 16 } };
                v.beginLine(.note);
            },
            'y' => v.copySelection(),
            'v', 'q' => v.mode = .normal,
            else => {},
        }
    }

    /// Scrolls so the visual cursor stays comfortably on screen.
    fn revealCursor(v: *Viewer) void {
        const l = v.doc() orelse return;
        const pt = v.pageText(l, v.sel.page) orelse return;
        if (pt.chars.len == 0) return;
        const ch = pt.chars[@min(v.sel.cursor, pt.chars.len - 1)].rect;
        const r = l.lay.pageRect(v.sel.page);
        const ppu = l.lay.ppu;
        const y = r.y + ch.y * ppu;
        const x = r.x + ch.x * ppu;
        var tx = v.tx;
        var ty = v.ty;
        if (y < ty + 24) ty = y - v.vh * 0.25 else if (y + ch.h * ppu > ty + v.vh - 24) ty = y + ch.h * ppu - v.vh * 0.75;
        if (x < tx + 16 or x > tx + v.vw - 32) tx = x - v.vw * 0.3;
        if (tx != v.tx or ty != v.ty) v.scrollTo(tx, ty, true);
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

    fn pageAnnots(v: *Viewer, l: *Loaded, i: usize) []docmod.Annot {
        _ = v;
        if (l.annots[i] == null) {
            var list: std.ArrayList(docmod.Annot) = .empty;
            l.doc.annots(i, &list) catch {};
            l.annots[i] = list;
        }
        return l.annots[i].?.items;
    }

    fn annotAt(v: *Viewer, l: *Loaded, ref: AnnotRef) ?*docmod.Annot {
        const list = v.pageAnnots(l, ref.page);
        return if (ref.idx < list.len) &list[ref.idx] else null;
    }

    /// Drops page `i`'s cached annotations and re-renders it after an edit.
    fn annotChanged(v: *Viewer, l: *Loaded, i: usize) void {
        if (l.annots[i]) |*list| {
            for (list.items) |a| a.deinit(v.gpa);
            list.deinit(v.gpa);
        }
        l.annots[i] = null;
        if (l.cache[i]) |*e| e.scale = 0;
        l.dirty = true;
        v.hover = null;
        v.scheduleRender();
        v.queueDraw();
    }

    fn createMarkup(v: *Viewer, sel: Sel, kind: docmod.MarkupKind, contents: []const u8) void {
        const l = v.doc() orelse return;
        v.mode = .normal;
        const pt = v.pageText(l, sel.page) orelse return;
        var rects: std.ArrayList(L.Rect) = .empty;
        defer rects.deinit(v.gpa);
        pt.selectionRects(v.gpa, sel.anchor, sel.cursor, &rects) catch return;
        l.doc.addMarkup(sel.page, kind, rects.items, contents) catch return v.toast("Nothing to mark: the selection is blank", .{});
        v.annotChanged(l, sel.page);
        const word: []const u8 = switch (kind) {
            .highlight => if (contents.len > 0) "Comment" else "Highlight",
            .underline => "Underline",
            .strikeout => "Strikeout",
        };
        v.toast("{s} added  \u{00b7}  :w to save", .{word});
    }

    fn cancelNote(v: *Viewer) void {
        v.mode = switch (v.note) {
            .edit => .annots,
            .markup => .visual,
            else => .normal,
        };
        v.note = .none;
    }

    fn finishNote(v: *Viewer, raw: []const u8) void {
        const target = v.note;
        v.note = .none;
        const l = v.doc() orelse return;
        const s = std.mem.trim(u8, raw, " \t");
        switch (target) {
            .none => {},
            .markup => |m| v.createMarkup(m.sel, m.kind, s),
            .sticky => |p| {
                if (s.len == 0) return v.toast("Empty note discarded", .{});
                l.doc.addNote(p.page, p.x, p.y, s) catch return v.toast("Cannot add the note", .{});
                v.annotChanged(l, p.page);
                v.toast("Note added  \u{00b7}  :w to save", .{});
            },
            .edit => |ref| {
                const a = v.annotAt(l, ref) orelse return;
                l.doc.setContents(a.*, s);
                v.annotChanged(l, ref.page);
                v.rebuildAnnotList();
                v.mode = .annots;
                v.toast("{s}", .{if (s.len > 0) "Comment updated" else "Comment removed"});
            },
        }
    }

    fn rebuildAnnotList(v: *Viewer) void {
        const l = v.doc() orelse return;
        v.annot_list.clearRetainingCapacity();
        for (0..l.doc.pages.len) |i| {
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
        v.annot_origin = v.ty;
        v.mode = .annots;
    }

    fn showAnnot(v: *Viewer, ref: AnnotRef) void {
        const l = v.doc() orelse return;
        const a = v.annotAt(l, ref) orelse return;
        const r = l.lay.pageRect(ref.page);
        const y = r.y + a.rect.y * l.lay.ppu;
        if (y < v.ty + v.vh * 0.1 or y > v.ty + v.vh * 0.8) v.scrollTo(v.tx, y - v.vh * 0.3, true);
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
            'e', 'c' => {
                const ref = v.annot_list.items[sel];
                const a = v.annotAt(l, ref) orelse return;
                v.note = .{ .edit = ref };
                v.beginLine(.note);
                var len = @min(a.contents.len, v.line.len);
                while (len > 0 and !std.unicode.utf8ValidateSlice(a.contents[0..len])) len -= 1;
                @memcpy(v.line[0..len], a.contents[0..len]);
                v.line_len = len;
                return;
            },
            'd', 'x' => return v.deleteAnnot(l),
            'q', 'A' => return v.closeAnnots(),
            else => {},
        }
        v.annot_sel = @min(next, n - 1);
        if (v.annot_sel != sel) v.showAnnot(v.annot_list.items[v.annot_sel]);
    }

    /// Leaves the panel and returns to where it was opened.
    fn closeAnnots(v: *Viewer) void {
        v.mode = .normal;
        v.scrollTo(v.tx, v.annot_origin, true);
    }

    fn followAnnot(v: *Viewer) void {
        v.mode = .normal;
        v.pushJumpAt(v.annot_origin);
        v.showAnnot(v.annot_list.items[v.annot_sel]);
    }

    fn deleteAnnot(v: *Viewer, l: *Loaded) void {
        const ref = v.annot_list.items[v.annot_sel];
        const a = v.annotAt(l, ref) orelse return;
        const kind = a.kind;
        l.doc.removeAnnot(a.*);
        v.annotChanged(l, ref.page);
        v.rebuildAnnotList();
        if (v.annot_list.items.len == 0) v.mode = .normal;
        v.toast("{s} deleted", .{kind.label()});
    }

    /// Page coordinates (points) under the widget point (x, y), if on a page.
    fn pagePoint(v: *Viewer, x: f64, y: f64) ?PagePoint {
        if (y > v.vh) return null;
        const l = v.doc() orelse return null;
        const dx = x + v.sx;
        const dy = y + v.sy;
        const i = l.lay.pageAt(dy);
        const r = l.lay.pageRect(i);
        if (dx < r.x or dx > r.x + r.w or dy < r.y or dy > r.y + r.h) return null;
        return .{ .page = i, .x = (dx - r.x) / l.lay.ppu, .y = (dy - r.y) / l.lay.ppu };
    }

    fn updateHover(v: *Viewer, x: f64, y: f64) void {
        var found: ?AnnotRef = null;
        const pp = v.pagePoint(x, y);
        if (pp) |p| if (v.doc()) |l| {
            for (v.pageAnnots(l, p.page), 0..) |a, k| {
                const r = a.rect;
                if (a.contents.len > 0 and p.x >= r.x - 2 and p.x <= r.x + r.w + 2 and p.y >= r.y - 2 and p.y <= r.y + r.h + 2) {
                    found = .{ .page = p.page, .idx = k };
                    break;
                }
            }
        };
        const on_text = pp != null and (v.mode == .normal or v.mode == .visual);
        if (on_text != v.text_cursor) {
            v.text_cursor = on_text;
            c.gtk_widget_set_cursor_from_name(v.area, if (on_text) "text" else null);
        }
        const same = if (found) |f| (if (v.hover) |h| f.page == h.page and f.idx == h.idx else false) else v.hover == null;
        if (!same) {
            v.hover = found;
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

    fn draw(v: *Viewer, cr: *c.cairo_t, w: f64, h: f64) void {
        v.updateDeviceScale();
        const vh = @max(0, h - bar_h);
        if (w != v.vw or vh != v.vh or v.layout_dirty) {
            v.vw = w;
            v.vh = vh;
            v.layout_dirty = false;
            v.relayout();
        }
        setColor(cr, theme.canvas, 1);
        c.cairo_paint(cr);

        c.cairo_save(cr);
        c.cairo_rectangle(cr, 0, 0, w, vh);
        c.cairo_clip(cr);
        if (v.doc()) |l| {
            v.drawPages(cr, l);
            v.drawScrollbar(cr, l, w, vh);
            if (v.mode == .normal or v.mode == .visual) v.drawHover(cr, l, w);
        } else v.drawEmpty(cr, w, vh);
        switch (v.mode) {
            .outline => v.drawOutline(cr, w, vh),
            .annots => v.drawAnnots(cr, w, vh),
            .help => v.drawHelp(cr, w, vh),
            else => {},
        }
        c.cairo_restore(cr);

        v.drawBar(cr, w, h);
        v.drawToast(cr, w, vh);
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

    fn drawPages(v: *Viewer, cr: *c.cairo_t, l: *Loaded) void {
        const bottom = v.sy + v.vh;
        const ppu = l.lay.ppu;
        var need_render = false;
        var i = l.lay.pageAt(v.sy);
        while (i < l.lay.sizes.len) : (i += 1) {
            const r = l.lay.pageRect(i);
            if (r.y > bottom) break;
            const x = v.snap(r.x - v.sx);
            const y = v.snap(r.y - v.sy);

            // Soft shadow.
            var k: f64 = 1;
            while (k <= 6) : (k += 1) {
                c.cairo_set_source_rgba(cr, 0, 0, 0, 0.05);
                roundRect(cr, x - k, y - k + 2, r.w + 2 * k, r.h + 2 * k, k + 1);
                c.cairo_fill(cr);
            }

            if (l.cache[i]) |e| {
                c.cairo_save(cr);
                c.cairo_rectangle(cr, x, y, r.w, r.h);
                c.cairo_clip(cr);
                c.cairo_translate(cr, x, y);
                const f = ppu / e.scale;
                c.cairo_scale(cr, f, f);
                c.cairo_set_source_surface(cr, e.surface, 0, 0);
                c.cairo_paint(cr);
                c.cairo_restore(cr);
                if (v.stale(l, i)) need_render = true;
            } else {
                if (v.dark) setRgb8(cr, theme.recolor_dark) else c.cairo_set_source_rgb(cr, 1, 1, 1);
                c.cairo_rectangle(cr, x, y, r.w, r.h);
                c.cairo_fill(cr);
                need_render = true;
            }

            for (v.matches.items, 0..) |m, mi| {
                if (m.page != i) continue;
                const current = v.match_idx == mi;
                roundRect(cr, x + m.rect.x * ppu - 1.5, y + m.rect.y * ppu - 1.5, m.rect.w * ppu + 3, m.rect.h * ppu + 3, 3);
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

            if (v.mode == .hints) v.drawHints(cr, l, i, x, y);
            v.drawAnnotMarks(cr, l, i, x, y);
        }
        if (need_render) v.scheduleRender();
    }

    /// Selection, note placement and panel focus drawn over page `i` at (x, y).
    fn drawAnnotMarks(v: *Viewer, cr: *c.cairo_t, l: *Loaded, i: usize, x: f64, y: f64) void {
        const ppu = l.lay.ppu;
        const sel: ?Sel = switch (v.mode) {
            .visual => v.sel,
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

    /// Popup with the comment of the annotation under the pointer.
    fn drawHover(v: *Viewer, cr: *c.cairo_t, l: *Loaded, w: f64) void {
        const ref = v.hover orelse return;
        const a = v.annotAt(l, ref) orelse return;
        const ppu = l.lay.ppu;
        const r = l.lay.pageRect(ref.page);
        const ax = r.x - v.sx + a.rect.x * ppu;
        const ay = r.y - v.sy + a.rect.y * ppu;
        const cw = @min(340, w - 24);
        const lay = wrapLayout(cr, a.contents, v.f_ui, cw - 28, 10) orelse return;
        defer c.g_object_unref(lay);
        var tw: c_int = 0;
        var th: c_int = 0;
        c.pango_layout_get_pixel_size(lay, &tw, &th);
        const ch = @as(f64, @floatFromInt(th)) + 50;
        const cx = std.math.clamp(ax, 12, @max(12, w - cw - 12));
        var cy = ay + a.rect.h * ppu + 8;
        if (cy + ch > v.vh - 8) cy = ay - ch - 8;
        cy = @max(8, cy);
        cardBg(cr, cx, cy, cw, ch, 10);
        c.cairo_arc(cr, cx + 20, cy + 22, 4.5, 0, 2 * pi);
        setRgb8(cr, a.color orelse docmod.note_color);
        c.cairo_fill(cr);
        _ = drawText(cr, a.kind.label(), v.f_bold, cx + 32, cy + 22, theme.fg, 1, null);
        var pbuf: [24]u8 = undefined;
        const pg = std.fmt.bufPrint(&pbuf, "p. {d}", .{ref.page + 1}) catch "";
        _ = drawRight(cr, pg, v.f_mono, cx + cw - 14, cy + 22, theme.muted);
        setColor(cr, theme.fg, 0.9);
        c.cairo_move_to(cr, cx + 14, cy + 38);
        c.pango_cairo_show_layout(cr, lay);
    }

    fn drawAnnots(v: *Viewer, cr: *c.cairo_t, w: f64, h: f64) void {
        const l = v.doc() orelse return;
        const items = v.annot_list.items;
        const pw = @min(420, @max(300, w * 0.38));
        const x0 = w - pw;
        var k: f64 = 1;
        while (k <= 8) : (k += 1) {
            c.cairo_set_source_rgba(cr, 0, 0, 0, 0.04);
            c.cairo_rectangle(cr, x0 - k, 0, k, h);
            c.cairo_fill(cr);
        }
        setColor(cr, theme.panel, 0.98);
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
            setRgb8(cr, a.color orelse docmod.note_color);
            c.cairo_fill(cr);
            _ = drawText(cr, a.kind.label(), v.f_bold, x0 + 42, ry + 20, theme.fg, if (selected) 1 else 0.85, null);
            var pbuf: [24]u8 = undefined;
            const pg = std.fmt.bufPrint(&pbuf, "p. {d}", .{items[i].page + 1}) catch "";
            _ = drawRight(cr, pg, v.f_mono, w - 22, ry + 20, if (selected) theme.accent else theme.muted);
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

    fn drawHints(v: *Viewer, cr: *c.cairo_t, l: *Loaded, page: usize, x: f64, y: f64) void {
        const ppu = l.lay.ppu;
        const typed = v.hint_buf[0..v.hint_typed];
        var buf: [8]u8 = undefined;
        for (v.links.items, 0..) |lk, i| {
            if (lk.page != page) continue;
            const lab = hints.label(i, v.hint_len, &buf);
            if (!std.mem.startsWith(u8, lab, typed)) continue;
            const lx = x + lk.rect.x * ppu;
            const ly = y + lk.rect.y * ppu;
            roundRect(cr, lx - 1, ly - 1, lk.rect.w * ppu + 2, lk.rect.h * ppu + 2, 3);
            setColor(cr, theme.hint, 0.18);
            c.cairo_fill(cr);

            const tw = measure(cr, lab, v.f_mono);
            const bw = tw + 10;
            const bh: f64 = 18;
            const bx = lx - 4;
            const by = ly - bh + 4;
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

    fn drawScrollbar(v: *Viewer, cr: *c.cairo_t, l: *Loaded, w: f64, vh: f64) void {
        if (l.lay.total_h <= vh or v.mode == .outline or v.mode == .annots) return;
        const track = vh - 12;
        const th = @max(32, track * vh / l.lay.total_h);
        const frac = v.sy / v.maxScroll()[1];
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

        const segs = [_]Seg{ .{ .text = "Press " }, .{ .text = "o", .cap = true }, .{ .text = " to open a document     " }, .{ .text = "?", .cap = true }, .{ .text = " for shortcuts" } };
        const total = v.drawSegs(cr, &segs, 0, 0, false);
        _ = v.drawSegs(cr, &segs, cx - total / 2, cy + 28, true);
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

    fn drawOutline(v: *Viewer, cr: *c.cairo_t, w: f64, h: f64) void {
        const l = v.doc() orelse return;
        const entries = l.doc.outline;
        c.cairo_set_source_rgba(cr, 0, 0, 0, 0.35);
        c.cairo_paint(cr);

        const pw = @min(460, @max(300, w * 0.42));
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

    const help_rows = [_][2][]const u8{
        .{ "j  k", "scroll down / up" },
        .{ "h  l", "scroll left / right" },
        .{ "^d  ^u", "half screen down / up" },
        .{ "space  ^b", "screen down / up" },
        .{ "J  K", "next / previous page" },
        .{ "gg  G", "first / last page" },
        .{ "n G", "go to page n" },
        .{ "^o  \u{232b}", "jump back" },
        .{ "Tab", "table of contents" },
        .{ "f", "follow a link by hint" },
        .{ "v", "select text (or drag)" },
        .{ "m  u  s", "highlight / underline / strike" },
        .{ "c  t  y", "comment / sticky note / copy" },
        .{ "A", "annotations" },
        .{ "+  -  z", "zoom in / out / 100%" },
        .{ "s  a", "fit width / fit page" },
        .{ "/", "search (smart case)" },
        .{ "n  N", "next / previous match" },
        .{ "i  ^r", "dark pages" },
        .{ "F", "fullscreen" },
        .{ ":", "command line" },
        .{ "o", "open a file" },
        .{ "R", "reload" },
        .{ "q", "quit" },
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
        for (help_rows, 0..) |row, i| {
            const col: f64 = @floatFromInt(i / half);
            const r: f64 = @floatFromInt(i % half);
            const x = x0 + 28 + col * col_w;
            const y = y0 + 76 + r * row_h;
            _ = drawText(cr, row[0], v.f_mono, x, y, theme.accent, 1, null);
            _ = drawText(cr, row[1], v.f_ui, x + 96, y, theme.fg, 0.85, col_w - 100);
        }
        const foot = ":w [path]   :open <path>   :page <n>   :zoom <pct>   :fit width|page   :q!";
        _ = drawText(cr, foot, v.f_mono, x0 + 28, y0 + ch - 30, theme.muted, 1, cw - 56);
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
            const frac = if (m > 0) v.sy / m else 1;
            setColor(cr, theme.accent, 0.8);
            c.cairo_rectangle(cr, 0, y, w * frac, 1.5);
            c.cairo_fill(cr);
        }

        const pad: f64 = 14;
        switch (v.mode) {
            .command, .search, .note => {
                const px = if (v.mode == .note)
                    pad + drawText(cr, "Comment", v.f_bold, pad, mid, theme.match, 1, null) + 10
                else
                    pad + drawText(cr, if (v.mode == .command) ":" else "/", v.f_mono, pad, mid, theme.accent, 1, null) + 2;
                const tw = drawText(cr, v.line[0..v.line_len], v.f_mono, px, mid, theme.fg, 1, w - px - 220);
                setColor(cr, theme.accent, 0.9);
                c.cairo_rectangle(cr, px + tw + 1, mid - 8, 2, 16);
                c.cairo_fill(cr);
                const tip: []const u8 = if (v.mode == .note) "\u{21b5} save   esc cancel" else "\u{21b5} run   esc cancel";
                _ = drawText(cr, tip, v.f_ui, w - pad - measure(cr, tip, v.f_ui), mid, theme.muted, 1, null);
                return;
            },
            else => {},
        }

        // Right side: built from the right edge leftwards.
        var rx = w - pad;
        var buf: [96]u8 = undefined;
        if (v.mode == .outline or v.mode == .hints or v.mode == .visual or v.mode == .annots) {
            const tip: []const u8 = switch (v.mode) {
                .outline => "j k move   \u{21b5} open   esc close",
                .visual => "m highlight   u underline   s strike   c comment   t note   y copy   esc",
                .annots => "j k move   \u{21b5} go   e edit   d delete   esc back",
                else => "type a label   esc cancel",
            };
            rx -= drawRight(cr, tip, v.f_ui, rx, mid, theme.muted) + 18;
        } else if (l) |ld| {
            const zoom_word: []const u8 = switch (v.zoom_mode) {
                .fit_width => "  fit width",
                .fit_page => "  fit page",
                .custom => "",
            };
            const z = std.fmt.bufPrint(&buf, "{d:.0}%{s}", .{ v.zoom_pct, zoom_word }) catch "";
            rx -= drawRight(cr, z, v.f_ui, rx, mid, theme.muted) + 18;
            var pbuf: [48]u8 = undefined;
            const p = std.fmt.bufPrint(&pbuf, "{d} / {d}", .{ v.currentPage() + 1, ld.lay.sizes.len }) catch "";
            rx -= drawRight(cr, p, v.f_mono, rx, mid, theme.fg) + 18;
            if (v.matches.items.len > 0) {
                var mbuf: [48]u8 = undefined;
                const s = std.fmt.bufPrint(&mbuf, "\u{2315} {d}/{d}", .{ (v.match_idx orelse 0) + 1, v.matches.items.len }) catch "";
                rx -= drawRight(cr, s, v.f_ui, rx, mid, theme.match) + 18;
            }
            if (v.dark) rx -= drawRight(cr, "dark", v.f_ui, rx, mid, theme.accent) + 18;
        }
        var kbuf: [24]u8 = undefined;
        const pending = v.parser.pendingText(&kbuf);
        if (pending.len > 0) rx -= drawRight(cr, pending, v.f_mono, rx, mid, theme.accent) + 18;

        // Left side: file name, or hint progress.
        if (v.mode == .hints) {
            const lx = pad + drawText(cr, "follow ", v.f_ui, pad, mid, theme.muted, 1, null);
            _ = drawText(cr, v.hint_buf[0..v.hint_typed], v.f_mono, lx, mid, theme.hint, 1, null);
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
            const nw = drawText(cr, std.fs.path.basename(ld.doc.path), v.f_bold, pad, mid, theme.fg, 0.9, @max(40, rx - pad - 30));
            if (ld.dirty) {
                c.cairo_arc(cr, pad + nw + 10, mid, 3.5, 0, 2 * pi);
                setColor(cr, theme.match, 1);
                c.cairo_fill(cr);
            }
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

// ── cairo / pango helpers ───────────────────────────────────────────────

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

/// Card background: shadow, fill and hairline border.
fn cardBg(cr: *c.cairo_t, x: f64, y: f64, w: f64, h: f64, r: f64) void {
    c.cairo_set_source_rgba(cr, 0, 0, 0, 0.4);
    roundRect(cr, x, y + 4, w, h, r);
    c.cairo_fill(cr);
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

/// Expands a leading `~/` and adds the sentinel.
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

fn onDraw(_: [*c]c.GtkDrawingArea, cr: ?*c.cairo_t, w: c_int, h: c_int, data: c.gpointer) callconv(.c) void {
    from(data).draw(cr.?, @floatFromInt(w), @floatFromInt(h));
}

fn onKey(_: ?*anyopaque, keyval: c.guint, _: c.guint, state: c.GdkModifierType, data: c.gpointer) callconv(.c) c.gboolean {
    return @intFromBool(from(data).handleKey(keyval, state));
}

fn onScroll(ctrl: ?*anyopaque, dx: f64, dy: f64, data: c.gpointer) callconv(.c) c.gboolean {
    const v = from(data);
    const state = c.gtk_event_controller_get_current_event_state(@ptrCast(ctrl));
    const wheel = c.gtk_event_controller_scroll_get_unit(@ptrCast(ctrl)) == c.GDK_SCROLL_UNIT_WHEEL;
    if ((state & c.GDK_CONTROL_MASK) != 0) {
        v.setZoom(v.zoom_pct * @exp(-dy * @as(f64, if (wheel) 0.1 else 0.01)));
    } else if (wheel) {
        v.scrollBy(dx * step_px * 1.25, dy * step_px * 1.25, true);
    } else {
        v.scrollBy(dx, dy, false);
    }
    return 1;
}

fn onDragBegin(gesture: ?*anyopaque, x: f64, y: f64, data: c.gpointer) callconv(.c) void {
    const v = from(data);
    v.stopTick();
    v.drag_x = v.sx;
    v.drag_y = v.sy;
    v.drag_bx = x;
    v.drag_by = y;
    v.sel_drag = false;
    v.drag_select = false;
    const button = c.gtk_gesture_single_get_current_button(@ptrCast(gesture));
    if (button != 1 or (v.mode != .normal and v.mode != .visual)) return;
    const pp = v.pagePoint(x, y) orelse return;
    const l = v.doc() orelse return;
    const pt = v.pageText(l, pp.page) orelse return;
    v.drag_page = pp.page;
    v.drag_anchor = pt.nearest(pp.x, pp.y) orelse return;
    v.drag_select = true;
}

fn onDragUpdate(_: ?*anyopaque, ox: f64, oy: f64, data: c.gpointer) callconv(.c) void {
    const v = from(data);
    if (!v.drag_select) return v.scrollTo(v.drag_x - ox, v.drag_y - oy, false);
    if (!v.sel_drag and ox * ox + oy * oy < 16) return;
    const l = v.doc() orelse return;
    const pt = v.pageText(l, v.drag_page) orelse return;
    const r = l.lay.pageRect(v.drag_page);
    const px = (v.drag_bx + ox + v.sx - r.x) / l.lay.ppu;
    const py = (v.drag_by + oy + v.sy - r.y) / l.lay.ppu;
    v.sel = .{ .page = v.drag_page, .anchor = v.drag_anchor, .cursor = pt.nearest(px, py) orelse return };
    v.sel_drag = true;
    v.mode = .visual;
    v.queueDraw();
}

fn onRightClick(_: ?*anyopaque, _: c_int, x: f64, y: f64, data: c.gpointer) callconv(.c) void {
    const v = from(data);
    if (v.mode != .normal and v.mode != .visual) return;
    const pp = v.pagePoint(x, y) orelse return;
    v.note = .{ .sticky = .{ .page = pp.page, .x = pp.x - 10, .y = pp.y - 10 } };
    v.beginLine(.note);
    v.queueDraw();
}

fn onMotion(_: ?*anyopaque, x: f64, y: f64, data: c.gpointer) callconv(.c) void {
    from(data).updateHover(x, y);
}

fn onLeave(_: ?*anyopaque, data: c.gpointer) callconv(.c) void {
    const v = from(data);
    if (v.hover != null) {
        v.hover = null;
        v.queueDraw();
    }
}

/// Window-manager close: asks once when annotations are unsaved.
fn onCloseRequest(_: ?*anyopaque, data: c.gpointer) callconv(.c) c.gboolean {
    const v = from(data);
    if (!v.unsaved()) return 0;
    const now = c.g_get_monotonic_time();
    if (now - v.quit_armed <= 3_000_000) return 0;
    v.quit_armed = now;
    v.toast("Unsaved annotations \u{2014} :w to save, close again to discard", .{});
    return 1;
}

fn onClick(_: ?*anyopaque, _: c_int, x: f64, y: f64, data: c.gpointer) callconv(.c) void {
    const v = from(data);
    if (v.sel_drag) return;
    if (v.mode == .visual) {
        v.mode = .normal;
        return v.queueDraw();
    }
    if (v.mode != .normal or y > v.vh) return;
    const l = v.doc() orelse return;
    const dx = x + v.sx;
    const dy = y + v.sy;
    const i = l.lay.pageAt(dy);
    const r = l.lay.pageRect(i);
    if (dx < r.x or dx > r.x + r.w or dy < r.y or dy > r.y + r.h) return;
    if (l.doc.linkAt(i, (dx - r.x) / l.lay.ppu, (dy - r.y) / l.lay.ppu)) |t| {
        defer t.deinit(v.gpa);
        v.follow(t);
    }
}

fn onTick(_: [*c]c.GtkWidget, clock: ?*c.GdkFrameClock, data: c.gpointer) callconv(.c) c.gboolean {
    const v = from(data);
    const now = c.gdk_frame_clock_get_frame_time(clock);
    const dt: f64 = if (v.last_frame == 0) 1.0 / 60.0 else @min(0.05, @as(f64, @floatFromInt(now - v.last_frame)) / 1e6);
    v.last_frame = now;
    const k = 1 - @exp(-dt * 20);
    v.sx += (v.tx - v.sx) * k;
    v.sy += (v.ty - v.sy) * k;
    v.queueDraw();
    if (@abs(v.tx - v.sx) < 0.5 and @abs(v.ty - v.sy) < 0.5) {
        v.sx = v.tx;
        v.sy = v.ty;
        v.tick_id = 0;
        return 0;
    }
    return 1;
}

fn onIdle(data: c.gpointer) callconv(.c) c.gboolean {
    const v = from(data);
    if (v.renderOne()) return 1;
    v.idle_id = 0;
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

fn onDestroy(_: ?*anyopaque, data: c.gpointer) callconv(.c) void {
    from(data).running = false;
}
