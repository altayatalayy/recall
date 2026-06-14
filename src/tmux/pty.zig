//! Pseudo-terminal for hosting a tmux control client: tmux stays attached only
//! when its stdio is a tty, so the daemon runs the client on a pty and reads the
//! master end (a plain pipe makes tmux `%exit` instantly). POSIX libc.
const std = @import("std");

extern "c" fn posix_openpt(oflag: std.c.O) c_int;
extern "c" fn grantpt(fd: c_int) c_int;
extern "c" fn unlockpt(fd: c_int) c_int;
extern "c" fn ptsname(fd: c_int) ?[*:0]const u8;
extern "c" fn close(fd: c_int) c_int;
extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;
extern "c" fn write(fd: c_int, buf: [*]const u8, count: usize) isize;

const winsize = extern struct { row: u16, col: u16, xpixel: u16, ypixel: u16 };
const TIOCSWINSZ: c_ulong = 0x5414; // Linux

pub const Pty = struct {
    master: std.Io.File,
    slave: std.Io.File,

    pub fn open() !Pty {
        const master_fd = posix_openpt(.{ .ACCMODE = .RDWR, .NOCTTY = true });
        if (master_fd < 0) return error.OpenptFailed;
        errdefer _ = close(master_fd);

        if (grantpt(master_fd) != 0) return error.GrantptFailed;
        if (unlockpt(master_fd) != 0) return error.UnlockptFailed;

        const name = ptsname(master_fd) orelse return error.PtsnameFailed;
        const slave_fd = std.c.open(name, .{ .ACCMODE = .RDWR, .NOCTTY = true });
        if (slave_fd < 0) return error.OpenSlaveFailed;
        errdefer _ = close(slave_fd);

        // No command echo, no output post-processing (OPOST would rewrite the
        // notification stream's "\n" to "\r\n" and break matches like "%exit").
        var tio = try std.posix.tcgetattr(slave_fd);
        tio.lflag.ECHO = false;
        tio.oflag.OPOST = false;
        try std.posix.tcsetattr(slave_fd, .NOW, tio);

        // Non-zero size is required: spawn makes this the child's controlling
        // terminal and a 0x0 size makes tmux thrash on resize (notification flood).
        var ws = winsize{ .row = 24, .col = 80, .xpixel = 0, .ypixel = 0 };
        _ = ioctl(slave_fd, TIOCSWINSZ, &ws);

        return .{
            .master = .{ .handle = master_fd, .flags = .{ .nonblocking = false } },
            .slave = .{ .handle = slave_fd, .flags = .{ .nonblocking = false } },
        };
    }

    /// Best-effort write to the master (a control command for the client); a
    /// failure here is not actionable.
    pub fn writeMaster(self: Pty, bytes: []const u8) void {
        _ = write(self.master.handle, bytes.ptr, bytes.len);
    }
};
