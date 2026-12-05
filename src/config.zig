//! User settings: the zpdfrc file and the :set, :map and :unmap commands.
//! Pure, no GTK.
//!
//! Each line is one of
//!     set <option> [value]     set noOPTION     set OPTION!     set OPTION?
//!     map <key> <action>       unmap <key>
//! and # starts a comment line.

const std = @import("std");
const input = @import("input.zig");

pub const FontSet = enum { pdf, system };
pub const Zoom = union(enum) { width, page, pct: f64 };

/// Names of the free-text faces, in the order of `document.text_fonts`.
pub const font_names = [_][]const u8{ "sans", "sans-bold", "serif", "mono" };

pub const NamedColor = struct { name: []const u8, rgb: [3]u8 };
/// Free-text palette, cycled by ^k; the other names work in any color option.
pub const text_colors = [_][3]u8{
    .{ 0xd9, 0x30, 0x25 },
    .{ 0x1f, 0x5f, 0xd6 },
    .{ 0x1a, 0x7f, 0x37 },
    .{ 0x00, 0x00, 0x00 },
    .{ 0xd9, 0x6c, 0x00 },
    .{ 0x86, 0x3b, 0xc9 },
};
pub const color_names = [_]NamedColor{
    .{ .name = "red", .rgb = text_colors[0] },
    .{ .name = "blue", .rgb = text_colors[1] },
    .{ .name = "green", .rgb = text_colors[2] },
    .{ .name = "black", .rgb = text_colors[3] },
    .{ .name = "orange", .rgb = text_colors[4] },
    .{ .name = "purple", .rgb = text_colors[5] },
    .{ .name = "yellow", .rgb = .{ 0xff, 0xd8, 0x4d } },
    .{ .name = "white", .rgb = .{ 0xff, 0xff, 0xff } },
    .{ .name = "gray", .rgb = .{ 0x80, 0x80, 0x80 } },
};

/// Markup palette: `2m` in visual mode highlights in color 2.
pub const palette_max = 9;
/// The highlight shades of folio's palette, then a red and a gray.
pub const default_palette = [_][3]u8{
    .{ 0xff, 0xe0, 0x66 }, // yellow
    .{ 0xb2, 0xf2, 0xbb }, // green
    .{ 0xa5, 0xd8, 0xff }, // blue
    .{ 0xfc, 0xc2, 0xd7 }, // pink
    .{ 0xff, 0xc0, 0x78 }, // orange
    .{ 0xd0, 0xbf, 0xff }, // purple
    .{ 0xff, 0xa8, 0xa8 }, // red
    .{ 0xce, 0xd4, 0xda }, // gray
};

const palette_init = blk: {
    var p: [palette_max][3]u8 = @splat(.{ 0, 0, 0 });
    for (default_palette, 0..) |rgb, i| p[i] = rgb;
    break :blk p;
};

pub const text_size_min: f64 = 6;
pub const text_size_max: f64 = 72;
pub const draw_width_min: f64 = 0.5;
pub const draw_width_max: f64 = 20;

pub const Settings = struct {
    text_fonts: FontSet = .pdf,
    text_font: usize = 0,
    text_size: f64 = 12,
    text_color: [3]u8 = text_colors[0],
    recolor: bool = false,
    zoom: Zoom = .width,
    smooth_scroll: bool = true,
    tabs_in_titlebar: bool = false,
    /// Minimize, maximize and close buttons in the title bar.
    window_buttons: bool = false,
    scroll_step: f64 = 64,
    highlight_color: [3]u8 = default_palette[0],
    underline_color: [3]u8 = .{ 0x3d, 0x8b, 0xfd },
    strikeout_color: [3]u8 = .{ 0xe5, 0x48, 0x4d },
    note_color: [3]u8 = .{ 0xff, 0xd8, 0x4d },
    palette_buf: [palette_max][3]u8 = palette_init,
    palette_len: usize = default_palette.len,
    /// Dark-mode colors, named as in zathura: `recolor-lightcolor` replaces
    /// white (the paper), `recolor-darkcolor` replaces black (the ink).
    recolor_lightcolor: [3]u8 = .{ 0x1b, 0x1b, 0x21 },
    recolor_darkcolor: [3]u8 = .{ 0xd6, 0xd6, 0xde },
    /// Opacity of highlights laid over recolored (dark) pages.
    dark_highlight_opacity: f64 = 0.42,
    /// Drawing: pen color and width in points.
    draw_color: [3]u8 = text_colors[0],
    draw_width: f64 = 2,
    author_buf: [128]u8 = undefined,
    author_len: usize = 0,
    /// Interface and monospace font families; empty follows the system.
    ui_font_buf: [128]u8 = undefined,
    ui_font_len: usize = 0,
    mono_font_buf: [128]u8 = undefined,
    mono_font_len: usize = 0,

    pub fn palette(s: *const Settings) []const [3]u8 {
        return s.palette_buf[0..s.palette_len];
    }

    /// Empty means the account's name.
    pub fn author(s: *const Settings) []const u8 {
        return s.author_buf[0..s.author_len];
    }

    pub fn uiFont(s: *const Settings) []const u8 {
        return s.ui_font_buf[0..s.ui_font_len];
    }

    pub fn monoFont(s: *const Settings) []const u8 {
        return s.mono_font_buf[0..s.mono_font_len];
    }
};

pub const Option = enum {
    text_fonts,
    text_font,
    text_size,
    text_color,
    recolor,
    zoom,
    smooth_scroll,
    tabs_in_titlebar,
    window_buttons,
    scroll_step,
    highlight_color,
    underline_color,
    strikeout_color,
    note_color,
    highlight_palette,
    recolor_lightcolor,
    recolor_darkcolor,
    dark_highlight_opacity,
    draw_color,
    draw_width,
    author,
    ui_font,
    mono_font,

    pub fn name(o: Option) []const u8 {
        return switch (o) {
            inline else => |tag| comptime kebab(@tagName(tag)),
        };
    }

    pub fn isBool(o: Option) bool {
        return o == .recolor or o == .smooth_scroll or o == .tabs_in_titlebar or o == .window_buttons;
    }
};

/// What a line did.
pub const Effect = union(enum) {
    /// Comment or blank line.
    none,
    set: Option,
    /// `set OPTION?`: report the value.
    show: Option,
    /// A key binding changed.
    bindings,
    /// Message for the user; the line changed nothing.
    err: []const u8,
};

pub const max_bindings = 128;

pub const Config = struct {
    settings: Settings = .{},
    binding_buf: [max_bindings]input.Binding = undefined,
    binding_len: usize = 0,

    pub fn bindings(self: *const Config) []const input.Binding {
        return self.binding_buf[0..self.binding_len];
    }

    /// Applies one zpdfrc line.
    pub fn apply(self: *Config, line: []const u8) Effect {
        const s = std.mem.trim(u8, line, " \t\r");
        if (s.len == 0 or s[0] == '#' or s[0] == '"') return .none;
        const cmd, const rest = split(s);
        if (eq(cmd, &.{ "set", "se" })) return self.set(rest);
        if (eq(cmd, &.{ "map", "nmap", "noremap", "nnoremap" })) {
            const k, const a = split(rest);
            const key = parseKey(k) orelse return .{ .err = "Invalid key" };
            const action = parseAction(a) orelse return .{ .err = "Unknown action" };
            return self.bind(key, action);
        }
        if (eq(cmd, &.{ "unmap", "nunmap" })) {
            const key = parseKey(rest) orelse return .{ .err = "Invalid key" };
            return self.bind(key, .none);
        }
        return .{ .err = "Unknown command" };
    }

    fn bind(self: *Config, key: input.Key, action: input.Action) Effect {
        for (self.binding_buf[0..self.binding_len]) |*b| if (std.meta.eql(b.key, key)) {
            b.action = action;
            return .bindings;
        };
        if (self.binding_len == max_bindings) return .{ .err = "Too many key bindings" };
        self.binding_buf[self.binding_len] = .{ .key = key, .action = action };
        self.binding_len += 1;
        return .bindings;
    }

    fn set(self: *Config, arg: []const u8) Effect {
        var word, const value = split(arg);
        if (word.len == 0) return .{ .err = "Usage: set <option> <value>" };
        const query = word[word.len - 1] == '?';
        const toggle = word[word.len - 1] == '!';
        if (query or toggle) word = word[0 .. word.len - 1];
        var negate = false;
        var opt = optionByName(word);
        if (opt == null and std.mem.startsWith(u8, word, "no")) {
            opt = optionByName(word[2..]);
            negate = opt != null;
        }
        const o = opt orelse return .{ .err = "Unknown option" };
        if (query) return .{ .show = o };
        const st = &self.settings;
        if (o.isBool()) {
            const p: *bool = switch (o) {
                .recolor => &st.recolor,
                .smooth_scroll => &st.smooth_scroll,
                .window_buttons => &st.window_buttons,
                else => &st.tabs_in_titlebar,
            };
            if (negate or toggle) {
                if (value.len > 0) return .{ .err = "Unexpected value" };
                p.* = if (toggle) !p.* else false;
            } else p.* = if (value.len == 0) true else parseBool(value) orelse return .{ .err = "Expected true or false" };
            return .{ .set = o };
        }
        if (negate or toggle) return .{ .err = "Not a true/false option" };
        if (value.len == 0) return .{ .show = o };
        switch (o) {
            .text_fonts => st.text_fonts = std.meta.stringToEnum(FontSet, value) orelse return .{ .err = "Expected pdf or system" },
            .text_font => st.text_font = indexOf(&font_names, value) orelse return .{ .err = "Expected sans, sans-bold, serif or mono" },
            .text_size => {
                const n = parseNumber(value) orelse return .{ .err = "Expected a number" };
                if (n < text_size_min or n > text_size_max) return .{ .err = "Size must be 6 to 72" };
                st.text_size = n;
            },
            .draw_width => {
                const n = parseNumber(value) orelse return .{ .err = "Expected a number" };
                if (n < draw_width_min or n > draw_width_max) return .{ .err = "Width must be 0.5 to 20" };
                st.draw_width = n;
            },
            .dark_highlight_opacity => {
                const n = parseNumber(value) orelse return .{ .err = "Expected a number" };
                if (n < 0 or n > 1) return .{ .err = "Opacity must be 0 to 1" };
                st.dark_highlight_opacity = n;
            },
            .scroll_step => {
                const n = parseNumber(value) orelse return .{ .err = "Expected a number" };
                if (n < 1 or n > 2000) return .{ .err = "Step must be 1 to 2000" };
                st.scroll_step = n;
            },
            .zoom => st.zoom = if (std.mem.eql(u8, value, "width"))
                .width
            else if (std.mem.eql(u8, value, "page"))
                .page
            else blk: {
                const n = parseNumber(std.mem.trimEnd(u8, value, "%")) orelse return .{ .err = "Expected width, page or a percentage" };
                if (n < 10 or n > 800) return .{ .err = "Zoom must be 10% to 800%" };
                break :blk .{ .pct = n };
            },
            .text_color, .highlight_color, .underline_color, .strikeout_color, .note_color, .recolor_lightcolor, .recolor_darkcolor, .draw_color => {
                const rgb = parseColor(value) orelse return .{ .err = "Expected a color name or #rrggbb" };
                switch (o) {
                    .text_color => st.text_color = rgb,
                    .highlight_color => st.highlight_color = rgb,
                    .underline_color => st.underline_color = rgb,
                    .strikeout_color => st.strikeout_color = rgb,
                    .recolor_lightcolor => st.recolor_lightcolor = rgb,
                    .recolor_darkcolor => st.recolor_darkcolor = rgb,
                    .draw_color => st.draw_color = rgb,
                    else => st.note_color = rgb,
                }
            },
            .highlight_palette => {
                var buf: [palette_max][3]u8 = undefined;
                var n: usize = 0;
                var it = std.mem.tokenizeAny(u8, value, ", \t");
                while (it.next()) |item| {
                    if (n == palette_max) return .{ .err = "At most 9 colors" };
                    buf[n] = parseColor(item) orelse return .{ .err = "Expected colors separated by commas" };
                    n += 1;
                }
                if (n == 0) return .{ .err = "Expected at least one color" };
                @memcpy(st.palette_buf[0..n], buf[0..n]);
                st.palette_len = n;
            },
            .author => {
                const name = unquote(value);
                if (name.len > st.author_buf.len) return .{ .err = "Name too long" };
                @memcpy(st.author_buf[0..name.len], name);
                st.author_len = name.len;
            },
            .ui_font, .mono_font => {
                var name = unquote(value);
                if (std.mem.eql(u8, name, "system")) name = "";
                if (std.mem.indexOfAny(u8, name, "\"\\;{}") != null) return .{ .err = "Invalid font name" };
                const buf, const len = if (o == .ui_font) .{ &st.ui_font_buf, &st.ui_font_len } else .{ &st.mono_font_buf, &st.mono_font_len };
                if (name.len > buf.len) return .{ .err = "Name too long" };
                @memcpy(buf[0..name.len], name);
                len.* = name.len;
            },
            .recolor, .smooth_scroll, .tabs_in_titlebar, .window_buttons => unreachable,
        }
        return .{ .set = o };
    }

    /// Writes "option=value".
    pub fn format(self: *const Config, o: Option, w: *std.Io.Writer) void {
        w.print("{s}=", .{o.name()}) catch return;
        self.formatValue(o, w) catch {};
    }

    fn formatValue(self: *const Config, o: Option, w: *std.Io.Writer) !void {
        const st = &self.settings;
        return switch (o) {
            .text_fonts => w.writeAll(@tagName(st.text_fonts)),
            .text_font => w.writeAll(font_names[@min(st.text_font, font_names.len - 1)]),
            .text_size => w.print("{d}", .{st.text_size}),
            .scroll_step => w.print("{d}", .{st.scroll_step}),
            .draw_width => w.print("{d}", .{st.draw_width}),
            .dark_highlight_opacity => w.print("{d}", .{st.dark_highlight_opacity}),
            .recolor => w.writeAll(if (st.recolor) "true" else "false"),
            .smooth_scroll => w.writeAll(if (st.smooth_scroll) "true" else "false"),
            .tabs_in_titlebar => w.writeAll(if (st.tabs_in_titlebar) "true" else "false"),
            .window_buttons => w.writeAll(if (st.window_buttons) "true" else "false"),
            .zoom => switch (st.zoom) {
                .width => w.writeAll("width"),
                .page => w.writeAll("page"),
                .pct => |p| w.print("{d}%", .{p}),
            },
            .text_color => writeColor(w, st.text_color),
            .highlight_color => writeColor(w, st.highlight_color),
            .underline_color => writeColor(w, st.underline_color),
            .strikeout_color => writeColor(w, st.strikeout_color),
            .note_color => writeColor(w, st.note_color),
            .highlight_palette => for (st.palette(), 0..) |rgb, i| {
                if (i > 0) try w.writeAll(",");
                try writeColor(w, rgb);
            },
            .recolor_lightcolor => writeColor(w, st.recolor_lightcolor),
            .recolor_darkcolor => writeColor(w, st.recolor_darkcolor),
            .draw_color => writeColor(w, st.draw_color),
            .author => w.writeAll(st.author()),
            .ui_font => w.writeAll(if (st.ui_font_len == 0) "system" else st.uiFont()),
            .mono_font => w.writeAll(if (st.mono_font_len == 0) "system" else st.monoFont()),
        };
    }
};

pub const LoadResult = struct {
    errors: usize = 0,
    /// Line number and message of the first error.
    first_line: usize = 0,
    first_msg: []const u8 = "",
};

/// Applies every line of a zpdfrc file.
pub fn load(cfg: *Config, text: []const u8) LoadResult {
    var r: LoadResult = .{};
    var it = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    while (it.next()) |line| {
        n += 1;
        switch (cfg.apply(line)) {
            .err => |msg| {
                if (r.errors == 0) {
                    r.first_line = n;
                    r.first_msg = msg;
                }
                r.errors += 1;
            },
            else => {},
        }
    }
    return r;
}

fn writeColor(w: *std.Io.Writer, rgb: [3]u8) !void {
    for (color_names) |nc| if (std.mem.eql(u8, &nc.rgb, &rgb)) return w.writeAll(nc.name);
    try w.print("#{x:0>2}{x:0>2}{x:0>2}", .{ rgb[0], rgb[1], rgb[2] });
}

pub fn kebab(comptime s: []const u8) []const u8 {
    comptime {
        var out: [s.len]u8 = undefined;
        for (s, 0..) |ch, i| out[i] = if (ch == '_') '-' else ch;
        const final = out;
        return &final;
    }
}

pub fn optionByName(s: []const u8) ?Option {
    inline for (@typeInfo(Option).@"enum".field_names) |name| {
        if (std.mem.eql(u8, s, comptime kebab(name))) return @field(Option, name);
    }
    return null;
}

/// Splits "word rest" at the first run of blanks.
fn split(s: []const u8) struct { []const u8, []const u8 } {
    const i = std.mem.indexOfAny(u8, s, " \t") orelse return .{ s, "" };
    return .{ s[0..i], std.mem.trim(u8, s[i..], " \t") };
}

fn eq(a: []const u8, comptime names: []const []const u8) bool {
    inline for (names) |n| if (std.mem.eql(u8, a, n)) return true;
    return false;
}

fn indexOf(names: []const []const u8, s: []const u8) ?usize {
    for (names, 0..) |n, i| if (std.mem.eql(u8, n, s)) return i;
    return null;
}

fn unquote(s: []const u8) []const u8 {
    if (s.len >= 2 and (s[0] == '"' or s[0] == '\'') and s[s.len - 1] == s[0]) return s[1 .. s.len - 1];
    return s;
}

fn parseBool(s: []const u8) ?bool {
    if (eq(s, &.{ "true", "on", "yes", "1" })) return true;
    if (eq(s, &.{ "false", "off", "no", "0" })) return false;
    return null;
}

fn parseNumber(s: []const u8) ?f64 {
    const n = std.fmt.parseFloat(f64, s) catch return null;
    return if (std.math.isFinite(n)) n else null;
}

pub fn parseColor(s: []const u8) ?[3]u8 {
    for (color_names) |nc| if (std.ascii.eqlIgnoreCase(nc.name, s)) return nc.rgb;
    const hex = if (s.len > 0 and s[0] == '#') s[1..] else return null;
    if (hex.len == 3) {
        var out: [3]u8 = undefined;
        for (hex, 0..) |ch, i| {
            const d = std.fmt.charToDigit(ch, 16) catch return null;
            out[i] = d * 17;
        }
        return out;
    }
    if (hex.len != 6) return null;
    var out: [3]u8 = undefined;
    for (0..3) |i| out[i] = std.fmt.parseInt(u8, hex[i * 2 ..][0..2], 16) catch return null;
    return out;
}

/// Action names are the kebab-case action names, plus "nop".
pub fn parseAction(s: []const u8) ?input.Action {
    if (std.mem.eql(u8, s, "nop")) return .none;
    inline for (@typeInfo(input.Action).@"enum".field_names) |name| {
        if (comptime (std.mem.eql(u8, name, "none") or std.mem.eql(u8, name, "pending"))) continue;
        if (std.mem.eql(u8, s, comptime kebab(name))) return @field(input.Action, name);
    }
    return null;
}

/// One key in vim notation: "j", "J", "<Space>", "<C-d>", "<C-PageDown>", "<lt>".
pub fn parseKey(s: []const u8) ?input.Key {
    if (s.len == 0) return null;
    if (s[0] != '<' or s.len < 3 or s[s.len - 1] != '>') {
        const view = std.unicode.Utf8View.init(s) catch return null;
        var it = view.iterator();
        const cp = it.nextCodepoint() orelse return null;
        if (it.nextCodepoint() != null) return null;
        return .ch(cp);
    }
    var name = s[1 .. s.len - 1];
    var ctrl = false;
    if (name.len > 2 and (name[0] == 'C' or name[0] == 'c') and name[1] == '-') {
        ctrl = true;
        name = name[2..];
    }
    const specials = [_]struct { []const u8, input.Special }{
        .{ "esc", .escape },     .{ "escape", .escape },       .{ "cr", .enter },
        .{ "enter", .enter },    .{ "return", .enter },        .{ "tab", .tab },
        .{ "bs", .backspace },   .{ "backspace", .backspace }, .{ "up", .up },
        .{ "down", .down },      .{ "left", .left },           .{ "right", .right },
        .{ "pageup", .page_up }, .{ "pagedown", .page_down },  .{ "home", .home },
        .{ "end", .end },        .{ "f1", .f1 },               .{ "f11", .f11 },
    };
    for (specials) |sp| if (std.ascii.eqlIgnoreCase(sp[0], name)) return .{ .special = sp[1], .ctrl = ctrl };
    var cp: u21 = 0;
    if (std.ascii.eqlIgnoreCase(name, "space")) {
        cp = ' ';
    } else if (std.ascii.eqlIgnoreCase(name, "lt")) {
        cp = '<';
    } else if (ctrl) {
        const view = std.unicode.Utf8View.init(name) catch return null;
        var it = view.iterator();
        cp = it.nextCodepoint() orelse return null;
        if (it.nextCodepoint() != null) return null;
    } else return null;
    // Ctrl+letter arrives as the lowercase letter, as in vim.
    if (ctrl and cp < 128) cp = std.ascii.toLower(@intCast(cp));
    return .{ .char = cp, .ctrl = ctrl };
}

/// $XDG_CONFIG_HOME/zpdf/zpdfrc, else ~/.config/zpdf/zpdfrc.
pub fn defaultPath(buf: []u8, xdg: ?[]const u8, home: ?[]const u8) ?[:0]u8 {
    if (xdg) |x| if (x.len > 0) return std.fmt.bufPrintSentinel(buf, "{s}/zpdf/zpdfrc", .{x}, 0) catch null;
    const h = home orelse return null;
    return std.fmt.bufPrintSentinel(buf, "{s}/.config/zpdf/zpdfrc", .{h}, 0) catch null;
}

const t = std.testing;

test "set options" {
    var cfg: Config = .{};
    try t.expectEqual(Effect{ .set = .text_fonts }, cfg.apply("set text-fonts system"));
    try t.expectEqual(FontSet.system, cfg.settings.text_fonts);
    _ = cfg.apply("  set text-size 14  ");
    try t.expectEqual(@as(f64, 14), cfg.settings.text_size);
    _ = cfg.apply("set text-color #1f5fd6");
    try t.expectEqual(text_colors[1], cfg.settings.text_color);
    _ = cfg.apply("set highlight-color #abc");
    try t.expectEqual([3]u8{ 0xaa, 0xbb, 0xcc }, cfg.settings.highlight_color);
    try t.expectEqual(Effect{ .set = .draw_width }, cfg.apply("set draw-width 3.5"));
    try t.expectEqual(@as(f64, 3.5), cfg.settings.draw_width);
    try t.expectEqual(Effect{ .set = .dark_highlight_opacity }, cfg.apply("set dark-highlight-opacity 0.6"));
    try t.expectEqual(@as(f64, 0.6), cfg.settings.dark_highlight_opacity);
    try t.expect(cfg.apply("set dark-highlight-opacity 2") == .err);
    try t.expectEqual(Effect{ .set = .draw_color }, cfg.apply("set draw-color blue"));
    try t.expectEqual(text_colors[1], cfg.settings.draw_color);
    try t.expect(cfg.apply("set draw-width 50") == .err);
    try t.expectEqual(Effect{ .set = .recolor_lightcolor }, cfg.apply("set recolor-lightcolor #102030"));
    try t.expectEqual([3]u8{ 0x10, 0x20, 0x30 }, cfg.settings.recolor_lightcolor);
    _ = cfg.apply("set recolor-darkcolor white");
    try t.expectEqual([3]u8{ 0xff, 0xff, 0xff }, cfg.settings.recolor_darkcolor);
    _ = cfg.apply("set text-font serif");
    try t.expectEqual(@as(usize, 2), cfg.settings.text_font);
    _ = cfg.apply("set zoom 150%");
    try t.expectEqual(Zoom{ .pct = 150 }, cfg.settings.zoom);
    _ = cfg.apply("set zoom page");
    try t.expectEqual(Zoom.page, cfg.settings.zoom);
    _ = cfg.apply("set author \"Ada Lovelace\"");
    try t.expectEqualStrings("Ada Lovelace", cfg.settings.author());
}

test "interface fonts" {
    var cfg: Config = .{};
    try t.expectEqualStrings("", cfg.settings.uiFont());
    try t.expectEqual(Effect{ .set = .ui_font }, cfg.apply("set ui-font Inter"));
    try t.expectEqualStrings("Inter", cfg.settings.uiFont());
    _ = cfg.apply("set mono-font \"JetBrains Mono\"");
    try t.expectEqualStrings("JetBrains Mono", cfg.settings.monoFont());
    _ = cfg.apply("set mono-font JetBrains Mono");
    try t.expectEqualStrings("JetBrains Mono", cfg.settings.monoFont());
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    cfg.format(.ui_font, &w);
    try t.expectEqualStrings("ui-font=Inter", w.buffered());
    _ = cfg.apply("set ui-font system");
    try t.expectEqualStrings("", cfg.settings.uiFont());
    _ = cfg.apply("set mono-font \"\"");
    try t.expectEqualStrings("", cfg.settings.monoFont());
    try t.expect(cfg.apply("set ui-font a;b") == .err);
}

test "highlight palette" {
    var cfg: Config = .{};
    try t.expectEqual(@as(usize, 8), cfg.settings.palette().len);
    try t.expectEqual(Effect{ .set = .highlight_palette }, cfg.apply("set highlight-palette yellow, #a6e3a1 blue"));
    try t.expectEqual(@as(usize, 3), cfg.settings.palette().len);
    try t.expectEqual([3]u8{ 0xa6, 0xe3, 0xa1 }, cfg.settings.palette()[1]);
    var buf: [128]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    cfg.format(.highlight_palette, &w);
    try t.expectEqualStrings("highlight-palette=yellow,#a6e3a1,blue", w.buffered());
    try t.expect(cfg.apply("set highlight-palette red,nope") == .err);
    try t.expect(cfg.apply("set highlight-palette 1,2,3,4,5,6,7,8,9,10") == .err);
    try t.expectEqual(@as(usize, 3), cfg.settings.palette().len);
}

test "bool options" {
    var cfg: Config = .{};
    _ = cfg.apply("set recolor");
    try t.expect(cfg.settings.recolor);
    _ = cfg.apply("set norecolor");
    try t.expect(!cfg.settings.recolor);
    _ = cfg.apply("set recolor!");
    try t.expect(cfg.settings.recolor);
    _ = cfg.apply("set smooth-scroll false");
    try t.expect(!cfg.settings.smooth_scroll);
    _ = cfg.apply("set tabs-in-titlebar");
    try t.expect(cfg.settings.tabs_in_titlebar);
    try t.expect(!cfg.settings.window_buttons);
    try t.expectEqual(Effect{ .set = .window_buttons }, cfg.apply("set window-buttons"));
    try t.expect(cfg.settings.window_buttons);
    _ = cfg.apply("set window-buttons!");
    try t.expect(!cfg.settings.window_buttons);
    try t.expectEqual(Effect{ .show = .recolor }, cfg.apply("set recolor?"));
    try t.expectEqual(Effect{ .show = .text_size }, cfg.apply("set text-size"));
}

test "errors" {
    var cfg: Config = .{};
    try t.expect(cfg.apply("set bogus 1") == .err);
    try t.expect(cfg.apply("set text-size 200") == .err);
    try t.expect(cfg.apply("set text-color mauve") == .err);
    try t.expect(cfg.apply("set notext-size") == .err);
    try t.expect(cfg.apply("frobnicate") == .err);
    try t.expect(cfg.apply("map <C-> scroll-down") == .err);
    try t.expect(cfg.apply("map x fly") == .err);
    try t.expectEqual(Effect.none, cfg.apply("# comment"));
    try t.expectEqual(@as(f64, 12), cfg.settings.text_size);
}

test "format" {
    var cfg: Config = .{};
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    cfg.format(.text_color, &w);
    try t.expectEqualStrings("text-color=red", w.buffered());
    _ = cfg.apply("set underline-color #102030");
    w = .fixed(&buf);
    cfg.format(.underline_color, &w);
    try t.expectEqualStrings("underline-color=#102030", w.buffered());
}

test "keys and bindings" {
    try t.expectEqual(input.Key.ch('j'), parseKey("j").?);
    try t.expectEqual(input.Key.ch(' '), parseKey("<Space>").?);
    try t.expectEqual(input.Key.ctl('d'), parseKey("<C-D>").?);
    try t.expectEqual(input.Key{ .special = .page_down, .ctrl = true }, parseKey("<C-PageDown>").?);
    try t.expectEqual(input.Key.sp(.escape), parseKey("<Esc>").?);
    try t.expectEqual(input.Key.ch('<'), parseKey("<lt>").?);
    try t.expectEqual(@as(?input.Key, null), parseKey("jk"));
    try t.expectEqual(input.Action.half_down, parseAction("half-down").?);
    try t.expectEqual(input.Action.none, parseAction("nop").?);
    try t.expectEqual(@as(?input.Action, null), parseAction("pending"));

    var cfg: Config = .{};
    try t.expectEqual(Effect.bindings, cfg.apply("map x quit"));
    _ = cfg.apply("map x half-up");
    _ = cfg.apply("unmap q");
    try t.expectEqual(@as(usize, 2), cfg.bindings().len);
    try t.expectEqual(input.Action.half_up, cfg.bindings()[0].action);

    var p: input.Parser = .{ .bindings = cfg.bindings() };
    try t.expectEqual(input.Action.half_up, p.feed(.ch('x')).action);
    try t.expectEqual(input.Action.none, p.feed(.ch('q')).action);
    const r = blk: {
        _ = p.feed(.ch('3'));
        break :blk p.feed(.ch('x'));
    };
    try t.expectEqual(@as(?u32, 3), r.count);
    try t.expectEqual(input.Action.tab_next, blk: {
        _ = p.feed(.ch('g'));
        break :blk p.feed(.ch('t')).action;
    });
}

test "load" {
    var cfg: Config = .{};
    const r = load(&cfg, "# zpdfrc\nset text-fonts system\nset nope 1\n\nmap J screen-down\nset text-size x\n");
    try t.expectEqual(@as(usize, 2), r.errors);
    try t.expectEqual(@as(usize, 3), r.first_line);
    try t.expectEqualStrings("Unknown option", r.first_msg);
    try t.expectEqual(FontSet.system, cfg.settings.text_fonts);
    try t.expectEqual(@as(usize, 1), cfg.bindings().len);
}

test "default path" {
    var buf: [128]u8 = undefined;
    try t.expectEqualStrings("/x/zpdf/zpdfrc", defaultPath(&buf, "/x", "/home/u").?);
    try t.expectEqualStrings("/home/u/.config/zpdf/zpdfrc", defaultPath(&buf, "", "/home/u").?);
    try t.expectEqual(@as(?[:0]u8, null), defaultPath(&buf, null, null));
}
