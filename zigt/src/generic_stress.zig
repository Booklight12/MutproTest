const std = @import("std");

const mul: u64 = 0x9e37_79b1_85eb_ca87;
const add: u64 = 0xc2b2_ae3d_27d4_eb4f;

inline fn step(initial: u64, input: u64) u64 {
    var state = initial *% mul +% input;
    state ^= (state << 13) | (state >> 51);
    return state +% add;
}

noinline fn kernel(comptime n: usize, initial: u64) u64 {
    var state = initial;
    for (0..n) |i| state = step(state, (@as(u64, n) << 32) ^ @as(u64, @intCast(i)));
    return state;
}

pub fn main() void {
    var state: u64 = 0x1234_5678_9abc_def0;
    inline for (1..129) |n| state = kernel(n, state);
    std.debug.print("checksum={d}\n", .{state});
}
