pub const model = @import("model.zig");
pub const client = @import("client.zig");
pub const db = @import("db.zig");
pub const config = @import("../config/ado.zig");
pub const Config = config.Config;

// Pulls the package's tests into the build (see tmux/tmux.zig). The ADO config
// lives under config/ and is aggregated there.
test {
    _ = @import("model.zig");
    _ = @import("client.zig");
    _ = @import("db.zig");
}
