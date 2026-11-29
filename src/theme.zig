//! Colors, fonts and CSS for the custom dark chrome.

pub const Rgb = struct { r: f64, g: f64, b: f64 };

fn hex(comptime v: u24) Rgb {
    return .{
        .r = @as(f64, @floatFromInt((v >> 16) & 0xff)) / 255.0,
        .g = @as(f64, @floatFromInt((v >> 8) & 0xff)) / 255.0,
        .b = @as(f64, @floatFromInt(v & 0xff)) / 255.0,
    };
}

pub const canvas = hex(0x111114);
pub const panel = hex(0x18181d);
pub const panel_hi = hex(0x23232a);
pub const border = hex(0x26262d);
/// Fills the gaps between split panes.
pub const gutter = hex(0x08080a);
pub const fg = hex(0xdcdce4);
pub const muted = hex(0x7a7a86);
pub const accent = hex(0x8ab4f8);
pub const match = hex(0xf5c86b);
pub const hint = hex(0xf5c86b);
pub const hint_fg = hex(0x16161a);


// The interface text uses the desktop's interface font (GTK's
// gtk-font-name) at these sizes, in points; code and labels use the
// system monospace font.
pub const size_ui = 10;
pub const size_title = 13;
pub const size_hero = 28;
pub const font_mono = "monospace 9.5";

pub const css =
    \\window, window.background {
    \\  background-color: #111114;
    \\  color: #dcdce4;
    \\}
    \\.zp-titlebar {
    \\  min-height: 30px;
    \\  background-color: #111114;
    \\  border-bottom: 1px solid #1c1c22;
    \\  box-shadow: none;
    \\}
    \\.zp-title {
    \\  font-size: 9.5pt;
    \\  font-weight: 500;
    \\  color: #7a7a86;
    \\  letter-spacing: 0.2px;
    \\}
    \\.zp-canvas { background-color: #111114; }
;
