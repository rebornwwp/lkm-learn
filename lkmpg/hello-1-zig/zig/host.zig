//! Root Zig source for the hello-1 module, compiled to C (host.c) by
//! `zig build-obj -ofmt=c ... zig/host.zig` (the flags in ../zig-as-c).
//!
//! Faithfully mirrors lkmpg's original examples/hello-1.c style:
//!   - Fixed legacy entry names `init_module` / `cleanup_module` (no module_init
//!     or module_exit macro needed), exported DIRECTLY from Zig;
//!   - No `static`, no `__init` / `__exit` section attributes;
//!   - on insmod -> pr_info("Hello world 1.\n")
//!   - on rmmod  -> pr_info("Goodbye world 1.\n")
//!
//! Why can Zig export init_module/cleanup_module directly here, whereas hello-2
//! needed C entry glue? Because `module_init(x)` expands to an `alias` attribute
//! (which must target a symbol in the same C TU), but here we use NO macro at all:
//! modpost's generated hello1.mod.c simply references the external C symbols
//! `init_module` and `cleanup_module` (declared `extern` in <linux/module.h>),
//! and the linker binds them to these Zig exports in zig.o.
//!
//! `pub const panic = std.debug.no_panic;` is mandatory in a kernel: the
//! default panic handler tries to write to an OS stderr that does not exist.
//!
//! Why `callconv(.c)` on every export: it selects the target's standard C ABI
//! (x86_64 Linux -> x86_64_sysv), the exact convention the kernel's gcc-compiled
//! callers use. With `-ofmt=c` it simply emits `__attribute__((sysv_abi))` in
//! host.c (and `.c` is already the default for `export`/`extern`, written here
//! explicitly for clarity). Do NOT use `.kernel` here -- that tag means a GPU
//! compute kernel, not a Linux kernel module.

const std = @import("std");
const kernel = @import("kernel.zig");

pub const panic = std.debug.no_panic;

/// Called on insmod (kernel reads __this_module.init -> init_module).
/// Return 0 = success; a nonzero return means init failed and the module
/// will not be loaded.
export fn init_module() callconv(.c) c_int {
    kernel.log.info("Hello world 1.\n");
    return 0;
}

/// Called on rmmod (kernel reads __this_module.exit -> cleanup_module).
/// Undoes whatever init_module did. Here init only logged, so nothing to undo.
export fn cleanup_module() callconv(.c) void {
    kernel.log.info("Goodbye world 1.\n");
}
