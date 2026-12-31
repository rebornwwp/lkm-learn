//! Root Zig source for the hello-3 module, compiled to C (host.c) by
//! `zig build-obj -ofmt=c ... zig/host.zig` (the flags in ../zig-as-c).
//!
//! Division of labor for lkmpg's examples/hello-3.c:
//!   C (c/main.c):
//!     int hello3_data __initdata = 3;        // no `static`: external linkage
//!     static int __init hello_3_init(void) { return hello3_start(); }
//!     static void __exit hello_3_exit(void) { hello3_stop(); }
//!   Zig (this file):
//!     extern var hello3_data: c_int;         // references C's variable
//!     export fn hello3_start() in .init.text reads & formats hello3_data;
//!     export fn hello3_stop() in resident .text logs "Goodbye, world 3\n".
//!
//! Why hello3_start MUST stay in linksection(".init.text"):
//!   hello3_start reads hello3_data, which lives in .init.data and is freed by
//!   the kernel as soon as module init finishes. If hello3_start stayed in
//!   ordinary .text, it would (a) trigger a modpost "Section mismatch" warning
//!   (.text referencing .init.data), and (b) leave dead init code resident for
//!   the module's whole lifetime. Putting it in .init.text means BOTH the code
//!   and the data are reclaimed before insmod(8) returns.
//!
//! Why `extern var` (not `export var`, not private `var linksection`):
//!   - `extern var` emits `zig_extern ... hello3_data;` in host.c and references
//!     C's symbol by name; GCC compiling host.c cannot see the initializer `3`,
//!     so it cannot constant-fold the variable away.
//!   - `export var` in Zig would DEFINE a new global variable owned by Zig
//!     instead of referencing C's one -- never use it for an extern reference.

const std = @import("std");
const kernel = @import("kernel.zig");

/// Mandatory in a kernel module: the default panic handler tries to write to
/// an OS stderr that does not exist.
pub const panic = std.debug.no_panic;

/// References C's `int hello3_data __initdata = 3;` (c/main.c, external linkage).
/// Placed in .init.data on the C side; Zig only declares the external symbol.
extern var hello3_data: c_int;

/// Called via C's `static int __init hello_3_init` on insmod.
/// Lives in `.init.text` (C `__init`) because it reads `.init.data`.
export fn hello3_start() linksection(".init.text") callconv(.c) c_int {
    var buf: [64]u8 = undefined;
    // Zig 0.17.1: std.fmt.bufPrintSentinel is deprecated in favor of
    // std.mem.printSentinel; trailing `0` appends the NUL byte pr_info needs.
    const msg = std.mem.printSentinel(&buf, "Hello, world {d}\n", .{hello3_data}, 0) catch return -1;
    kernel.log.info(msg.ptr);
    return 0;
}

/// Called via C's `static void __exit hello_3_exit` on rmmod.
/// Kept in ordinary `.text`: it runs at module exit, long after init is gone.
export fn hello3_stop() callconv(.c) void {
    kernel.log.info("Goodbye, world 3\n");
}
