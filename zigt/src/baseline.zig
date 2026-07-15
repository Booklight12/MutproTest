const std = @import("std");

const mul: u64 = 0x9e37_79b1_85eb_ca87;
const add: u64 = 0xc2b2_ae3d_27d4_eb4f;

inline fn step(initial: u64, input: u64) u64 {
    var state = initial *% mul +% input;
    state ^= (state << 13) | (state >> 51);
    return state +% add;
}

fn parseUnsigned(value: []const u8, name: []const u8) !u64 {
    return std.fmt.parseInt(u64, value, 10) catch {
        std.debug.print("invalid {s}\n", .{name});
        return error.InvalidArgument;
    };
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) return error.InvalidArgument;

    if (std.mem.eql(u8, args[1], "noop")) {
        if (args.len != 2) return error.InvalidArgument;
        std.debug.print("checksum=0\n", .{});
        return;
    }
    if (std.mem.eql(u8, args[1], "compute")) {
        if (args.len != 3) return error.InvalidArgument;
        const iterations = try parseUnsigned(args[2], "iterations");
        var state: u64 = 0x1234_5678_9abc_def0;
        for (0..iterations) |i| state = step(state, @intCast(i));
        std.debug.print("checksum={d}\n", .{state});
        return;
    }
    if (std.mem.eql(u8, args[1], "memory")) {
        if (args.len != 4) return error.InvalidArgument;
        const elements_u64 = try parseUnsigned(args[2], "elements");
        const passes = try parseUnsigned(args[3], "passes");
        const elements = std.math.cast(usize, elements_u64) orelse return error.OutOfMemory;
        const values = try arena.alloc(u64, elements);
        var seed: u64 = 0x1234_5678_9abc_def0;
        for (values, 0..) |*value, i| {
            seed = step(seed, @intCast(i));
            value.* = seed;
        }
        for (0..passes) |pass| {
            for (values, 0..) |*value, i| {
                value.* = step(value.*, (@as(u64, @intCast(pass)) << 32) ^ @as(u64, @intCast(i)));
            }
        }
        var checksum: u64 = 0;
        for (values, 0..) |value, i| checksum = step(checksum ^ value, @intCast(i));
        std.debug.print("checksum={d}\n", .{checksum});
        return;
    }
    return error.InvalidArgument;
}
