const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "comm",
    .summary = "compare two sorted files line by line",
    .run = run,
};

const help_text =
    \\Usage: comm [OPTION]... FILE1 FILE2
    \\Compare sorted files FILE1 and FILE2 line by line.
    \\
    \\  -1             suppress column 1 (lines unique to FILE1)
    \\  -2             suppress column 2 (lines unique to FILE2)
    \\  -3             suppress column 3 (lines that appear in both files)
    \\      --help     display this help and exit
    \\      --version  output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = '1' },
    .{ .short = '2' },
    .{ .short = '3' },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var suppress1 = false;
    var suppress2 = false;
    var suppress3 = false;
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(ctx.allocator);

    var parser = args_mod.Parser.init(&options, args, .{});
    while (parser.next()) |item| {
        switch (item) {
            .opt => |m| {
                if (m.opt.long) |long| {
                    if (std.mem.eql(u8, long, "help")) {
                        ctx.stdout.writeAll(help_text) catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "version")) {
                        ctx.stdout.print("comm (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    '1' => suppress1 = true,
                    '2' => suppress2 = true,
                    '3' => suppress3 = true,
                    else => {},
                };
            },
            .positional => |p| pos.append(ctx.allocator, p) catch return 1,
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 1;
            },
        }
    }

    if (pos.items.len != 2) {
        ctx.errPrint("expected two file operands", .{});
        return 1;
    }

    const d1 = readAll(ctx, pos.items[0]) catch |err| {
        ctx.errFile(pos.items[0], err);
        return 1;
    };
    defer ctx.allocator.free(d1);
    const d2 = readAll(ctx, pos.items[1]) catch |err| {
        ctx.errFile(pos.items[1], err);
        return 1;
    };
    defer ctx.allocator.free(d2);

    const l1 = splitLines(ctx.allocator, d1) catch return 1;
    defer ctx.allocator.free(l1);
    const l2 = splitLines(ctx.allocator, d2) catch return 1;
    defer ctx.allocator.free(l2);

    var i: usize = 0;
    var j: usize = 0;
    while (i < l1.len or j < l2.len) {
        if (i < l1.len and j < l2.len) {
            switch (std.mem.order(u8, l1[i], l2[j])) {
                .lt => {
                    if (!suppress1) ctx.stdout.print("{s}\n", .{l1[i]}) catch return 1;
                    i += 1;
                },
                .gt => {
                    if (!suppress2) {
                        if (!suppress1) ctx.stdout.writeByte('\t') catch return 1;
                        ctx.stdout.print("{s}\n", .{l2[j]}) catch return 1;
                    }
                    j += 1;
                },
                .eq => {
                    if (!suppress3) {
                        if (!suppress1) ctx.stdout.writeByte('\t') catch return 1;
                        if (!suppress2) ctx.stdout.writeByte('\t') catch return 1;
                        ctx.stdout.print("{s}\n", .{l1[i]}) catch return 1;
                    }
                    i += 1;
                    j += 1;
                },
            }
        } else if (i < l1.len) {
            if (!suppress1) ctx.stdout.print("{s}\n", .{l1[i]}) catch return 1;
            i += 1;
        } else {
            if (!suppress2) {
                if (!suppress1) ctx.stdout.writeByte('\t') catch return 1;
                ctx.stdout.print("{s}\n", .{l2[j]}) catch return 1;
            }
            j += 1;
        }
    }
    return 0;
}

fn readAll(ctx: *Context, path: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(ctx.allocator);
    errdefer aw.deinit();
    if (std.mem.eql(u8, path, "-")) {
        _ = try ctx.stdin.streamRemaining(&aw.writer);
        return aw.toOwnedSlice();
    }
    var f = try ctx.cwd.openFile(ctx.io, path, .{});
    defer f.close(ctx.io);
    var rbuf: [16 * 1024]u8 = undefined;
    var fr = f.reader(ctx.io, &rbuf);
    _ = try fr.interface.streamRemaining(&aw.writer);
    return aw.toOwnedSlice();
}

fn splitLines(allocator: std.mem.Allocator, data: []const u8) ![][]const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(allocator);
    var pos: usize = 0;
    while (pos < data.len) {
        const nl = std.mem.indexOfScalarPos(u8, data, pos, '\n');
        if (nl) |n| {
            try list.append(allocator, data[pos..n]);
            pos = n + 1;
        } else {
            try list.append(allocator, data[pos..]);
            break;
        }
    }
    return list.toOwnedSlice(allocator);
}
