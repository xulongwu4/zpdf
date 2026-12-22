//! Positions to go back and forward to, as in a browser. Pure data, no GTK.

const std = @import("std");
const Anchor = @import("layout.zig").Anchor;

const capacity = 64;

/// `list[0..pos]` are the positions to go back to, oldest first, and
/// `list[pos..len]` the ones to go forward to, nearest first. Moving swaps the
/// current position with the one gone to, so each step can be undone.
pub const Jumps = struct {
    list: [capacity]Anchor = undefined,
    len: usize = 0,
    pos: usize = 0,

    /// Records `from`, the position a jump leaves. Drops the forward
    /// positions, and the oldest one when the list is full.
    pub fn push(self: *Jumps, from: Anchor) void {
        if (self.pos == capacity) {
            std.mem.copyForwards(Anchor, self.list[0 .. capacity - 1], self.list[1..]);
            self.pos -= 1;
        }
        self.list[self.pos] = from;
        self.pos += 1;
        self.len = self.pos;
    }

    /// The position to go back to from `cur`, or null at the oldest one.
    pub fn back(self: *Jumps, cur: Anchor) ?Anchor {
        if (self.pos == 0) return null;
        self.pos -= 1;
        return self.exchange(self.pos, cur);
    }

    /// The position to go forward to from `cur`, or null at the newest one.
    pub fn forward(self: *Jumps, cur: Anchor) ?Anchor {
        if (self.pos == self.len) return null;
        self.pos += 1;
        return self.exchange(self.pos - 1, cur);
    }

    /// The position before the last jump, with `cur` put in its place.
    pub fn swap(self: *Jumps, cur: Anchor) ?Anchor {
        if (self.pos == 0) return null;
        return self.exchange(self.pos - 1, cur);
    }

    fn exchange(self: *Jumps, i: usize, cur: Anchor) Anchor {
        defer self.list[i] = cur;
        return self.list[i];
    }
};

const t = std.testing;

fn at(page: usize) Anchor {
    return .{ .page = page, .offset_pt = 0 };
}

test "back and forward retrace the same positions" {
    var j: Jumps = .{};
    j.push(at(1)); // 1 -> 5
    j.push(at(5)); // 5 -> 9
    try t.expectEqual(@as(usize, 5), j.back(at(9)).?.page);
    try t.expectEqual(@as(usize, 1), j.back(at(5)).?.page);
    try t.expectEqual(null, j.back(at(1)));
    try t.expectEqual(@as(usize, 5), j.forward(at(1)).?.page);
    try t.expectEqual(@as(usize, 9), j.forward(at(5)).?.page);
    try t.expectEqual(null, j.forward(at(9)));
}

test "forward returns to where back was pressed, after scrolling" {
    var j: Jumps = .{};
    j.push(at(1));
    try t.expectEqual(@as(usize, 1), j.back(at(12)).?.page);
    try t.expectEqual(@as(usize, 12), j.forward(at(2)).?.page);
    try t.expectEqual(@as(usize, 2), j.back(at(12)).?.page);
}

test "a new jump drops the forward positions" {
    var j: Jumps = .{};
    j.push(at(1));
    j.push(at(5));
    _ = j.back(at(9));
    j.push(at(5));
    try t.expectEqual(null, j.forward(at(20)));
    try t.expectEqual(@as(usize, 5), j.back(at(20)).?.page);
    try t.expectEqual(@as(usize, 1), j.back(at(5)).?.page);
}

test "swap toggles with the last position and keeps the forward ones" {
    var j: Jumps = .{};
    try t.expectEqual(null, j.swap(at(3)));
    j.push(at(1));
    j.push(at(5));
    _ = j.back(at(9));
    try t.expectEqual(@as(usize, 1), j.swap(at(5)).?.page);
    try t.expectEqual(@as(usize, 5), j.swap(at(1)).?.page);
    try t.expectEqual(@as(usize, 9), j.forward(at(5)).?.page);
}

test "a full list drops the oldest position" {
    var j: Jumps = .{};
    for (0..capacity + 1) |i| j.push(at(i));
    var cur = at(capacity + 1);
    var n: usize = 0;
    while (j.back(cur)) |a| : (n += 1) cur = a;
    try t.expectEqual(capacity, n);
    try t.expectEqual(@as(usize, 1), cur.page);
}
