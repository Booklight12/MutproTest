const std = @import("std");

const mul: u64 = 0x9e37_79b1_85eb_ca87;
const add: u64 = 0xc2b2_ae3d_27d4_eb4f;

inline fn step(initial: u64, input: u64) u64 {
    var state = initial *% mul +% input;
    state ^= (state << 13) | (state >> 51);
    return state +% add;
}

fn usage() void {
    std.debug.print("usage: bench <mode> [parameters]\n", .{});
}

fn parseUnsigned(value: []const u8, name: []const u8) !u64 {
    return std.fmt.parseInt(u64, value, 10) catch {
        std.debug.print("invalid {s}\n", .{name});
        return error.InvalidArgument;
    };
}

fn threadKernel(thread_id: u64, iterations: u64, salt: u64) u64 {
    var state: u64 = 0x1234_5678_9abc_def0 ^ thread_id ^ std.math.rotl(u64, salt, 17);
    for (0..iterations) |i| {
        state = step(state, (thread_id << 48) ^ salt ^ @as(u64, @intCast(i)));
    }
    return state;
}

fn parallelWorker(thread_id: u64, iterations: u64, salt: u64, result: *u64) void {
    result.* = threadKernel(thread_id, iterations, salt);
}

fn runParallel(allocator: std.mem.Allocator, thread_count: usize, iterations: u64) !u64 {
    const threads = try allocator.alloc(std.Thread, thread_count);
    defer allocator.free(threads);
    const results = try allocator.alloc(u64, thread_count);
    defer allocator.free(results);
    for (threads, 0..) |*thread, thread_id| {
        thread.* = try std.Thread.spawn(.{}, parallelWorker, .{
            @as(u64, @intCast(thread_id)), iterations, @as(u64, 0), &results[thread_id],
        });
    }
    for (threads) |thread| thread.join();
    var checksum: u64 = 0;
    for (results, 0..) |result, i| checksum = step(checksum ^ result, @intCast(i));
    return checksum;
}

fn runSpawn(allocator: std.mem.Allocator, rounds: u64, thread_count: usize) !u64 {
    const threads = try allocator.alloc(std.Thread, thread_count);
    defer allocator.free(threads);
    const results = try allocator.alloc(u64, thread_count);
    defer allocator.free(results);
    var checksum: u64 = 0;
    for (0..rounds) |round| {
        for (threads, 0..) |*thread, thread_id| {
            thread.* = try std.Thread.spawn(.{}, parallelWorker, .{
                @as(u64, @intCast(thread_id)), @as(u64, 1000), @as(u64, @intCast(round)), &results[thread_id],
            });
        }
        for (threads) |thread| thread.join();
        for (results, 0..) |result, thread_id| {
            checksum = step(
                checksum ^ result,
                (@as(u64, @intCast(round)) << 32) ^ @as(u64, @intCast(thread_id)),
            );
        }
    }
    return checksum;
}

const AtomicCounter = std.atomic.Value(u64);

fn atomicWorker(counter: *AtomicCounter, increments: u64) void {
    for (0..increments) |_| _ = counter.fetchAdd(1, .monotonic);
}

fn runAtomic(allocator: std.mem.Allocator, thread_count: usize, increments: u64) !u64 {
    const threads = try allocator.alloc(std.Thread, thread_count);
    defer allocator.free(threads);
    var counter = AtomicCounter.init(0);
    for (threads) |*thread| thread.* = try std.Thread.spawn(.{}, atomicWorker, .{ &counter, increments });
    for (threads) |thread| thread.join();
    return counter.load(.monotonic);
}

const MutexCounter = struct {
    mutex: std.Io.Mutex = .init,
    value: u64 = 0,
};

fn mutexWorker(counter: *MutexCounter, increments: u64, io: std.Io) void {
    for (0..increments) |_| {
        counter.mutex.lockUncancelable(io);
        counter.value += 1;
        counter.mutex.unlock(io);
    }
}

fn runMutex(allocator: std.mem.Allocator, thread_count: usize, increments: u64, io: std.Io) !u64 {
    const threads = try allocator.alloc(std.Thread, thread_count);
    defer allocator.free(threads);
    var counter: MutexCounter = .{};
    for (threads) |*thread| thread.* = try std.Thread.spawn(.{}, mutexWorker, .{ &counter, increments, io });
    for (threads) |thread| thread.join();
    return counter.value;
}

fn runAllocFixed(allocator: std.mem.Allocator, count: usize, size_raw: usize) !u64 {
    const size = @max(size_raw, 1);
    const blocks = try allocator.alloc([]u8, count);
    defer allocator.free(blocks);
    for (blocks, 0..) |*block, i| {
        block.* = try allocator.alloc(u8, size);
        block.*[0] = @as(u8, @truncate(i)) *% 17;
        block.*[size - 1] = @as(u8, @truncate(i)) *% 31;
    }
    var checksum: u64 = 0;
    for (blocks, 0..) |block, i| {
        const value = @as(u64, block[0]) | (@as(u64, block[size - 1]) << 8);
        checksum = step(checksum ^ value, @intCast(i));
    }
    var i = blocks.len;
    while (i > 0) {
        i -= 1;
        allocator.free(blocks[i]);
    }
    return checksum;
}

fn mixedSize(i: usize) usize {
    const sizes = [_]usize{ 16, 24, 32, 64, 128, 256, 1024, 4096 };
    return sizes[i & 7];
}

fn runAllocMixed(allocator: std.mem.Allocator, count: usize) !u64 {
    const blocks = try allocator.alloc([]u8, count);
    defer allocator.free(blocks);
    for (blocks, 0..) |*block, i| {
        const size = mixedSize(i);
        block.* = try allocator.alloc(u8, size);
        block.*[0] = @as(u8, @truncate(i)) *% 17;
        block.*[size - 1] = @as(u8, @truncate(i)) *% 31;
    }
    var checksum: u64 = 0;
    for (blocks, 0..) |block, i| {
        const value = @as(u64, block[0]) | (@as(u64, block[block.len - 1]) << 8);
        checksum = step(checksum ^ value, @intCast(i));
    }
    var i = blocks.len;
    while (i > 0) {
        i -= 1;
        allocator.free(blocks[i]);
    }
    return checksum;
}

fn runAllocChurn(allocator: std.mem.Allocator, count: u64, size_raw: usize) !u64 {
    const size = @max(size_raw, 1);
    var checksum: u64 = 0;
    for (0..count) |i| {
        const block = try allocator.alloc(u8, size);
        block[0] = @as(u8, @truncate(i)) *% 17;
        checksum = step(checksum ^ @as(u64, block[0]), @intCast(i));
        allocator.free(block);
    }
    return checksum;
}

const Node = struct {
    value: u64,
    next: ?*Node,
};

fn runSmallObjects(allocator: std.mem.Allocator, count: usize) !u64 {
    const nodes = try allocator.alloc(*Node, count);
    defer allocator.free(nodes);
    var head: ?*Node = null;
    var seed: u64 = 0x1234_5678_9abc_def0;
    for (nodes, 0..) |*slot, i| {
        seed = step(seed, @intCast(i));
        const node = try allocator.create(Node);
        node.* = .{ .value = seed, .next = head };
        slot.* = node;
        head = node;
    }
    var checksum: u64 = 0;
    var index: u64 = 0;
    while (head) |node| {
        checksum = step(checksum ^ node.value, index);
        head = node.next;
        index += 1;
    }
    for (nodes) |node| allocator.destroy(node);
    return checksum;
}

const Small = struct { a: u64, b: u64 };

fn runVecObjects(allocator: std.mem.Allocator, count: usize, passes: u64) !u64 {
    const values = try allocator.alloc(Small, count);
    defer allocator.free(values);
    var seed: u64 = 0x1234_5678_9abc_def0;
    for (values, 0..) |*value, i| {
        seed = step(seed, @intCast(i));
        value.* = .{ .a = seed, .b = seed ^ @as(u64, @intCast(i)) };
    }
    for (0..passes) |pass| {
        for (values, 0..) |*value, i| {
            value.a = step(value.a, value.b ^ @as(u64, @intCast(pass)));
            value.b = step(value.b, value.a ^ @as(u64, @intCast(i)));
        }
    }
    var checksum: u64 = 0;
    for (values, 0..) |value, i| checksum = step(checksum ^ value.a ^ value.b, @intCast(i));
    return checksum;
}

fn runHashMap(allocator: std.mem.Allocator, count: usize) !u64 {
    var map = std.AutoHashMap(u64, u64).init(allocator);
    defer map.deinit();
    try map.ensureTotalCapacity(@intCast(count));
    var seed: u64 = 0x1234_5678_9abc_def0;
    for (0..count) |i| {
        seed = step(seed, @intCast(i));
        try map.put(seed, @intCast(i));
    }
    seed = 0x1234_5678_9abc_def0;
    var checksum: u64 = 0;
    for (0..count) |i| {
        seed = step(seed, @intCast(i));
        checksum = step(checksum ^ map.get(seed).?, seed);
    }
    return checksum;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) {
        usage();
        return error.InvalidArgument;
    }

    if (std.mem.eql(u8, args[1], "noop")) {
        if (args.len != 2) return error.InvalidArgument;
        std.debug.print("checksum=0\n", .{});
        return;
    }

    if (std.mem.eql(u8, args[1], "compute")) {
        if (args.len != 3) {
            usage();
            return error.InvalidArgument;
        }
        const iterations = try parseUnsigned(args[2], "iterations");
        var state: u64 = 0x1234_5678_9abc_def0;
        for (0..iterations) |i| state = step(state, @intCast(i));
        std.debug.print("checksum={d}\n", .{state});
        return;
    }

    if (std.mem.eql(u8, args[1], "memory")) {
        if (args.len != 4) {
            usage();
            return error.InvalidArgument;
        }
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

    const allocator = std.heap.smp_allocator;

    if (std.mem.eql(u8, args[1], "parallel")) {
        if (args.len != 4) return error.InvalidArgument;
        const thread_count = std.math.cast(usize, try parseUnsigned(args[2], "threads")) orelse return error.InvalidArgument;
        const iterations = try parseUnsigned(args[3], "iterations-per-thread");
        std.debug.print("checksum={d}\n", .{try runParallel(allocator, thread_count, iterations)});
        return;
    }
    if (std.mem.eql(u8, args[1], "spawn")) {
        if (args.len != 4) return error.InvalidArgument;
        const rounds = try parseUnsigned(args[2], "rounds");
        const thread_count = std.math.cast(usize, try parseUnsigned(args[3], "threads")) orelse return error.InvalidArgument;
        std.debug.print("checksum={d}\n", .{try runSpawn(allocator, rounds, thread_count)});
        return;
    }
    if (std.mem.eql(u8, args[1], "atomic")) {
        if (args.len != 4) return error.InvalidArgument;
        const thread_count = std.math.cast(usize, try parseUnsigned(args[2], "threads")) orelse return error.InvalidArgument;
        const increments = try parseUnsigned(args[3], "increments-per-thread");
        std.debug.print("checksum={d}\n", .{try runAtomic(allocator, thread_count, increments)});
        return;
    }
    if (std.mem.eql(u8, args[1], "mutex")) {
        if (args.len != 4) return error.InvalidArgument;
        const thread_count = std.math.cast(usize, try parseUnsigned(args[2], "threads")) orelse return error.InvalidArgument;
        const increments = try parseUnsigned(args[3], "increments-per-thread");
        std.debug.print("checksum={d}\n", .{try runMutex(allocator, thread_count, increments, init.io)});
        return;
    }
    if (std.mem.eql(u8, args[1], "alloc-fixed")) {
        if (args.len != 4) return error.InvalidArgument;
        const count = std.math.cast(usize, try parseUnsigned(args[2], "count")) orelse return error.InvalidArgument;
        const size = std.math.cast(usize, try parseUnsigned(args[3], "size")) orelse return error.InvalidArgument;
        std.debug.print("checksum={d}\n", .{try runAllocFixed(allocator, count, size)});
        return;
    }
    if (std.mem.eql(u8, args[1], "alloc-mixed")) {
        if (args.len != 3) return error.InvalidArgument;
        const count = std.math.cast(usize, try parseUnsigned(args[2], "count")) orelse return error.InvalidArgument;
        std.debug.print("checksum={d}\n", .{try runAllocMixed(allocator, count)});
        return;
    }
    if (std.mem.eql(u8, args[1], "alloc-churn")) {
        if (args.len != 4) return error.InvalidArgument;
        const count = try parseUnsigned(args[2], "count");
        const size = std.math.cast(usize, try parseUnsigned(args[3], "size")) orelse return error.InvalidArgument;
        std.debug.print("checksum={d}\n", .{try runAllocChurn(allocator, count, size)});
        return;
    }
    if (std.mem.eql(u8, args[1], "small-objects")) {
        if (args.len != 3) return error.InvalidArgument;
        const count = std.math.cast(usize, try parseUnsigned(args[2], "count")) orelse return error.InvalidArgument;
        std.debug.print("checksum={d}\n", .{try runSmallObjects(allocator, count)});
        return;
    }
    if (std.mem.eql(u8, args[1], "vec-objects")) {
        if (args.len != 4) return error.InvalidArgument;
        const count = std.math.cast(usize, try parseUnsigned(args[2], "count")) orelse return error.InvalidArgument;
        const passes = try parseUnsigned(args[3], "passes");
        std.debug.print("checksum={d}\n", .{try runVecObjects(allocator, count, passes)});
        return;
    }
    if (std.mem.eql(u8, args[1], "hashmap")) {
        if (args.len != 3) return error.InvalidArgument;
        const count = std.math.cast(usize, try parseUnsigned(args[2], "count")) orelse return error.InvalidArgument;
        std.debug.print("checksum={d}\n", .{try runHashMap(allocator, count)});
        return;
    }

    usage();
    return error.InvalidArgument;
}
