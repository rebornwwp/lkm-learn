//! Root Zig source for the hello-3 module, compiled to C (host.c) by
//! `zig build-obj -ofmt=c ... zig/host.zig` (the flags in ../zig-as-c).
//!
//! Mirrors lkmpg's examples/hello-3.c line for line:
//!   static int hello3_data __initdata = 3;
//!       -> `var hello3_data: c_int linksection(".init.data") = 3;` below
//!   static int __init hello_3_init(void) { pr_info("Hello, world %d\n", hello3_data); }
//!       -> `hello3_start` in linksection(".init.text"), formats with `{d}`
//!   static void __exit hello_3_exit(void) { pr_info("Goodbye, world 3\n"); }
//!       -> C's __exit glue calls `hello3_stop`
//!
//! Why `linksection(".init.text")` on hello3_start matters:
//! hello3_start reads hello3_data, which lives in .init.data and is freed by
//! the kernel as soon as module initialization finishes. If hello3_start stayed
//! in ordinary .text, it would (a) trigger a modpost "Section mismatch" warning
//! (.text referencing .init.data), and (b) leave dead init code resident for the
//! module's whole lifetime. Putting it in .init.text means BOTH the code and
//! the data are reclaimed before insmod(8) returns.

const std = @import("std");
const kernel = @import("kernel.zig");

/// Mandatory in a kernel module: the default panic handler tries to write to
/// an OS stderr that does not exist.
pub const panic = std.debug.no_panic;

/// `static int hello3_data __initdata = 3;`
/// - Not `pub` / `export`: internal linkage, emitted as C `static` (ELF LOCAL).
/// - `linksection(".init.data")`: exactly what __initdata expands to in <linux/init.h>.
var hello3_data: c_int linksection(".init.data") = 3;

/// Called via C's `static int __init hello_3_init` on insmod.
/// Lives in `.init.text` (C `__init`) so it is freed together with hello3_data.
/// `callconv(.c)` = platform C ABI (sysv_abi on x86_64 Linux) used by C callers.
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
