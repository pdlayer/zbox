const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;

pub const applet: Applet = .{
    .name = "tsort",
    .summary = "perform topological sort",
    .run = run,
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    if (args.len == 1) {
        if (std.mem.eql(u8, args[0], "--help")) {
            ctx.stdout.writeAll("Usage: tsort [FILE]\n") catch return 1;
            return 0;
        }
        if (std.mem.eql(u8, args[0], "--version")) {
            ctx.stdout.print("tsort (zbox) {s}\n", .{build_options.version}) catch return 1;
            return 0;
        }
    }
    if (args.len > 1) {
        ctx.errPrint("extra operand '{s}'", .{args[1]});
        return 1;
    }

    var aw: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer aw.deinit();

    const path: []const u8 = if (args.len == 1) args[0] else "-";
    if (std.mem.eql(u8, path, "-")) {
        _ = ctx.stdin.streamRemaining(&aw.writer) catch return 1;
    } else {
        var f = ctx.cwd.openFile(ctx.io, path, .{}) catch |err| {
            ctx.errFile(path, err);
            return 1;
        };
        defer f.close(ctx.io);
        var rbuf: [16 * 1024]u8 = undefined;
        var fr = f.readerStreaming(ctx.io, &rbuf);
        _ = fr.interface.streamRemaining(&aw.writer) catch return 1;
    }

    var tokens: std.ArrayList([]const u8) = .empty;
    defer tokens.deinit(ctx.allocator);
    var it = std.mem.tokenizeAny(u8, aw.written(), " \t\r\n");
    while (it.next()) |tok| tokens.append(ctx.allocator, tok) catch return 1;

    if (tokens.items.len % 2 != 0) {
        ctx.errPrint("input contains an odd number of tokens", .{});
        return 1;
    }

    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(ctx.allocator);
    var name_to_id: std.StringHashMap(usize) = .init(ctx.allocator);
    defer name_to_id.deinit();
    var adj: std.ArrayList(std.ArrayList(usize)) = .empty;
    defer {
        for (adj.items) |*l| l.deinit(ctx.allocator);
        adj.deinit(ctx.allocator);
    }
    var indeg: std.ArrayList(usize) = .empty;
    defer indeg.deinit(ctx.allocator);

    var i: usize = 0;
    while (i < tokens.items.len) : (i += 2) {
        const u = getOrAdd(ctx.allocator, &names, &name_to_id, &adj, &indeg, tokens.items[i]) catch return 1;
        const v = getOrAdd(ctx.allocator, &names, &name_to_id, &adj, &indeg, tokens.items[i + 1]) catch return 1;
        if (u != v) {
            adj.items[u].append(ctx.allocator, v) catch return 1;
            indeg.items[v] += 1;
        }
    }

    const n = names.items.len;
    const emitted = ctx.allocator.alloc(bool, n) catch return 1;
    defer ctx.allocator.free(emitted);
    @memset(emitted, false);

    var emitted_count: usize = 0;
    var has_cycle = false;

    while (emitted_count < n) {
        var picked: ?usize = null;
        for (0..n) |idx| {
            if (!emitted[idx] and indeg.items[idx] == 0) {
                picked = idx;
                break;
            }
        }
        if (picked == null) {
            has_cycle = true;
            for (0..n) |idx| {
                if (!emitted[idx]) {
                    picked = idx;
                    break;
                }
            }
        }
        const u = picked.?;
        emitted[u] = true;
        emitted_count += 1;
        ctx.stdout.print("{s}\n", .{names.items[u]}) catch return 1;
        for (adj.items[u].items) |v| {
            if (indeg.items[v] > 0) indeg.items[v] -= 1;
        }
    }

    if (has_cycle) {
        ctx.errPrint("input contains a loop", .{});
        return 1;
    }
    return 0;
}

fn getOrAdd(
    allocator: std.mem.Allocator,
    names: *std.ArrayList([]const u8),
    map: *std.StringHashMap(usize),
    adj: *std.ArrayList(std.ArrayList(usize)),
    indeg: *std.ArrayList(usize),
    name: []const u8,
) !usize {
    if (map.get(name)) |id| return id;
    const id = names.items.len;
    try names.append(allocator, name);
    try map.put(name, id);
    try adj.append(allocator, .empty);
    try indeg.append(allocator, 0);
    return id;
}
