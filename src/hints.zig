//! Fixed-length labels for keyboard link hints.

const std = @import("std");

/// Home row first, so small sets get home-row labels.
pub const alphabet = "asdfghjklqwertyuiopzxcvbnm";

/// Shortest label length that gives every one of `n` links a unique label.
pub fn labelLen(n: usize) usize {
    var len: usize = 1;
    var cap: usize = alphabet.len;
    while (cap < n) : (len += 1) cap *= alphabet.len;
    return len;
}

pub fn label(index: usize, len: usize, buf: []u8) []const u8 {
    var i = index;
    var k = len;
    while (k > 0) {
        k -= 1;
        buf[k] = alphabet[i % alphabet.len];
        i /= alphabet.len;
    }
    return buf[0..len];
}

test "labels are unique and fixed length" {
    try std.testing.expectEqual(@as(usize, 1), labelLen(26));
    try std.testing.expectEqual(@as(usize, 2), labelLen(27));
    var a: [4]u8 = undefined;
    var b: [4]u8 = undefined;
    try std.testing.expectEqualStrings("as", label(1, 2, &a));
    try std.testing.expect(!std.mem.eql(u8, label(26, 2, &a), label(27, 2, &b)));
}
