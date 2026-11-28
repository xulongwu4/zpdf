//! Vim-style key sequence and command-line parsing. Pure, no GTK.

const std = @import("std");

pub const Special = enum { escape, enter, tab, backspace, up, down, left, right, page_up, page_down, home, end, f1, f11 };

pub const Key = struct {
    char: u21 = 0,
    special: ?Special = null,
    ctrl: bool = false,

    pub fn ch(c: u21) Key {
        return .{ .char = c };
    }
    pub fn ctl(c: u21) Key {
        return .{ .char = c, .ctrl = true };
    }
    pub fn sp(s: Special) Key {
        return .{ .special = s };
    }
};

pub const Action = enum {
    none,
    pending,
    cancel,
    scroll_down,
    scroll_up,
    scroll_left,
    scroll_right,
    half_down,
    half_up,
    screen_down,
    screen_up,
    next_page,
    prev_page,
    goto_first,
    goto_last,
    goto_page,
    zoom_in,
    zoom_out,
    zoom_reset,
    fit_width,
    fit_page,
    search,
    search_next,
    search_prev,
    command,
    recolor,
    fullscreen,
    outline,
    help,
    hints,
    visual,
    annots,
    jump_back,
    reload,
    open,
    quit,
};

pub const Result = struct { action: Action, count: ?u32 = null };

pub const Parser = struct {
    count: ?u32 = null,
    pending_g: bool = false,

    pub fn reset(self: *Parser) void {
        self.* = .{};
    }

    pub fn feed(self: *Parser, key: Key) Result {
        const count = self.count;
        const was_g = self.pending_g;
        self.reset();

        if (key.special) |s| return .{ .count = count, .action = switch (s) {
            .escape => .cancel,
            .enter, .down => .scroll_down,
            .up => .scroll_up,
            .left => .scroll_left,
            .right => .scroll_right,
            .page_down => .screen_down,
            .page_up => .screen_up,
            .home => .goto_first,
            .end => .goto_last,
            .tab => .outline,
            .backspace => .jump_back,
            .f1 => .help,
            .f11 => .fullscreen,
        } };

        if (key.ctrl) return .{ .count = count, .action = switch (key.char) {
            'd' => .half_down,
            'u' => .half_up,
            'f' => .screen_down,
            'b' => .screen_up,
            'r' => .recolor,
            'o' => .jump_back,
            '+', '=' => .zoom_in,
            '-' => .zoom_out,
            '0' => .zoom_reset,
            else => .none,
        } };

        switch (key.char) {
            '0'...'9' => {
                const d: u32 = key.char - '0';
                if (d == 0 and count == null) return .{ .action = .none };
                self.count = @min((count orelse 0) *| 10 +| d, 999_999);
                self.pending_g = was_g;
                return .{ .action = .pending };
            },
            'g' => {
                if (!was_g) {
                    self.pending_g = true;
                    self.count = count;
                    return .{ .action = .pending };
                }
                return .{ .count = count, .action = if (count != null) .goto_page else .goto_first };
            },
            'G' => return .{ .count = count, .action = if (count != null) .goto_page else .goto_last },
            else => {},
        }

        return .{ .count = count, .action = switch (key.char) {
            'j' => .scroll_down,
            'k' => .scroll_up,
            'h' => .scroll_left,
            'l' => .scroll_right,
            'J' => .next_page,
            'K' => .prev_page,
            ' ' => .screen_down,
            '+', '=' => .zoom_in,
            '-' => .zoom_out,
            'z' => .zoom_reset,
            's', 'w' => .fit_width,
            'a' => .fit_page,
            '/' => .search,
            'n' => .search_next,
            'N' => .search_prev,
            ':' => .command,
            'i' => .recolor,
            'F' => .fullscreen,
            '?' => .help,
            'f' => .hints,
            'v' => .visual,
            'A' => .annots,
            'R' => .reload,
            'o' => .open,
            'q' => .quit,
            else => .none,
        } };
    }

    /// Text describing the pending keys, e.g. "12g".
    pub fn pendingText(self: Parser, buf: []u8) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        if (self.count) |n| w.print("{d}", .{n}) catch {};
        if (self.pending_g) w.writeByte('g') catch {};
        return w.buffered();
    }
};

pub const Command = union(enum) {
    empty,
    unknown,
    /// `true` discards unsaved annotations.
    quit: bool,
    /// Target path; empty means the open document.
    write: []const u8,
    write_quit,
    open: struct { path: []const u8, force: bool = false },
    page: u32,
    zoom: f64,
    fit_width,
    fit_page,
    recolor,
    help,
    outline,
    fullscreen,
    reload: bool,
    annots,
};

pub fn parseCommand(line: []const u8) Command {
    const s = std.mem.trim(u8, line, " \t");
    if (s.len == 0) return .empty;
    const sp = std.mem.indexOfScalar(u8, s, ' ');
    const word = if (sp) |i| s[0..i] else s;
    const arg = if (sp) |i| std.mem.trim(u8, s[i + 1 ..], " \t") else "";
    const force = word.len > 1 and word[word.len - 1] == '!';
    const name = if (force) word[0 .. word.len - 1] else word;
    const eq = struct {
        fn f(a: []const u8, comptime names: []const []const u8) bool {
            inline for (names) |n| if (std.mem.eql(u8, a, n)) return true;
            return false;
        }
    }.f;

    if (std.fmt.parseInt(u32, name, 10)) |n| return .{ .page = n } else |_| {}
    if (eq(name, &.{ "q", "quit" })) return .{ .quit = force };
    if (eq(name, &.{ "w", "write", "save" })) return .{ .write = arg };
    if (eq(name, &.{ "wq", "x" })) return .write_quit;
    if (eq(name, &.{ "o", "open", "e", "edit" })) return if (arg.len > 0) .{ .open = .{ .path = arg, .force = force } } else .{ .reload = force };
    if (eq(name, &.{ "p", "page", "goto" })) {
        const n = std.fmt.parseInt(u32, arg, 10) catch return .unknown;
        return .{ .page = n };
    }
    if (eq(name, &.{ "z", "zoom" })) {
        if (eq(arg, &.{"width"})) return .fit_width;
        if (eq(arg, &.{"page"})) return .fit_page;
        const num = std.mem.trimEnd(u8, arg, "%");
        const v = std.fmt.parseFloat(f64, num) catch return .unknown;
        if (!(v > 0)) return .unknown;
        return .{ .zoom = v };
    }
    if (eq(name, &.{"fit"})) {
        if (eq(arg, &.{ "width", "w", "" })) return .fit_width;
        if (eq(arg, &.{ "page", "p" })) return .fit_page;
        return .unknown;
    }
    if (eq(name, &.{ "recolor", "dark" })) return .recolor;
    if (eq(name, &.{ "h", "help" })) return .help;
    if (eq(name, &.{ "toc", "outline", "index" })) return .outline;
    if (eq(name, &.{ "fs", "fullscreen" })) return .fullscreen;
    if (eq(name, &.{ "reload", "r" })) return .{ .reload = force };
    if (eq(name, &.{ "annots", "annotations", "notes" })) return .annots;
    return .unknown;
}

const t = std.testing;

fn feedStr(p: *Parser, s: []const u8) Result {
    var r: Result = .{ .action = .none };
    for (s) |c| r = p.feed(.ch(c));
    return r;
}

test "simple keys" {
    var p: Parser = .{};
    try t.expectEqual(Action.scroll_down, p.feed(.ch('j')).action);
    try t.expectEqual(Action.half_down, p.feed(.ctl('d')).action);
    try t.expectEqual(Action.cancel, p.feed(.sp(.escape)).action);
    try t.expectEqual(Action.none, p.feed(.ch('0')).action);
}

test "counts and gg / G" {
    var p: Parser = .{};
    const r = feedStr(&p, "12j");
    try t.expectEqual(Action.scroll_down, r.action);
    try t.expectEqual(@as(?u32, 12), r.count);
    try t.expectEqual(Action.goto_first, feedStr(&p, "gg").action);
    try t.expectEqual(Action.goto_last, feedStr(&p, "G").action);
    const r2 = feedStr(&p, "42G");
    try t.expectEqual(Action.goto_page, r2.action);
    try t.expectEqual(@as(?u32, 42), r2.count);
    const r3 = feedStr(&p, "7gg");
    try t.expectEqual(Action.goto_page, r3.action);
    try t.expectEqual(@as(?u32, 7), r3.count);
}

test "pending state" {
    var p: Parser = .{};
    _ = feedStr(&p, "3g");
    var buf: [16]u8 = undefined;
    try t.expectEqualStrings("3g", p.pendingText(&buf));
    try t.expectEqual(Action.scroll_down, p.feed(.ch('j')).action);
    try t.expectEqualStrings("", p.pendingText(&buf));
}

test "commands" {
    try t.expectEqual(Command{ .quit = false }, parseCommand(" q "));
    try t.expectEqual(Command{ .quit = true }, parseCommand("q!"));
    try t.expectEqualStrings("", parseCommand("w").write);
    try t.expectEqualStrings("/tmp/x.pdf", parseCommand("w /tmp/x.pdf").write);
    try t.expectEqual(Command.write_quit, parseCommand("wq"));
    try t.expectEqual(Command{ .reload = true }, parseCommand("e!"));
    try t.expectEqual(true, parseCommand("open! /tmp/a.pdf").open.force);
    try t.expectEqual(Command.annots, parseCommand("annots"));
    try t.expectEqual(@as(u32, 12), parseCommand("12").page);
    try t.expectEqual(@as(u32, 3), parseCommand("page 3").page);
    try t.expectEqual(@as(f64, 150), parseCommand("zoom 150%").zoom);
    try t.expectEqual(Command.fit_page, parseCommand("fit page"));
    try t.expectEqualStrings("/tmp/a b.pdf", parseCommand("open /tmp/a b.pdf").open.path);
    try t.expectEqual(Command.unknown, parseCommand("zoom -3"));
    try t.expectEqual(Command.unknown, parseCommand("bogus"));
    try t.expectEqual(Command.empty, parseCommand("   "));
}
