//! tmux package: the session model, tmux CLI wrapper, and SQLite store.
pub const model = @import("model.zig");
pub const client = @import("client.zig");
pub const db = @import("db.zig");
pub const Transport = @import("transport.zig").Transport;

// Pulls the package's tests into the build: each sibling must be referenced in
// an analyzed context like this (a `pub const = @import` alone does not).
test {
    _ = @import("model.zig");
    _ = @import("client.zig");
    _ = @import("db.zig");
    _ = @import("pty.zig");
    _ = @import("transport.zig");
}
