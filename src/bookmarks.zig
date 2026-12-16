//! Bookmarks: named positions in a document, kept sorted by position. A mark
//! (`ma`) is a bookmark with a one-letter name. Pure, no GTK.

const std = @import("std");

/// `offset` is in points below the top of `page` (0-based); it is negative
/// in the gap above the page.
pub const Bookmark = struct { name: []const u8, page: u32, offset: f64 = 0 };

pub const List = std.ArrayList(Bookmark);

pub fn find(items: []const Bookmark, name: []const u8) ?usize {
    for (items, 0..) |b, i| if (std.mem.eql(u8, b.name, name)) return i;
    return null;
}

/// Puts `name` at the position, moving the bookmark when the name exists.
/// The list owns a copy of the name. Returns the bookmark's index.
pub fn set(list: *List, gpa: std.mem.Allocator, name: []const u8, page: u32, offset: f64) !usize {
    try list.ensureUnusedCapacity(gpa, 1);
    const owned = if (find(list.items, name)) |i| list.orderedRemove(i).name else try gpa.dupe(u8, name);
    var at: usize = 0;
    for (list.items) |b| {
        if (b.page > page or (b.page == page and b.offset > offset)) break;
        at += 1;
    }
    list.insertAssumeCapacity(at, .{ .name = owned, .page = page, .offset = offset });
    return at;
}

pub fn remove(list: *List, gpa: std.mem.Allocator, i: usize) void {
    gpa.free(list.orderedRemove(i).name);
}

pub fn deinit(list: *List, gpa: std.mem.Allocator) void {
    for (list.items) |b| gpa.free(b.name);
    list.deinit(gpa);
}

const t = std.testing;

test "set keeps the list sorted by position" {
    var list: List = .empty;
    defer deinit(&list, t.allocator);
    try t.expectEqual(@as(usize, 0), try set(&list, t.allocator, "proof", 7, 100));
    try t.expectEqual(@as(usize, 0), try set(&list, t.allocator, "intro", 0, -4));
    try t.expectEqual(@as(usize, 1), try set(&list, t.allocator, "a", 7, 20));
    try t.expectEqual(@as(usize, 3), try set(&list, t.allocator, "end", 7, 100));
    try t.expectEqualStrings("intro", list.items[0].name);
    try t.expectEqualStrings("a", list.items[1].name);
    try t.expectEqualStrings("proof", list.items[2].name);
    try t.expectEqualStrings("end", list.items[3].name);
}

test "set moves an existing name" {
    var list: List = .empty;
    defer deinit(&list, t.allocator);
    _ = try set(&list, t.allocator, "a", 1, 0);
    _ = try set(&list, t.allocator, "b", 2, 0);
    try t.expectEqual(@as(usize, 1), try set(&list, t.allocator, "a", 5, 30));
    try t.expectEqual(@as(usize, 2), list.items.len);
    try t.expectEqualStrings("b", list.items[0].name);
    try t.expectEqual(@as(u32, 5), list.items[1].page);
    try t.expectEqual(@as(f64, 30), list.items[1].offset);
}

test "find and remove" {
    var list: List = .empty;
    defer deinit(&list, t.allocator);
    _ = try set(&list, t.allocator, "a", 1, 0);
    _ = try set(&list, t.allocator, "chapter 2", 2, 0);
    try t.expectEqual(@as(?usize, 1), find(list.items, "chapter 2"));
    try t.expectEqual(@as(?usize, null), find(list.items, "chapter"));
    remove(&list, t.allocator, 0);
    try t.expectEqual(@as(?usize, 0), find(list.items, "chapter 2"));
    try t.expectEqual(@as(?usize, null), find(list.items, "a"));
}
