//! Root Zig source for the hello-2 module, compiled to C (host.c) by
//! `zig build-obj -ofmt=c ... zig/host.zig` (the flags in ../zig-as-c).
//!
//! Mirrors lkmpg's examples/hello-2.c message text byte-for-byte:
//!   on insmod -> pr_info("Hello, world 2\n")
//!   on rmmod  -> pr_info("Goodbye, world 2\n")
//! (Note the comma and the absence of a trailing period, unlike hello-1's
//! "Hello world 1.\n".)
//!
//! The business logic lives in these Zig exports (hello2_start / hello2_stop).
//! C's c/main.c defines `static int __init hello_2_init` and
//! `static void __exit hello_2_exit`, registers them with module_init/module_exit,
//! and calls into these exports.

const std = @import("std");
const kernel = @import("kernel.zig");

/// Mandatory in a kernel module: the default panic handler tries to write to
/// an OS stderr that does not exist.
pub const panic = std.debug.no_panic;

/// Called via C's __init entry on insmod. 0 = load succeeds; nonzero = fail.
/// `callconv(.c)` = the platform C ABI (sysv_abi on x86_64 Linux), matching the
/// C caller in c/main.c (default for `export` too; `.kernel` would be GPU-only).
export fn hello2_start() callconv(.c) c_int {
    kernel.log.info("Hello, world 2\n");
    return 0;
}

/// Called via C's __exit entry on rmmod. Undoes what hello2_start did.
export fn hello2_stop() callconv(.c) void {
    kernel.log.info("Goodbye, world 2\n");
}
