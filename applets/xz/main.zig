const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "xz",
    .summary = "decompress .xz files (compression not supported)",
    .run = runXz,
};

pub const unxz_applet: Applet = .{
    .name = "unxz",
    .summary = "decompress .xz files",
    .run = runUnxz,
};

pub const xzcat_applet: Applet = .{
    .name = "xzcat",
    .summary = "decompress .xz files to standard output",
    .run = runXzcat,
};

const options = [_]args_mod.Option{
    .{ .short = 'd', .long = "decompress" },
    .{ .short = 'c', .long = "stdout" },
    .{ .short = 'k', .long = "keep" },
    .{ .short = 'f', .long = "force" },
    .{ .short = 't', .long = "test" },
    .{ .short = 'q', .long = "quiet" },
    .{ .short = 'v', .long = "verbose" },
    .{ .long = "help" },
    .{ .long = "version" },
};

fn runXz(ctx: *Context, args: []const []const u8) u8 {
    return runCommon(ctx, args, false, false);
}

fn runUnxz(ctx: *Context, args: []const []const u8) u8 {
    return runCommon(ctx, args, true, false);
}

fn runXzcat(ctx: *Context, args: []const []const u8) u8 {
    return runCommon(ctx, args, true, true);
}

fn runCommon(ctx: *Context, args: []const []const u8, default_decomp: bool, default_stdout: bool) u8 {
    var decompress = default_decomp;
    var to_stdout = default_stdout;
    var keep = false;
    var test_only = false;
    var files: std.ArrayList([]const u8) = .empty;
    defer files.deinit(ctx.allocator);

    var parser = args_mod.Parser.init(&options, args, .{});
    while (parser.next()) |item| {
        switch (item) {
            .opt => |m| {
                if (m.opt.long) |long| {
                    if (std.mem.eql(u8, long, "help")) {
                        ctx.stdout.print("Usage: {s} [-dckftqv] [FILE...]\nDecompress .xz files (compression is not supported).\n", .{ctx.prog_name}) catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "version")) {
                        ctx.stdout.print("{s} (zbox) {s}\n", .{ ctx.prog_name, build_options.version }) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'd' => decompress = true,
                    'c' => to_stdout = true,
                    'k' => keep = true,
                    't' => {
                        decompress = true;
                        test_only = true;
                    },
                    'f', 'q', 'v' => {},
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

    if (!decompress) {
        ctx.errPrint("compression is not supported (use -d, unxz, or xzcat to decompress)", .{});
        return 1;
    }

    if (files.items.len == 0) {
        if (test_only) {
            var dbuf: [4096]u8 = undefined;
            var disc: std.Io.Writer.Discarding = .init(&dbuf);
            decompressStream(ctx.allocator, ctx.stdin, &disc.writer) catch |err| {
                ctx.errPrint("decompress failed: {s}", .{@errorName(err)});
                return 1;
            };
        } else {
            decompressStream(ctx.allocator, ctx.stdin, ctx.stdout) catch |err| {
                ctx.errPrint("decompress failed: {s}", .{@errorName(err)});
                return 1;
            };
        }
        return 0;
    }

    var status: u8 = 0;
    for (files.items) |path| {
        if (std.mem.eql(u8, path, "-")) {
            decompressStream(ctx.allocator, ctx.stdin, ctx.stdout) catch {
                status = 1;
            };
            continue;
        }

        var in_f = ctx.cwd.openFile(ctx.io, path, .{}) catch |err| {
            ctx.errFile(path, err);
            status = 1;
            continue;
        };
        defer in_f.close(ctx.io);
        var rbuf: [16 * 1024]u8 = undefined;
        var fr = in_f.readerStreaming(ctx.io, &rbuf);

        if (test_only) {
            var dbuf: [4096]u8 = undefined;
            var disc: std.Io.Writer.Discarding = .init(&dbuf);
            decompressStream(ctx.allocator, &fr.interface, &disc.writer) catch |err| {
                ctx.errPrint("{s}: {s}", .{ path, @errorName(err) });
                status = 1;
            };
            continue;
        }

        if (to_stdout) {
            decompressStream(ctx.allocator, &fr.interface, ctx.stdout) catch |err| {
                ctx.errPrint("{s}: {s}", .{ path, @errorName(err) });
                status = 1;
            };
            continue;
        }

        if (!std.mem.endsWith(u8, path, ".xz")) {
            ctx.errPrint("{s}: unknown suffix -- ignored", .{path});
            status = 1;
            continue;
        }
        const out_path = path[0 .. path.len - 3];
        var out_f = ctx.cwd.createFile(ctx.io, out_path, .{ .truncate = true }) catch |err| {
            ctx.errFile(out_path, err);
            status = 1;
            continue;
        };
        var wbuf: [16 * 1024]u8 = undefined;
        var fw = out_f.writerStreaming(ctx.io, &wbuf);

        if (decompressStream(ctx.allocator, &fr.interface, &fw.interface)) |_| {
            fw.interface.flush() catch {
                out_f.close(ctx.io);
                status = 1;
                continue;
            };
            out_f.close(ctx.io);
            if (!keep) ctx.cwd.deleteFile(ctx.io, path) catch {};
        } else |err| {
            out_f.close(ctx.io);
            ctx.cwd.deleteFile(ctx.io, out_path) catch {};
            ctx.errPrint("{s}: {s}", .{ path, @errorName(err) });
            status = 1;
        }
    }
    return status;
}

pub fn decompressStream(
    allocator: std.mem.Allocator,
    in_r: *std.Io.Reader,
    out_w: *std.Io.Writer,
) !void {
    var decomp = try std.compress.xz.Decompress.init(in_r, allocator, &.{});
    defer decomp.deinit();

    var buf: [16 * 1024]u8 = undefined;
    while (true) {
        const n = decomp.reader.readSliceShort(&buf) catch |err| switch (err) {
            error.ReadFailed => return decomp.err orelse err,
        };
        if (n == 0) break;
        try out_w.writeAll(buf[0..n]);
    }
}
