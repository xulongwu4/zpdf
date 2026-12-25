//! Vim-style key sequence and command-line parsing. Pure, no GTK.

const std = @import("std");

pub const Special = enum { escape, enter, tab, backtab, backspace, up, down, left, right, page_up, page_down, home, end, f1, f11 };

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
    fit_column,
    rotate,
    two_pages,
    search,
    search_next,
    search_prev,
    command,
    recolor,
    fullscreen,
    outline,
    help,
    hints,
    preview_hints,
    word_hints,
    visual,
    annots,
    figures,
    bookmarks,
    /// The key after it names the mark (a-z): see `Result.mark`.
    set_mark,
    goto_mark,
    thumbnails,
    thumb_strip,
    draw,
    jump_back,
    jump_forward,
    reload,
    open,
    recent,
    quit,
    tab_next,
    tab_prev,
    split_rows,
    split_cols,
    focus_left,
    focus_down,
    focus_up,
    focus_right,
    focus_next,
    focus_prev,
    close_pane,
    only_pane,
    equalize,
    grow_h,
    shrink_h,
    grow_w,
    shrink_w,
    pane_to_tab,
    print,
};

pub const Result = struct {
    action: Action,
    count: ?u32 = null,
    /// The mark's letter, for `set_mark` and `goto_mark`. For `goto_mark` it
    /// can also be `'`: the position before the last jump.
    mark: u8 = 0,
};

/// A user key binding; it overrides the built-in meaning of `key`.
pub const Binding = struct { key: Key, action: Action };

pub const Parser = struct {
    count: ?u32 = null,
    pending_g: bool = false,
    /// After Ctrl+w: the next key is a window command.
    pending_w: bool = false,
    /// After `set_mark` or `goto_mark`: the next key names the mark.
    pending_mark: ?Action = null,
    bindings: []const Binding = &.{},

    pub fn reset(self: *Parser) void {
        self.count = null;
        self.pending_g = false;
        self.pending_w = false;
        self.pending_mark = null;
    }

    pub fn feed(self: *Parser, key: Key) Result {
        if (self.pending_mark) |action| {
            self.reset();
            if (action == .goto_mark and !key.ctrl and key.special == null and key.char == '\'') return .{ .action = action, .mark = '\'' };
            // Anything but a-z cancels.
            if (key.ctrl or key.special != null or key.char < 'a' or key.char > 'z') return .{ .action = .none };
            return .{ .action = action, .mark = @intCast(key.char) };
        }
        const r = self.step(key);
        if (r.action != .set_mark and r.action != .goto_mark) return r;
        self.pending_mark = r.action;
        return .{ .action = .pending };
    }

    fn step(self: *Parser, key: Key) Result {
        const count = self.count;
        const was_g = self.pending_g;
        const was_w = self.pending_w;
        self.reset();

        if (was_w) return .{ .count = count, .action = windowAction(key) };
        // gt, gT and gg keep working whatever t, T and g are bound to; a
        // digit after a count stays part of the count.
        const g_seq = was_g and !key.ctrl and (key.char == 't' or key.char == 'T' or key.char == 'g');
        const in_count = count != null and !key.ctrl and key.special == null and key.char >= '0' and key.char <= '9';
        if (!g_seq and !in_count) for (self.bindings) |b| if (std.meta.eql(b.key, key)) {
            return .{ .count = count, .action = b.action };
        };
        if (key.ctrl and key.char == 'w') {
            self.pending_w = true;
            self.count = count;
            return .{ .action = .pending };
        }
        if (key.ctrl and key.special == .page_down) return .{ .count = count, .action = .tab_next };
        if (key.ctrl and key.special == .page_up) return .{ .count = count, .action = .tab_prev };
        if (was_g and !key.ctrl and key.special == null) switch (key.char) {
            't' => return .{ .count = count, .action = .tab_next },
            'T' => return .{ .count = count, .action = .tab_prev },
            else => {},
        };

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
            .tab, .backtab => .outline,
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
            'i' => .jump_forward,
            '+', '=' => .zoom_in,
            '-' => .zoom_out,
            '0' => .zoom_reset,
            'p' => .print,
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
            'c' => .fit_column,
            'r' => .rotate,
            'd' => .two_pages,
            '/' => .search,
            'n' => .search_next,
            'N' => .search_prev,
            ':' => .command,
            'i' => .recolor,
            'F' => .fullscreen,
            '?' => .help,
            'f' => .hints,
            'p' => .preview_hints,
            ';' => .word_hints,
            'v' => .visual,
            'A' => .annots,
            'L' => .figures,
            'B' => .bookmarks,
            'm' => .set_mark,
            '\'' => .goto_mark,
            't' => .thumbnails,
            'T' => .thumb_strip,
            'D' => .draw,
            'R' => .reload,
            'o' => .open,
            'O' => .recent,
            'q' => .quit,
            else => .none,
        } };
    }

    /// The key after Ctrl+w; Ctrl on it is ignored, as in vim.
    fn windowAction(key: Key) Action {
        if (key.special) |s| return switch (s) {
            .left => .focus_left,
            .down => .focus_down,
            .up => .focus_up,
            .right => .focus_right,
            else => .none,
        };
        return switch (key.char) {
            's', 'S' => .split_rows,
            'v' => .split_cols,
            'h' => .focus_left,
            'j' => .focus_down,
            'k' => .focus_up,
            'l' => .focus_right,
            'w' => .focus_next,
            'W' => .focus_prev,
            'q', 'c' => .close_pane,
            'o' => .only_pane,
            '=' => .equalize,
            '+' => .grow_h,
            '-' => .shrink_h,
            '>' => .grow_w,
            '<' => .shrink_w,
            'T' => .pane_to_tab,
            else => .none,
        };
    }

    /// Text describing the pending keys, e.g. "12g" or "m".
    pub fn pendingText(self: Parser, buf: []u8) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        if (self.count) |n| w.print("{d}", .{n}) catch {};
        if (self.pending_g) w.writeByte('g') catch {};
        if (self.pending_w) w.writeAll("^W") catch {};
        if (self.pending_mark) |a| w.writeByte(if (a == .set_mark) 'm' else '\'') catch {};
        return w.buffered();
    }
};

pub const Command = union(enum) {
    empty,
    unknown,
    /// Closes the pane (quits after the last one); `true` discards unsaved annotations.
    quit: bool,
    quit_all: bool,
    /// Path to open in the new pane; empty shows the same document.
    split: struct { path: []const u8, cols: bool },
    close: bool,
    only: bool,
    /// Path to open in the new tab; empty opens an empty tab.
    tab_new: []const u8,
    tab_close: bool,
    tab_only: bool,
    /// 1-based tab number, or null for the next tab.
    tab_next: ?u32,
    tab_prev: u32,
    /// Target path; empty means the open document.
    write: struct { path: []const u8, force: bool },
    write_quit: bool,
    /// Markdown file for the notes; an empty path means one next to the document.
    export_notes: struct { path: []const u8, force: bool },
    open: struct { path: []const u8, force: bool = false },
    page: u32,
    zoom: f64,
    fit_width,
    fit_page,
    fit_column,
    rotate,
    two_pages,
    recolor,
    help,
    outline,
    fullscreen,
    reload: bool,
    restore,
    print,
    annots,
    figures,
    /// The bookmark's name.
    bmark: []const u8,
    bdelete: []const u8,
    bjump: []const u8,
    bookmarks,
    /// A zpdfrc line: set, map or unmap.
    config: []const u8,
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
    if (eq(name, &.{ "qa", "qall", "quitall" })) return .{ .quit_all = force };
    if (eq(name, &.{ "sp", "split" })) return .{ .split = .{ .path = arg, .cols = false } };
    if (eq(name, &.{ "vs", "vsp", "vsplit" })) return .{ .split = .{ .path = arg, .cols = true } };
    if (eq(name, &.{ "clo", "close" })) return .{ .close = force };
    if (eq(name, &.{ "on", "only" })) return .{ .only = force };
    if (eq(name, &.{ "tabnew", "tabe", "tabedit" })) return .{ .tab_new = arg };
    if (eq(name, &.{ "tabc", "tabclose" })) return .{ .tab_close = force };
    if (eq(name, &.{ "tabo", "tabonly" })) return .{ .tab_only = force };
    if (eq(name, &.{ "tabn", "tabnext" })) {
        if (arg.len == 0) return .{ .tab_next = null };
        return .{ .tab_next = std.fmt.parseInt(u32, arg, 10) catch return .unknown };
    }
    if (eq(name, &.{ "tabp", "tabprevious", "tabN", "tabNext" })) {
        if (arg.len == 0) return .{ .tab_prev = 1 };
        return .{ .tab_prev = std.fmt.parseInt(u32, arg, 10) catch return .unknown };
    }
    if (eq(name, &.{ "tabfirst", "tabr", "tabrewind" })) return .{ .tab_next = 1 };
    if (eq(name, &.{ "tablast", "tabl" })) return .{ .tab_next = std.math.maxInt(u32) };
    if (eq(name, &.{ "w", "write", "save" })) return .{ .write = .{ .path = arg, .force = force } };
    if (eq(name, &.{ "wq", "x" })) return .{ .write_quit = force };
    if (eq(name, &.{"export"})) return .{ .export_notes = .{ .path = arg, .force = force } };
    if (eq(name, &.{ "o", "open", "e", "edit" })) return if (arg.len > 0) .{ .open = .{ .path = arg, .force = force } } else .{ .reload = force };
    if (eq(name, &.{ "p", "page", "goto" })) {
        const n = std.fmt.parseInt(u32, arg, 10) catch return .unknown;
        return .{ .page = n };
    }
    if (eq(name, &.{ "z", "zoom" })) {
        if (eq(arg, &.{"width"})) return .fit_width;
        if (eq(arg, &.{"page"})) return .fit_page;
        if (eq(arg, &.{"column"})) return .fit_column;
        const num = std.mem.trimEnd(u8, arg, "%");
        const v = std.fmt.parseFloat(f64, num) catch return .unknown;
        if (!(v > 0)) return .unknown;
        return .{ .zoom = v };
    }
    if (eq(name, &.{"fit"})) {
        if (eq(arg, &.{ "width", "w", "" })) return .fit_width;
        if (eq(arg, &.{ "page", "p" })) return .fit_page;
        if (eq(arg, &.{ "column", "c" })) return .fit_column;
        return .unknown;
    }
    if (eq(name, &.{"rotate"})) return .rotate;
    if (eq(name, &.{"two-pages"})) return .two_pages;
    if (eq(name, &.{ "recolor", "dark" })) return .recolor;
    if (eq(name, &.{ "h", "help" })) return .help;
    if (eq(name, &.{ "toc", "outline", "index" })) return .outline;
    if (eq(name, &.{ "fs", "fullscreen" })) return .fullscreen;
    if (eq(name, &.{ "reload", "r" })) return .{ .reload = force };
    if (eq(name, &.{"restore"})) return .restore;
    if (eq(name, &.{ "print", "hardcopy" })) return .print;
    if (eq(name, &.{ "annots", "annotations", "notes" })) return .annots;
    if (eq(name, &.{ "figures", "figs", "lof" })) return .figures;
    if (eq(name, &.{"bmark"})) return .{ .bmark = arg };
    if (eq(name, &.{ "bdelete", "bdel" })) return .{ .bdelete = arg };
    if (eq(name, &.{"bjump"})) return .{ .bjump = arg };
    if (eq(name, &.{ "bmarks", "blist", "bookmarks" })) return .bookmarks;
    if (eq(word, &.{ "set", "se", "map", "nmap", "noremap", "nnoremap", "unmap", "nunmap" })) return .{ .config = s };
    return .unknown;
}

/// Adds pasted `text` to the input line in `line[0..len]` and returns the new
/// length, or null when it does not fit. An input line has no line breaks, so
/// they become spaces, and one at the end is dropped.
pub fn paste(line: []u8, len: usize, text: []const u8) ?usize {
    var n = len;
    for (std.mem.trim(u8, text, "\r\n")) |byte| {
        const control = std.ascii.isControl(byte);
        if (control and n > len and line[n - 1] == ' ') continue;
        if (n == line.len) return null;
        line[n] = if (control) ' ' else byte;
        n += 1;
    }
    return n;
}

const t = std.testing;

fn feedStr(p: *Parser, s: []const u8) Result {
    var r: Result = .{ .action = .none };
    for (s) |c| r = p.feed(.ch(c));
    return r;
}

test "paste" {
    var line: [12]u8 = undefined;
    @memcpy(line[0..2], "a ");
    const n = paste(&line, 2, "é b\r\n\tc\n").?;
    try t.expectEqualStrings("a é b c", line[0..n]);
    try t.expectEqual(@as(?usize, 12), paste(&line, 2, "1234567890"));
    try t.expectEqual(@as(?usize, null), paste(&line, 2, "12345678901"));
    try t.expectEqual(@as(?usize, 2), paste(&line, 2, "\n"));
}

test "simple keys" {
    var p: Parser = .{};
    try t.expectEqual(Action.scroll_down, p.feed(.ch('j')).action);
    try t.expectEqual(Action.half_down, p.feed(.ctl('d')).action);
    try t.expectEqual(Action.jump_back, p.feed(.ctl('o')).action);
    try t.expectEqual(Action.jump_forward, p.feed(.ctl('i')).action);
    try t.expectEqual(Action.outline, p.feed(.sp(.tab)).action);
    try t.expectEqual(Action.cancel, p.feed(.sp(.escape)).action);
    try t.expectEqual(Action.none, p.feed(.ch('0')).action);
    try t.expectEqual(Action.hints, p.feed(.ch('f')).action);
    try t.expectEqual(Action.preview_hints, p.feed(.ch('p')).action);
    try t.expectEqual(Action.word_hints, p.feed(.ch(';')).action);
    try t.expectEqual(Action.thumbnails, p.feed(.ch('t')).action);
    try t.expectEqual(Action.thumb_strip, p.feed(.ch('T')).action);
    try t.expectEqual(Action.draw, p.feed(.ch('D')).action);
    try t.expectEqual(Action.open, p.feed(.ch('o')).action);
    try t.expectEqual(Action.recent, p.feed(.ch('O')).action);
    try t.expectEqual(Action.tab_next, feedStr(&p, "gt").action);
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

test "marks" {
    var p: Parser = .{};
    try t.expectEqual(Action.bookmarks, p.feed(.ch('B')).action);
    try t.expectEqual(Action.pending, p.feed(.ch('m')).action);
    var buf: [16]u8 = undefined;
    try t.expectEqualStrings("m", p.pendingText(&buf));
    const set = p.feed(.ch('a'));
    try t.expectEqual(Action.set_mark, set.action);
    try t.expectEqual(@as(u8, 'a'), set.mark);
    try t.expectEqualStrings("", p.pendingText(&buf));
    try t.expectEqual(Action.pending, p.feed(.ch('\'')).action);
    try t.expectEqualStrings("'", p.pendingText(&buf));
    const jump = p.feed(.ch('z'));
    try t.expectEqual(Action.goto_mark, jump.action);
    try t.expectEqual(@as(u8, 'z'), jump.mark);
    // `''` is the position before the last jump; `m'` is nothing.
    try t.expectEqual(@as(u8, '\''), feedStr(&p, "''").mark);
    try t.expectEqual(Action.none, feedStr(&p, "m'").action);
    // Anything but a-z cancels, and the key is not run.
    try t.expectEqual(Action.none, feedStr(&p, "m1").action);
    try t.expectEqual(Action.none, feedStr(&p, "'J").action);
    _ = p.feed(.ch('m'));
    try t.expectEqual(Action.none, p.feed(.sp(.escape)).action);
    try t.expectEqual(Action.scroll_down, p.feed(.ch('j')).action);
    // The mark name is not looked up in the bindings, and a bound key can start a mark.
    p.bindings = &.{ .{ .key = .ch('a'), .action = .quit }, .{ .key = .ch('x'), .action = .goto_mark } };
    try t.expectEqual(Action.set_mark, feedStr(&p, "ma").action);
    try t.expectEqual(@as(u8, 'a'), feedStr(&p, "xa").mark);
}

test "tabs and windows" {
    var p: Parser = .{};
    try t.expectEqual(Action.tab_next, feedStr(&p, "gt").action);
    try t.expectEqual(Action.tab_prev, feedStr(&p, "gT").action);
    const r = feedStr(&p, "3gt");
    try t.expectEqual(Action.tab_next, r.action);
    try t.expectEqual(@as(?u32, 3), r.count);
    try t.expectEqual(Action.pending, p.feed(.ctl('w')).action);
    var buf: [16]u8 = undefined;
    try t.expectEqualStrings("^W", p.pendingText(&buf));
    try t.expectEqual(Action.split_cols, p.feed(.ch('v')).action);
    _ = p.feed(.ctl('w'));
    try t.expectEqual(Action.focus_left, p.feed(.ctl('h')).action);
    _ = p.feed(.ctl('w'));
    try t.expectEqual(Action.focus_down, p.feed(.sp(.down)).action);
    _ = p.feed(.ctl('w'));
    try t.expectEqual(Action.none, p.feed(.ch('z')).action);
    try t.expectEqual(Action.scroll_down, p.feed(.ch('j')).action);
    try t.expectEqual(Action.tab_next, p.feed(.{ .special = .page_down, .ctrl = true }).action);
    try t.expectEqual(Action.print, p.feed(.{ .char = 'p', .ctrl = true }).action);
    try t.expectEqual(Action.two_pages, feedStr(&p, "d").action);
    try t.expectEqual(Result{ .action = .rotate, .count = 3 }, feedStr(&p, "3r"));
}

test "tab and window commands" {
    try t.expectEqual(true, parseCommand("vs").split.cols);
    try t.expectEqualStrings("/tmp/a.pdf", parseCommand("sp /tmp/a.pdf").split.path);
    try t.expectEqual(false, parseCommand("split").split.cols);
    try t.expectEqualStrings("b.pdf", parseCommand("tabnew b.pdf").tab_new);
    try t.expectEqual(Command{ .tab_next = null }, parseCommand("tabn"));
    try t.expectEqual(Command{ .tab_next = 2 }, parseCommand("tabn 2"));
    try t.expectEqual(Command{ .tab_prev = 1 }, parseCommand("tabp"));
    try t.expectEqual(Command{ .tab_close = true }, parseCommand("tabc!"));
    try t.expectEqual(Command{ .quit_all = false }, parseCommand("qa"));
    try t.expectEqual(Command{ .only = false }, parseCommand("only"));
    try t.expectEqual(Command{ .close = false }, parseCommand("clo"));
}

test "commands" {
    try t.expectEqual(Command{ .quit = false }, parseCommand(" q "));
    try t.expectEqual(Command{ .quit = true }, parseCommand("q!"));
    try t.expectEqualStrings("", parseCommand("w").write.path);
    try t.expectEqual(false, parseCommand("w").write.force);
    try t.expectEqual(true, parseCommand("w!").write.force);
    try t.expectEqualStrings("/tmp/x.pdf", parseCommand("w /tmp/x.pdf").write.path);
    try t.expectEqual(Command{ .write_quit = false }, parseCommand("wq"));
    try t.expectEqual(Command{ .write_quit = true }, parseCommand("wq!"));
    try t.expectEqualStrings("my notes.md", parseCommand("export my notes.md").export_notes.path);
    try t.expectEqual(true, parseCommand("export!").export_notes.force);
    try t.expectEqual(Command{ .reload = true }, parseCommand("e!"));
    try t.expectEqual(true, parseCommand("open! /tmp/a.pdf").open.force);
    try t.expectEqual(Command.print, parseCommand("print"));
    try t.expectEqual(Command.rotate, parseCommand("rotate"));
    try t.expectEqual(Command.two_pages, parseCommand("two-pages"));
    try t.expectEqual(Command.annots, parseCommand("annots"));
    try t.expectEqual(Command.figures, parseCommand("figures"));
    try t.expectEqual(@as(u32, 12), parseCommand("12").page);
    try t.expectEqual(@as(u32, 3), parseCommand("page 3").page);
    try t.expectEqual(@as(f64, 150), parseCommand("zoom 150%").zoom);
    try t.expectEqual(Command.fit_page, parseCommand("fit page"));
    try t.expectEqual(Command.fit_column, parseCommand("fit column"));
    try t.expectEqual(Command.fit_column, parseCommand("zoom column"));
    try t.expectEqualStrings("/tmp/a b.pdf", parseCommand("open /tmp/a b.pdf").open.path);
    try t.expectEqualStrings("chapter 2", parseCommand("bmark  chapter 2 ").bmark);
    try t.expectEqualStrings("a", parseCommand("bdelete a").bdelete);
    try t.expectEqualStrings("a", parseCommand("bjump a").bjump);
    try t.expectEqualStrings("", parseCommand("bmark").bmark);
    try t.expectEqual(Command.bookmarks, parseCommand("bmarks"));
    try t.expectEqual(Command.bookmarks, parseCommand("blist"));
    try t.expectEqual(Command.unknown, parseCommand("zoom -3"));
    try t.expectEqual(Command.unknown, parseCommand("bogus"));
    try t.expectEqual(Command.empty, parseCommand("   "));
}
