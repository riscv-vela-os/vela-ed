//! vela-ed entry point: CLI parsing, terminal lifecycle and the input/render
//! event loop.  All modal editing logic lives in `editor.zig`.

const std = @import("std");
const editor_mod = @import("editor.zig");
const Editor = editor_mod.Editor;
const input = @import("input.zig");
const render = @import("render.zig");
const screen_mod = @import("screen.zig");
const Screen = screen_mod.Screen;
const terminal = @import("terminal.zig");
const file_mod = @import("file.zig");

const VERSION = "0.1.0";
const ESC_TIMEOUT_MS: i32 = 30;

const usage_text =
    \\Usage: vela-ed [OPTIONS] [FILE]
    \\
    \\A Vim-inspired modal terminal text editor written in Zig.
    \\
    \\Options:
    \\  -R, --readonly    open the file in read-only mode (:w! overrides)
    \\  -h, --help        show this help and exit
    \\  -v, --version     show version and exit
    \\  --                treat the next argument as a file name
    \\
    \\Inside the editor press :help for key bindings and commands.
    \\
;

fn writeFdAll(fd: c_int, bytes: []const u8) void {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = std.c.write(fd, bytes.ptr + off, bytes.len - off);
        if (n < 0) {
            const e: std.c.E = @enumFromInt(std.c._errno().*);
            if (e == .INTR) continue;
            break;
        }
        if (n == 0) break;
        off += @intCast(n);
    }
}

fn printErr(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt, args) catch blk: {
        break :blk "vela-ed: error\n";
    };
    writeFdAll(2, msg);
}

fn syncSize(screen: *Screen) !void {
    _ = terminal.takeResize();
    const sz = terminal.getSize();
    if (sz.rows != screen.rows or sz.cols != screen.cols) {
        try screen.resize(sz.rows, sz.cols);
    }
}

fn present(screen: *Screen, ed: *Editor, frame: *std.ArrayList(u8)) !void {
    try syncSize(screen);
    const cursor = render.draw(screen, ed);
    try screen.serialize(frame, screen.alloc, cursor, cursor != null);
    try terminal.writeAll(frame.items);
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    const arena = init.arena.allocator();

    const args = try init.minimal.args.toSlice(arena);
    var path: ?[]const u8 = null;
    var readonly = false;
    var no_more_opts = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a: []const u8 = args[i];
        if (!no_more_opts and std.mem.eql(u8, a, "--")) {
            no_more_opts = true;
            continue;
        }
        if (!no_more_opts and a.len > 1 and a[0] == '-') {
            if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
                writeFdAll(1, usage_text);
                return;
            }
            if (std.mem.eql(u8, a, "--version") or std.mem.eql(u8, a, "-v")) {
                writeFdAll(1, "vela-ed " ++ VERSION ++ "\n");
                return;
            }
            if (std.mem.eql(u8, a, "--readonly") or std.mem.eql(u8, a, "-R")) {
                readonly = true;
                continue;
            }
            printErr("vela-ed: unknown option '{s}'\n\n", .{a});
            writeFdAll(2, usage_text);
            std.process.exit(2);
        }
        if (path != null) {
            printErr("vela-ed: too many arguments (only one file is supported)\n\n", .{});
            writeFdAll(2, usage_text);
            std.process.exit(2);
        }
        path = a;
    }

    if (!terminal.isTty()) {
        printErr("vela-ed: standard input and output must be connected to a terminal\n", .{});
        std.process.exit(1);
    }

    var ed = Editor.create(alloc, path, readonly) catch |err| {
        printErr("vela-ed: cannot open '{s}': {s}\n", .{ path orelse "", file_mod.describeError(err) });
        std.process.exit(1);
    };
    defer ed.deinit();
    if (path == null) {
        ed.setMessage("Vela Ed " ++ VERSION ++ " - :help for help", .{});
    }

    terminal.enter() catch |err| {
        printErr("vela-ed: cannot initialize terminal: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    defer terminal.leave();

    const start_size = terminal.getSize();
    var screen = try Screen.init(alloc, start_size.rows, start_size.cols);
    defer screen.deinit();
    var decoder = input.Decoder.init(alloc);
    defer decoder.deinit();
    var frame: std.ArrayList(u8) = .empty;
    defer frame.deinit(alloc);

    present(&screen, &ed, &frame) catch {
        return;
    };

    var buf: [4096]u8 = undefined;
    var fatal_error = false;
    while (!ed.quit_requested and !fatal_error) {
        // Wait for the first byte of a new batch.  A signal (resize) makes
        // poll return EINTR, which readInput reports as 0.
        if (decoder.pendingLen() == 0) {
            const n = terminal.readInput(&buf, -1) catch |err| switch (err) {
                error.EndOfStream => break,
                else => break,
            };
            if (n == 0) {
                present(&screen, &ed, &frame) catch break;
                continue;
            }
            decoder.feed(buf[0..n]) catch {
                fatal_error = true;
                break;
            };
        }

        // Decode complete keys.  If a prefix (lone ESC, CSI or partial UTF-8
        // sequence) remains, wait briefly for more bytes and otherwise resolve
        // it with `flush = true` so a standalone ESC works.
        while (!ed.quit_requested and !fatal_error) {
            while (decoder.next(false)) |key| {
                ed.handleKey(key) catch {
                    fatal_error = true;
                    break;
                };
                if (ed.quit_requested) break;
            }
            if (ed.quit_requested or fatal_error) break;
            if (decoder.pendingLen() == 0) break;
            const n2 = terminal.readInput(&buf, ESC_TIMEOUT_MS) catch 0;
            if (n2 == 0) {
                if (decoder.next(true)) |key| {
                    ed.handleKey(key) catch {
                        fatal_error = true;
                        break;
                    };
                }
                continue;
            }
            decoder.feed(buf[0..n2]) catch {
                fatal_error = true;
                break;
            };
        }
        if (ed.quit_requested or fatal_error) break;

        present(&screen, &ed, &frame) catch break;
    }
    // `defer terminal.leave()` restores raw mode, cursor, autowrap and the
    // alternate screen on every normal return path as well.
}
