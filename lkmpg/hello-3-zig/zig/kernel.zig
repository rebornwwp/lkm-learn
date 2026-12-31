//! Zig's view of the kernel for hello-3: a single thin C wrapper for logging.
//! No kernel headers are imported or translated (in Zig 0.17.1 C->Zig
//! translation is `zig translate-c`, which we do not run on kernel headers);
//! we only declare the flat C ABI function implemented in c/kernel_ops.c.
//! Same convention as hello-2-zig / virtax / zig-lkm's zig/kernel.zig.

extern fn hello3_log_info(msg: [*:0]const u8) void;

pub const log = struct {
    pub const info = hello3_log_info;
};
