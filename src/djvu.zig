//! DjVu pages through djvulibre's ddjvuapi: page sizes, rendering, hidden
//! text and outline. Decoding is synchronous: each call waits for the data.

const std = @import("std");
const c = @import("c");
const layout = @import("layout.zig");
const text_mod = @import("text.zig");
const docmod = @import("document.zig");

/// A page as stored: `w` x `h` pixels before its initial rotation
/// (counter-clockwise quarter turns).
const Page = struct {
    w: f64,
    h: f64,
    /// Points per pixel.
    k: f64,
    rot: u2,

    /// Size in points as shown, after rotation.
    fn size(p: Page) layout.Size {
        return if (p.rot & 1 != 0) .{ .w = p.h * p.k, .h = p.w * p.k } else .{ .w = p.w * p.k, .h = p.h * p.k };
    }

    /// Maps a DjVu rectangle (pixels, origin bottom-left, unrotated) to
    /// top-left points on the shown page.
    fn toPoints(p: Page, x0: f64, y0: f64, x1: f64, y1: f64) layout.Rect {
        // Top-down, unrotated.
        const ax, const ay, const bx, const by = .{ x0, p.h - y1, x1, p.h - y0 };
        const r: [4]f64 = switch (p.rot) {
            0 => .{ ax, ay, bx, by },
            1 => .{ ay, p.w - bx, by, p.w - ax },
            2 => .{ p.w - bx, p.h - by, p.w - ax, p.h - ay },
            3 => .{ p.h - by, ax, p.h - ay, bx },
        };
        return .{ .x = r[0] * p.k, .y = r[1] * p.k, .w = (r[2] - r[0]) * p.k, .h = (r[3] - r[1]) * p.k };
    }
};

pub const File = struct {
    ctx: *c.ddjvu_context_t,
    doc: *c.ddjvu_document_t,
    pages: []Page,

    pub fn open(gpa: std.mem.Allocator, path: [*:0]const u8, err_buf: []u8) !File {
        if (err_buf.len > 0) err_buf[0] = 0;
        const ctx = c.ddjvu_context_create("zpdf") orelse return error.OpenFailed;
        errdefer c.ddjvu_context_release(ctx);
        const doc = c.ddjvu_document_create_by_filename_utf8(ctx, path, 1) orelse return fail(err_buf, "cannot open DjVu file");
        errdefer c.ddjvu_document_release(doc);
        var self: File = .{ .ctx = ctx, .doc = doc, .pages = &.{} };
        while (c.ddjvu_document_decoding_status(doc) < c.DDJVU_JOB_OK) self.wait(err_buf);
        if (c.ddjvu_document_decoding_status(doc) >= c.DDJVU_JOB_FAILED) return fail(err_buf, "cannot decode DjVu file");
        const n: usize = @intCast(@max(0, c.ddjvu_document_get_pagenum(doc)));
        self.pages = try gpa.alloc(Page, n);
        errdefer gpa.free(self.pages);
        for (self.pages, 0..) |*p, i| {
            var info: c.ddjvu_pageinfo_t = undefined;
            const pn: c_int = @intCast(i);
            const isz: c_uint = @sizeOf(c.ddjvu_pageinfo_t);
            var st = c.ddjvu_document_get_pageinfo_imp(doc, pn, &info, isz);
            while (st < c.DDJVU_JOB_OK) : (st = c.ddjvu_document_get_pageinfo_imp(doc, pn, &info, isz)) self.wait(err_buf);
            if (st >= c.DDJVU_JOB_FAILED) return fail(err_buf, "cannot read DjVu page");
            const rot: u2 = @intCast(info.rotation & 3);
            // ddjvuapi reports the rotated size; keep the stored one.
            const w: f64 = @floatFromInt(@max(1, if (rot & 1 != 0) info.height else info.width));
            const h: f64 = @floatFromInt(@max(1, if (rot & 1 != 0) info.width else info.height));
            p.* = .{ .w = w, .h = h, .k = 72.0 / @as(f64, @floatFromInt(if (info.dpi > 0) info.dpi else 300)), .rot = rot };
        }
        return self;
    }

    pub fn deinit(self: *File, gpa: std.mem.Allocator) void {
        gpa.free(self.pages);
        c.ddjvu_document_release(self.doc);
        c.ddjvu_context_release(self.ctx);
    }

    pub fn size(self: File, i: usize) layout.Size {
        return self.pages[i].size();
    }

    fn fail(err_buf: []u8, msg: []const u8) error{OpenFailed} {
        note(err_buf, msg);
        return error.OpenFailed;
    }

    /// Writes `msg` into `err_buf` unless it already holds a message.
    fn note(err_buf: []u8, msg: []const u8) void {
        if (err_buf.len > 0 and err_buf[0] == 0) _ = std.fmt.bufPrint(err_buf, "{s}\x00", .{msg}) catch {};
    }

    /// Waits for a message and handles the queue; the first error message
    /// goes into `err_buf` when it is empty.
    fn wait(self: *File, err_buf: []u8) void {
        _ = c.ddjvu_message_wait(self.ctx);
        while (c.ddjvu_message_peek(self.ctx)) |msg| : (c.ddjvu_message_pop(self.ctx)) {
            if (msg.*.m_any.tag == c.DDJVU_ERROR and msg.*.m_error.message != null)
                note(err_buf, std.mem.span(msg.*.m_error.message));
        }
    }

    /// Renders page `i` into a `w` x `h` cairo ARGB32 buffer. Leaves the
    /// buffer untouched and returns false when the page cannot be decoded.
    pub fn render(self: *File, i: usize, data: [*]u8, w: c_int, h: c_int, stride: c_int) bool {
        const page = c.ddjvu_page_create_by_pageno(self.doc, @intCast(i)) orelse return false;
        defer c.ddjvu_page_release(page);
        while (c.ddjvu_page_decoding_status(page) < c.DDJVU_JOB_OK) self.wait(&.{});
        if (c.ddjvu_page_decoding_status(page) >= c.DDJVU_JOB_FAILED) return false;
        // Native-endian 0xAARRGGBB with opaque alpha, top row first.
        var masks = [4]c_uint{ 0xff0000, 0xff00, 0xff, 0xff000000 };
        const fmt = c.ddjvu_format_create(c.DDJVU_FORMAT_RGBMASK32, masks.len, &masks) orelse return false;
        defer c.ddjvu_format_release(fmt);
        c.ddjvu_format_set_row_order(fmt, 1);
        c.ddjvu_format_set_y_direction(fmt, 1);
        const rect: c.ddjvu_rect_t = .{ .x = 0, .y = 0, .w = @intCast(w), .h = @intCast(h) };
        return c.ddjvu_page_render(page, c.DDJVU_RENDER_COLOR, &rect, &rect, fmt, @intCast(stride), @ptrCast(data)) != 0;
    }

    /// Hidden text of page `i` as glyph boxes (top-left points). Words are
    /// followed by a space and lines by a newline. Caller owns the slice.
    pub fn pageText(self: *File, gpa: std.mem.Allocator, i: usize) ![]text_mod.Char {
        var exp = c.ddjvu_document_get_pagetext(self.doc, @intCast(i), "char");
        while (exp == c.miniexp_dummy) : (exp = c.ddjvu_document_get_pagetext(self.doc, @intCast(i), "char")) self.wait(&.{});
        defer c.ddjvu_miniexp_release(self.doc, exp);
        var chars: std.ArrayList(text_mod.Char) = .empty;
        errdefer chars.deinit(gpa);
        if (c.miniexp_consp(exp) != 0) try walkZone(gpa, self.pages[i], exp, &chars);
        return chars.toOwnedSlice(gpa);
    }

    /// The outline (bookmarks); empty when the file has none.
    pub fn outline(self: *File, gpa: std.mem.Allocator) ![]docmod.OutlineEntry {
        var exp = c.ddjvu_document_get_outline(self.doc);
        while (exp == c.miniexp_dummy) : (exp = c.ddjvu_document_get_outline(self.doc)) self.wait(&.{});
        defer c.ddjvu_miniexp_release(self.doc, exp);
        var list: std.ArrayList(docmod.OutlineEntry) = .empty;
        errdefer {
            for (list.items) |e| {
                gpa.free(e.title);
                if (e.target) |t| t.deinit(gpa);
            }
            list.deinit(gpa);
        }
        // (bookmarks ("title" "#page" children...) ...)
        if (c.miniexp_consp(exp) != 0) try self.walkOutline(gpa, c.miniexp_cdr(exp), 0, &list);
        return list.toOwnedSlice(gpa);
    }

    fn walkOutline(self: *File, gpa: std.mem.Allocator, items: c.miniexp_t, depth: u16, list: *std.ArrayList(docmod.OutlineEntry)) !void {
        var it = items;
        while (c.miniexp_consp(it) != 0) : (it = c.miniexp_cdr(it)) {
            const e = c.miniexp_car(it);
            if (c.miniexp_consp(e) == 0) continue;
            const title_exp = c.miniexp_car(e);
            const url_exp = c.miniexp_car(c.miniexp_cdr(e));
            if (c.miniexp_stringp(title_exp) != 0) {
                const title = try gpa.dupeSentinel(u8, std.mem.trim(u8, std.mem.span(c.miniexp_to_str(title_exp)), " \t\r\n"), 0);
                errdefer gpa.free(title);
                const target = if (c.miniexp_stringp(url_exp) != 0) try self.urlTarget(gpa, std.mem.span(c.miniexp_to_str(url_exp))) else null;
                try list.append(gpa, .{ .title = title, .depth = depth, .target = target });
            }
            if (depth < 16) try self.walkOutline(gpa, c.miniexp_cdr(c.miniexp_cdr(e)), depth + 1, list);
        }
    }

    /// "#12" is page 12, "#name" a page by its id or title; anything else
    /// is an external link.
    fn urlTarget(self: *File, gpa: std.mem.Allocator, url: []const u8) !?docmod.Target {
        if (url.len == 0) return null;
        if (url[0] != '#') return .{ .uri = try gpa.dupeSentinel(u8, url, 0) };
        const n = std.fmt.parseInt(usize, url[1..], 10) catch blk: {
            var buf: [512]u8 = undefined;
            const name = std.fmt.bufPrintSentinel(&buf, "{s}", .{url[1..]}, 0) catch return null;
            const p = c.ddjvu_document_search_pageno(self.doc, name.ptr);
            break :blk if (p >= 0) @as(usize, @intCast(p)) + 1 else return null;
        };
        if (n < 1 or n > self.pages.len) return null;
        return .{ .page = .{ .index = n - 1 } };
    }
};

fn num(e: c.miniexp_t) f64 {
    return @floatFromInt(c.miniexp_to_int(e));
}

/// Appends the text of zone `z` = (type x0 y0 x1 y1 "text") or
/// (type x0 y0 x1 y1 subzones...). A string spreads evenly over the box.
fn walkZone(gpa: std.mem.Allocator, page: Page, z: c.miniexp_t, out: *std.ArrayList(text_mod.Char)) !void {
    var it = c.miniexp_cdr(z);
    var box: [4]f64 = undefined;
    for (&box) |*v| {
        if (c.miniexp_consp(it) == 0) return;
        v.* = num(c.miniexp_car(it));
        it = c.miniexp_cdr(it);
    }
    const first = c.miniexp_car(it);
    if (c.miniexp_stringp(first) != 0) {
        const s = std.mem.span(c.miniexp_to_str(first));
        const view = std.unicode.Utf8View.init(s) catch return;
        const n = std.unicode.utf8CountCodepoints(s) catch return;
        if (n == 0) return;
        // Even pieces along the stored x axis, then rotated with the page.
        const step = (box[2] - box[0]) / @as(f64, @floatFromInt(n));
        var cps = view.iterator();
        var k: f64 = 0;
        while (cps.nextCodepoint()) |cp| : (k += 1) {
            const x = box[0] + k * step;
            try out.append(gpa, .{ .cp = cp, .rect = page.toPoints(x, box[1], x + step, box[3]) });
        }
    } else while (c.miniexp_consp(it) != 0) : (it = c.miniexp_cdr(it)) {
        const child = c.miniexp_car(it);
        if (c.miniexp_consp(child) != 0) try walkZone(gpa, page, child, out);
    }
    if (out.items.len == 0 or c.miniexp_symbolp(c.miniexp_car(z)) == 0) return;
    const kind = std.mem.span(c.miniexp_to_name(c.miniexp_car(z)));
    const last = &out.items[out.items.len - 1];
    // A zero-width separator at the end of the last glyph.
    const end: layout.Rect = .{ .x = last.rect.x + last.rect.w, .y = last.rect.y, .w = 0, .h = last.rect.h };
    if (std.mem.eql(u8, kind, "word")) {
        try out.append(gpa, .{ .cp = ' ', .rect = end });
    } else if (!std.mem.eql(u8, kind, "char") and !std.mem.eql(u8, kind, "page")) {
        if (last.cp == ' ') last.cp = '\n' else if (last.cp != '\n') try out.append(gpa, .{ .cp = '\n', .rect = end });
    }
}
