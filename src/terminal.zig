//! Linux/libc terminal backend: raw mode, alternate screen, signal-safe
//! restoration, window size discovery and poll-based input waiting.

const std = @import("std");
const posix = std.posix;

const ENTER_SEQUENCE = "\x1b[?1049h\x1b[?7l\x1b[?2004h\x1b[?25l\x1b[2J\x1b[H";
// Leave bracketed paste, restore autowrap, show cursor, reset attributes and
// leave the alternate screen.
const LEAVE_SEQUENCE = "\x1b[?2004l\x1b[?7h\x1b[?25h\x1b[0m\x1b[?1049l";

const TIOCGWINSZ: c_ulong = 0x5413; // Linux asm-generic tty ioctl

extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;

var g_orig_termios: posix.termios = undefined;
var g_term_active = std.atomic.Value(bool).init(false);
var g_resize_pending = std.atomic.Value(bool).init(false);

pub const Size = struct {
    rows: usize,
    cols: usize,
};

fn currentErrno() std.c.E {
    return @enumFromInt(std.c._errno().*);
}

/// Async-signal-safe best-effort write loop (used by the termination handler).
fn writeRaw(fd: c_int, bytes: []const u8) void {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = std.c.write(fd, bytes.ptr + off, bytes.len - off);
        if (n < 0) {
            if (currentErrno() == .INTR) continue;
            break;
        }
        if (n == 0) break;
        off += @intCast(n);
    }
}

fn onTerminateSignal(sig: posix.SIG) callconv(.c) void {
    if (g_term_active.swap(false, .seq_cst)) {
        // Both write(2) and tcsetattr(2) are async-signal-safe per POSIX.
        writeRaw(1, LEAVE_SEQUENCE);
        posix.tcsetattr(0, .FLUSH, g_orig_termios) catch {};
    }
    std.c._exit(128 + @as(c_int, @intCast(@intFromEnum(sig))));
}

fn onWinchSignal(_: posix.SIG) callconv(.c) void {
    g_resize_pending.store(true, .seq_cst);
}

fn installSignal(sig: posix.SIG, handler: posix.Sigaction.handler_fn, flags: c_uint) void {
    const act: posix.Sigaction = .{
        .handler = .{ .handler = handler },
        .mask = posix.sigemptyset(),
        .flags = flags,
    };
    posix.sigaction(sig, &act, null);
}

pub fn isTty() bool {
    return std.c.isatty(0) == 1 and std.c.isatty(1) == 1;
}

pub fn writeAll(bytes: []const u8) !void {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = std.c.write(1, bytes.ptr + off, bytes.len - off);
        if (n < 0) {
            const e = currentErrno();
            if (e == .INTR) continue;
            return error.IoError;
        }
        if (n == 0) return error.IoError;
        off += @intCast(n);
    }
}

/// Switch stdin to raw mode, install SIGWINCH/termination handlers, enter the
/// alternate screen, hide the cursor and enable bracketed paste.
pub fn enter() !void {
    const orig = try posix.tcgetattr(0);
    g_orig_termios = orig;

    var raw = orig;
    raw.iflag.BRKINT = false;
    raw.iflag.ICRNL = false;
    raw.iflag.INPCK = false;
    raw.iflag.ISTRIP = false;
    raw.iflag.IXON = false;
    raw.oflag.OPOST = false;
    raw.cflag.CSIZE = .CS8;
    raw.cflag.PARENB = false;
    raw.lflag.ECHO = false;
    raw.lflag.ICANON = false;
    raw.lflag.IEXTEN = false;
    raw.lflag.ISIG = false;
    raw.cc[@intFromEnum(posix.V.MIN)] = 1;
    raw.cc[@intFromEnum(posix.V.TIME)] = 0;

    // DRAIN rather than FLUSH: type-ahead sent right after startup should not
    // be discarded when switching to raw mode.
    try posix.tcsetattr(0, .DRAIN, raw);
    g_resize_pending.store(false, .seq_cst);
    g_term_active.store(true, .seq_cst);

    installSignal(.INT, onTerminateSignal, 0);
    installSignal(.TERM, onTerminateSignal, 0);
    installSignal(.HUP, onTerminateSignal, 0);
    installSignal(.QUIT, onTerminateSignal, 0);
    // Also try to put the terminal back on fatal runtime signals (e.g. a
    // Zig panic ends in SIGABRT) so a crash does not leave a raw alternate
    // screen behind.
    installSignal(.ABRT, onTerminateSignal, 0);
    installSignal(.SEGV, onTerminateSignal, 0);
    installSignal(.BUS, onTerminateSignal, 0);
    installSignal(.FPE, onTerminateSignal, 0);
    installSignal(.ILL, onTerminateSignal, 0);
    installSignal(.WINCH, onWinchSignal, 0);

    writeAll(ENTER_SEQUENCE) catch |err| {
        leave();
        return err;
    };
}

/// Restore the terminal.  Safe to call multiple times and from error paths.
pub fn leave() void {
    if (g_term_active.swap(false, .seq_cst)) {
        writeRaw(1, LEAVE_SEQUENCE);
        posix.tcsetattr(0, .FLUSH, g_orig_termios) catch {};
    }
}

/// Query the terminal window size, falling back to 24x80.
pub fn getSize() Size {
    var ws: posix.winsize = std.mem.zeroes(posix.winsize);
    var ok = false;
    if (ioctl(1, TIOCGWINSZ, &ws) == 0 and ws.row > 0 and ws.col > 0) {
        ok = true;
    } else if (ioctl(0, TIOCGWINSZ, &ws) == 0 and ws.row > 0 and ws.col > 0) {
        ok = true;
    }
    if (!ok) return .{ .rows = 24, .cols = 80 };
    return .{ .rows = ws.row, .cols = ws.col };
}

pub fn takeResize() bool {
    return g_resize_pending.swap(false, .seq_cst);
}

/// Wait up to `timeout_ms` for terminal input and read one chunk.  Returns 0
/// on timeout or EINTR (the caller re-checks resize/termination state).
pub fn readInput(buf: []u8, timeout_ms: i32) !usize {
    if (buf.len == 0) return 0;
    var fds = [_]std.c.pollfd{.{ .fd = 0, .events = std.c.POLL.IN, .revents = 0 }};
    while (true) {
        fds[0].revents = 0;
        const rc = std.c.poll(&fds, 1, timeout_ms);
        if (rc < 0) {
            if (currentErrno() == .INTR) return 0;
            return error.IoError;
        }
        if (rc == 0) return 0;
        const ev = fds[0].revents;
        if ((ev & std.c.POLL.NVAL) != 0) return error.IoError;
        const n = std.c.read(0, buf.ptr, buf.len);
        if (n < 0) {
            const e = currentErrno();
            if (e == .INTR or e == .AGAIN) return 0;
            return error.IoError;
        }
        if (n == 0) return error.EndOfStream;
        return @intCast(n);
    }
}
