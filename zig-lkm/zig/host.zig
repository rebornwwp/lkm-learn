//! Root source file of the module's Zig, compiled to C (host.c) by
//! `zig build-obj -ofmt=c ... zig/host.zig` (the flags in ../zig-as-c).
//! Mirrors virtax's zig/host.zig:
//! - `pub const panic = std.debug.no_panic;` is mandatory: the default panic
//!   handler tries to write to an OS stderr, which does not exist in a kernel.
//! - comptime imports pull in the other Zig translation units' exports.

const std = @import("std");
const kernel = @import("kernel.zig");
const abi = @import("abi.zig");
const greeter = @import("greeter.zig");

pub const panic = std.debug.no_panic;

comptime {
    _ = abi;
    _ = greeter;
}

var active: ?*greeter.Greeter = null;

export fn hello_zig_start(abi_from_c: u32, who: [*:0]const u8) callconv(.c) c_int {
    if (abi_from_c != abi.version) return -kernel.E.INVAL;
    if (active != null) {
        kernel.log.err("hello_zig_start called while already active", -kernel.E.INVAL);
        return -kernel.E.INVAL;
    }

    // std.mem.span reads a NUL-terminated C string into a Zig slice; Greeter.create
    // copies & bounds-checks it into the struct's own fixed buffer.
    const g = greeter.Greeter.create(std.mem.span(who)) catch |err| {
        const code: c_int = switch (err) {
            error.OutOfMemory => -kernel.E.NOMEM,
            error.InvalidName => -kernel.E.INVAL,
        };
        kernel.log.err("Greeter.create failed", code);
        return code;
    };
    active = g;

    kernel.log.info("Zig logic starting (struct + slice + error union + std.mem.printSentinel working)\n");
    g.greet();
    g.greet();
    return 0;
}

export fn hello_zig_stop() callconv(.c) void {
    if (active) |g| {
        active = null;
        g.destroy();
    }
}

export fn hello_zig_greet_count() callconv(.c) u64 {
    if (active) |g| return g.count;
    return 0;
}
