//! Zig's view of the kernel: plain `extern fn` declarations of the thin C
//! wrappers in c/kernel_ops.c, plus ergonomic Zig wrappers around them.
//! Same convention as virtax's zig/kernel.zig: no translation/import of kernel
//! C headers (in Zig 0.17.1 C->Zig translation is `zig translate-c`, which we do
//! not run on kernel headers); only flat C ABI functions and `opaque {}` pointers.

pub const E = struct {
    pub const PERM = 1;
    pub const NOMEM = 12;
    pub const INVAL = 22;
};

extern fn hello_zig_log_info(msg: [*:0]const u8) void;
extern fn hello_zig_log_info_u64(label: [*:0]const u8, value: u64) void;
extern fn hello_zig_log_err(msg: [*:0]const u8, err: c_int) void;
extern fn hello_zig_kmalloc(size: usize) ?*anyopaque;
extern fn hello_zig_kfree(ptr: ?*anyopaque) void;

pub const log = struct {
    pub const info = hello_zig_log_info;
    pub const infoU64 = hello_zig_log_info_u64;
    pub const err = hello_zig_log_err;
};

pub const heap = struct {
    /// Allocates one T from kernel memory (GFP_KERNEL via C wrapper).
    pub fn create(comptime T: type) ?*T {
        const raw = hello_zig_kmalloc(@sizeOf(T)) orelse return null;
        return @ptrCast(@alignCast(raw));
    }

    pub fn destroy(ptr: anytype) void {
        hello_zig_kfree(ptr);
    }
};
