//! Glyph boxes of one page, grouped into lines, with vim-style cursor
//! motions and selection geometry. Pure, no GTK.

const std = @import("std");
const Rect = @import("layout.zig").Rect;
const PreviewCaption = @import("layout.zig").PreviewCaption;

/// One code point of the page text and its box in top-left page points.
pub const Char = struct { rect: Rect, cp: u21 };

/// Chars `start..end` (end exclusive) and the box around their glyphs.
pub const Line = struct { start: usize, end: usize, rect: Rect };

/// Lines `start..end` (end exclusive), such as a column, and the space they have.
pub const Area = struct {
    start: usize,
    end: usize,
    rect: Rect,
    part: enum { column, across, rotated } = .column,
};

pub fn isSpace(cp: u21) bool {
    return cp == ' ' or cp == '\n' or cp == '\r' or cp == '\t' or cp == 0xa0;
}

/// Makes two boxes on consecutive lines meet instead of overlapping: when
/// they overlap horizontally and vertically by less than half the shorter
/// one's height, both are cut at the middle of the overlap. Glyph boxes are
/// often taller than the line spacing, so highlights of neighboring lines
/// would otherwise cover each other.
pub fn separate(a: *Rect, b: *Rect) void {
    if (@min(a.x + a.w, b.x + b.w) <= @max(a.x, b.x)) return;
    const up, const down = if (a.y <= b.y) .{ a, b } else .{ b, a };
    const up_bottom = up.y + up.h;
    const down_bottom = down.y + down.h;
    const overlap = up_bottom - down.y;
    if (overlap <= 0 or overlap >= 0.5 * @min(up.h, down.h)) return;
    const mid = (up_bottom + down.y) / 2;
    up.h = mid - up.y;
    down.y = mid;
    down.h = down_bottom - mid;
}

pub fn unite(a: ?Rect, b: Rect) Rect {
    const r = a orelse return b;
    const x = @min(r.x, b.x);
    const y = @min(r.y, b.y);
    return .{ .x = x, .y = y, .w = @max(r.x + r.w, b.x + b.w) - x, .h = @max(r.y + r.h, b.y + b.h) - y };
}

const CaptionKind = enum { figure, table };

fn captionLabel(chars: []const Char) ?CaptionKind {
    for ([_][]const u8{ "figure", "fig.", "fig", "table", "tab." }) |label| {
        if (chars.len <= label.len) continue;
        for (label, chars[0..label.len]) |letter, ch| {
            if (asciiLower(ch.cp) != letter) break;
        } else {
            var i = label.len;
            while (i < chars.len and isSpace(chars[i].cp)) i += 1;
            if (i == chars.len) return null;
            const table = label[0] == 't';
            if (chars[i].cp >= '0' and chars[i].cp <= '9') return if (table) .table else .figure;
            // Some papers use Roman numerals, e.g. TABLE IV.
            if (table and i > label.len) {
                const start = i;
                while (i < chars.len) : (i += 1) switch (chars[i].cp) {
                    'I', 'V', 'X', 'L', 'C', 'D', 'M' => {},
                    else => break,
                };
                if (i > start and (i == chars.len or isSpace(chars[i].cp) or chars[i].cp == '.' or chars[i].cp == ':')) return .table;
            }
            return null;
        }
    }
    return null;
}

pub const PageText = struct {
    chars: []Char,
    lines: []Line,
    line_of: []u32,
    /// Set by columns.zig; empty when the columns are not known.
    areas: []Area = &.{},

    /// Takes ownership of `chars`, which must come from `gpa`.
    pub fn init(gpa: std.mem.Allocator, chars: []Char) !PageText {
        errdefer gpa.free(chars);
        var lines: std.ArrayList(Line) = .empty;
        errdefer lines.deinit(gpa);
        var start: usize = 0;
        var box: ?Rect = null;
        for (chars, 0..) |ch, i| {
            if (i > start) {
                const prev = chars[i - 1].cp;
                const cy = ch.rect.y + ch.rect.h / 2;
                // A newline ends the line; so does a glyph outside the line's band.
                const jump = if (box) |b| !isSpace(ch.cp) and (cy < b.y or cy > b.y + b.h) else false;
                if (prev == '\n' or jump) {
                    try lines.append(gpa, .{ .start = start, .end = i, .rect = box orelse chars[start].rect });
                    start = i;
                    box = null;
                }
            }
            if (!isSpace(ch.cp)) box = unite(box, ch.rect);
        }
        if (start < chars.len) try lines.append(gpa, .{ .start = start, .end = chars.len, .rect = box orelse chars[start].rect });

        const line_of = try gpa.alloc(u32, chars.len);
        errdefer gpa.free(line_of);
        for (lines.items, 0..) |ln, li| @memset(line_of[ln.start..ln.end], @intCast(li));
        return .{ .chars = chars, .lines = try lines.toOwnedSlice(gpa), .line_of = line_of };
    }

    pub fn deinit(self: *PageText, gpa: std.mem.Allocator) void {
        gpa.free(self.chars);
        gpa.free(self.lines);
        gpa.free(self.line_of);
        gpa.free(self.areas);
    }

    const Neighbor = struct {
        gap: f64 = std.math.inf(f64),
        cells: bool = false,
    };

    /// Look for cells in the nearest row on one side of the caption.
    fn tableNeighbor(self: PageText, caption: Rect, above: bool) Neighbor {
        var neighbor: Neighbor = .{};
        var first: ?Line = null;
        for (self.lines) |line| {
            const r = line.rect;
            const gap = if (above) caption.y - (r.y + r.h) else r.y - (caption.y + caption.h);
            if (gap < 0 or gap > 3 * caption.h) continue;
            if (r.x >= caption.x + caption.w or r.x + r.w <= caption.x) continue;
            if (line.end == line.start + 1 and isSpace(self.chars[line.start].cp)) continue;

            // Poppler may return each cell as a line on the same baseline.
            if (first) |prev| {
                const p = prev.rect;
                if (@abs(p.y - r.y) < caption.h / 2 and (p.x + p.w <= r.x or r.x + r.w <= p.x)) {
                    neighbor.cells = true;
                    continue;
                }
            }
            if (gap < neighbor.gap) {
                neighbor = .{ .gap = gap };
                first = line;
            }
        }

        // Or it may merge the cells into one line with large gaps.
        const line = first orelse return neighbor;
        var end = line.rect.x;
        for (self.chars[line.start..line.end]) |ch| {
            if (isSpace(ch.cp)) continue;
            if (end >= caption.x and ch.rect.x <= caption.x + caption.w and ch.rect.x - end >= line.rect.h)
                neighbor.cells = true;
            end = ch.rect.x + ch.rect.w;
        }
        return neighbor;
    }

    /// A link can land just above the caption instead of on the figure or table.
    pub fn previewCaption(self: PageText, top: f64) ?PreviewCaption {
        for (self.lines, 0..) |line, i| {
            const r = line.rect;
            // Check both columns, but don't reach past the next line.
            if (r.y + r.h <= top or r.y > top + @min(r.h, 16)) continue;
            // Poppler can merge two columns into one line of text.
            var kind: ?CaptionKind = null;
            var x: f64 = 0;
            var end: f64 = -std.math.inf(f64);
            for (self.chars[line.start..line.end], line.start..) |ch, j| {
                if (isSpace(ch.cp)) continue;
                if (ch.rect.x - end >= r.h) {
                    if (kind != null) break;
                    kind = captionLabel(self.chars[j..line.end]);
                    x = ch.rect.x;
                }
                end = ch.rect.x + ch.rect.w;
            }
            const label = kind orelse continue;
            var rect: Rect = .{ .x = x, .y = r.y, .w = end - x, .h = r.h };
            if (label == .table) {
                const above = self.tableNeighbor(rect, true);
                const below = self.tableNeighbor(rect, false);
                // Prefer cells to prose, then the closer line. Ties favor rows below.
                const body_above = if (above.cells != below.cells) above.cells else above.gap < below.gap;
                if (!body_above) return .{ .rect = rect, .body_above = false };
            }

            // Include up to three continuation lines, stopping at a gap or column change.
            var bottom = r.y + r.h;
            for (self.lines[i + 1 .. @min(i + 4, self.lines.len)]) |next| {
                const b = next.rect;
                if (b.y + b.h <= bottom or b.y - bottom > 0.75 * r.h) break;
                if (b.x >= r.x + r.w or b.x + b.w <= r.x) break;
                bottom = b.y + b.h;
            }
            rect.h = bottom - r.y;
            return .{ .rect = rect, .body_above = true };
        }
        return null;
    }

    fn word(self: PageText, i: usize) bool {
        return !isSpace(self.chars[i].cp);
    }

    fn newline(self: PageText, i: usize) bool {
        return self.chars[i].cp == '\n';
    }

    pub fn right(self: PageText, i: usize) usize {
        var j = i + 1;
        while (j < self.chars.len and self.newline(j)) j += 1;
        return if (j < self.chars.len) j else i;
    }

    pub fn left(self: PageText, i: usize) usize {
        var j = i;
        while (j > 0) {
            j -= 1;
            if (!self.newline(j)) return j;
        }
        return i;
    }

    /// Start of the next word (vim `w`).
    pub fn wordForward(self: PageText, i: usize) usize {
        const n = self.chars.len;
        var j = i;
        while (j < n and self.word(j)) j += 1;
        while (j < n and !self.word(j)) j += 1;
        return if (j < n) j else i;
    }

    /// Start of the current or previous word (vim `b`).
    pub fn wordBackward(self: PageText, i: usize) usize {
        if (i == 0) return 0;
        var j = i - 1;
        while (j > 0 and !self.word(j)) j -= 1;
        while (j > 0 and self.word(j - 1)) j -= 1;
        return if (self.word(j)) j else i;
    }

    /// End of the current or next word (vim `e`).
    pub fn wordEnd(self: PageText, i: usize) usize {
        const n = self.chars.len;
        var j = i + 1;
        while (j < n and !self.word(j)) j += 1;
        while (j + 1 < n and self.word(j + 1)) j += 1;
        return if (j < n) j else i;
    }

    pub fn lineStart(self: PageText, i: usize) usize {
        return self.lines[self.line_of[i]].start;
    }

    pub fn lineEnd(self: PageText, i: usize) usize {
        const ln = self.lines[self.line_of[i]];
        var j = ln.end - 1;
        while (j > ln.start and self.newline(j)) j -= 1;
        return j;
    }

    /// The char on the line `delta` lines away closest to char `i` horizontally.
    pub fn lineMove(self: PageText, i: usize, delta: isize) usize {
        const cur: isize = self.line_of[i];
        const target = std.math.clamp(cur + delta, 0, @as(isize, @intCast(self.lines.len)) - 1);
        if (target == cur) return i;
        const r = self.chars[i].rect;
        return self.closestInLine(@intCast(target), r.x + r.w / 2);
    }

    fn closestInLine(self: PageText, li: usize, x: f64) usize {
        const ln = self.lines[li];
        var best = ln.start;
        var best_d = std.math.inf(f64);
        for (ln.start..ln.end) |j| {
            if (self.newline(j)) continue;
            const r = self.chars[j].rect;
            const d = if (x < r.x) r.x - x else if (x > r.x + r.w) x - r.x - r.w else 0;
            if (d < best_d) {
                best = j;
                best_d = d;
            }
        }
        return best;
    }

    /// The char nearest to the point (x, y), or null on an empty page.
    pub fn nearest(self: PageText, x: f64, y: f64) ?usize {
        if (self.lines.len == 0) return null;
        // The column first, or a line in the next one could be nearer.
        const area = if (self.areas.len > 0) self.areas[nearestBox(Area, self.areas, x, y)] else Area{ .start = 0, .end = self.lines.len, .rect = undefined };
        return self.closestInLine(area.start + nearestBox(Line, self.lines[area.start..area.end], x, y), x);
    }

    fn nearestBox(comptime T: type, items: []const T, x: f64, y: f64) usize {
        var best: usize = 0;
        var best_d = std.math.inf(f64);
        for (items, 0..) |item, i| {
            const r = item.rect;
            const dy = if (y < r.y) r.y - y else if (y > r.y + r.h) y - r.y - r.h else 0;
            const dx = if (x < r.x) r.x - x else if (x > r.x + r.w) x - r.x - r.w else 0;
            // Vertical distance dominates so the pointer's own line wins.
            const d = dy * 1000 + dx;
            if (d < best_d) {
                best = i;
                best_d = d;
            }
        }
        return best;
    }

    /// First char of the first line whose bottom edge is below `y`.
    /// Whether char `i` begins a word: a run of visible chars, first in its line
    /// or after white space, holding a letter or digit (so dot leaders don't count).
    pub fn wordStart(self: PageText, i: usize) bool {
        if (!self.word(i)) return false;
        const ln = self.lines[self.line_of[i]];
        if (i != ln.start and self.word(i - 1)) return false;
        var j = i;
        while (j < ln.end and self.word(j)) : (j += 1) {
            const cp = self.chars[j].cp;
            if (cp >= 0xc0 or std.ascii.isAlphanumeric(@intCast(@min(cp, 127)))) return true;
        }
        return false;
    }

    /// Last char of the run of visible chars that contains `i`, within its line.
    pub fn runEnd(self: PageText, i: usize) usize {
        const end = self.lines[self.line_of[i]].end;
        var j = i;
        while (j + 1 < end and self.word(j + 1)) j += 1;
        return j;
    }

    pub fn firstBelow(self: PageText, y: f64) usize {
        for (self.lines) |ln| if (ln.rect.y + ln.rect.h > y) return ln.start;
        return 0;
    }

    /// Appends one box per line covered by chars a..b (inclusive, either order),
    /// trimmed of leading and trailing white space.
    pub fn selectionRects(self: PageText, gpa: std.mem.Allocator, a: usize, b: usize, out: *std.ArrayList(Rect)) !void {
        if (self.chars.len == 0) return;
        const lo = @min(a, b);
        const hi = @min(@max(a, b), self.chars.len - 1);
        var li: usize = self.line_of[lo];
        while (li <= self.line_of[hi]) : (li += 1) {
            const ln = self.lines[li];
            var box: ?Rect = null;
            for (@max(lo, ln.start)..@min(hi + 1, ln.end)) |j| {
                if (self.word(j)) box = unite(box, self.chars[j].rect);
            }
            if (box) |r| {
                var r_ = r;
                // Stop at the lines above and below, selected or not, so
                // this and any other highlight there meet without overlap.
                if (li > 0) {
                    var prev = self.lines[li - 1].rect;
                    separate(&prev, &r_);
                }
                if (li + 1 < self.lines.len) {
                    var next = self.lines[li + 1].rect;
                    separate(&r_, &next);
                }
                try out.append(gpa, r_);
            }
        }
    }

    /// Appends the text whose glyph centers lie in any of `rects`, with one
    /// space for each gap, and returns its first char.
    pub fn coveredText(self: PageText, gpa: std.mem.Allocator, rects: []const Rect, out: *std.ArrayList(u8)) !?usize {
        var first: ?usize = null;
        var gap = false;
        for (self.chars, 0..) |ch, i| {
            const x = ch.rect.x + ch.rect.w / 2;
            const y = ch.rect.y + ch.rect.h / 2;
            const covered = self.word(i) and for (rects) |r| {
                if (x >= r.x and x <= r.x + r.w and y >= r.y and y <= r.y + r.h) break true;
            } else false;
            if (!covered) {
                gap = true;
                continue;
            }
            var enc: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(ch.cp, &enc) catch continue;
            if (gap and first != null) try out.append(gpa, ' ');
            try out.appendSlice(gpa, enc[0..len]);
            gap = false;
            if (first == null) first = i;
        }
        return first;
    }

    /// Number of non-space chars in a..b (inclusive).
    pub fn countWordChars(self: PageText, a: usize, b: usize) usize {
        var n: usize = 0;
        for (@min(a, b)..@max(a, b) + 1) |j| {
            if (j < self.chars.len and self.word(j)) n += 1;
        }
        return n;
    }

    /// An occurrence: its box on the first line and the box around the others.
    pub const Hit = struct { rect: Rect, rest: ?Rect = null };

    /// Appends the occurrences of `needle` (UTF-8). Code points are compared
    /// after `fold`; any white space matches any other.
    pub fn find(self: PageText, gpa: std.mem.Allocator, needle: []const u8, fold: *const fn (u21) u21, out: *std.ArrayList(Hit)) !void {
        var q: std.ArrayList(u21) = .empty;
        defer q.deinit(gpa);
        const view = std.unicode.Utf8View.init(needle) catch return;
        var it = view.iterator();
        while (it.nextCodepoint()) |cp| try q.append(gpa, fold(cp));
        const n = q.items.len;
        if (n == 0) return;
        var s: usize = 0;
        while (s + n <= self.chars.len) {
            const hit = for (q.items, self.chars[s..][0..n]) |a, ch| {
                const b = fold(ch.cp);
                if (a != b and !(isSpace(a) and isSpace(b))) break false;
            } else true;
            if (!hit) {
                s += 1;
                continue;
            }
            var first: ?Rect = null;
            var rest: ?Rect = null;
            var line: usize = 0;
            for (s..s + n) |j| {
                if (!self.word(j)) continue;
                if (first == null) line = self.line_of[j];
                const box = if (self.line_of[j] == line) &first else &rest;
                box.* = unite(box.*, self.chars[j].rect);
            }
            if (first) |r| try out.append(gpa, .{ .rect = r, .rest = rest });
            s += n;
        }
    }
};

const t = std.testing;

/// Lays out `s` on a grid: 10 pt per column, 20 pt per row, glyphs 12 pt tall.
/// A newline gets the box of the glyph before it, as Poppler does.
fn grid(s: []const u8) !PageText {
    const chars = try t.allocator.alloc(Char, s.len);
    var col: f64 = 0;
    var row: f64 = 0;
    for (s, 0..) |ch, i| {
        if (ch == '\n') {
            chars[i] = .{ .cp = '\n', .rect = if (i > 0) chars[i - 1].rect else .{ .x = 0, .y = 0, .w = 0, .h = 12 } };
            col = 0;
            row += 1;
        } else {
            chars[i] = .{ .cp = ch, .rect = .{ .x = col * 10, .y = row * 20, .w = 10, .h = 12 } };
            col += 1;
        }
    }
    return PageText.init(t.allocator, chars);
}

test "table preview favors the nearer rows and defaults to below" {
    var p = try grid("Table 1: top\nA  12\nB  23\nTab. 2: bottom\n\nParagraph");
    defer p.deinit(t.allocator);
    try t.expect(!p.previewCaption(0).?.body_above);
    try t.expect(p.previewCaption(55).?.body_above);

    var tie = try grid("Prose\nTABLE IV. Results\nRows");
    defer tie.deinit(t.allocator);
    try t.expect(!tie.previewCaption(20).?.body_above);
    tie.lines[2].rect.x = 300; // Ignore the adjacent column.
    try t.expect(tie.previewCaption(20).?.body_above);
}

test "cell gaps distinguish rows from a wrapped table caption" {
    var p = try grid("Run   Count\nA     21\nTable 3: long\ncaption\n\nBody");
    defer p.deinit(t.allocator);
    const cap = p.previewCaption(40).?;
    try t.expect(cap.body_above);
    try t.expectEqual(32, cap.rect.h);
}

test "Poppler can return each cell as a separate line at the same height" {
    var p = try grid("Run\n21\nTABLE II: long\ncaption");
    defer p.deinit(t.allocator);
    p.lines[1].rect.y = 0;
    p.lines[1].rect.x = 80;
    try t.expect(p.previewCaption(40).?.body_above);
}

test "ordinary headings are not table captions" {
    var p = try grid("Table of contents\nTabular data\nTable Index");
    defer p.deinit(t.allocator);
    for (p.lines) |line| try t.expectEqual(null, p.previewCaption(line.rect.y));
}

test "figure captions match a numbered label near the link destination" {
    var p = try grid("Heading\n Figure 12: plot\ncontinued\n\nBody");
    defer p.deinit(t.allocator);
    try t.expectEqual(null, p.previewCaption(0));
    try t.expectEqual(null, p.previewCaption(6)); // Inside the heading, not the next line.
    try t.expectEqual(32, p.previewCaption(15).?.rect.h);
    try t.expectEqual(32, p.previewCaption(22).?.rect.h);
    try t.expectEqual(null, p.previewCaption(75));

    var short = try grid("  FIG. 2. Result");
    defer short.deinit(t.allocator);
    try t.expectEqual(12, short.previewCaption(0).?.rect.h);
    var other = try grid("Figurative language\nTable 1\n\nFigure 4: far below");
    defer other.deinit(t.allocator);
    try t.expectEqual(null, other.previewCaption(0));
    try t.expectEqual(20, other.previewCaption(20).?.rect.y);
    try t.expectEqual(null, other.previewCaption(33));
}

test "figure caption can follow body text at the same height in another column" {
    var p = try grid("Body text\nFigure 3: right column");
    defer p.deinit(t.allocator);
    p.lines[1].rect.x = 240;
    p.lines[1].rect.y = 0;
    try t.expectEqual(12, p.previewCaption(0).?.rect.h);
}

test "a wide column gap can precede a caption on a merged line" {
    var p = try grid("Body Figure 3: caption");
    defer p.deinit(t.allocator);
    try t.expectEqual(null, p.previewCaption(0));
    for (p.chars[5..]) |*ch| ch.rect.x += 30;
    const caption = p.previewCaption(0).?.rect;
    try t.expectEqual(80, caption.x);
    try t.expectEqual(170, caption.w);
}

test "lines split at newlines" {
    var p = try grid("ab cd\nef");
    defer p.deinit(t.allocator);
    try t.expectEqual(@as(usize, 2), p.lines.len);
    try t.expectEqual(@as(usize, 6), p.lines[1].start);
    try t.expectEqual(@as(f64, 50), p.lines[0].rect.w);
}

test "word motions" {
    var p = try grid("ab cd\nef");
    defer p.deinit(t.allocator);
    try t.expectEqual(@as(usize, 3), p.wordForward(0));
    try t.expectEqual(@as(usize, 6), p.wordForward(3));
    try t.expectEqual(@as(usize, 6), p.wordForward(6));
    try t.expectEqual(@as(usize, 3), p.wordBackward(6));
    try t.expectEqual(@as(usize, 0), p.wordBackward(3));
    try t.expectEqual(@as(usize, 1), p.wordEnd(0));
    try t.expectEqual(@as(usize, 4), p.wordEnd(1));
    try t.expectEqual(@as(usize, 6), p.right(4));
    try t.expectEqual(@as(usize, 4), p.left(6));
}

fn asciiLower(cp: u21) u21 {
    return if (cp < 128) std.ascii.toLower(@intCast(cp)) else cp;
}

fn identity(cp: u21) u21 {
    return cp;
}

test "find matches, folded and across line breaks" {
    var p = try grid("Ab cd\nab");
    defer p.deinit(t.allocator);
    var out: std.ArrayList(PageText.Hit) = .empty;
    defer out.deinit(t.allocator);
    try p.find(t.allocator, "ab", asciiLower, &out);
    try t.expectEqual(@as(usize, 2), out.items.len);
    try t.expectEqual(@as(f64, 20), out.items[1].rect.y);
    try t.expectEqual(@as(?Rect, null), out.items[1].rest);
    out.clearRetainingCapacity();
    try p.find(t.allocator, "ab", identity, &out);
    try t.expectEqual(@as(usize, 1), out.items.len);
    try t.expectEqual(@as(f64, 20), out.items[0].rect.y);
    out.clearRetainingCapacity();
    // The newline matches the space; one match with a box on each line.
    try p.find(t.allocator, "d a", identity, &out);
    try t.expectEqual(@as(usize, 1), out.items.len);
    try t.expectEqual(Rect{ .x = 40, .y = 0, .w = 10, .h = 12 }, out.items[0].rect);
    try t.expectEqual(Rect{ .x = 0, .y = 20, .w = 10, .h = 12 }, out.items[0].rest.?);
}

test "line motions" {
    var p = try grid("ab cd\nef");
    defer p.deinit(t.allocator);
    try t.expectEqual(@as(usize, 7), p.lineMove(3, 1));
    try t.expectEqual(@as(usize, 1), p.lineMove(7, -1));
    try t.expectEqual(@as(usize, 7), p.lineMove(7, 1));
    try t.expectEqual(@as(usize, 0), p.lineStart(4));
    try t.expectEqual(@as(usize, 4), p.lineEnd(1));
    try t.expectEqual(@as(usize, 6), p.firstBelow(13));
}

test "nearest char to a point" {
    var p = try grid("ab cd\nef");
    defer p.deinit(t.allocator);
    try t.expectEqual(@as(?usize, 7), p.nearest(12, 25));
    try t.expectEqual(@as(?usize, 4), p.nearest(300, -40));
    try t.expectEqual(@as(?usize, 6), p.nearest(-5, 200));
}

test "selection boxes per line" {
    var p = try grid("ab cd\nef");
    defer p.deinit(t.allocator);
    var out: std.ArrayList(Rect) = .empty;
    defer out.deinit(t.allocator);
    try p.selectionRects(t.allocator, 6, 1, &out);
    try t.expectEqual(@as(usize, 2), out.items.len);
    try t.expectEqual(Rect{ .x = 10, .y = 0, .w = 40, .h = 12 }, out.items[0]);
    try t.expectEqual(Rect{ .x = 0, .y = 20, .w = 10, .h = 12 }, out.items[1]);
    try t.expectEqual(@as(usize, 4), p.countWordChars(1, 6));
}

test "word starts" {
    var p = try grid(" ab . cd\n  \nef");
    defer p.deinit(t.allocator);
    var starts: [16]usize = undefined;
    var n: usize = 0;
    for (0..p.chars.len) |i| if (p.wordStart(i)) {
        starts[n] = i;
        n += 1;
    };
    try t.expectEqualSlices(usize, &.{ 1, 6, 12 }, starts[0..n]);
    try t.expectEqual(@as(usize, 2), p.runEnd(1));
    try t.expectEqual(@as(usize, 13), p.runEnd(12));
}

test "separate cuts overlapping lines at the middle" {
    var a: Rect = .{ .x = 0, .y = 0, .w = 50, .h = 10 };
    var b: Rect = .{ .x = 10, .y = 8, .w = 50, .h = 10 };
    separate(&b, &a);
    try t.expectEqual(@as(f64, 9), a.y + a.h);
    try t.expectEqual(@as(f64, 9), b.y);
    try t.expectEqual(@as(f64, 18), b.y + b.h);
    // Same line (overlap of half the height or more): unchanged.
    var c: Rect = .{ .x = 0, .y = 0, .w = 10, .h = 10 };
    var e: Rect = .{ .x = 5, .y = 4, .w = 10, .h = 10 };
    separate(&c, &e);
    try t.expectEqual(@as(f64, 10), c.h);
    try t.expectEqual(@as(f64, 4), e.y);
    // Side by side columns: unchanged.
    var f: Rect = .{ .x = 0, .y = 0, .w = 10, .h = 10 };
    var g: Rect = .{ .x = 20, .y = 8, .w = 10, .h = 10 };
    separate(&f, &g);
    try t.expectEqual(@as(f64, 10), f.h);
}

test "selection rects of tall glyphs do not overlap" {
    // Rows 10 pt apart, glyphs 12 pt tall: neighbors overlap by 2 pt.
    const s = "ab\ncd\nef";
    const chars = try t.allocator.alloc(Char, s.len);
    var row: f64 = 0;
    var col: f64 = 0;
    for (s, 0..) |ch, i| {
        if (ch == '\n') {
            chars[i] = .{ .cp = '\n', .rect = chars[i - 1].rect };
            row += 1;
            col = 0;
        } else {
            chars[i] = .{ .cp = ch, .rect = .{ .x = col * 10, .y = row * 10, .w = 10, .h = 12 } };
            col += 1;
        }
    }
    var p = try PageText.init(t.allocator, chars);
    defer p.deinit(t.allocator);
    var rects: std.ArrayList(Rect) = .empty;
    defer rects.deinit(t.allocator);
    try p.selectionRects(t.allocator, 0, s.len - 1, &rects);
    try t.expectEqual(@as(usize, 3), rects.items.len);
    try t.expectEqual(@as(f64, 0), rects.items[0].y);
    try t.expectEqual(@as(f64, 11), rects.items[0].y + rects.items[0].h);
    try t.expectEqual(@as(f64, 11), rects.items[1].y);
    try t.expectEqual(@as(f64, 21), rects.items[1].y + rects.items[1].h);
    try t.expectEqual(@as(f64, 21), rects.items[2].y);
    try t.expectEqual(@as(f64, 32), rects.items[2].y + rects.items[2].h);
    // A highlight of the middle line alone stops at the same edges.
    rects.clearRetainingCapacity();
    try p.selectionRects(t.allocator, 3, 4, &rects);
    try t.expectEqual(@as(f64, 11), rects.items[0].y);
    try t.expectEqual(@as(f64, 21), rects.items[0].y + rects.items[0].h);
}

test "covered text takes each char once, in page order" {
    // Two rows 10 pt apart; the H is so tall that its box reaches the first row.
    const s = "ab cd\nH ef";
    const chars = try t.allocator.alloc(Char, s.len);
    for (s, chars, 0..) |ch, *out, i| {
        const row: f64 = if (i < 6) 0 else 10;
        const col: f64 = @floatFromInt(if (i < 6) i else i - 6);
        out.* = .{ .cp = ch, .rect = .{ .x = col * 10, .y = row, .w = 10, .h = 10 } };
    }
    chars[6].rect.y = 4;
    chars[6].rect.h = 18;
    var p = try PageText.init(t.allocator, chars);
    defer p.deinit(t.allocator);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(t.allocator);
    // The rectangles overlap and are not in page order.
    const both = [_]Rect{ .{ .x = 0, .y = 8, .w = 40, .h = 12 }, .{ .x = 30, .y = 0, .w = 20, .h = 16 } };
    try t.expectEqual(@as(?usize, 3), try p.coveredText(t.allocator, &both, &out));
    try t.expectEqualStrings("cd H ef", out.items);
    out.clearRetainingCapacity();
    try t.expectEqual(@as(?usize, 0), try p.coveredText(t.allocator, &.{.{ .x = 0, .y = 0, .w = 50, .h = 10 }}, &out));
    try t.expectEqualStrings("ab cd", out.items);
    out.clearRetainingCapacity();
    try t.expectEqual(@as(?usize, null), try p.coveredText(t.allocator, &.{.{ .x = 0, .y = 50, .w = 50, .h = 10 }}, &out));
    try t.expectEqualStrings("", out.items);
}
