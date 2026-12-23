//! Markdown export of a document's annotations. Pure, no GTK.

const std = @import("std");

pub const Item = struct {
    /// 0-based.
    page: usize,
    /// What the annotation is, such as "Highlight" or "Note".
    kind: []const u8,
    /// Page text under a text markup; empty for other kinds.
    quote: []const u8 = "",
    comment: []const u8 = "",
};

/// Appends the notes under one heading per page. `items` are in page order.
pub fn write(gpa: std.mem.Allocator, out: *std.ArrayList(u8), title: []const u8, path: []const u8, items: []const Item) !void {
    try out.print(gpa, "# {s}\n\n{s}\n", .{ title, path });
    var page: ?usize = null;
    for (items) |it| {
        if (page != it.page) try out.print(gpa, "\n## Page {d}\n", .{it.page + 1});
        page = it.page;
        try out.append(gpa, '\n');
        if (it.quote.len > 0) {
            try out.appendSlice(gpa, "> ");
            try appendQuote(gpa, out, it.quote);
            if (!std.mem.eql(u8, it.kind, "Highlight")) {
                try out.appendSlice(gpa, " *(");
                for (it.kind) |ch| try out.append(gpa, std.ascii.toLower(ch));
                try out.appendSlice(gpa, ")*");
            }
            try out.append(gpa, '\n');
            if (it.comment.len == 0) continue;
            try out.append(gpa, '\n');
        } else try out.print(gpa, "**{s}:** ", .{it.kind});
        try appendComment(gpa, out, it.comment);
        try out.append(gpa, '\n');
    }
}

/// A comment is kept as typed, so it can hold Markdown. PDF viewers may
/// store its line breaks as CR.
fn appendComment(gpa: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    for (s, 0..) |ch, i| {
        if (ch != '\r') try out.append(gpa, ch) else if (i + 1 == s.len or s[i + 1] != '\n') try out.append(gpa, '\n');
    }
}

/// Page text on one line: words hyphenated at a line end are joined and
/// characters that Markdown would interpret are escaped.
fn appendQuote(gpa: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    var i: usize = 0;
    while (i < s.len) {
        if (hyphenBreak(s, i)) |next| {
            i = next;
            continue;
        }
        const ch = s[i];
        const special = switch (ch) {
            '\\', '*', '_', '`', '<' => true,
            '#', '-', '+', '>' => i == 0,
            else => false,
        };
        if (special) try out.append(gpa, '\\');
        try out.append(gpa, ch);
        i += 1;
    }
}

/// When a word is broken at `i` ("exam- ple"), where its second half starts.
/// Lines are joined by a space here, so "pre- and post-" looks the same and
/// is told apart by its next word. A word that already has a hyphen keeps
/// this one too ("state-of- the-art").
pub fn hyphenBreak(s: []const u8, i: usize) ?usize {
    const len: usize = if (s[i] == '-') 1 else if (std.mem.startsWith(u8, s[i..], "\u{2010}")) 3 else {
        if (!std.mem.startsWith(u8, s[i..], "\u{ad}")) return null;
        return if (i + 2 < s.len and s[i + 2] == ' ') i + 3 else i + 2;
    };
    const next = i + len + 1;
    if (i == 0 or next >= s.len or s[next - 1] != ' ' or !std.ascii.isLower(s[next])) return null;
    if (!std.ascii.isAlphabetic(s[i - 1]) and s[i - 1] < 0x80) return null;
    const start = if (std.mem.lastIndexOfScalar(u8, s[0..i], ' ')) |k| k + 1 else 0;
    if (std.mem.indexOfScalar(u8, s[start..i], '-') != null) return null;
    const end = std.mem.indexOfScalarPos(u8, s, next, ' ') orelse s.len;
    for ([_][]const u8{ "and", "or", "to" }) |w| if (std.mem.eql(u8, s[next..end], w)) return null;
    return next;
}

const t = std.testing;

fn expectQuote(want: []const u8, s: []const u8) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(t.allocator);
    try appendQuote(t.allocator, &out, s);
    try t.expectEqualStrings(want, out.items);
}

test "notes are grouped by page" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(t.allocator);
    try write(t.allocator, &out, "A Paper", "/tmp/a.pdf", &.{
        .{ .page = 0, .kind = "Highlight", .quote = "first claim" },
        .{ .page = 0, .kind = "Highlight", .quote = "second", .comment = "is it?\rsee [2]" },
        .{ .page = 4, .kind = "Underline", .quote = "third" },
        .{ .page = 4, .kind = "Note", .comment = "a\r\nb" },
    });
    try t.expectEqualStrings(
        \\# A Paper
        \\
        \\/tmp/a.pdf
        \\
        \\## Page 1
        \\
        \\> first claim
        \\
        \\> second
        \\
        \\is it?
        \\see [2]
        \\
        \\## Page 5
        \\
        \\> third *(underline)*
        \\
        \\**Note:** a
        \\b
        \\
    , out.items);
}

test "line-end hyphens" {
    try expectQuote("an example here", "an exam- ple here");
    try expectQuote("an example here", "an exam\u{2010} ple here");
    try expectQuote("cooperate now", "co\u{ad}oper\u{ad} ate now");
    try expectQuote("pre- and post-training", "pre- and post-training");
    try expectQuote("state-of- the-art", "state-of- the-art");
    try expectQuote("a - b, 3- fold, Non- English, end-", "a - b, 3- fold, Non- English, end-");
}

test "markdown characters are escaped" {
    try expectQuote("a\\*b \\_c\\_ \\<d> \\\\ #1 [2]", "a*b _c_ <d> \\ #1 [2]");
    try expectQuote("\\# x", "# x");
}
