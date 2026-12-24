//! A search through a document, one page at a time. It starts at the page on
//! screen and wraps around, so that the nearest matches come first.
const std = @import("std");
const layout = @import("layout.zig");

pub const Match = struct {
    page: usize,
    rect: layout.Rect,
    /// The part on the next line, when the match runs over a line break.
    rest: ?layout.Rect = null,
};

pub const Scan = struct {
    /// Position on screen when the search started.
    from: layout.Anchor,
    pages: usize,
    /// Number of pages searched.
    done: usize = 0,

    /// The page to search now, or null when all are done.
    pub fn page(s: Scan) ?usize {
        return if (s.done < s.pages) (s.from.page + s.done) % s.pages else null;
    }

    pub fn percent(s: Scan) usize {
        return if (s.pages == 0) 100 else s.done * 100 / s.pages;
    }

    /// Index of the first match at or after `from`, once it is known. The
    /// matches are in the order in which the pages were searched.
    pub fn first(s: Scan, matches: []const Match) ?usize {
        for (matches, 0..) |m, i| {
            if (m.page != s.from.page or m.rect.y >= s.from.offset_pt) return i;
        }
        return if (s.page() == null and matches.len > 0) 0 else null;
    }

    /// Puts the matches of a finished scan in page order. Returns the new
    /// index of match `i`.
    pub fn sort(s: Scan, matches: []Match, i: ?usize) ?usize {
        const wrapped = for (matches, 0..) |m, k| {
            if (m.page < s.from.page) break k;
        } else return i;
        std.mem.rotate(Match, matches, wrapped);
        return ((i orelse return null) + matches.len - wrapped) % matches.len;
    }
};

const t = std.testing;

fn at(page: usize, y: f64) Match {
    return .{ .page = page, .rect = .{ .x = 0, .y = y, .w = 1, .h = 1 } };
}

test "scan starts at the current page and wraps around" {
    var s: Scan = .{ .from = .{ .page = 2, .offset_pt = 0 }, .pages = 4 };
    for ([_]usize{ 2, 3, 0, 1 }) |want| {
        try t.expectEqual(want, s.page().?);
        s.done += 1;
    }
    try t.expectEqual(null, s.page());
    try t.expectEqual(100, s.percent());
}

test "first match at or after the position" {
    var s: Scan = .{ .from = .{ .page = 2, .offset_pt = 50 }, .pages = 4, .done = 1 };
    const above = [_]Match{at(2, 10)};
    // A later page can still have a nearer one.
    try t.expectEqual(null, s.first(&above));
    try t.expectEqual(1, s.first(&.{ at(2, 10), at(2, 50) }));
    s.done = 3;
    try t.expectEqual(1, s.first(&.{ at(2, 10), at(0, 5) }));
    s.done = 4;
    try t.expectEqual(0, s.first(&above));
    try t.expectEqual(null, s.first(&.{}));
}

test "sort puts matches in page order and follows the current one" {
    const s: Scan = .{ .from = .{ .page = 2, .offset_pt = 0 }, .pages = 4, .done = 4 };
    var m = [_]Match{ at(2, 1), at(3, 1), at(3, 2), at(0, 1), at(1, 1) };
    try t.expectEqual(3, s.sort(&m, 1));
    for ([_]usize{ 0, 1, 2, 3, 3 }, m) |want, x| try t.expectEqual(want, x.page);

    var tail = [_]Match{ at(2, 1), at(3, 1) };
    try t.expectEqual(1, s.sort(&tail, 1));
    var head = [_]Match{ at(0, 1), at(1, 1) };
    try t.expectEqual(1, s.sort(&head, 1));
    try t.expectEqual(null, s.sort(&m, null));
}
