//! Root Zig source for the hello-1 module, compiled to C (host.c) by
//! `zig build-obj -ofmt=c ... zig/host.zig` (the flags in ../zig-as-c).
//!
//! Mirrors the simplest lkmpg example (examples/hello-1.c):
//!   on insmod -> pr_info("Hello world 1.\n")
//!   on rmmod  -> pr_info("Goodbye world 1.\n")
//!
//! The actual work lives in these Zig exports (hello1_start / hello1_stop).
//! C's c/main.c defines the module_init/module_exit entry points and calls
//! them (module_init uses an alias, which must target a function defined in
//! the same C translation unit, so the entry glue stays in C).
//!
//! `pub const panic = std.debug.no_panic;` is mandatory in a kernel: the
//! default panic handler tries to write to an OS stderr that does not exist.

const std = @import("std");
const kernel = @import("kernel.zig");

pub const panic = std.debug.no_panic;

/// The module's "start" logic, called from C's init entry on insmod.
/// Return 0 = success; a nonzero return means init failed and the module
/// will not be loaded. Typically init registers something with the kernel;
/// here we only log, so there is nothing to register.
export fn hello1_start() callconv(.c) c_int {
    kernel.log.info("Hello world 1.\n");
    return 0;
}

/// The module's "stop" logic, called from C's exit entry just before rmmod.
/// It undoes whatever start did so the module can be unloaded safely.
/// Here start only logged, so there is nothing to undo.
export fn hello1_stop() callconv(.c) void {
    kernel.log.info("Goodbye world 1.\n");
}