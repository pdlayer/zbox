const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "sum",
    .summary = "checksum and count the blocks in a file",
    .run = run,
};

const options = [_]args_mod.Option{
    .{ .short = 'r' },
    .{ .short = 's', .long = "sysv" },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var sysv = false;
    var files: std.ArrayList([]const u8) = .empty;
    defer files.deinit(ctx.allocator);

    var parser = args_mod.Parser.init(&options, args, .{});
    while (parser.next()) |item| {
        switch (item) {
            .opt => |m| {
                if (m.opt.long) |long| {
                    if (std.mem.eql(u8, long, "help")) {
                        ctx.stdout.writeAll("Usage: sum [-rs] [FILE...]\n") catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "version")) {
                        ctx.stdout.print("sum (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'r' => sysv = false,
                    's' => sysv = true,
                    else => {},
                };
            },
            .positional => |p| files.append(ctx.allocator, p) catch return 1,
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 1;
            },
        }
    }

    const targets: []const []const u8 = if (files.items.len == 0) &.{"-"} else files.items;
    const show_name = files.items.len > 1 or (files.items.len == 1 and !std.mem.eql(u8, files.items[0], "-"));

    var status: u8 = 0;
    for (targets) |path| {
        const res = sumPath(ctx, path, sysv) catch |err| {
            ctx.errFile(path, err);
            status = 1;
            continue;
        };
        if (sysv) {
            if (show_name) {
                ctx.stdout.print("{d} {d} {s}\n", .{ res.checksum, res.blocks, path }) catch return 1;
            } else {
                ctx.stdout.print("{d} {d}\n", .{ res.checksum, res.blocks }) catch return 1;
            }
        } else {
            if (show_name) {
                ctx.stdout.print("{d:0>5} {d:>5} {s}\n", .{ res.checksum, res.blocks, path }) catch return 1;
            } else {
                ctx.stdout.print("{d:0>5} {d:>5}\n", .{ res.checksum, res.blocks }) catch return 1;
            }
        }
    }
    return status;
}

const SumResult = struct {
    checksum: u32,
    blocks: u64,
};

fn sumPath(ctx: *Context, path: []const u8, sysv: bool) !SumResult {
    if (std.mem.eql(u8, path, "-")) {
        return sumReader(ctx.stdin, sysv);
    }
    var f = try ctx.cwd.openFile(ctx.io, path, .{});
    defer f.close(ctx.io);
    var rbuf: [16 * 1024]u8 = undefined;
    var fr = f.readerStreaming(ctx.io, &rbuf);
    return sumReader(&fr.interface, sysv);
}

fn sumReader(r: *std.Io.Reader, sysv: bool) !SumResult {
    var total_bytes: u64 = 0;
    var bsd_cksum: u32 = 0;
    var sysv_acc: u64 = 0;

    var buf: [16 * 1024]u8 = undefined;
    while (true) {
        const n = r.readSliceShort(&buf) catch |err| switch (err) {
            error.ReadFailed => return err,
        };
        if (n == 0) break;
        total_bytes += n;
        if (sysv) {
            for (buf[0..n]) |b| sysv_acc += b;
        } else {
            for (buf[0..n]) |b| {
                bsd_cksum = (bsd_cksum >> 1) + ((bsd_cksum & 1) << 15);
                bsd_cksum = (bsd_cksum + b) & 0xffff;
            }
        }
    }

    if (sysv) {
        const r1: u64 = (sysv_acc & 0xffff) + ((sysv_acc & 0xffffffff) >> 16);
        const cksum: u32 = @intCast((r1 & 0xffff) + (r1 >> 16));
        const blocks = (total_bytes + 511) / 512;
        return .{ .checksum = cksum, .blocks = blocks };
    }
    const blocks = (total_bytes + 1023) / 1024;
    return .{ .checksum = bsd_cksum, .blocks = blocks };
}

test "sum BSD and SysV checksums" {
    var r1: std.Io.Reader = .fixed("hello\n");
    const bsd = try sumReader(&r1, false);
    try std.testing.expectEqual(@as(u32, 36979), bsd.checksum);
    try std.testing.expectEqual(@as(u64, 1), bsd.blocks);

    var r2: std.Io.Reader = .fixed("hello\n");
    const sysv = try sumReader(&r2, true);
    try std.testing.expectEqual(@as(u32, 542), sysv.checksum);
    try std.testing.expectEqual(@as(u64, 1), sysv.blocks);
}
