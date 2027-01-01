//! Root Zig source for the hello-4 module, compiled to C (host.c) by
//! `zig build-obj -ofmt=c ... zig/host.zig` (the flags in ../zig-as-c).
//!
//! Division of labor for lkmpg's examples/hello-4.c ("module documentation"):
//!   C (c/main.c):
//!     MODULE_LICENSE("GPL"); MODULE_AUTHOR("LKMPG");
//!     MODULE_DESCRIPTION("A sample driver");   // -> ELF .modinfo strings
//!     static int __init init_hello_4(void) { return hello4_start(); }
//!     static void __exit cleanup_hello_4(void) { hello4_stop(); }
//!   Zig (this file):
//!     export fn hello4_start() in .init.text logs "Hello, world 4\n";
//!     export fn hello4_stop() in resident .text logs "Goodbye, world 4\n".
//!
//! No __initdata and no formatting in this example: both bodies forward a
//! fixed string literal to the thin C pr_info wrapper, so std.mem.printSentinel
//! (and its std.Io.Writer helpers) are never instantiated -- compare hello-3's
//! resident Io_Writer_* bloat.
//!
//! Why hello4_start still carries linksection(".init.text"):
//!   it runs exactly once, from C's __init entry. Marking it init-only lets the
//!   kernel reclaim its code together with init_hello_4 before insmod returns
//!   (the hello-3 lesson). Unlike hello-3 this is good practice rather than a
//!   MODPOST hard requirement: nothing here references .init.data.

const std = @import("std");
const kernel = @import("kernel.zig");

/// Mandatory in a kernel module: the default panic handler tries to write to
/// an OS stderr that does not exist.
pub const panic = std.debug.no_panic;

/// Called via C's `static int __init init_hello_4` on insmod.
/// Init-only code: reclaimed with .init.text after module init finishes.
export fn hello4_start() linksection(".init.text") callconv(.c) c_int {
    kernel.log.info("Hello, world 4\n");
    return 0;
}

/// Called via C's `static void __exit cleanup_hello_4` on rmmod.
/// Kept in ordinary `.text`: it runs at module exit, long after init is gone.
export fn hello4_stop() callconv(.c) void {
    kernel.log.info("Goodbye, world 4\n");
}
