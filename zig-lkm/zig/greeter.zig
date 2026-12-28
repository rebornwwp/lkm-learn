//! The main module logic, written in idiomatic Zig: struct methods, slices,
//! bounds-checked slicing, `errdefer`, error unions, and std.mem.printSentinel
//! formatting into a stack buffer (compiled to C by `zig build-obj -ofmt=c`).

const std = @import("std");
const kernel = @import("kernel.zig");
const abi = @import("abi.zig");

pub const StartError = error{
    InvalidName,
    OutOfMemory,
};

pub const Greeter = struct {
    count: u64 = 0,
    name_len: usize = 0,
    name_buf: [64]u8 = undefined,

    pub fn create(who: []const u8) StartError!*Greeter {
        if (who.len == 0 or who.len >= 64) return error.InvalidName;
        const self = kernel.heap.create(Greeter) orelse return error.OutOfMemory;
        errdefer kernel.heap.destroy(self);

        self.* = .{ .name_len = who.len };
        @memcpy(self.name_buf[0..who.len], who);
        self.name_buf[who.len] = 0;
        return self;
    }

    pub fn name(self: *const Greeter) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn greet(self: *Greeter) void {
        self.count += 1;
        var line: [192]u8 = undefined;
        const msg = std.mem.printSentinel(
            &line,
            "Hello, {s}! Greeting #{d} from Zig 0.17.1 (ABI {d}), compiled Zig -> C -> .ko!\n",
            .{ self.name(), self.count, abi.version },
            0,
        ) catch "greeting format error\n";
        kernel.log.info(msg.ptr);
    }

    pub fn destroy(self: *Greeter) void {
        kernel.log.infoU64("Goodbye from Zig! Total greetings sent: ", self.count);
        kernel.heap.destroy(self);
    }
};
