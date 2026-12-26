//! File loading and crash-safe saving for the Linux host backend.
//!
//! Only a small POSIX surface is used (open/read/write/fsync/fchmod/rename/
//! unlink plus a single statx call).  The editor model itself is independent
//! of this file, so a future Vela OS port only needs to provide equivalents
//! for these few operations.

const std = @import("std");
const linux = std.os.linux;

pub const MAX_FILE_SIZE: usize = 64 * 1024 * 1024;

pub const SaveOptions = struct {
    /// Override a missing owner-write permission bit (like Vim's `:w!`).
    force: bool = false,
};

pub const Error = error{
    OutOfMemory,
    FileNotFound,
    IsDir,
    NotRegular,
    NotDir,
    AccessDenied,
    ReadOnlyFileSystem,
    NoSpaceLeft,
    QuotaExceeded,
    NameTooLong,
    FileTooBig,
    Busy,
    AlreadyExists,
    TooManyOpenFiles,
    InvalidArgument,
    IoError,
};

pub fn describeError(err: anyerror) []const u8 {
    return switch (err) {
        error.OutOfMemory => "out of memory",
        error.FileNotFound => "no such file or directory",
        error.IsDir => "is a directory",
        error.NotRegular => "not a regular file",
        error.NotDir => "not a directory",
        error.AccessDenied => "permission denied",
        error.ReadOnlyFileSystem => "read-only file system",
        error.NoSpaceLeft => "no space left on device",
        error.QuotaExceeded => "disk quota exceeded",
        error.NameTooLong => "file name too long",
        error.FileTooBig => "file too large",
        error.Busy => "text file busy",
        error.AlreadyExists => "file already exists",
        error.TooManyOpenFiles => "too many open files",
        error.InvalidArgument => "invalid argument",
        else => "I/O error",
    };
}

fn randomU64() u64 {
    var bytes: [8]u8 = undefined;
    std.c.arc4random_buf(&bytes, bytes.len);
    return std.mem.readInt(u64, &bytes, .little);
}

fn currentErrno() std.c.E {
    return @enumFromInt(std.c._errno().*);
}

fn mapErrno(e: std.c.E) Error {
    return switch (e) {
        .NOENT => error.FileNotFound,
        .ISDIR => error.IsDir,
        .NOTDIR => error.NotDir,
        .ACCES, .PERM => error.AccessDenied,
        .ROFS => error.ReadOnlyFileSystem,
        .NOSPC => error.NoSpaceLeft,
        .DQUOT => error.QuotaExceeded,
        .NAMETOOLONG => error.NameTooLong,
        .FBIG => error.FileTooBig,
        .BUSY, .TXTBSY => error.Busy,
        .EXIST => error.AlreadyExists,
        .MFILE, .NFILE => error.TooManyOpenFiles,
        .INVAL => error.InvalidArgument,
        .NOMEM => error.OutOfMemory,
        else => error.IoError,
    };
}

fn statMode(pathz: [*:0]const u8) Error!u16 {
    var st: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, pathz, 0, .{ .TYPE = true, .MODE = true }, &st);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        else => |e| return mapErrno(e),
    }
    return st.mode;
}

/// Returns the permission/type bits of an existing path, or null if it does
/// not exist.  Useful for tests and for the editor's read-only checks.
pub fn fileMode(alloc: std.mem.Allocator, path: []const u8) Error!?u32 {
    const pathz = try alloc.dupeSentinel(u8, path, 0);
    defer alloc.free(pathz);
    const mode = statMode(pathz.ptr) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return mode & 0o7777;
}

pub const LoadedFile = struct {
    data: []u8,
    mode: u32,
};

/// Read an entire file.  Returns `error.FileNotFound` when the file does not
/// exist so the editor can turn that into a new empty buffer.  Caller owns
/// `data`.
pub fn loadFile(alloc: std.mem.Allocator, path: []const u8) Error!LoadedFile {
    if (path.len == 0) return error.FileNotFound;
    const pathz = try alloc.dupeSentinel(u8, path, 0);
    defer alloc.free(pathz);

    const mode = try statMode(pathz.ptr);
    if ((mode & linux.S.IFMT) == linux.S.IFDIR) return error.IsDir;
    // Refuse FIFOs/devices/sockets: opening them could block forever or stream
    // unbounded data that is not editable regular-file content.
    if ((mode & linux.S.IFMT) != linux.S.IFREG) return error.NotRegular;

    const fd_rc = std.c.open(pathz.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd_rc < 0) return mapErrno(currentErrno());
    const fd: std.c.fd_t = fd_rc;
    defer _ = std.c.close(fd);

    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(alloc);
    var chunk: [16384]u8 = undefined;
    while (true) {
        const n = std.c.read(fd, &chunk, chunk.len);
        if (n < 0) {
            const e = currentErrno();
            if (e == .INTR) continue;
            return mapErrno(e);
        }
        if (n == 0) break;
        const got: usize = @intCast(n);
        if (list.items.len + got > MAX_FILE_SIZE) return error.FileTooBig;
        try list.appendSlice(alloc, chunk[0..got]);
    }
    const data = try list.toOwnedSlice(alloc);
    return .{ .data = data, .mode = mode & 0o7777 };
}

fn writeAllFd(fd: std.c.fd_t, data: []const u8) Error!void {
    var off: usize = 0;
    while (off < data.len) {
        const n = std.c.write(fd, data.ptr + off, data.len - off);
        if (n < 0) {
            const e = currentErrno();
            if (e == .INTR) continue;
            return mapErrno(e);
        }
        if (n == 0) return error.IoError;
        off += @intCast(n);
    }
}

fn syncDirectory(alloc: std.mem.Allocator, path: []const u8) void {
    const slash = std.mem.findScalarLast(u8, path, '/');
    const dir = if (slash) |idx| blk: {
        if (idx == 0) break :blk "/";
        break :blk path[0..idx];
    } else ".";
    const dirz = alloc.dupeSentinel(u8, dir, 0) catch return;
    defer alloc.free(dirz);
    const fd_rc = std.c.open(dirz.ptr, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true });
    if (fd_rc < 0) return;
    _ = std.c.fsync(fd_rc);
    _ = std.c.close(fd_rc);
}

/// Atomically replace `path` with `data`.
///
/// The data is written to a freshly created (O_EXCL) temporary file in the
/// same directory, flushed with fsync, given the original permission bits if
/// the target already existed, and then renamed over the target.  On failure
/// the temporary file is removed and the original file is left untouched.
pub fn saveAtomic(alloc: std.mem.Allocator, path: []const u8, data: []const u8, opts: SaveOptions) Error!void {
    if (path.len == 0) return error.InvalidArgument;
    if (data.len > MAX_FILE_SIZE) return error.FileTooBig;
    if (path[path.len - 1] == '/') return error.IsDir;

    const pathz = try alloc.dupeSentinel(u8, path, 0);
    defer alloc.free(pathz);

    var existing_mode: ?u32 = null;
    const st_mode = statMode(pathz.ptr) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    if (st_mode) |m| {
        if ((m & linux.S.IFMT) == linux.S.IFDIR) return error.IsDir;
        const perms: u32 = m & 0o7777;
        if (!opts.force and (perms & 0o222) == 0) return error.AccessDenied;
        existing_mode = perms;
    }

    // Build a temp name in the same directory so rename(2) is atomic.
    const dir_prefix: []const u8 = if (std.mem.findScalarLast(u8, path, '/')) |idx| path[0 .. idx + 1] else "";
    const pid = linux.getpid();
    const create_mode: std.c.mode_t = @intCast(existing_mode orelse 0o666);

    var tmpz: ?[:0]u8 = null;
    var fd: std.c.fd_t = -1;
    var attempt: usize = 0;
    while (attempt < 32) : (attempt += 1) {
        const nonce = randomU64();
        const candidate = std.fmt.allocPrint(alloc, "{s}.vela-ed.{d}.{x}.tmp", .{ dir_prefix, pid, nonce }) catch return error.OutOfMemory;
        defer alloc.free(candidate);
        const candidate_z = alloc.dupeSentinel(u8, candidate, 0) catch return error.OutOfMemory;
        const rc = std.c.open(candidate_z.ptr, .{
            .ACCMODE = .WRONLY,
            .CREAT = true,
            .EXCL = true,
            .CLOEXEC = true,
            .NOFOLLOW = true,
        }, create_mode);
        if (rc >= 0) {
            fd = rc;
            tmpz = candidate_z;
            break;
        }
        const e = currentErrno();
        alloc.free(candidate_z);
        if (e == .EXIST) continue;
        return mapErrno(e);
    }
    if (tmpz == null) return error.AlreadyExists;
    const tmp_path = tmpz.?;
    defer alloc.free(tmp_path);

    writeAllFd(fd, data) catch |err| {
        _ = std.c.close(fd);
        _ = std.c.unlink(tmp_path.ptr);
        return err;
    };

    if (existing_mode) |m| {
        if (std.c.fchmod(fd, @intCast(m)) != 0) {
            const e = currentErrno();
            _ = std.c.close(fd);
            _ = std.c.unlink(tmp_path.ptr);
            return mapErrno(e);
        }
    }

    if (std.c.fsync(fd) != 0) {
        const e = currentErrno();
        _ = std.c.close(fd);
        _ = std.c.unlink(tmp_path.ptr);
        return mapErrno(e);
    }

    if (std.c.close(fd) != 0) {
        const e = currentErrno();
        _ = std.c.unlink(tmp_path.ptr);
        return mapErrno(e);
    }

    if (std.c.rename(tmp_path.ptr, pathz.ptr) != 0) {
        const e = currentErrno();
        _ = std.c.unlink(tmp_path.ptr);
        return mapErrno(e);
    }

    // Best-effort directory fsync for durability across power loss.
    syncDirectory(alloc, path);
}

/// Test helper: create a unique temporary path in the system temp directory.
/// Caller frees the returned string and is responsible for unlinking it.
pub fn uniqueTempPath(alloc: std.mem.Allocator, stem: []const u8) ![]u8 {
    const base = std.c.getenv("TMPDIR");
    const dir: []const u8 = if (base) |p| std.mem.span(p) else "/tmp";
    const nonce = randomU64();
    return std.fmt.allocPrint(alloc, "{s}/vela-ed-{s}-{d}-{x}.tmp", .{ dir, stem, linux.getpid(), nonce });
}

const TestFile = struct {
    alloc: std.mem.Allocator,
    path: []u8,
    z: [:0]u8,

    fn init(alloc: std.mem.Allocator, stem: []const u8) !TestFile {
        const path = try uniqueTempPath(alloc, stem);
        errdefer alloc.free(path);
        const z = try alloc.dupeSentinel(u8, path, 0);
        return .{ .alloc = alloc, .path = path, .z = z };
    }

    fn cleanup(self: *TestFile) void {
        _ = std.c.unlink(self.z.ptr);
        self.alloc.free(self.z);
        self.alloc.free(self.path);
    }
};

test "saveAtomic roundtrip, mode preservation and overwrite" {
    const alloc = std.testing.allocator;
    var tf = try TestFile.init(alloc, "save");
    defer tf.cleanup();
    const path = tf.path;

    // New file via atomic save.
    try saveAtomic(alloc, path, "hello\nworld\n", .{});
    const loaded = try loadFile(alloc, path);
    defer alloc.free(loaded.data);
    try std.testing.expectEqualStrings("hello\nworld\n", loaded.data);

    // Change mode, overwrite and verify bits are preserved.
    try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(tf.z.ptr, 0o640));
    try saveAtomic(alloc, path, "second version", .{});
    try std.testing.expectEqual(@as(?u32, 0o640), try fileMode(alloc, path));
    const loaded2 = try loadFile(alloc, path);
    defer alloc.free(loaded2.data);
    try std.testing.expectEqualStrings("second version", loaded2.data);
}

test "saveAtomic refuses read-only target unless forced" {
    const alloc = std.testing.allocator;
    var tf = try TestFile.init(alloc, "ro");
    defer tf.cleanup();

    try saveAtomic(alloc, tf.path, "original", .{});
    try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(tf.z.ptr, 0o444));
    try std.testing.expectError(error.AccessDenied, saveAtomic(alloc, tf.path, "nope", .{}));
    const after = try loadFile(alloc, tf.path);
    defer alloc.free(after.data);
    try std.testing.expectEqualStrings("original", after.data);

    try saveAtomic(alloc, tf.path, "forced", .{ .force = true });
    const forced = try loadFile(alloc, tf.path);
    defer alloc.free(forced.data);
    try std.testing.expectEqualStrings("forced", forced.data);
    try std.testing.expectEqual(@as(?u32, 0o444), try fileMode(alloc, tf.path));
}

test "load missing file and directory errors" {
    const alloc = std.testing.allocator;
    const path = try uniqueTempPath(alloc, "missing");
    defer alloc.free(path);
    try std.testing.expectError(error.FileNotFound, loadFile(alloc, path));
    try std.testing.expectError(error.IsDir, loadFile(alloc, "/tmp"));
    try std.testing.expectError(error.NotRegular, loadFile(alloc, "/dev/null"));
    try std.testing.expectError(error.IsDir, saveAtomic(alloc, "/tmp", "x", .{}));
}

test "saveAtomic failure into missing directory leaves nothing behind" {
    const alloc = std.testing.allocator;
    const path = "/tmp/vela-ed-no-such-dir-xyz/file.txt";
    try std.testing.expectError(error.FileNotFound, saveAtomic(alloc, path, "data", .{}));
}
