//! References in the text of a page, such as "[12]", "Fig. 3" or "Eq. (5)", and
//! the places they refer to, for documents without links. Pure data, no GTK.

const std = @import("std");
const text = @import("text.zig");
const notes = @import("notes.zig");
const Rect = @import("layout.zig").Rect;
const PageText = text.PageText;
const Char = text.Char;

pub const Kind = enum { citation, figure, table, equation };

/// "3", "2.5" or "A.1", padded with zeros.
const Label = [8]u8;

/// A reference on a page. The box covers it up to the end of its line.
pub const Ref = struct { kind: Kind, label: Label, rect: Rect };

/// Where a figure, a table, an equation or an entry of the bibliography is.
pub const Place = struct {
    kind: Kind,
    label: Label,
    page: usize,
    rect: Rect,
    /// Left edge of the text column.
    left: f64,
    /// How much it looks like the real place rather than a mention of it.
    score: u8,
    /// For a citation: the number is in brackets.
    brackets: bool = false,
    /// The caption of a figure or a table without its label, in Index.captions.
    caption: struct { start: usize = 0, end: usize = 0 } = .{},
};

const words = [_]struct { []const u8, Kind }{
    .{ "figures", .figure },    .{ "figure", .figure }, .{ "figs", .figure },  .{ "fig", .figure },
    .{ "tables", .table },      .{ "table", .table },   .{ "tab", .table },    .{ "equations", .equation },
    .{ "equation", .equation }, .{ "eqns", .equation }, .{ "eqn", .equation }, .{ "eqs", .equation },
    .{ "eq", .equation },
};

/// The references on a page, in reading order.
pub fn find(gpa: std.mem.Allocator, pt: PageText, out: *std.ArrayList(Ref)) !void {
    const cs = pt.chars;
    var i: usize = 0;
    while (i < cs.len) {
        if (cs[i].cp == '[') {
            i = try citations(gpa, pt, i, out);
        } else if (i == 0 or !alnum(cs[i - 1].cp)) {
            i = try named(gpa, pt, i, out);
        } else i += 1;
    }
}

/// Reads "[3, 7-9]" at `i`. Returns where to go on.
fn citations(gpa: std.mem.Allocator, pt: PageText, i: usize, out: *std.ArrayList(Ref)) !usize {
    const cs = pt.chars;
    const kept = out.items.len;
    var k = i + 1;
    var comma = false;
    while (true) {
        k = skipSpace(cs, k);
        const n = number(cs, k) orelse break;
        try out.append(gpa, .{ .kind = .citation, .label = n.label, .rect = box(pt, k, n.end) });
        k = skipSpace(cs, n.end);
        if (k < cs.len and cs[k].cp == ']') return k + 1;
        if (k >= cs.len or !(dash(cs[k].cp) or cs[k].cp == ',' or cs[k].cp == ';')) break;
        comma = cs[k].cp == ',';
        k += 1;
    }
    // A note can follow the number, as in "[12, Theorem 3]".
    if (out.items.len > kept and comma) {
        for (cs[k..@min(k + 40, cs.len)], k..) |ch, j| {
            if (ch.cp == '[') break;
            if (ch.cp == ']') return j + 1;
        }
    }
    out.shrinkRetainingCapacity(kept);
    return i + 1;
}

/// Reads "Fig. 3" or "Eqs. (4) and (5)" at `i`. Returns where to go on.
fn named(gpa: std.mem.Allocator, pt: PageText, i: usize, out: *std.ArrayList(Ref)) !usize {
    const cs = pt.chars;
    const w = word(cs, i) orelse return i + 1;
    var from = i;
    var k = w.end;
    while (labelOf(cs, k, w.kind)) |l| {
        // The box is on the line of the number.
        const line = pt.lines[pt.line_of[l.start]];
        try out.append(gpa, .{ .kind = w.kind, .label = l.label, .rect = box(pt, @max(from, line.start), l.end) });
        k = l.end;
        if (!w.plural) break;
        const sep = separator(cs, k) orelse break;
        k = sep;
        from = skipSpace(cs, sep);
    }
    return @max(k, i + 1);
}

const Word = struct { kind: Kind, plural: bool, end: usize };

/// The word before a number at `i`, with its period and the space after it.
fn word(cs: []const Char, i: usize) ?Word {
    for (words) |w| {
        const end = i + w[0].len;
        if (end >= cs.len or alnum(cs[end].cp)) continue;
        for (w[0], cs[i..end]) |letter, ch| {
            if (lower(ch.cp) != letter) break;
        } else {
            const k = if (cs[end].cp == '.') end + 1 else end;
            const next = skipSpace(cs, k);
            // "Eq.(5)" and "Fig.3" have no space.
            if (next == end and cs[end].cp != '(') return null;
            return .{ .kind = w[1], .plural = w[0][w[0].len - 1] == 's', .end = next };
        }
    }
    return null;
}

/// After ", ", " and ", "-" and the like.
fn separator(cs: []const Char, i: usize) ?usize {
    var k = skipSpace(cs, i);
    const from = k;
    if (k < cs.len and (cs[k].cp == ',' or cs[k].cp == '&' or dash(cs[k].cp))) k = skipSpace(cs, k + 1);
    for ([_][]const u8{ "and", "or", "to" }) |w| {
        if (k + w.len >= cs.len or !text.isSpace(cs[k + w.len].cp)) continue;
        for (w, cs[k..][0..w.len]) |a, b| {
            if (a != b.cp) break;
        } else return skipSpace(cs, k + w.len);
    }
    return if (k > from) k else null;
}

const Found = struct { label: Label, start: usize, end: usize };

/// The label at `i`: "3", "2.5", "S1", "A.1", "3a", or "IV" for a table. That of
/// an equation can be in parentheses.
fn labelOf(cs: []const Char, i: usize, kind: Kind) ?Found {
    const paren = kind == .equation and i < cs.len and cs[i].cp == '(';
    const start = if (paren) i + 1 else i;
    var k = start;
    if (k < cs.len and upper(cs[k].cp)) {
        k += 1;
        if (k < cs.len and cs[k].cp == '.') k += 1;
    }
    if (k < cs.len and digit(cs[k].cp)) {
        while (k < cs.len and (digit(cs[k].cp) or (cs[k].cp == '.' and k + 1 < cs.len and digit(cs[k + 1].cp)))) k += 1;
        if (k < cs.len and cs[k].cp >= 'a' and cs[k].cp <= 'z') k += 1;
    } else if (kind == .table) {
        k = start;
        while (k < cs.len and (cs[k].cp == 'I' or cs[k].cp == 'V' or cs[k].cp == 'X')) k += 1;
    } else return null;
    if (k == start or k - start > @sizeOf(Label)) return null;
    if (k < cs.len and alnum(cs[k].cp)) return null;
    if (paren and (k >= cs.len or cs[k].cp != ')')) return null;
    return .{ .label = labelFrom(cs[start..k]), .start = start, .end = if (paren) k + 1 else k };
}

/// A number from 1 to 9999 at `i`.
fn number(cs: []const Char, i: usize) ?Found {
    var k = i;
    while (k < cs.len and digit(cs[k].cp)) k += 1;
    if (k == i or k - i > 4 or cs[i].cp == '0') return null;
    return .{ .label = labelFrom(cs[i..k]), .start = i, .end = k };
}

fn labelFrom(cs: []const Char) Label {
    var l: Label = @splat(0);
    for (cs, 0..) |ch, i| l[i] = @intCast(ch.cp);
    return l;
}

/// The places in a document, collected page by page in order.
pub const Index = struct {
    places: std.ArrayList(Place) = .empty,
    captions: std.ArrayList(u8) = .empty,
    /// The number of pages read so far.
    pages: usize = 0,
    in_bibliography: bool = false,

    pub fn deinit(self: *Index, gpa: std.mem.Allocator) void {
        self.places.deinit(gpa);
        self.captions.deinit(gpa);
    }

    /// Adds the places on the next page.
    pub fn add(self: *Index, gpa: std.mem.Allocator, pt: PageText) !void {
        const page = self.pages;
        self.pages += 1;
        for (pt.lines, 0..) |ln, li| {
            if (heading(pt.chars[ln.start..ln.end])) self.in_bibliography = true;
            // The edge of the text, as neighboring areas share their borders.
            var left = ln.rect.x;
            for (pt.areas) |a| {
                if (li < a.start or li >= a.end) continue;
                for (pt.lines[a.start..a.end]) |other| left = @min(left, other.rect.x);
            }
            // Poppler can merge the cells of a row, or a formula and its
            // number, into one line with wide gaps.
            var start = ln.start;
            while (start < ln.end) {
                while (start < ln.end and text.isSpace(pt.chars[start].cp)) start += 1;
                if (start == ln.end) break;
                var end = start + 1;
                var k = end;
                while (k < ln.end) : (k += 1) {
                    if (text.isSpace(pt.chars[k].cp)) continue;
                    const r = pt.chars[end - 1].rect;
                    if (pt.chars[k].rect.x - r.x - r.w >= ln.rect.h) break;
                    end = k + 1;
                }
                if (self.place(pt, li, start, end)) |found| {
                    var p = found;
                    p.page = page;
                    p.left = left;
                    if (p.kind == .figure or p.kind == .table) {
                        p.caption.start = self.captions.items.len;
                        try self.addCaption(gpa, pt, li, start);
                        p.caption.end = self.captions.items.len;
                    }
                    try self.places.append(gpa, p);
                }
                start = k;
            }
        }
    }

    /// Keeps the start of the caption whose label is at `start` in line `li`.
    fn addCaption(self: *Index, gpa: std.mem.Allocator, pt: PageText, li: usize, start: usize) !void {
        const w = word(pt.chars, start) orelse return;
        const l = labelOf(pt.chars, w.end, w.kind) orelse return;
        var from = l.end;
        while (from < pt.lines[li].end and (text.isSpace(pt.chars[from].cp) or dash(pt.chars[from].cp) or
            std.mem.indexOfScalar(u21, &.{ ':', '|', '.' }, pt.chars[from].cp) != null)) from += 1;

        var buf: [240]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buf);
        var last = pt.lines[li];
        var next = li + 1;
        // The caption of a figure next to this one can be on the same line.
        var to = for (from..last.end) |k| {
            if (k > from and text.isSpace(pt.chars[k - 1].cp) and upper(pt.chars[k].cp) and gapBefore(pt, k) >= last.rect.h and word(pt.chars[0..last.end], k) != null) break k;
        } else last.end;
        const alone = to == last.end;
        // Until the buffer is full.
        full: while (true) {
            for (pt.chars[from..to]) |ch| {
                const cp = if (text.isSpace(ch.cp)) ' ' else ch.cp;
                if (cp == ' ' and (out.end == 0 or buf[out.end - 1] == ' ')) continue;
                if (buf.len - out.end < 4) break :full;
                out.print("{u}", .{cp}) catch break :full;
            }
            if (!alone or next == pt.lines.len) break;
            var ln = pt.lines[next];
            const space = ln.rect.x - last.rect.x - last.rect.w;
            if (@abs(ln.rect.y - last.rect.y) < 0.5 * last.rect.h) {
                // The rest of a line that was split at a wide space.
                if (space < 0 or space > 3 * last.rect.h or !sameArea(pt, next) or word(pt.chars[0..ln.end], ln.start) != null) break;
                ln.rect.w += ln.rect.x - last.rect.x;
                ln.rect.x = last.rect.x;
            } else {
                const gap = ln.rect.y - last.rect.y - last.rect.h;
                if (ln.rect.y <= last.rect.y or gap > 0.75 * last.rect.h) break;
                if (space >= 0 or ln.rect.x + ln.rect.w <= last.rect.x) break;
            }
            if (out.end > 0 and buf[out.end - 1] != ' ') out.writeByte(' ') catch break;
            from = ln.start;
            to = ln.end;
            last = ln;
            next += 1;
        }
        const s = std.mem.trimEnd(u8, buf[0..out.end], " ");
        var i: usize = 0;
        while (i < s.len) {
            if (notes.hyphenBreak(s, i)) |k| {
                i = k;
                continue;
            }
            try self.captions.append(gpa, s[i]);
            i += 1;
        }
    }

    /// The figures and tables in the order of the document. The caller frees it.
    pub fn list(self: Index, gpa: std.mem.Allocator) ![]Place {
        var out: std.ArrayList(Place) = .empty;
        errdefer out.deinit(gpa);
        for (self.places.items) |p| {
            if (p.kind != .figure and p.kind != .table) continue;
            const seen = for (out.items) |o| {
                if (o.kind == p.kind and std.mem.eql(u8, &o.label, &p.label)) break true;
            } else false;
            if (!seen) try out.append(gpa, self.best(p.kind, p.label, 0).?);
        }
        std.mem.sort(Place, out.items, {}, before);
        return out.toOwnedSlice(gpa);
    }

    fn before(_: void, a: Place, b: Place) bool {
        if (a.page != b.page) return a.page < b.page;
        // Side by side on a page of two columns.
        if (a.left != b.left and (a.left + a.rect.w <= b.left or b.left + b.rect.w <= a.left)) return a.left < b.left;
        return a.rect.y < b.rect.y;
    }

    /// What the piece of a line from `start` to `end` is the place of.
    fn place(self: *Index, pt: PageText, li: usize, start: usize, end: usize) ?Place {
        const ln = pt.lines[li];
        const cs = pt.chars[0..ln.end];
        var p: Place = .{ .kind = .citation, .label = undefined, .page = 0, .rect = box(pt, start, end), .left = 0, .score = 0 };
        if (word(cs, start)) |w| {
            if (w.plural or w.kind == .equation or !upper(cs[start].cp)) return null;
            const l = labelOf(cs, w.end, w.kind) orelse return null;
            p.kind = w.kind;
            p.label = l.label;
            const k = skipSpace(cs, l.end);
            // A mention can start a line too, but a caption has a gap above it.
            const gap = li == 0 or blk: {
                const above = pt.lines[li - 1].rect;
                break :blk above.y > ln.rect.y or ln.rect.y - above.y - above.h > 0.4 * ln.rect.h;
            };
            p.score = if (k == cs.len) 2 else switch (cs[k].cp) {
                ':', '|' => 4,
                '.', 0x2013, 0x2014 => 2,
                else => 0,
            };
            if (gap) p.score += 1;
            // A line in the document's own list of figures ends in "..... 12".
            if (p.score > 1 and leaders(cs[l.end..@max(l.end, end)])) p.score = 1;
            return if (p.score > 0) p else null;
        }
        p.brackets = cs[start].cp == '[';
        // Lines of two columns can be merged too.
        if (start == ln.start or (p.brackets and self.in_bibliography)) {
            if (number(cs, start + @intFromBool(p.brackets))) |n| {
                const closed = n.end < end and if (p.brackets) cs[n.end].cp == ']' else text.isSpace(cs[n.end].cp) or (cs[n.end].cp == '.' and (n.end + 1 == end or !digit(cs[n.end + 1].cp)));
                if (closed and (p.brackets or self.in_bibliography)) {
                    p.label = n.label;
                    p.score = @intFromBool(self.in_bibliography);
                    return p;
                }
            }
        }
        // The number of an equation stands alone at a side.
        if (cs[start].cp == '(') if (labelOf(cs, start, .equation)) |l| if (l.end == end) {
            p.kind = .equation;
            p.label = l.label;
            // At the left it can be the number of a list item.
            p.score = if (skipSpace(cs, end) == cs.len) 2 else 1;
            return p;
        };
        return null;
    }

    /// The place `ref` on `page` refers to, or null when it was not found.
    pub fn lookup(self: Index, ref: Ref, page: usize) ?Place {
        if (self.best(ref.kind, ref.label, page)) |p| return p;
        // "Fig. 3a" is a part of figure 3.
        const n = std.mem.indexOfScalar(u8, &ref.label, 0) orelse ref.label.len;
        if (n < 2 or ref.label[n - 1] < 'a') return null;
        var whole = ref.label;
        whole[n - 1] = 0;
        return self.best(ref.kind, whole, page);
    }

    fn best(self: Index, kind: Kind, label: Label, page: usize) ?Place {
        var found: ?Place = null;
        var found_score: u8 = 0;
        for (self.places.items, 0..) |p, i| {
            if (p.kind != kind or !std.mem.eql(u8, &p.label, &label)) continue;
            var score = p.score;
            if (kind == .citation) {
                // The entries before and after it have the numbers next to it.
                const near = @as(u8, @intFromBool(self.follows(i, -1))) + @intFromBool(self.follows(i, 1));
                if (near == 0 and !(p.brackets and p.score > 0)) continue;
                score += 2 * near;
            }
            // Each chapter of a book can have its own bibliography.
            const later = kind == .citation and found != null and score == found_score and found.?.page < page;
            if (found == null or score > found_score or later) {
                found = p;
                found_score = score;
            }
        }
        return found;
    }

    /// Whether the next citation place in the direction `step` has the next number.
    fn follows(self: Index, i: usize, step: i32) bool {
        const p = self.places.items[i];
        var k = i;
        while (true) {
            if (if (step < 0) k == 0 else k + 1 == self.places.items.len) return false;
            k = if (step < 0) k - 1 else k + 1;
            const q = self.places.items[k];
            if (q.kind == .citation and q.brackets == p.brackets) return value(q.label) == value(p.label) + step;
        }
    }
};

/// The space between the character at `i` and the one before it on its line.
fn gapBefore(pt: PageText, i: usize) f64 {
    var k = i;
    while (k > 0 and text.isSpace(pt.chars[k - 1].cp)) k -= 1;
    if (k == 0) return 0;
    const r = pt.chars[k - 1].rect;
    return pt.chars[i].rect.x - r.x - r.w;
}

/// Whether line `li` is in the same column as the one before it.
fn sameArea(pt: PageText, li: usize) bool {
    for (pt.areas) |a| if (li == a.start) return false;
    return true;
}

/// Whether a line ends in a row of dots and a page number.
fn leaders(cs: []const Char) bool {
    var k = cs.len;
    while (k > 0 and (digit(cs[k - 1].cp) or text.isSpace(cs[k - 1].cp))) k -= 1;
    if (k == cs.len) return false;
    var dots: usize = 0;
    while (k > 0 and (cs[k - 1].cp == '.' or text.isSpace(cs[k - 1].cp))) : (k -= 1) {
        if (cs[k - 1].cp == '.') dots += 1;
    }
    return dots >= 4;
}

fn value(l: Label) i32 {
    return std.fmt.parseInt(i32, std.mem.sliceTo(&l, 0), 10) catch 0;
}

/// Whether a line is the heading of a bibliography, perhaps with a number.
fn heading(line: []const Char) bool {
    var buf: [24]u8 = undefined;
    var n: usize = 0;
    for (line) |ch| {
        if (ch.cp > 127 or !std.ascii.isAlphabetic(@intCast(ch.cp))) continue;
        if (n == buf.len) return false;
        buf[n] = @intCast(lower(ch.cp));
        n += 1;
    }
    for ([_][]const u8{ "references", "bibliography", "literaturecited", "workscited" }) |w| {
        if (std.mem.eql(u8, buf[0..n], w)) return true;
    }
    return false;
}

fn box(pt: PageText, start: usize, end: usize) Rect {
    var r: ?Rect = null;
    for (pt.chars[start..end]) |ch| if (!text.isSpace(ch.cp)) {
        r = text.unite(r, ch.rect);
    };
    return r orelse pt.chars[start].rect;
}

fn skipSpace(cs: []const Char, i: usize) usize {
    var k = i;
    while (k < cs.len and text.isSpace(cs[k].cp)) k += 1;
    return k;
}

fn digit(cp: u21) bool {
    return cp >= '0' and cp <= '9';
}

fn upper(cp: u21) bool {
    return cp >= 'A' and cp <= 'Z';
}

fn lower(cp: u21) u21 {
    return if (upper(cp)) cp + 32 else cp;
}

fn alnum(cp: u21) bool {
    return digit(cp) or (lower(cp) >= 'a' and lower(cp) <= 'z') or cp > 0xbf and cp < 0x2000;
}

fn dash(cp: u21) bool {
    return cp == '-' or (cp >= 0x2010 and cp <= 0x2015) or cp == 0x2212;
}

const t = std.testing;

const Item = struct { s: []const u8, x: f64 = 0, y: f64 };

/// A page with one character every 5 points. A tab is a wide gap.
fn testPage(items: []const Item) !PageText {
    var cs: std.ArrayList(Char) = .empty;
    errdefer cs.deinit(t.allocator);
    for (items) |it| {
        var x = it.x;
        for (it.s) |ch| {
            if (ch == '\t') x += 60 else try cs.append(t.allocator, .{ .cp = ch, .rect = .{ .x = x, .y = it.y, .w = 5, .h = 10 } });
            x += 5;
        }
        try cs.append(t.allocator, .{ .cp = '\n', .rect = .{ .x = x, .y = it.y, .w = 0, .h = 10 } });
    }
    return PageText.init(t.allocator, try cs.toOwnedSlice(t.allocator));
}

fn expectRefs(line: []const u8, expected: []const u8) !void {
    var pt = try testPage(&.{.{ .s = line, .y = 100 }});
    defer pt.deinit(t.allocator);
    var found: std.ArrayList(Ref) = .empty;
    defer found.deinit(t.allocator);
    try find(t.allocator, pt, &found);
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    for (found.items) |r| try w.print("{c}{s} ", .{ @tagName(r.kind)[0], std.mem.sliceTo(&r.label, 0) });
    try t.expectEqualStrings(expected, std.mem.trimEnd(u8, w.buffered(), " "));
}

test "references in text" {
    try expectRefs("as in [3, 7-9] and [12].", "c3 c7 c9 c12");
    try expectRefs("see [12, Theorem 3]", "c12");
    try expectRefs("x[i] in [0, 1] or [a1] or [12", "");
    try expectRefs("Fig. 3 and Figures 4, 5a and S1", "f3 f4 f5a fS1");
    try expectRefs("Table IV, Tab. 2 or Table 2.5.", "tIV t2 t2.5");
    try expectRefs("Eq. (5), Eqs. (6) and (7), Eq.(A.1)", "e5 e6 e7 eA.1");
    try expectRefs("config 3, a table of 4, stable 5, table 3rd", "");
}

fn expectPlace(idx: Index, kind: Kind, label: []const u8, page: usize, expected: ?struct { usize, f64 }) !void {
    var ref: Ref = .{ .kind = kind, .label = @splat(0), .rect = undefined };
    @memcpy(ref.label[0..label.len], label);
    const p = idx.lookup(ref, page);
    if (expected) |e| {
        try t.expectEqual(e[0], p.?.page);
        try t.expectEqual(e[1], p.?.rect.y);
    } else try t.expectEqual(null, p);
}

test "a place is inside its column, not on the border" {
    var pt = try testPage(&.{
        .{ .s = "[1] A. Author. Title.", .y = 100 },
        .{ .s = "[2] B. Author. Title.", .x = 200, .y = 100 },
        .{ .s = "Journal, 1999.", .x = 220, .y = 112 },
    });
    defer pt.deinit(t.allocator);
    var areas = [_]text.Area{
        .{ .part = .column, .start = 0, .end = 1, .rect = .{ .x = 0, .y = 100, .w = 150, .h = 10 } },
        .{ .part = .column, .start = 1, .end = 3, .rect = .{ .x = 150, .y = 100, .w = 200, .h = 22 } },
    };
    const own = pt.areas;
    pt.areas = &areas;
    defer pt.areas = own;
    var idx: Index = .{};
    defer idx.deinit(t.allocator);
    try idx.add(t.allocator, pt);
    try t.expectEqual(2, idx.places.items.len);
    try t.expectEqual(0, idx.places.items[0].left);
    try t.expectEqual(200, idx.places.items[1].left);
}

fn expectList(items: []const Item, expected: []const u8) !void {
    var idx: Index = .{};
    defer idx.deinit(t.allocator);
    var pt = try testPage(items);
    defer pt.deinit(t.allocator);
    try idx.add(t.allocator, pt);
    const found = try idx.list(t.allocator);
    defer t.allocator.free(found);
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    for (found) |p| try w.print("{c}{s} {s}|", .{ @tagName(p.kind)[0], std.mem.sliceTo(&p.label, 0), idx.captions.items[p.caption.start..p.caption.end] });
    try t.expectEqualStrings(expected, w.buffered());
}

test "list of figures and tables" {
    // A caption goes on until a gap, and a mention does not count.
    try expectList(&.{
        .{ .s = "Figure 1. shows this", .y = 88 },
        .{ .s = "Table IV: Many exam-", .y = 200 },
        .{ .s = "ples of it.", .y = 212 },
        .{ .s = "Other text", .y = 240 },
        .{ .s = "Figure 1: Results", .y = 300 },
    }, "tIV Many examples of it.|f1 Results|");
    // Wide gaps, and two captions on a line.
    try expectList(&.{.{ .s = "Figure \t11: \tWide \tgaps", .y = 100 }}, "f11 Wide gaps|");
    try expectList(&.{
        .{ .s = "Figure 5:", .y = 100 },
        .{ .s = "A stretched line", .x = 65, .y = 100 },
        .{ .s = "and the next", .y = 112 },
    }, "f5 A stretched line and the next|");
    try expectList(&.{.{ .s = "Figure 1: One \tFigure 2: Two", .y = 100 }}, "f1 One|f2 Two|");
    // A label in a picture.
    try expectList(&.{.{ .s = "table 0.68", .y = 100 }}, "");
    // The document's own list of figures.
    try expectList(&.{
        .{ .s = "Figure 1: Results ........ 12", .y = 100 },
        .{ .s = "Figure 1: Results", .x = 50, .y = 300 },
        .{ .s = "of the test", .x = 50, .y = 312 },
    }, "f1 Results of the test|");
}

test "places of references" {
    var idx: Index = .{};
    defer idx.deinit(t.allocator);
    for ([_][]const Item{
        &.{
            .{ .s = "The results are in", .y = 100 },
            .{ .s = "Figure 2. They are good", .y = 112 },
            .{ .s = "\tE = mc\t(1)", .y = 150 },
            .{ .s = "Figure 2: Results", .y = 300 },
            .{ .s = "3 apples", .y = 400 },
        },
        &.{
            .{ .s = "7 References", .y = 50 },
            .{ .s = "[1] A. Author. Title.", .y = 100 },
            .{ .s = "[2] B. Author. Title.", .y = 120 },
            .{ .s = "[3] C. Author. Title.", .y = 140 },
        },
    }) |items| {
        var pt = try testPage(items);
        defer pt.deinit(t.allocator);
        try idx.add(t.allocator, pt);
    }
    try expectPlace(idx, .figure, "2", 1, .{ 0, 300 });
    try expectPlace(idx, .figure, "2b", 1, .{ 0, 300 });
    try expectPlace(idx, .figure, "4", 1, null);
    try expectPlace(idx, .equation, "1", 0, .{ 0, 150 });
    try expectPlace(idx, .citation, "3", 0, .{ 1, 140 });
    try expectPlace(idx, .citation, "9", 0, null);
}
