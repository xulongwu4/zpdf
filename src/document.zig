//! Thin Poppler wrapper: open, render, search, links, outline, text, annotations.
//! DjVu files are drawn with djvulibre (see `djvu.zig`) over blank poppler pages.

const std = @import("std");
const c = @import("c");
const layout = @import("layout.zig");
const text_mod = @import("text.zig");
const columns = @import("columns.zig");
const config = @import("config.zig");
const store = @import("store.zig");
const inkgeo = @import("ink.zig");
const djvu = @import("djvu.zig");
const pdfgen = @import("pdfgen.zig");
const search_mod = @import("search.zig");

const default_settings: config.Settings = .{};
/// User settings (colors, author, free-text fonts); the viewer points this
/// at its loaded configuration.
pub var settings: *const config.Settings = &default_settings;

pub const Target = union(enum) {
    /// Coordinates in points from the top-left corner of the page.
    page: struct {
        index: usize,
        top: ?f64 = null,
        left: ?f64 = null,
        /// What it shows is above `top`, as a figure is above its caption.
        above: bool = false,
    },
    uri: [:0]u8,

    pub fn deinit(self: Target, gpa: std.mem.Allocator) void {
        switch (self) {
            .uri => |u| gpa.free(u),
            .page => {},
        }
    }
};

/// Rect in points, origin at the top-left of the page.
pub const Match = search_mod.Match;

pub const Link = struct { page: usize, rect: layout.Rect, target: Target };

pub const OutlineEntry = struct { title: [:0]u8, depth: u16, target: ?Target };

pub const AnnotKind = enum {
    note,
    free_text,
    highlight,
    underline,
    squiggly,
    strikeout,
    shape,
    ink,
    stamp,
    other,

    pub fn label(k: AnnotKind) []const u8 {
        return switch (k) {
            .note => "Note",
            .free_text => "Text",
            .highlight => "Highlight",
            .underline => "Underline",
            .squiggly => "Squiggly",
            .strikeout => "Strikeout",
            .shape => "Shape",
            .ink => "Ink",
            .stamp => "Stamp",
            .other => "Annotation",
        };
    }

    pub fn isMarkup(k: AnnotKind) bool {
        return switch (k) {
            .highlight, .underline, .squiggly, .strikeout => true,
            else => false,
        };
    }
};

/// Markup kinds the viewer can create.
pub const MarkupKind = enum { highlight, underline, strikeout };

/// Closed shapes the viewer can draw.
pub const ShapeKind = enum { rect, ellipse };

/// A user-visible annotation on a page. `rect` is in top-left page points.
pub const Annot = struct {
    page: usize,
    rect: layout.Rect,
    kind: AnnotKind,
    obj: *c.PopplerAnnot,
    /// The annotation's comment ("Contents"); may be empty.
    contents: [:0]u8,
    /// Page text under a markup annotation; empty for other kinds.
    text: [:0]u8,
    /// The char of the page's text, in reading order, where it starts.
    at: usize,
    color: ?[3]u8,
    /// Font, size and color of a free-text annotation.
    style: ?TextStyle = null,
    /// A highlight's rectangles, top-left in points; empty for other kinds.
    quads: []layout.Rect = &.{},
    /// Markup opacity (0..1).
    opacity: f64 = 1,
    hidden: bool = false,

    pub fn deinit(self: Annot, gpa: std.mem.Allocator) void {
        gpa.free(self.contents);
        gpa.free(self.text);
        if (self.quads.len > 0) gpa.free(self.quads);
        c.g_object_unref(self.obj);
    }
};

fn annotKind(t: c_uint) ?AnnotKind {
    return switch (t) {
        c.POPPLER_ANNOT_TEXT => .note,
        c.POPPLER_ANNOT_FREE_TEXT => .free_text,
        c.POPPLER_ANNOT_HIGHLIGHT => .highlight,
        c.POPPLER_ANNOT_UNDERLINE => .underline,
        c.POPPLER_ANNOT_SQUIGGLY => .squiggly,
        c.POPPLER_ANNOT_STRIKE_OUT => .strikeout,
        c.POPPLER_ANNOT_LINE, c.POPPLER_ANNOT_SQUARE, c.POPPLER_ANNOT_CIRCLE, c.POPPLER_ANNOT_POLYGON, c.POPPLER_ANNOT_POLY_LINE => .shape,
        c.POPPLER_ANNOT_INK => .ink,
        c.POPPLER_ANNOT_STAMP => .stamp,
        c.POPPLER_ANNOT_CARET, c.POPPLER_ANNOT_FILE_ATTACHMENT, c.POPPLER_ANNOT_SOUND => .other,
        else => null,
    };
}

/// Copies a g_malloc'd string (null → "") into `gpa` and frees it.
fn dupeOwned(gpa: std.mem.Allocator, s: [*c]u8) ![]u8 {
    defer c.g_free(s);
    return gpa.dupe(u8, if (s != null) std.mem.span(s) else "");
}

fn dupeTrimmed(gpa: std.mem.Allocator, s: [*c]u8) ![:0]u8 {
    const src: []const u8 = if (s != null) std.mem.trim(u8, std.mem.span(s), " \t\r\n") else "";
    return gpa.dupeSentinel(u8, src, 0);
}

/// A free-text face. With `text-fonts pdf` it is a standard PDF font
/// (named, not embedded; `pdf_family` is the family pango measures it
/// with). With `text-fonts system` it is the system's default font for a
/// generic family, which poppler embeds in full when the PDF is saved.
pub const FontFace = struct {
    pdf: [:0]const u8,
    pdf_family: [:0]const u8,
    generic: [:0]const u8,
    bold: bool,
    label: []const u8,
};
pub const text_fonts = [_]FontFace{
    .{ .pdf = "Helvetica", .pdf_family = "Helvetica", .generic = "sans-serif", .bold = false, .label = "Sans" },
    .{ .pdf = "Helvetica-Bold", .pdf_family = "Helvetica", .generic = "sans-serif", .bold = true, .label = "Sans Bold" },
    .{ .pdf = "Times-Roman", .pdf_family = "Times", .generic = "serif", .bold = false, .label = "Serif" },
    .{ .pdf = "Courier", .pdf_family = "Courier", .generic = "monospace", .bold = false, .label = "Mono" },
};

fn systemFonts() bool {
    return settings.text_fonts == .system;
}

var family_buf: [text_fonts.len][128]u8 = undefined;
var family_names: [text_fonts.len]?[:0]const u8 = @splat(null);

/// Installed family that fontconfig picks for face `k` (looked up once).
pub fn fontFamily(k: usize) [:0]const u8 {
    if (family_names[k]) |name| return name;
    const f = text_fonts[k];
    const name = resolveFamily(f, &family_buf[k]) orelse f.generic;
    family_names[k] = name;
    return name;
}

fn resolveFamily(f: FontFace, buf: []u8) ?[:0]const u8 {
    const map = c.pango_cairo_font_map_get_default() orelse return null;
    const ctx = c.pango_font_map_create_context(map) orelse return null;
    defer c.g_object_unref(ctx);
    const want = c.pango_font_description_from_string(f.generic.ptr) orelse return null;
    defer c.pango_font_description_free(want);
    c.pango_font_description_set_weight(want, if (f.bold) c.PANGO_WEIGHT_BOLD else c.PANGO_WEIGHT_NORMAL);
    const font = c.pango_font_map_load_font(map, ctx, want) orelse return null;
    defer c.g_object_unref(font);
    const got = c.pango_font_describe(font) orelse return null;
    defer c.pango_font_description_free(got);
    const family = c.pango_font_description_get_family(got) orelse return null;
    return std.fmt.bufPrintSentinel(buf, "{s}", .{std.mem.span(family)}, 0) catch null;
}
pub const text_colors = config.text_colors;
pub const text_size_min = config.text_size_min;
pub const text_size_max = config.text_size_max;
/// Free text wraps at this width (points).
pub const free_text_max_w: f64 = 300;

pub const TextStyle = struct {
    font: usize = 0,
    size: f64 = 12,
    color: [3]u8 = text_colors[0],

    pub fn face(st: TextStyle) FontFace {
        return text_fonts[@min(st.font, text_fonts.len - 1)];
    }

    /// Family pango draws the face with.
    pub fn family(st: TextStyle) [:0]const u8 {
        const k = @min(st.font, text_fonts.len - 1);
        return if (systemFonts()) fontFamily(k) else text_fonts[k].pdf_family;
    }

    /// Pango description of the face at `scale` pixels per point.
    pub fn pangoFont(st: TextStyle, scale: f64) ?*c.PangoFontDescription {
        const fd = c.pango_font_description_new() orelse return null;
        c.pango_font_description_set_family(fd, st.family().ptr);
        c.pango_font_description_set_weight(fd, if (st.face().bold) c.PANGO_WEIGHT_BOLD else c.PANGO_WEIGHT_NORMAL);
        c.pango_font_description_set_absolute_size(fd, st.size * scale * c.PANGO_SCALE);
        return fd;
    }
};

/// Box (points) that fits `text` as poppler lays it out: wrapped at
/// `free_text_max_w`, one font size per line.
pub fn textBox(st: TextStyle, text: []const u8) layout.Size {
    const fallback: layout.Size = .{ .w = free_text_max_w, .h = st.size * 1.4 };
    const ctx = c.pango_font_map_create_context(c.pango_cairo_font_map_get_default()) orelse return fallback;
    defer c.g_object_unref(ctx);
    c.pango_cairo_context_set_resolution(ctx, 72);
    const lay = c.pango_layout_new(ctx) orelse return fallback;
    defer c.g_object_unref(lay);
    const fd = st.pangoFont(1) orelse return fallback;
    defer c.pango_font_description_free(fd);
    c.pango_layout_set_font_description(lay, fd);
    c.pango_layout_set_width(lay, @intFromFloat((free_text_max_w - 6) * c.PANGO_SCALE));
    c.pango_layout_set_wrap(lay, c.PANGO_WRAP_WORD_CHAR);
    c.pango_layout_set_text(lay, text.ptr, @intCast(text.len));
    var ink: c.PangoRectangle = undefined;
    var logical: c.PangoRectangle = undefined;
    c.pango_layout_get_pixel_extents(lay, &ink, &logical);
    const lines: f64 = @floatFromInt(@max(1, c.pango_layout_get_line_count(lay)));
    return .{
        .w = @min(free_text_max_w, @as(f64, @floatFromInt(logical.width)) + 6),
        .h = lines * st.size + st.size * 0.45 + 2,
    };
}

fn toPopplerColor(rgb: [3]u8) c.PopplerColor {
    return .{ .red = @as(u16, rgb[0]) * 257, .green = @as(u16, rgb[1]) * 257, .blue = @as(u16, rgb[2]) * 257 };
}

/// A poppler ink path from `pts` in PDF points. Poppler takes the points.
fn newPath(pts: []const [2]f64) ?*c.PopplerPath {
    const n = @max(pts.len, 1);
    const raw: [*]c.PopplerPoint = @ptrCast(@alignCast(c.g_malloc_n(n, @sizeOf(c.PopplerPoint)) orelse return null));
    for (pts, 0..) |p, k| raw[k] = .{ .x = p[0], .y = p[1] };
    return c.poppler_path_new_from_array(raw, pts.len);
}

/// The ink list of `obj` in PDF points, allocated in `a`.
fn inkList(a: std.mem.Allocator, obj: *c.PopplerAnnot) ![]const []const [2]f64 {
    var n: usize = 0;
    const list = c.poppler_annot_ink_get_ink_list(@ptrCast(obj), &n);
    if (list == null) return &.{};
    defer {
        for (list[0..n]) |p| c.poppler_path_free(p);
        c.g_free(@ptrCast(list));
    }
    const out = try a.alloc([]const [2]f64, n);
    for (list[0..n], out) |path, *o| {
        var k: usize = 0;
        const pts = c.poppler_path_get_points(path, &k);
        const dst = try a.alloc([2]f64, k);
        for (dst, 0..) |*d, j| d.* = .{ pts[j].x, pts[j].y };
        o.* = dst;
    }
    return out;
}

fn borderWidth(obj: *c.PopplerAnnot) f64 {
    var w: f64 = 1;
    if (c.poppler_annot_get_border_width(obj, &w) == 0) return 1;
    return w;
}

fn interiorColor(obj: *c.PopplerAnnot) ?[3]u8 {
    const pc = switch (c.poppler_annot_get_annot_type(obj)) {
        c.POPPLER_ANNOT_SQUARE => c.poppler_annot_square_get_interior_color(@ptrCast(obj)),
        c.POPPLER_ANNOT_CIRCLE => c.poppler_annot_circle_get_interior_color(@ptrCast(obj)),
        else => return null,
    };
    if (pc == null) return null;
    defer c.g_free(pc);
    return fromPopplerColor(pc.*);
}

fn setInterior(obj: *c.PopplerAnnot, rgb: [3]u8) void {
    var pc = toPopplerColor(rgb);
    switch (c.poppler_annot_get_annot_type(obj)) {
        c.POPPLER_ANNOT_SQUARE => c.poppler_annot_square_set_interior_color(@ptrCast(obj), &pc),
        c.POPPLER_ANNOT_CIRCLE => c.poppler_annot_circle_set_interior_color(@ptrCast(obj), &pc),
        else => {},
    }
}

fn fromPopplerColor(pc: c.PopplerColor) [3]u8 {
    return .{ @intCast(pc.red >> 8), @intCast(pc.green >> 8), @intCast(pc.blue >> 8) };
}

fn freeTextStyle(obj: *c.PopplerAnnot) TextStyle {
    var st: TextStyle = .{};
    const ft: *c.PopplerAnnotFreeText = @ptrCast(obj);
    if (c.poppler_annot_free_text_get_font_desc(ft)) |fd| {
        defer c.poppler_font_description_free(fd);
        if (fd.*.font_name != null) {
            const name = std.mem.span(fd.*.font_name);
            const bold = fd.*.weight >= c.POPPLER_WEIGHT_SEMIBOLD;
            for (text_fonts, 0..) |f, k| if (std.mem.eql(u8, f.pdf, name)) {
                st.font = k;
                break;
            } else for (text_fonts, 0..) |g, j| if (g.bold == bold and std.mem.eql(u8, fontFamily(j), name)) {
                st.font = j;
                break;
            };
        }
        if (fd.*.size_pt > 0) st.size = fd.*.size_pt;
    }
    if (c.poppler_annot_free_text_get_font_color(ft)) |pc| {
        defer c.g_free(pc);
        st.color = fromPopplerColor(pc.*);
    }
    return st;
}

fn applyStyle(obj: *c.PopplerAnnot, st: TextStyle) void {
    const ft: *c.PopplerAnnotFreeText = @ptrCast(obj);
    const system = systemFonts();
    const fd = c.poppler_font_description_new(if (system) st.family().ptr else st.face().pdf.ptr);
    defer c.poppler_font_description_free(fd);
    fd.*.size_pt = st.size;
    if (system) fd.*.weight = if (st.face().bold) c.POPPLER_WEIGHT_BOLD else c.POPPLER_WEIGHT_NORMAL;
    c.poppler_annot_free_text_set_font_desc(ft, fd);
    var pc = toPopplerColor(st.color);
    c.poppler_annot_free_text_set_font_color(ft, &pc);
    c.poppler_annot_set_border_width(obj, 0);
}

fn sameCase(cp: u21) u21 {
    return cp;
}

fn lowerCase(cp: u21) u21 {
    return std.math.cast(u21, c.g_unichar_tolower(cp)) orelse cp;
}

/// Whether `file` starts with a DjVu header ("AT&TFORM", a length, "DJV").
fn isDjvu(file: anytype) bool {
    const in = c.g_file_read(file, null, null);
    if (in == null) return false;
    defer c.g_object_unref(in);
    var head: [16]u8 = undefined;
    var n: usize = 0;
    if (c.g_input_stream_read_all(@ptrCast(in), &head, head.len, &n, null, null) == 0 or n < head.len) return false;
    return std.mem.eql(u8, head[0..8], "AT&TFORM") and std.mem.eql(u8, head[12..15], "DJV");
}

/// Opens the local file behind `file` with djvulibre.
fn openDjvu(gpa: std.mem.Allocator, file: anytype, err_buf: []u8) !djvu.File {
    const p = c.g_file_get_path(file);
    defer c.g_free(p);
    if (p == null) {
        _ = std.fmt.bufPrint(err_buf, "DjVu files must be local\x00", .{}) catch {};
        return error.OpenFailed;
    }
    return djvu.File.open(gpa, p, err_buf);
}

/// A poppler document of blank pages sized like `dj`'s.
fn blankDoc(gpa: std.mem.Allocator, dj: *const djvu.File, gerr: *[*c]c.GError) !?*c.PopplerDocument {
    const sizes = try gpa.alloc(layout.Size, dj.pages.len);
    defer gpa.free(sizes);
    for (sizes, 0..) |*s, i| s.* = dj.size(i);
    const pdf = try pdfgen.blank(gpa, sizes);
    defer gpa.free(pdf);
    const bytes = c.g_bytes_new(pdf.ptr, pdf.len);
    defer c.g_bytes_unref(bytes);
    return c.poppler_document_new_from_bytes(bytes, null, gerr);
}

/// Mirror of `struct _PopplerDest`; translate-c makes it opaque because of
/// its trailing bitfields (`change_left:1, change_top:1, change_zoom:1`).
const Dest = extern struct {
    type: c_uint,
    page_num: c_int,
    left: f64,
    bottom: f64,
    right: f64,
    top: f64,
    zoom: f64,
    named_dest: [*c]u8,
    flags: c_uint,
};

pub const Document = struct {
    gpa: std.mem.Allocator,
    doc: *c.PopplerDocument,
    pages: []*c.PopplerPage,
    sizes: []layout.Size,
    path: [:0]u8,
    title: [:0]u8,
    outline: []OutlineEntry,
    /// The DjVu file whose pages are shown, or null for a PDF. `doc` then
    /// has blank pages of the same sizes, which hold the annotations.
    djvu: ?djvu.File = null,
    /// What the document was opened with, for opening its next version.
    password: ?[:0]u8 = null,

    /// Fails with `error.Encrypted` when `password` is missing or wrong.
    pub fn open(gpa: std.mem.Allocator, path: [*:0]const u8, password: ?[]const u8, err_buf: []u8) !Document {
        const file = c.g_file_new_for_commandline_arg(path);
        defer c.g_object_unref(file);
        var gerr: [*c]c.GError = null;
        const password_z = if (password) |p| try gpa.dupeSentinel(u8, p, 0) else null;
        errdefer freePassword(gpa, password_z);
        const arg = if (password) |p| try popplerPassword(gpa, p) else null;
        defer freePassword(gpa, arg);
        // A DjVu file opens as a blank PDF of the same page sizes, which
        // holds the annotations; its pages are drawn from the DjVu file.
        var dj: ?djvu.File = null;
        errdefer if (dj) |*d| d.deinit(gpa);
        const opened = if (isDjvu(file)) blk: {
            dj = try openDjvu(gpa, file, err_buf);
            break :blk try blankDoc(gpa, &dj.?, &gerr);
        } else c.poppler_document_new_from_gfile(file, if (arg) |p| p.ptr else null, null, &gerr);
        const doc = opened orelse {
            const encrypted = c.g_error_matches(gerr, c.poppler_error_quark(), c.POPPLER_ERROR_ENCRYPTED) != 0;
            const msg: []const u8 = if (gerr) |e| std.mem.span(e.*.message) else "unknown error";
            _ = std.fmt.bufPrint(err_buf, "{s}\x00", .{msg}) catch {};
            if (gerr) |e| c.g_error_free(e);
            return if (encrypted) error.Encrypted else error.OpenFailed;
        };
        errdefer c.g_object_unref(doc);

        const n: usize = @intCast(@max(0, c.poppler_document_get_n_pages(doc)));
        if (n == 0) {
            _ = std.fmt.bufPrint(err_buf, "document has no pages\x00", .{}) catch {};
            return error.OpenFailed;
        }
        const pages = try gpa.alloc(*c.PopplerPage, n);
        errdefer gpa.free(pages);
        const sizes = try gpa.alloc(layout.Size, n);
        errdefer gpa.free(sizes);
        var got: usize = 0;
        errdefer for (pages[0..got]) |p| c.g_object_unref(p);
        for (0..n) |i| {
            const p = c.poppler_document_get_page(doc, @intCast(i)) orelse return error.OpenFailed;
            pages[i] = p;
            got += 1;
            c.poppler_page_get_size(p, &sizes[i].w, &sizes[i].h);
        }

        const gpath = c.g_file_get_path(file);
        defer c.g_free(gpath);
        const path_z = try gpa.dupeSentinel(u8, if (gpath != null) std.mem.span(gpath) else std.mem.span(path), 0);
        errdefer gpa.free(path_z);

        const meta_title = c.poppler_document_get_title(doc);
        defer c.g_free(meta_title);
        const title_src: []const u8 = if (meta_title != null and std.mem.trim(u8, std.mem.span(meta_title), " ").len > 0)
            std.mem.span(meta_title)
        else
            std.fs.path.basename(path_z);
        const title = try gpa.dupeSentinel(u8, title_src, 0);
        errdefer gpa.free(title);

        var self: Document = .{
            .gpa = gpa,
            .doc = doc,
            .pages = pages,
            .sizes = sizes,
            .path = path_z,
            .title = title,
            .outline = &.{},
            .djvu = dj,
            .password = password_z,
        };
        self.outline = (if (self.djvu) |*d| d.outline(gpa) else self.loadOutline()) catch &.{};
        return self;
    }

    pub fn deinit(self: *Document) void {
        for (self.outline) |e| {
            self.gpa.free(e.title);
            if (e.target) |t| t.deinit(self.gpa);
        }
        self.gpa.free(self.outline);
        for (self.pages) |p| c.g_object_unref(p);
        c.g_object_unref(self.doc);
        if (self.djvu) |*d| d.deinit(self.gpa);
        self.gpa.free(self.pages);
        self.gpa.free(self.sizes);
        self.gpa.free(self.path);
        self.gpa.free(self.title);
        freePassword(self.gpa, self.password);
    }

    /// Renders page `i` at `scale` device pixels per point, in its own
    /// colors. Highlights are left out unless `highlights` is set: the
    /// viewer draws them over the page itself (see `Annot.quads`). Caller
    /// owns the surface.
    pub fn render(self: *Document, i: usize, scale: f64, highlights: bool) ?*c.cairo_surface_t {
        const s = self.sizes[i];
        const w: c_int = @intFromFloat(@max(1, @ceil(s.w * scale)));
        const h: c_int = @intFromFloat(@max(1, @ceil(s.h * scale)));
        const surf = c.cairo_image_surface_create(c.CAIRO_FORMAT_ARGB32, w, h) orelse return null;
        if (c.cairo_surface_status(surf) != c.CAIRO_STATUS_SUCCESS) {
            c.cairo_surface_destroy(surf);
            return null;
        }
        const cr = c.cairo_create(surf);
        c.cairo_set_source_rgb(cr, 1, 1, 1);
        defer c.cairo_destroy(cr);
        c.cairo_paint(cr);
        if (self.djvu) |*d| {
            c.cairo_surface_flush(surf);
            if (d.render(i, c.cairo_image_surface_get_data(surf), w, h, c.cairo_image_surface_get_stride(surf))) c.cairo_surface_mark_dirty(surf);
        }
        c.cairo_scale(cr, scale, scale);
        // Poppler draws highlights with rounded ends; they are drawn
        // square-ended here or by the viewer instead.
        c.poppler_page_render_full(self.pages[i], cr, 0, render_flags);
        if (highlights) self.drawHighlights(i, cr);
        c.cairo_surface_flush(surf);
        return surf;
    }

    /// Draws page `i` with its annotations onto a printer's `cr` (in points).
    pub fn print(self: *Document, i: usize, cr: *c.cairo_t) void {
        if (self.djvu != null) {
            const scale: f64 = 300.0 / 72.0;
            const surf = self.render(i, scale, true) orelse return;
            defer c.cairo_surface_destroy(surf);
            c.cairo_scale(cr, 1 / scale, 1 / scale);
            c.cairo_set_source_surface(cr, surf, 0, 0);
            return c.cairo_paint(cr);
        }
        // Poppler prints only annotations that have the print flag, which its
        // own new ones lack. Set it on all comments and marks for the moment.
        const mapping = c.poppler_page_get_annot_mapping(self.pages[i]);
        defer c.poppler_page_free_annot_mapping(mapping);
        var flagged: std.ArrayList(*c.PopplerAnnot) = .empty;
        defer flagged.deinit(self.gpa);
        var marked = false;
        defer for (flagged.items) |obj| c.poppler_annot_set_flags(obj, c.poppler_annot_get_flags(obj) & ~@as(c.PopplerAnnotFlag, c.POPPLER_ANNOT_FLAG_PRINT));
        var node = mapping;
        while (node != null) : (node = node.*.next) {
            const m: *c.PopplerAnnotMapping = @ptrCast(@alignCast(node.*.data));
            const obj: *c.PopplerAnnot = m.annot orelse continue;
            if (c.g_type_check_instance_is_a(@ptrCast(@alignCast(obj)), c.poppler_annot_markup_get_type()) == 0) continue;
            marked = true;
            const flags = c.poppler_annot_get_flags(obj);
            if (flags & c.POPPLER_ANNOT_FLAG_PRINT != 0) continue;
            flagged.append(self.gpa, obj) catch break;
            c.poppler_annot_set_flags(obj, flags | c.POPPLER_ANNOT_FLAG_PRINT);
        }
        if (marked) {
            // At some positions on the paper, cairo prints the text under an
            // underline twice and drops the line. Recorded first, it does not.
            const size = self.sizes[i];
            const rec = c.cairo_recording_surface_create(c.CAIRO_CONTENT_COLOR_ALPHA, &.{ .x = 0, .y = 0, .width = size.w, .height = size.h });
            defer c.cairo_surface_destroy(rec);
            const rec_cr = c.cairo_create(rec);
            c.poppler_page_render_full(self.pages[i], rec_cr, 1, render_flags);
            c.cairo_destroy(rec_cr);
            c.cairo_set_source_surface(cr, rec, 0, 0);
            c.cairo_paint(cr);
        } else c.poppler_page_render_full(self.pages[i], cr, 1, render_flags);
        self.drawHighlights(i, cr);
    }

    const render_flags: c.PopplerRenderAnnotsFlags = c.POPPLER_RENDER_ANNOTS_ALL & ~@as(c.PopplerRenderAnnotsFlags, c.POPPLER_RENDER_ANNOTS_HIGHLIGHT);

    /// Paints page `i`'s highlight annotations onto `cr` (in points): one
    /// rectangle per quadrilateral, multiplied with the page so text stays
    /// dark. Overlapping rectangles of one annotation are filled once.
    fn drawHighlights(self: *Document, i: usize, cr: ?*c.cairo_t) void {
        const h = self.sizes[i].h;
        const mapping = c.poppler_page_get_annot_mapping(self.pages[i]);
        defer c.poppler_page_free_annot_mapping(mapping);
        c.cairo_save(cr);
        defer c.cairo_restore(cr);
        c.cairo_set_operator(cr, c.CAIRO_OPERATOR_MULTIPLY);
        c.cairo_set_fill_rule(cr, c.CAIRO_FILL_RULE_WINDING);
        var node = mapping;
        while (node != null) : (node = node.*.next) {
            const m: *c.PopplerAnnotMapping = @ptrCast(@alignCast(node.*.data));
            const obj = m.annot orelse continue;
            if (c.poppler_annot_get_annot_type(obj) != c.POPPLER_ANNOT_HIGHLIGHT) continue;
            if (c.poppler_annot_get_flags(obj) & c.POPPLER_ANNOT_FLAG_HIDDEN != 0) continue;
            const quads = c.poppler_annot_text_markup_get_quadrilaterals(@ptrCast(obj));
            if (quads == null) continue;
            defer _ = c.g_array_free(quads, 1);
            const q: [*]c.PopplerQuadrilateral = @ptrCast(@alignCast(quads.*.data));
            c.cairo_new_path(cr);
            for (q[0..quads.*.len]) |quad| {
                const xs = [_]f64{ quad.p1.x, quad.p2.x, quad.p3.x, quad.p4.x };
                const ys = [_]f64{ quad.p1.y, quad.p2.y, quad.p3.y, quad.p4.y };
                const x1 = @min(@min(xs[0], xs[1]), @min(xs[2], xs[3]));
                const x2 = @max(@max(xs[0], xs[1]), @max(xs[2], xs[3]));
                const y1 = h - @max(@max(ys[0], ys[1]), @max(ys[2], ys[3]));
                const y2 = h - @min(@min(ys[0], ys[1]), @min(ys[2], ys[3]));
                c.cairo_rectangle(cr, x1, y1, x2 - x1, y2 - y1);
            }
            const pc = c.poppler_annot_get_color(obj);
            const rgb = if (pc != null) fromPopplerColor(pc.*) else settings.highlight_color;
            c.g_free(pc);
            const alpha = std.math.clamp(c.poppler_annot_markup_get_opacity(@ptrCast(obj)), 0, 1);
            c.cairo_set_source_rgba(cr, @as(f64, @floatFromInt(rgb[0])) / 255, @as(f64, @floatFromInt(rgb[1])) / 255, @as(f64, @floatFromInt(rgb[2])) / 255, alpha);
            c.cairo_fill(cr);
        }
    }

    /// Converts a Poppler rectangle (origin bottom-left) to a top-left rect in points.
    fn flip(self: *Document, i: usize, r: c.PopplerRectangle) layout.Rect {
        const h = self.sizes[i].h;
        const y1 = @min(r.y1, r.y2);
        const y2 = @max(r.y1, r.y2);
        return .{ .x = @min(r.x1, r.x2), .y = h - y2, .w = @abs(r.x2 - r.x1), .h = y2 - y1 };
    }

    pub fn search(self: *Document, i: usize, query: [*:0]const u8, case_sensitive: bool, out: *std.ArrayList(Match)) !void {
        if (self.djvu != null) {
            var pt = try self.pageText(i);
            defer pt.deinit(self.gpa);
            var hits: std.ArrayList(text_mod.PageText.Hit) = .empty;
            defer hits.deinit(self.gpa);
            try pt.find(self.gpa, std.mem.span(query), if (case_sensitive) sameCase else lowerCase, &hits);
            for (hits.items) |h| try out.append(self.gpa, .{ .page = i, .rect = h.rect, .rest = h.rest });
            return;
        }
        // Finds phrases on two lines, and words hyphenated at the end of a line.
        var flags: c.PopplerFindFlags = c.POPPLER_FIND_MULTILINE;
        if (case_sensitive) flags |= c.POPPLER_FIND_CASE_SENSITIVE;
        // A page object keeps its text, which adds up in a long document.
        const page = c.poppler_document_get_page(self.doc, @intCast(i)) orelse return error.NoSuchPage;
        defer c.g_object_unref(page);
        const list = c.poppler_page_find_text_with_options(page, query, flags);
        defer c.g_list_free_full(list, @ptrCast(&c.poppler_rectangle_free));
        var it = list;
        var continued = false;
        while (it != null) : (it = it.*.next) {
            const r: *c.PopplerRectangle = @ptrCast(@alignCast(it.*.data));
            const rect = self.flip(i, r.*);
            if (continued) out.items[out.items.len - 1].rest = rect else try out.append(self.gpa, .{ .page = i, .rect = rect });
            continued = c.poppler_rectangle_find_get_match_continued(r) != 0;
        }
    }

    /// Appends the resolvable links on page `i`.
    pub fn links(self: *Document, i: usize, out: *std.ArrayList(Link)) !void {
        const list = c.poppler_page_get_link_mapping(self.pages[i]);
        defer c.poppler_page_free_link_mapping(list);
        var it = list;
        while (it != null) : (it = it.*.next) {
            const m: *c.PopplerLinkMapping = @ptrCast(@alignCast(it.*.data));
            const target = (try self.resolve(m.action)) orelse continue;
            errdefer target.deinit(self.gpa);
            try out.append(self.gpa, .{ .page = i, .rect = self.flip(i, m.area), .target = target });
        }
    }

    /// Resolve only the link under the pointer, in top-left page points.
    pub fn linkAt(self: *Document, i: usize, x: f64, y: f64) ?Link {
        const list = c.poppler_page_get_link_mapping(self.pages[i]);
        defer c.poppler_page_free_link_mapping(list);
        var it = list;
        while (it != null) : (it = it.*.next) {
            const m: *c.PopplerLinkMapping = @ptrCast(@alignCast(it.*.data));
            const rect = self.flip(i, m.area);
            if (!rect.contains(x, y)) continue;
            const target = (self.resolve(m.action) catch return null) orelse continue;
            return .{ .page = i, .rect = rect, .target = target };
        }
        return null;
    }

    pub fn resolve(self: *Document, action: [*c]c.PopplerAction) !?Target {
        if (action == null) return null;
        const a = action.*;
        switch (a.type) {
            c.POPPLER_ACTION_GOTO_DEST => return self.resolveDest(a.goto_dest.dest),
            c.POPPLER_ACTION_URI => {
                if (a.uri.uri == null) return null;
                return .{ .uri = try self.gpa.dupeSentinel(u8, std.mem.span(a.uri.uri), 0) };
            },
            else => return null,
        }
    }

    fn resolveDest(self: *Document, dest_opt: ?*c.PopplerDest) ?Target {
        const raw = dest_opt orelse return null;
        var d: *Dest = @ptrCast(@alignCast(raw));
        var owned: ?*c.PopplerDest = null;
        defer if (owned) |o| c.poppler_dest_free(o);
        if (d.type == c.POPPLER_DEST_NAMED) {
            owned = c.poppler_document_find_dest(self.doc, d.named_dest) orelse return null;
            d = @ptrCast(@alignCast(owned.?));
        }
        if (d.page_num < 1 or d.page_num > self.pages.len) return null;
        const idx: usize = @intCast(d.page_num - 1);
        const change_top = (d.flags & 0b10) != 0;
        const has_top = change_top and (d.type == c.POPPLER_DEST_XYZ or d.type == c.POPPLER_DEST_FITH or d.type == c.POPPLER_DEST_FITBH);
        const change_left = (d.flags & 0b01) != 0;
        const has_left = change_left and (d.type == c.POPPLER_DEST_XYZ or d.type == c.POPPLER_DEST_FITV or d.type == c.POPPLER_DEST_FITBV);
        return .{ .page = .{
            .index = idx,
            .top = if (has_top) @max(0, self.sizes[idx].h - d.top) else null,
            .left = if (has_left) @max(0, d.left) else null,
        } };
    }

    fn loadOutline(self: *Document) ![]OutlineEntry {
        var list: std.ArrayList(OutlineEntry) = .empty;
        errdefer {
            for (list.items) |e| {
                self.gpa.free(e.title);
                if (e.target) |t| t.deinit(self.gpa);
            }
            list.deinit(self.gpa);
        }
        const iter = c.poppler_index_iter_new(self.doc) orelse return &.{};
        defer c.poppler_index_iter_free(iter);
        try self.walkOutline(iter, 0, &list);
        return list.toOwnedSlice(self.gpa);
    }

    fn walkOutline(self: *Document, iter: *c.PopplerIndexIter, depth: u16, list: *std.ArrayList(OutlineEntry)) !void {
        while (true) {
            const action = c.poppler_index_iter_get_action(iter);
            defer c.poppler_action_free(action);
            if (action != null and action.*.any.title != null) {
                const title = try self.gpa.dupeSentinel(u8, std.mem.span(action.*.any.title), 0);
                errdefer self.gpa.free(title);
                const target = try self.resolve(action);
                try list.append(self.gpa, .{ .title = title, .depth = depth, .target = target });
            }
            if (c.poppler_index_iter_get_child(iter)) |child| {
                defer c.poppler_index_iter_free(child);
                if (depth < 16) try self.walkOutline(child, depth + 1, list);
            }
            if (c.poppler_index_iter_next(iter) == 0) break;
        }
    }

    /// Appends the user-visible annotations of page `i` in reading order.
    pub fn annots(self: *Document, i: usize, out: *std.ArrayList(Annot)) !void {
        const list = c.poppler_page_get_annot_mapping(self.pages[i]);
        defer c.poppler_page_free_annot_mapping(list);
        const start = out.items.len;
        var page_text: ?text_mod.PageText = null;
        defer if (page_text) |*pt| pt.deinit(self.gpa);
        var it = list;
        while (it != null) : (it = it.*.next) {
            const m: *c.PopplerAnnotMapping = @ptrCast(@alignCast(it.*.data));
            const obj: *c.PopplerAnnot = m.annot orelse continue;
            const kind = annotKind(c.poppler_annot_get_annot_type(obj)) orelse continue;
            const raw = c.poppler_annot_get_contents(obj);
            defer c.g_free(raw);
            const contents = try dupeTrimmed(self.gpa, raw);
            errdefer self.gpa.free(contents);
            if (page_text == null) {
                var pt = try self.pageText(i);
                defer pt.deinit(self.gpa);
                page_text = try columns.readingOrder(self.gpa, pt);
            }
            const rect = self.flip(i, m.area);
            const marked: []layout.Rect = if (kind.isMarkup()) try self.quadRects(i, obj) else &.{};
            defer if (kind != .highlight and marked.len > 0) self.gpa.free(marked);
            errdefer if (kind == .highlight and marked.len > 0) self.gpa.free(marked);
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(self.gpa);
            const at = try page_text.?.coveredText(self.gpa, marked, &buf) orelse
                page_text.?.nearest(rect.x + rect.w / 2, rect.y) orelse 0;
            const text = try self.gpa.dupeSentinel(u8, buf.items, 0);
            errdefer self.gpa.free(text);
            var color: ?[3]u8 = null;
            if (c.poppler_annot_get_color(obj)) |pc| {
                defer c.g_free(pc);
                color = fromPopplerColor(pc.*);
            }
            const style: ?TextStyle = if (kind == .free_text) freeTextStyle(obj) else null;
            if (style) |st| color = st.color;
            try out.append(self.gpa, .{
                .page = i,
                .rect = rect,
                .kind = kind,
                .obj = @ptrCast(c.g_object_ref(obj)),
                .contents = contents,
                .text = text,
                .at = at,
                .color = color,
                .style = style,
                .quads = if (kind == .highlight) marked else &.{},
                .opacity = if (kind.isMarkup()) std.math.clamp(c.poppler_annot_markup_get_opacity(@ptrCast(obj)), 0, 1) else 1,
                .hidden = c.poppler_annot_get_flags(obj) & c.POPPLER_ANNOT_FLAG_HIDDEN != 0,
            });
        }
        const S = struct {
            fn lessThan(_: void, a: Annot, b: Annot) bool {
                if (a.at != b.at) return a.at < b.at;
                if (@abs(a.rect.y - b.rect.y) > 2) return a.rect.y < b.rect.y;
                return a.rect.x < b.rect.x;
            }
        };
        std.mem.sort(Annot, out.items[start..], {}, S.lessThan);
        // Highlights saved with overlapping lines (by older zpdf builds or
        // other apps) are drawn so neighboring lines meet instead.
        const added = out.items[start..];
        for (added, 0..) |*a, ai| if (a.kind == .highlight) {
            for (a.quads, 0..) |*q, qi| {
                for (added[ai..], ai..) |*b, bi| if (b.kind == .highlight) {
                    const from = if (bi == ai) qi + 1 else 0;
                    for (b.quads[from..]) |*r| text_mod.separate(q, r);
                };
            }
        };
    }

    /// The bounding rectangles of a text-markup annotation's
    /// quadrilaterals, top-left in points.
    fn quadRects(self: *Document, i: usize, obj: *c.PopplerAnnot) ![]layout.Rect {
        const h = self.sizes[i].h;
        const quads = c.poppler_annot_text_markup_get_quadrilaterals(@ptrCast(obj));
        if (quads == null) return &.{};
        defer _ = c.g_array_free(quads, 1);
        const q: [*]c.PopplerQuadrilateral = @ptrCast(@alignCast(quads.*.data));
        const out = try self.gpa.alloc(layout.Rect, quads.*.len);
        for (q[0..quads.*.len], out) |quad, *r| {
            const xs = [_]f64{ quad.p1.x, quad.p2.x, quad.p3.x, quad.p4.x };
            const ys = [_]f64{ quad.p1.y, quad.p2.y, quad.p3.y, quad.p4.y };
            const x1 = @min(@min(xs[0], xs[1]), @min(xs[2], xs[3]));
            const x2 = @max(@max(xs[0], xs[1]), @max(xs[2], xs[3]));
            const y1 = h - @max(@max(ys[0], ys[1]), @max(ys[2], ys[3]));
            const y2 = h - @min(@min(ys[0], ys[1]), @min(ys[2], ys[3]));
            r.* = .{ .x = x1, .y = y1, .w = x2 - x1, .h = y2 - y1 };
        }
        return out;
    }

    /// Glyph boxes of page `i` (top-left points).
    pub fn pageText(self: *Document, i: usize) !text_mod.PageText {
        if (self.djvu) |*d| return text_mod.PageText.init(self.gpa, try d.pageText(self.gpa, i));
        // A page object keeps its text, which adds up in a long document.
        const page = c.poppler_document_get_page(self.doc, @intCast(i)) orelse return error.NoSuchPage;
        defer c.g_object_unref(page);
        const raw = c.poppler_page_get_text(page);
        defer c.g_free(raw);
        var rects: [*c]c.PopplerRectangle = null;
        var n: c.guint = 0;
        const ok = c.poppler_page_get_text_layout(page, &rects, &n) != 0;
        defer c.g_free(rects);
        var chars: std.ArrayList(text_mod.Char) = .empty;
        errdefer chars.deinit(self.gpa);
        if (ok and raw != null) {
            try chars.ensureTotalCapacity(self.gpa, n);
            const view = std.unicode.Utf8View.init(std.mem.span(raw)) catch return text_mod.PageText.init(self.gpa, try chars.toOwnedSlice(self.gpa));
            var it = view.iterator();
            var k: usize = 0;
            while (it.nextCodepoint()) |cp| : (k += 1) {
                if (k >= n) break;
                const r = rects[k];
                chars.appendAssumeCapacity(.{
                    .cp = cp,
                    .rect = .{ .x = @min(r.x1, r.x2), .y = @min(r.y1, r.y2), .w = @abs(r.x2 - r.x1), .h = @abs(r.y2 - r.y1) },
                });
            }
        }
        return text_mod.PageText.init(self.gpa, try chars.toOwnedSlice(self.gpa));
    }

    fn setCommon(obj: *c.PopplerAnnot, color: [3]u8, contents: []const u8) void {
        var pc = toPopplerColor(color);
        c.poppler_annot_set_color(obj, &pc);
        if (contents.len > 0) setContentsRaw(obj, contents);
        setAuthor(obj);
    }

    fn setAuthor(obj: *c.PopplerAnnot) void {
        var buf: [130]u8 = undefined;
        if (settings.author().len > 0) {
            const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{settings.author()}, 0) catch return;
            return c.poppler_annot_markup_set_label(@ptrCast(obj), z.ptr);
        }
        const name = c.g_get_real_name();
        const user = if (name != null and std.mem.span(name).len > 0 and !std.mem.eql(u8, std.mem.span(name), "Unknown")) name else c.g_get_user_name();
        if (user != null) c.poppler_annot_markup_set_label(@ptrCast(obj), user);
    }

    fn setContentsRaw(obj: *c.PopplerAnnot, contents: []const u8) void {
        var buf: [4096]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{contents[0..@min(contents.len, buf.len - 1)]}, 0) catch return;
        c.poppler_annot_set_contents(obj, z.ptr);
    }

    /// Adds a text-markup annotation over `rects` (top-left points, one per
    /// line). The caller owns the returned reference.
    /// Adds a text markup over `rects` (top-left points) in `color`, or the
    /// kind's default color when null. The caller owns the returned reference.
    pub fn addMarkup(self: *Document, i: usize, kind: MarkupKind, rects: []const layout.Rect, color: ?[3]u8, contents: []const u8) !*c.PopplerAnnot {
        if (rects.len == 0) return error.EmptySelection;
        const h = self.sizes[i].h;
        const quads = c.g_array_sized_new(0, 0, @sizeOf(c.PopplerQuadrilateral), @intCast(rects.len));
        defer _ = c.g_array_free(quads, 1);
        var bx1: f64 = std.math.inf(f64);
        var by1: f64 = std.math.inf(f64);
        var bx2: f64 = -std.math.inf(f64);
        var by2: f64 = -std.math.inf(f64);
        for (rects) |r| {
            const top = h - r.y;
            const bottom = h - (r.y + r.h);
            const q: c.PopplerQuadrilateral = .{
                .p1 = .{ .x = r.x, .y = top },
                .p2 = .{ .x = r.x + r.w, .y = top },
                .p3 = .{ .x = r.x, .y = bottom },
                .p4 = .{ .x = r.x + r.w, .y = bottom },
            };
            _ = c.g_array_append_vals(quads, &q, 1);
            bx1 = @min(bx1, r.x);
            bx2 = @max(bx2, r.x + r.w);
            by1 = @min(by1, bottom);
            by2 = @max(by2, top);
        }
        var area: c.PopplerRectangle = .{ .x1 = bx1, .y1 = by1, .x2 = bx2, .y2 = by2 };
        const obj: *c.PopplerAnnot = switch (kind) {
            .highlight => c.poppler_annot_text_markup_new_highlight(self.doc, &area, quads),
            .underline => c.poppler_annot_text_markup_new_underline(self.doc, &area, quads),
            .strikeout => c.poppler_annot_text_markup_new_strikeout(self.doc, &area, quads),
        } orelse return error.AnnotFailed;
        setCommon(obj, color orelse switch (kind) {
            .highlight => settings.highlight_color,
            .underline => settings.underline_color,
            .strikeout => settings.strikeout_color,
        }, contents);
        c.poppler_page_add_annot(self.pages[i], obj);
        return obj;
    }

    /// Adds a sticky note whose icon's top-left corner is at (x, y) in top-left
    /// points. The caller owns the returned reference.
    pub fn addNote(self: *Document, i: usize, x: f64, y: f64, contents: []const u8) !*c.PopplerAnnot {
        const s = self.sizes[i];
        const size = 20.0;
        const nx = std.math.clamp(x, 0, @max(0, s.w - size));
        const ny = std.math.clamp(y, 0, @max(0, s.h - size));
        var area: c.PopplerRectangle = .{ .x1 = nx, .y1 = s.h - ny - size, .x2 = nx + size, .y2 = s.h - ny };
        const obj: *c.PopplerAnnot = c.poppler_annot_text_new(self.doc, &area) orelse return error.AnnotFailed;
        c.poppler_annot_text_set_icon(@ptrCast(obj), "Note");
        setCommon(obj, settings.note_color, contents);
        c.poppler_page_add_annot(self.pages[i], obj);
        return obj;
    }

    /// Adds an ink annotation: `paths` in top-left points, stroked at
    /// `width`. The caller owns the returned reference.
    pub fn addInk(self: *Document, i: usize, paths: []const []const [2]f64, width: f64, color: [3]u8) !*c.PopplerAnnot {
        if (paths.len == 0) return error.EmptyStroke;
        const h = self.sizes[i].h;
        var flipped: std.ArrayList([]const [2]f64) = .empty;
        defer {
            for (flipped.items) |p| self.gpa.free(p);
            flipped.deinit(self.gpa);
        }
        for (paths) |path| {
            const out = try self.gpa.alloc([2]f64, path.len);
            for (path, out) |p, *o| o.* = .{ p[0], h - p[1] };
            try flipped.append(self.gpa, out);
        }
        const obj = try self.newInk(i, flipped.items, width);
        var pc = toPopplerColor(color);
        c.poppler_annot_set_color(obj, &pc);
        setAuthor(obj);
        return obj;
    }

    /// An ink annotation on page `i` from `paths` in PDF points, added to the page.
    fn newInk(self: *Document, i: usize, paths: []const []const [2]f64, width: f64) !*c.PopplerAnnot {
        var b = [4]f64{ std.math.inf(f64), std.math.inf(f64), -std.math.inf(f64), -std.math.inf(f64) };
        for (paths) |path| for (path) |p| {
            b = .{ @min(b[0], p[0]), @min(b[1], p[1]), @max(b[2], p[0]), @max(b[3], p[1]) };
        };
        const m = width / 2 + 1;
        var area: c.PopplerRectangle = .{ .x1 = b[0] - m, .y1 = b[1] - m, .x2 = b[2] + m, .y2 = b[3] + m };
        const obj: *c.PopplerAnnot = c.poppler_annot_ink_new(self.doc, &area) orelse return error.AnnotFailed;
        errdefer c.g_object_unref(obj);
        c.poppler_annot_set_border_width(obj, width);
        // Poppler only accepts the ink list once the annotation is on a page.
        c.poppler_page_add_annot(self.pages[i], obj);
        const list = try self.gpa.alloc(?*c.PopplerPath, paths.len);
        defer self.gpa.free(list);
        var made: usize = 0;
        defer for (list[0..made]) |p| c.poppler_path_free(p);
        for (paths) |path| {
            list[made] = newPath(path) orelse return error.OutOfMemory;
            made += 1;
        }
        c.poppler_annot_ink_set_ink_list(@ptrCast(obj), @ptrCast(list.ptr), made);
        return obj;
    }

    /// Adds a rectangle or ellipse inside `r` (top-left points) whose outline
    /// is `width` wide; `fill` sets the interior. The caller owns the reference.
    pub fn addShape(self: *Document, i: usize, kind: ShapeKind, r: layout.Rect, width: f64, color: [3]u8, fill: ?[3]u8) !*c.PopplerAnnot {
        const h = self.sizes[i].h;
        var area: c.PopplerRectangle = .{ .x1 = r.x, .y1 = h - (r.y + r.h), .x2 = r.x + r.w, .y2 = h - r.y };
        const obj: *c.PopplerAnnot = switch (kind) {
            .rect => c.poppler_annot_square_new(self.doc, &area),
            .ellipse => c.poppler_annot_circle_new(self.doc, &area),
        } orelse return error.AnnotFailed;
        c.poppler_annot_set_border_width(obj, width);
        if (fill) |f| setInterior(obj, f);
        var pc = toPopplerColor(color);
        c.poppler_annot_set_color(obj, &pc);
        setAuthor(obj);
        c.poppler_page_add_annot(self.pages[i], obj);
        return obj;
    }

    /// Whether the circle at `q` (top-left points) with radius `r` touches
    /// the ink or shape `obj` on page `i`.
    pub fn hitsDrawing(self: *Document, i: usize, obj: *c.PopplerAnnot, q: [2]f64, r: f64) bool {
        const h = self.sizes[i].h;
        const w = borderWidth(obj);
        const ty = c.poppler_annot_get_annot_type(obj);
        if (ty == c.POPPLER_ANNOT_INK) {
            var arena: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena.deinit();
            const paths = inkList(arena.allocator(), obj) catch return false;
            return inkgeo.hitPaths(paths, w, .{ q[0], h - q[1] }, r);
        }
        var pr: c.PopplerRectangle = undefined;
        c.poppler_annot_get_rectangle(obj, &pr);
        const x1 = @min(pr.x1, pr.x2) + w / 2;
        const y1 = @min(pr.y1, pr.y2) + w / 2;
        const bw = @max(0, @abs(pr.x2 - pr.x1) - w);
        const bh = @max(0, @abs(pr.y2 - pr.y1) - w);
        const pq: [2]f64 = .{ q[0], h - q[1] };
        const filled = interiorColor(obj) != null;
        return switch (ty) {
            c.POPPLER_ANNOT_SQUARE => inkgeo.hitRect(x1, y1, bw, bh, w, filled, pq, r),
            c.POPPLER_ANNOT_CIRCLE => inkgeo.hitEllipse(x1, y1, bw, bh, w, filled, pq, r),
            else => false,
        };
    }

    /// PDF rectangle of the box with top-left (x, y) and size `sz`, kept on page `i`.
    fn boxArea(self: *Document, i: usize, x: f64, y: f64, sz: layout.Size) c.PopplerRectangle {
        const s = self.sizes[i];
        const nx = std.math.clamp(x, 0, @max(0, s.w - sz.w));
        const ny = std.math.clamp(y, 0, @max(0, s.h - sz.h));
        return .{ .x1 = nx, .y1 = s.h - ny - sz.h, .x2 = nx + sz.w, .y2 = s.h - ny };
    }

    /// Adds free text whose top-left corner is at (x, y) in top-left points.
    /// The caller owns the returned reference.
    pub fn addFreeText(self: *Document, i: usize, x: f64, y: f64, st: TextStyle, text: []const u8) !*c.PopplerAnnot {
        var area = self.boxArea(i, x, y, textBox(st, text));
        const obj: *c.PopplerAnnot = c.poppler_annot_free_text_new(self.doc, &area) orelse return error.AnnotFailed;
        applyStyle(obj, st);
        setContentsRaw(obj, text);
        setAuthor(obj);
        c.poppler_page_add_annot(self.pages[i], obj);
        return obj;
    }

    /// Restyles and rewrites free text, keeping its top-left corner.
    /// Recolors a markup, note or drawing; a filled shape's fill follows as a
    /// light tint. Free text is recolored through `updateFreeText`.
    pub fn setAnnotColor(_: *Document, a: Annot, rgb: [3]u8) void {
        var pc = toPopplerColor(rgb);
        c.poppler_annot_set_color(a.obj, &pc);
        if (a.kind == .shape and interiorColor(a.obj) != null) {
            var t: [3]u8 = undefined;
            for (rgb, &t) |ch, *o| o.* = ch + @as(u8, @intFromFloat(@as(f64, @floatFromInt(255 - ch)) * 0.7));
            setInterior(a.obj, t);
        }
    }

    pub fn updateFreeText(self: *Document, a: Annot, st: TextStyle, text: []const u8) void {
        applyStyle(a.obj, st);
        setContentsRaw(a.obj, text);
        var area = self.boxArea(a.page, a.rect.x, a.rect.y, textBox(st, text));
        c.poppler_annot_set_rectangle(a.obj, &area);
    }

    /// Moves an annotation on page `i` so its top-left corner is at (x, y).
    pub fn moveAnnot(self: *Document, i: usize, obj: *c.PopplerAnnot, x: f64, y: f64) void {
        var r: c.PopplerRectangle = undefined;
        c.poppler_annot_get_rectangle(obj, &r);
        var area = self.boxArea(i, x, y, .{ .w = @abs(r.x2 - r.x1), .h = @abs(r.y2 - r.y1) });
        c.poppler_annot_set_rectangle(obj, &area);
    }

    /// The stored form of `obj` on page `i`, or null for kinds zpdf does not
    /// create. Strings are allocated in `arena`.
    pub fn exportAnnot(_: *Document, arena: std.mem.Allocator, i: usize, obj: *c.PopplerAnnot) !?store.Entry {
        const kind: store.Entry.Type = switch (c.poppler_annot_get_annot_type(obj)) {
            c.POPPLER_ANNOT_HIGHLIGHT => .highlight,
            c.POPPLER_ANNOT_UNDERLINE => .underline,
            c.POPPLER_ANNOT_STRIKE_OUT => .strikeout,
            c.POPPLER_ANNOT_TEXT => .note,
            c.POPPLER_ANNOT_FREE_TEXT => .free_text,
            c.POPPLER_ANNOT_INK => .ink,
            c.POPPLER_ANNOT_SQUARE => .square,
            c.POPPLER_ANNOT_CIRCLE => .circle,
            else => return null,
        };
        var r: c.PopplerRectangle = undefined;
        c.poppler_annot_get_rectangle(obj, &r);
        var e: store.Entry = .{ .page = @intCast(i), .type = kind, .rect = .{ r.x1, r.y1, r.x2, r.y2 } };
        if (c.poppler_annot_get_color(obj)) |pc| {
            defer c.g_free(pc);
            const buf = try arena.create([7]u8);
            e.color = store.formatColor(fromPopplerColor(pc.*), buf);
        }
        e.contents = try dupeOwned(arena, c.poppler_annot_get_contents(obj));
        e.author = try dupeOwned(arena, c.poppler_annot_markup_get_label(@ptrCast(obj)));
        switch (kind) {
            .highlight, .underline, .strikeout => {
                const quads = c.poppler_annot_text_markup_get_quadrilaterals(@ptrCast(obj));
                defer if (quads != null) {
                    _ = c.g_array_free(quads, 1);
                };
                if (quads != null) {
                    const q: [*]c.PopplerQuadrilateral = @ptrCast(@alignCast(quads.*.data));
                    const out = try arena.alloc([8]f64, quads.*.len);
                    for (q[0..quads.*.len], out) |quad, *o| o.* = .{ quad.p1.x, quad.p1.y, quad.p2.x, quad.p2.y, quad.p3.x, quad.p3.y, quad.p4.x, quad.p4.y };
                    e.quads = out;
                }
            },
            .free_text => {
                const ft: *c.PopplerAnnotFreeText = @ptrCast(obj);
                if (c.poppler_annot_free_text_get_font_desc(ft)) |fd| {
                    defer c.poppler_font_description_free(fd);
                    if (fd.*.font_name != null) e.font = try arena.dupe(u8, std.mem.span(fd.*.font_name));
                    e.weight = @intCast(fd.*.weight);
                    if (fd.*.size_pt > 0) e.size = fd.*.size_pt;
                }
                if (c.poppler_annot_free_text_get_font_color(ft)) |pc| {
                    defer c.g_free(pc);
                    const buf = try arena.create([7]u8);
                    e.font_color = store.formatColor(fromPopplerColor(pc.*), buf);
                }
            },
            .ink => {
                e.paths = try inkList(arena, obj);
                e.width = borderWidth(obj);
            },
            .square, .circle => {
                e.width = borderWidth(obj);
                if (interiorColor(obj)) |rgb| {
                    const buf = try arena.create([7]u8);
                    e.interior = store.formatColor(rgb, buf);
                }
            },
            .note => {},
        }
        return e;
    }

    /// Recreates a stored annotation on its page. The caller owns the returned reference.
    pub fn importAnnot(self: *Document, e: store.Entry) !*c.PopplerAnnot {
        if (e.page >= self.pages.len) return error.NoSuchPage;
        var area: c.PopplerRectangle = .{ .x1 = e.rect[0], .y1 = e.rect[1], .x2 = e.rect[2], .y2 = e.rect[3] };
        const obj: *c.PopplerAnnot = switch (e.type) {
            .highlight, .underline, .strikeout => blk: {
                if (e.quads.len == 0) return error.NoQuads;
                const quads = c.g_array_sized_new(0, 0, @sizeOf(c.PopplerQuadrilateral), @intCast(e.quads.len));
                defer _ = c.g_array_free(quads, 1);
                for (e.quads) |p| {
                    const q: c.PopplerQuadrilateral = .{
                        .p1 = .{ .x = p[0], .y = p[1] },
                        .p2 = .{ .x = p[2], .y = p[3] },
                        .p3 = .{ .x = p[4], .y = p[5] },
                        .p4 = .{ .x = p[6], .y = p[7] },
                    };
                    _ = c.g_array_append_vals(quads, &q, 1);
                }
                break :blk switch (e.type) {
                    .highlight => c.poppler_annot_text_markup_new_highlight(self.doc, &area, quads),
                    .underline => c.poppler_annot_text_markup_new_underline(self.doc, &area, quads),
                    else => c.poppler_annot_text_markup_new_strikeout(self.doc, &area, quads),
                } orelse return error.AnnotFailed;
            },
            .note => blk: {
                const o: *c.PopplerAnnot = c.poppler_annot_text_new(self.doc, &area) orelse return error.AnnotFailed;
                c.poppler_annot_text_set_icon(@ptrCast(o), "Note");
                break :blk o;
            },
            .free_text => blk: {
                const o: *c.PopplerAnnot = c.poppler_annot_free_text_new(self.doc, &area) orelse return error.AnnotFailed;
                const ft: *c.PopplerAnnotFreeText = @ptrCast(o);
                var nbuf: [256]u8 = undefined;
                const name = std.fmt.bufPrintSentinel(&nbuf, "{s}", .{if (e.font.len > 0 and e.font.len < nbuf.len) e.font else "Helvetica"}, 0) catch unreachable;
                const fd = c.poppler_font_description_new(name.ptr);
                defer c.poppler_font_description_free(fd);
                fd.*.size_pt = std.math.clamp(e.size, text_size_min, text_size_max);
                fd.*.weight = @intCast(std.math.clamp(e.weight, 100, 1000));
                c.poppler_annot_free_text_set_font_desc(ft, fd);
                var pc = toPopplerColor(store.parseColor(e.font_color) orelse settings.text_color);
                c.poppler_annot_free_text_set_font_color(ft, &pc);
                c.poppler_annot_set_border_width(o, 0);
                break :blk o;
            },
            .ink => {
                if (e.paths.len == 0) return error.NoPaths;
                // newInk adds the annotation to the page itself.
                const o = try self.newInk(e.page, e.paths, e.width orelse 1);
                if (store.parseColor(e.color)) |rgb| {
                    var pc = toPopplerColor(rgb);
                    c.poppler_annot_set_color(o, &pc);
                }
                if (e.contents.len > 0) setContentsRaw(o, e.contents);
                self.setLabel(o, e.author);
                return o;
            },
            .square, .circle => blk: {
                const o: *c.PopplerAnnot = (if (e.type == .square) c.poppler_annot_square_new(self.doc, &area) else c.poppler_annot_circle_new(self.doc, &area)) orelse return error.AnnotFailed;
                c.poppler_annot_set_border_width(o, e.width orelse 1);
                if (store.parseColor(e.interior)) |rgb| setInterior(o, rgb);
                break :blk o;
            },
        };
        errdefer c.g_object_unref(obj);
        if (e.type != .free_text) if (store.parseColor(e.color)) |rgb| {
            var pc = toPopplerColor(rgb);
            c.poppler_annot_set_color(obj, &pc);
        };
        if (e.contents.len > 0) setContentsRaw(obj, e.contents);
        self.setLabel(obj, e.author);
        c.poppler_page_add_annot(self.pages[e.page], obj);
        return obj;
    }

    /// Sets the author to `author`, or to the configured one when empty.
    fn setLabel(_: *Document, obj: *c.PopplerAnnot, author: []const u8) void {
        if (author.len == 0) return setAuthor(obj);
        var abuf: [256]u8 = undefined;
        if (std.fmt.bufPrintSentinel(&abuf, "{s}", .{author}, 0)) |z| c.poppler_annot_markup_set_label(@ptrCast(obj), z.ptr) else |_| {}
    }

    /// The poppler-core annotation behind `obj`. poppler-glib makes a new
    /// wrapper object on every annotation listing, so wrapper pointers can't
    /// identify an annotation; the core pointer (the field after the GObject
    /// header in poppler's private `_PopplerAnnot`) can.
    pub fn annotCore(obj: *c.PopplerAnnot) ?*anyopaque {
        const Wrapper = extern struct { parent: c.GObject, annot: ?*anyopaque };
        return @as(*const Wrapper, @ptrCast(@alignCast(obj))).annot;
    }

    pub fn removeAnnot(self: *Document, a: Annot) void {
        c.poppler_page_remove_annot(self.pages[a.page], a.obj);
    }

    pub fn setContents(_: *Document, a: Annot, contents: []const u8) void {
        if (contents.len == 0) c.poppler_annot_set_contents(a.obj, "") else setContentsRaw(a.obj, contents);
    }

    /// Writes the document with its annotations to `path` (atomically via a temp file).
    /// An existing file keeps its permissions. A symlink at `path` is replaced:
    /// resolve it first.
    pub fn save(self: *Document, path: [*:0]const u8, err_buf: []u8) !void {
        if (self.djvu != null) {
            _ = std.fmt.bufPrint(err_buf, "annotations cannot be written into a DjVu file; they stay in the zpdf store\x00", .{}) catch {};
            return error.SaveFailed;
        }
        var tmp_buf: [4096]u8 = undefined;
        const tmp = std.fmt.bufPrintSentinel(&tmp_buf, "{s}.zpdf-tmp", .{std.mem.span(path)}, 0) catch return error.NameTooLong;
        const tmp_file = c.g_file_new_for_path(tmp.ptr);
        defer c.g_object_unref(tmp_file);
        const dest = c.g_file_new_for_path(path);
        defer c.g_object_unref(dest);
        const uri = c.g_file_get_uri(tmp_file);
        defer c.g_free(uri);
        const mode = fileMode(dest);
        if (mode != null) {
            // Poppler writes into an existing file, so the copy is private
            // until it has the permissions of the file it replaces.
            _ = std.c.unlink(tmp.ptr);
            const fd = std.c.open(tmp.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, @as(c_uint, 0o600));
            if (fd >= 0) _ = std.c.close(fd);
        }
        var gerr: [*c]c.GError = null;
        const saved = c.poppler_document_save(self.doc, uri, &gerr) != 0;
        if (saved) if (mode) |m| {
            _ = std.c.chmod(tmp.ptr, m);
        };
        if (!saved or
            c.g_file_move(tmp_file, dest, c.G_FILE_COPY_OVERWRITE, null, null, null, &gerr) == 0)
        {
            const msg: []const u8 = if (gerr) |e| std.mem.span(e.*.message) else "unknown error";
            _ = std.fmt.bufPrint(err_buf, "{s}\x00", .{msg}) catch {};
            if (gerr) |e| c.g_error_free(e);
            _ = c.g_file_delete(tmp_file, null, null);
            return error.SaveFailed;
        }
    }
};

/// Wipes and frees a password.
pub fn freePassword(gpa: std.mem.Allocator, password: ?[:0]u8) void {
    const p = password orelse return;
    std.crypto.secureZero(u8, p);
    gpa.free(p);
}

/// `password` in the form poppler-glib needs. It converts the password to
/// Latin-1 and crashes when that is not possible. Such a password only works
/// as UTF-8, so each byte is passed as the Latin-1 character it converts to.
fn popplerPassword(gpa: std.mem.Allocator, password: []const u8) ![:0]u8 {
    const latin1 = for (password) |b| {
        // The first byte of every character above U+00FF.
        if (b >= 0xC4) break false;
    } else true;
    if (latin1) return gpa.dupeSentinel(u8, password, 0);
    const out = try gpa.alloc(u8, password.len * 2);
    defer {
        std.crypto.secureZero(u8, out);
        gpa.free(out);
    }
    var n: usize = 0;
    for (password) |b| n += std.unicode.utf8Encode(b, out[n..]) catch unreachable;
    return gpa.dupeSentinel(u8, out[0..n], 0);
}

/// Permission bits of `f`, or null when it does not exist.
fn fileMode(f: ?*c.GFile) ?std.c.mode_t {
    const info = c.g_file_query_info(f, "unix::mode", c.G_FILE_QUERY_INFO_NONE, null, null) orelse return null;
    defer c.g_object_unref(info);
    return @intCast(c.g_file_info_get_attribute_uint32(info, "unix::mode") & 0o777);
}
