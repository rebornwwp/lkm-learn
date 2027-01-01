//! Root Zig source for the hello-5 module, compiled to C (host.c) by
//! `zig build-obj -ofmt=c ... zig/host.zig` (the flags in ../zig-as-c).
//!
//! Division of labor for lkmpg's examples/hello-5.c (module parameters):
//!   C (c/main.c):
//!     short int myshort = 1;  int myint = 420;  long int mylong = 9999;
//!     char *mystring = "blah";  int myintarray[2] = {420, 420};  int arr_argc = 0;
//!     (all without `static`, in resident .data/.bss -- NOT __initdata!)
//!     module_param / module_param_array / MODULE_PARM_DESC (verbatim)
//!     MODULE_LICENSE("GPL");
//!     static int __init hello_5_init(void) { return hello5_start(); }
//!     static void __exit hello_5_exit(void) { hello5_stop(); }
//!   Zig (this file):
//!     `extern var` for all six variables (extern, not export, so Zig references
//!     C's storage instead of defining a second variable and so GCC compiling
//!     host.c cannot constant-fold the initial values -- insmod's parameter
//!     parser overwrites them before hello_5_init ever runs!).
//!     hello5_start in .init.text formats and logs upstream's exact lines;
//!     hello5_stop in resident .text logs "Goodbye, world 5\n".
//!
//! Why hello5_start reads parameters AFTER insmod has already set them:
//!   The kernel module loader calls parse_args() on the module's `__param`
//!   section (which lives in resident memory, NOT freed by init) BEFORE it
//!   calls init_module(). By the time hello_5_init -> hello5_start runs,
//!   myshort/myint/mylong/mystring/myintarray/arr_argc already hold either the
//!   user-supplied insmod values or their C initializers.
//!
//! Why hello5_start is linksection(".init.text") even though params are resident:
//!   init-only execution happens once, so its code belongs in .init.text to be
//!   reclaimed (hello-3 lesson). Reading resident .data from .init.text is legal
//!   and produces no MODPOST section mismatch (only the reverse direction --
//!   resident code/data referencing .init.* -- is illegal).

const std = @import("std");
const kernel = @import("kernel.zig");

/// Mandatory in a kernel module: the default panic handler tries to write to
/// an OS stderr that does not exist.
pub const panic = std.debug.no_panic;

/// References C's six parameter variables in c/main.c (external linkage).
/// Types match C's ABI on x86-64 Linux: short=c_short (i16), int=c_int (i32),
/// long=c_long (i64), char*=[*:0]u8 (NUL-terminated pointer), int[2]=[2]c_int.
extern var myshort: c_short;
extern var myint: c_int;
extern var mylong: c_long;
extern var mystring: [*:0]u8;
extern var myintarray: [2]c_int;
extern var arr_argc: c_int;

/// Format one line with a trailing NUL into `buf` and forward it via pr_info("%s").
/// If a caller passes an oversized mystring that does not fit in `buf`, log a
/// clear diagnostic instead of failing insmod or panicking (kernel has no stderr).
fn logFormatted(buf: []u8, comptime format: []const u8, args: anytype) void {
    const msg = std.mem.printSentinel(buf, format, args, 0) catch {
        kernel.log.info("hello5: formatted line too long for 256-byte stack buffer\n");
        return;
    };
    kernel.log.info(msg.ptr);
}

/// Called via C's `static int __init hello_5_init` on insmod.
/// Runs once; reclaimed together with .init.text before insmod returns.
export fn hello5_start() linksection(".init.text") callconv(.c) c_int {
    var buf: [256]u8 = undefined;

    // Upstream prints these two lines in one pr_info("Hello, world 5\n=============\n").
    kernel.log.info("Hello, world 5\n=============\n");
    logFormatted(&buf, "myshort is a short integer: {d}\n", .{myshort});
    logFormatted(&buf, "myint is an integer: {d}\n", .{myint});
    logFormatted(&buf, "mylong is a long integer: {d}\n", .{mylong});
    logFormatted(&buf, "mystring is a string: {s}\n", .{std.mem.span(mystring)});

    // Upstream loops `for (i = 0; i < ARRAY_SIZE(myintarray); i++)`, i.e. all 2
    // slots -- NOT just the first arr_argc slots! Unused slots keep their
    // initial value 420, which is why myintarray=-1 prints [-1, 420] and got 1.
    for (0..myintarray.len) |i| {
        logFormatted(&buf, "myintarray[{d}] = {d}\n", .{ i, myintarray[i] });
    }
    logFormatted(&buf, "got {d} arguments for myintarray.\n", .{arr_argc});
    return 0;
}

/// Called via C's `static void __exit hello_5_exit` on rmmod.
/// Kept in ordinary `.text`: runs at module exit, long after .init.text is gone.
export fn hello5_stop() callconv(.c) void {
    kernel.log.info("Goodbye, world 5\n");
}
