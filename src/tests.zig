//! Test root: importing a module from a `test` block pulls in its `test`
//! declarations so `zig build test` runs the complete suite.

test {
    _ = @import("unicode.zig");
    _ = @import("buffer.zig");
    _ = @import("file.zig");
    _ = @import("undo.zig");
    _ = @import("input.zig");
    _ = @import("syntax.zig");
    _ = @import("screen.zig");
    _ = @import("editor.zig");
    _ = @import("render.zig");
}
