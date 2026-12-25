//! Command-line completion: which word is being completed and what can
//! complete it. Pure, no GTK; file names are listed by the caller.

const std = @import("std");
const input = @import("input.zig");
const config = @import("config.zig");

/// Canonical command names; aliases still run when typed.
pub const commands = [_][]const u8{
    "annots",     "bdelete", "bjump",       "bmark",     "bmarks", "close",   "edit",     "export",   "figures", "fit",
    "fullscreen", "help",    "map",         "only",      "open",   "outline", "page",     "print",    "qall",    "quit",
    "recolor",    "reload",  "restore",     "rotate",    "set",    "split",   "tabclose", "tabfirst", "tablast", "tabnew",
    "tabnext",    "tabonly", "tabprevious", "two-pages", "unmap",  "vsplit",  "wq",       "write",    "zoom",
};

/// Commands whose argument is a file name.
const path_commands = [_][]const u8{ "o", "open", "e", "edit", "tabnew", "tabe", "tabedit", "sp", "split", "vs", "vsp", "vsplit", "w", "write", "save", "export" };
/// Commands whose argument is the name of a bookmark.
const bookmark_commands = [_][]const u8{ "bjump", "bdelete", "bdel" };
const set_commands = [_][]const u8{ "set", "se" };
const map_commands = [_][]const u8{ "map", "nmap", "noremap", "nnoremap" };

/// What `set` accepts as its first word: every option, and `no<option>` for
/// the on/off ones.
pub const set_words = blk: {
    const fields = @typeInfo(config.Option).@"enum".field_names;
    var n = fields.len;
    for (fields) |f| {
        if (@field(config.Option, f).isBool()) n += 1;
    }
    var out: [n][]const u8 = undefined;
    var i = 0;
    for (fields) |f| {
        out[i] = config.kebab(f);
        i += 1;
    }
    for (fields) |f| if (@field(config.Option, f).isBool()) {
        out[i] = "no" ++ config.kebab(f);
        i += 1;
    };
    const final = out;
    break :blk &final;
};

/// Action names for `map`, as `config.parseAction` accepts them.
pub const action_names = blk: {
    const fields = @typeInfo(input.Action).@"enum".field_names;
    var out: [fields.len - 1][]const u8 = undefined;
    var i = 0;
    for (fields) |f| {
        if (std.mem.eql(u8, f, "none") or std.mem.eql(u8, f, "pending")) continue;
        out[i] = config.kebab(f);
        i += 1;
    }
    out[i] = "nop";
    i += 1;
    const final = out[0..i].*;
    break :blk &final;
};

const color_words = blk: {
    var out: [config.color_names.len][]const u8 = undefined;
    for (config.color_names, 0..) |nc, i| out[i] = nc.name;
    const final = out;
    break :blk &final;
};

const zoom_words = [_][]const u8{ "width", "page" };
const fit_words = zoom_words ++ [_][]const u8{"column"};
const bool_words = [_][]const u8{ "on", "off" };
const font_set_words = [_][]const u8{ "pdf", "system" };

/// Values offered after `set OPTION `.
pub fn values(o: config.Option) []const []const u8 {
    if (o.isBool()) return &bool_words;
    return switch (o) {
        .text_fonts => &font_set_words,
        .text_font => &config.font_names,
        .text_color, .highlight_color, .underline_color, .strikeout_color, .note_color, .highlight_palette, .recolor_lightcolor, .recolor_darkcolor, .draw_color => color_words,
        .zoom => &zoom_words,
        else => &.{},
    };
}

pub const Source = union(enum) {
    none,
    list: []const []const u8,
    /// A file name; the caller lists the directory.
    path,
    /// A bookmark name; the caller lists the document's bookmarks.
    bookmark,
    /// A font family; the caller lists the installed ones (only monospace
    /// families when `mono`).
    font: struct { mono: bool },
};

pub const Context = struct {
    /// Byte offset in the line where the completed word starts.
    start: usize,
    word: []const u8,
    source: Source,
};

/// The word at the end of `line` and where its completions come from.
pub fn context(line: []const u8) Context {
    const lead = line.len - std.mem.trimStart(u8, line, " \t").len;
    const body = line[lead..];
    const sp = std.mem.indexOfAny(u8, body, " \t") orelse
        return .{ .start = lead, .word = body, .source = .{ .list = &commands } };
    var cmd = body[0..sp];
    if (cmd.len > 1 and cmd[cmd.len - 1] == '!') cmd = cmd[0 .. cmd.len - 1];

    // A file name or a bookmark name may hold blanks: it is everything after
    // the command.
    const whole: ?Source = if (eq(cmd, &path_commands)) .path else if (eq(cmd, &bookmark_commands)) .bookmark else null;
    if (whole) |source| {
        const start = lead + sp + (body[sp..].len - std.mem.trimStart(u8, body[sp..], " \t").len);
        return .{ .start = start, .word = line[start..], .source = source };
    }

    // A font family may hold blanks too: it is everything after the option.
    if (eq(cmd, &set_commands)) {
        const rest = std.mem.trimStart(u8, body[sp..], " \t");
        if (std.mem.indexOfAny(u8, rest, " \t")) |e| if (config.optionByName(rest[0..e])) |o| if (o == .ui_font or o == .mono_font) {
            const after = rest[e..];
            const start = line.len - after.len + (after.len - std.mem.trimStart(u8, after, " \t").len);
            return .{ .start = start, .word = line[start..], .source = .{ .font = .{ .mono = o == .mono_font } } };
        };
    }

    const start = if (std.mem.lastIndexOfAny(u8, line, " \t")) |i| i + 1 else 0;
    const word = line[start..];
    var args = std.mem.tokenizeAny(u8, line[lead + sp .. start], " \t");
    var prev: [2][]const u8 = undefined;
    var n: usize = 0;
    while (args.next()) |a| {
        if (n == prev.len) return none(start, word);
        prev[n] = a;
        n += 1;
    }
    const list: []const []const u8 = if (eq(cmd, &set_commands)) switch (n) {
        0 => set_words,
        1 => if (config.optionByName(prev[0])) |o| values(o) else &.{},
        else => &.{},
    } else if (eq(cmd, &map_commands))
        (if (n == 1) action_names else &.{})
    else if (eq(cmd, &.{ "fit", "z", "zoom" }) and n == 0)
        &fit_words
    else
        &.{};
    if (list.len == 0) return none(start, word);
    return .{ .start = start, .word = word, .source = .{ .list = list } };
}

fn none(start: usize, word: []const u8) Context {
    return .{ .start = start, .word = word, .source = .none };
}

fn eq(a: []const u8, names: []const []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, a, n)) return true;
    return false;
}

/// Items of `list` that start with `prefix`.
pub fn filter(gpa: std.mem.Allocator, list: []const []const u8, prefix: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(gpa);
    for (list) |s| if (std.mem.startsWith(u8, s, prefix)) try out.append(gpa, s);
    return out.toOwnedSlice(gpa);
}

/// The longest prefix all `items` share (whole UTF-8 sequences only).
pub fn commonPrefix(items: []const []const u8) []const u8 {
    if (items.len == 0) return "";
    var n = items[0].len;
    for (items[1..]) |s| n = @min(n, std.mem.indexOfDiff(u8, items[0][0..n], s[0..@min(n, s.len)]) orelse @min(n, s.len));
    while (n > 0 and n < items[0].len and (items[0][n] & 0xC0) == 0x80) n -= 1;
    return items[0][0..n];
}

const t = std.testing;

fn expectList(line: []const u8, start: usize, has: []const u8) !void {
    const ctx = context(line);
    try t.expectEqual(start, ctx.start);
    try t.expect(ctx.source == .list);
    try t.expect(eq(has, ctx.source.list));
}

test "command names" {
    try expectList("", 0, "open");
    try expectList("tab", 0, "tabnew");
    try expectList("  sp", 2, "split");
}

test "set, map and fit arguments" {
    try expectList("set ", 4, "recolor");
    try expectList("set norec", 4, "norecolor");
    try expectList("set text-font s", 14, "serif");
    try expectList("set highlight-color ", 20, "yellow");
    try expectList("set recolor ", 12, "off");
    try expectList("map x half", 6, "half-down");
    try expectList("map <C-d> ", 10, "nop");
    try expectList("fit ", 4, "column");
    try t.expect(context("map ").source == .none);
    try t.expect(context("set zoom width x").source == .none);
    try t.expect(context("set author ").source == .none);
    const f = context("set ui-font Jet Br");
    try t.expectEqual(@as(usize, 12), f.start);
    try t.expectEqualStrings("Jet Br", f.word);
    try t.expect(!f.source.font.mono);
    try t.expect(context("set  mono-font  ").source.font.mono);
    try t.expectEqual(@as(usize, 16), context("set  mono-font  ").start);
    try t.expect(context("page 3").source == .none);
    try t.expect(!eq("none", action_names) and !eq("pending", action_names));
}

test "file names keep blanks" {
    const ctx = context("open! ~/My Docs/a");
    try t.expect(ctx.source == .path);
    try t.expectEqualStrings("~/My Docs/a", ctx.word);
    try t.expectEqual(@as(usize, 6), ctx.start);
    try t.expect(context("tabnew ").source == .path);
    try t.expect(context("export ").source == .path);
}

test "bookmark names keep blanks" {
    const ctx = context("bjump chapter t");
    try t.expect(ctx.source == .bookmark);
    try t.expectEqualStrings("chapter t", ctx.word);
    try t.expectEqual(@as(usize, 6), ctx.start);
    try t.expect(context("bdelete ").source == .bookmark);
    try t.expect(context("bmark ").source == .none);
}

test "filter and common prefix" {
    const got = try filter(t.allocator, &commands, "tab");
    defer t.allocator.free(got);
    try t.expectEqual(@as(usize, 7), got.len);
    try t.expectEqualStrings("tab", commonPrefix(got));
    try t.expectEqualStrings("tabne", commonPrefix(&.{ "tabnew", "tabnext" }));
    try t.expectEqualStrings("só", commonPrefix(&.{ "sóa", "sób" }));
    try t.expectEqualStrings("s", commonPrefix(&.{ "sé", "sè" }));
    try t.expectEqualStrings("", commonPrefix(&.{}));
}
