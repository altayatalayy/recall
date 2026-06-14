//! Picker color scheme on top of the tui library's truecolor faces.

const tui = @import("tui");

const Color = tui.style.Color;
const rgb = tui.style.rgb;

pub const ColorScheme = struct {
    text: Color,
    title: Color,
    heading: Color,
    muted: Color,
    subtle: Color,
    rule: Color,
    prompt: Color,
    cursor: Color,
    host: Color,
    match: Color,
    warning: Color,

    task_closed: Color,
    task_verification: Color,
    task_other: Color,
};

pub const rose_pine = ColorScheme{
    .text = rgb(0xe0, 0xde, 0xf4),
    .title = rgb(0xeb, 0xbc, 0xba),
    .heading = rgb(0xc4, 0xa7, 0xe7),
    .muted = rgb(0x6e, 0x6a, 0x86),
    .subtle = rgb(0x90, 0x8c, 0xaa),
    .rule = rgb(0x6e, 0x6a, 0x86),
    .prompt = rgb(0x9c, 0xcf, 0xd8),
    .cursor = rgb(0xc4, 0xa7, 0xe7),
    .host = rgb(0x9c, 0xcf, 0xd8),
    .match = rgb(0xeb, 0x6f, 0x92),
    .warning = rgb(0xf6, 0xc1, 0x77),

    .task_closed = rgb(0x9c, 0xcf, 0xd8),
    .task_verification = rgb(0xf6, 0xc1, 0x77),
    .task_other = rgb(0x90, 0x8c, 0xaa),
};
