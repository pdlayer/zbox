const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");
const flate = std.compress.flate;

pub const applet: Applet = .{
    .name = "gzip",
    .summary = "compress or expand files",
    .run = runGzip,
};

pub const gunzip_applet: Applet = .{
    .name = "gunzip",
    .summary = "decompress gzip files",
    .run = runGunzip,
};

pub const zcat_applet: Applet = .{
    .name = "zcat",
    .summary = "decompress gzip files to standard output",
    .run = runZcat,
};

pub const gzcat_applet: Applet = .{
    .name = "gzcat",
    .summary = "decompress gzip files to standard output",
    .run = runZcat,
};

const options = [_]args_mod.Option{
    .{ .short = 'd', .long = "decompress" },
    .{ .short = 'c', .long = "stdout" },
    .{ .short = 'k', .long = "keep" },
    .{ .short = 'f', .long = "force" },
    .{ .short = 't', .long = "test" },
    .{ .short = 'q', .long = "quiet" },
    .{ .short = 'v', .long = "verbose" },
    .{ .short = '1', .long = "fast" },
    .{ .short = '2' },
    .{ .short = '3' },
    .{ .short = '4' },
    .{ .short = '5' },
    .{ .short = '6' },
    .{ .short = '7' },
    .{ .short = '8' },
    .{ .short = '9', .long = "best" },
    .{ .long = "help" },
    .{ .long = "version" },
};

fn runGzip(ctx: *Context, args: []const []const u8) u8 {
    return runCommon(ctx, args, false, false);
}

fn runGunzip(ctx: *Context, args: []const []const u8) u8 {
    return runCommon(ctx, args, true, false);
}

fn runZcat(ctx: *Context, args: []const []const u8) u8 {
    return runCommon(ctx, args, true, true);
}

fn runCommon(ctx: *Context, args: []const []const u8, default_decomp: bool, default_stdout: bool) u8 {
    var decompress = default_decomp;
    var to_stdout = default_stdout;
    var keep = false;
    var test_only = false;
    var level: flate.Compress.Options = .default;

    var files: std.ArrayList([]const u8) = .empty;
    defer files.deinit(ctx.allocator);

    var parser = args_mod.Parser.init(&options, args, .{});
    while (parser.next()) |item| {
        switch (item) {
            .opt => |m| {
                if (m.opt.long) |long| {
                    if (std.mem.eql(u8, long, "help")) {
                        ctx.stdout.print("Usage: {s} [-dckftv1..9] [FILE...]\n", .{ctx.prog_name}) catch return 1;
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
                    '1' => level = .level_1,
                    '2' => level = .level_2,
                    '3' => level = .level_3,
                    '4' => level = .level_4,
                    '5' => level = .level_5,
                    '6' => level = .level_6,
                    '7' => level = .level_7,
                    '8' => level = .level_8,
                    '9' => level = .level_9,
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

    if (files.items.len == 0) {
        if (decompress) {
            if (test_only) {
                var discard_buf: [4096]u8 = undefined;
                var discarding: std.Io.Writer.Discarding = .init(&discard_buf);
                decompressStream(ctx.allocator, ctx.stdin, &discarding.writer) catch |err| {
                    ctx.errPrint("decompress failed: {s}", .{@errorName(err)});
                    return 1;
                };
            } else {
                decompressStream(ctx.allocator, ctx.stdin, ctx.stdout) catch |err| {
                    ctx.errPrint("decompress failed: {s}", .{@errorName(err)});
                    return 1;
                };
            }
        } else {
            compressStream(ctx.allocator, ctx.stdin, ctx.stdout, level) catch |err| {
                ctx.errPrint("compress failed: {s}", .{@errorName(err)});
                return 1;
            };
        }
        return 0;
    }

    var status: u8 = 0;
    for (files.items) |path| {
        if (std.mem.eql(u8, path, "-")) {
            if (decompress) {
                decompressStream(ctx.allocator, ctx.stdin, ctx.stdout) catch {
                    status = 1;
                };
            } else {
                compressStream(ctx.allocator, ctx.stdin, ctx.stdout, level) catch {
                    status = 1;
                };
            }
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
            var discard_buf: [4096]u8 = undefined;
            var discarding: std.Io.Writer.Discarding = .init(&discard_buf);
            decompressStream(ctx.allocator, &fr.interface, &discarding.writer) catch |err| {
                ctx.errPrint("{s}: {s}", .{ path, @errorName(err) });
                status = 1;
            };
            continue;
        }

        if (to_stdout) {
            if (decompress) {
                decompressStream(ctx.allocator, &fr.interface, ctx.stdout) catch |err| {
                    ctx.errPrint("{s}: {s}", .{ path, @errorName(err) });
                    status = 1;
                };
            } else {
                compressStream(ctx.allocator, &fr.interface, ctx.stdout, level) catch |err| {
                    ctx.errPrint("{s}: {s}", .{ path, @errorName(err) });
                    status = 1;
                };
            }
            continue;
        }

        const out_path = if (decompress) blk: {
            if (std.mem.endsWith(u8, path, ".gz")) {
                break :blk ctx.allocator.dupe(u8, path[0 .. path.len - 3]) catch return 1;
            }
            ctx.errPrint("{s}: unknown suffix -- ignored", .{path});
            status = 1;
            continue;
        } else std.fmt.allocPrint(ctx.allocator, "{s}.gz", .{path}) catch return 1;
        defer ctx.allocator.free(out_path);

        var out_f = ctx.cwd.createFile(ctx.io, out_path, .{ .truncate = true }) catch |err| {
            ctx.errFile(out_path, err);
            status = 1;
            continue;
        };
        var wbuf: [16 * 1024]u8 = undefined;
        var fw = out_f.writerStreaming(ctx.io, &wbuf);

        const op_res = if (decompress)
            decompressStream(ctx.allocator, &fr.interface, &fw.interface)
        else
            compressStream(ctx.allocator, &fr.interface, &fw.interface, level);

        if (op_res) |_| {
            fw.interface.flush() catch {
                out_f.close(ctx.io);
                status = 1;
                continue;
            };
            out_f.close(ctx.io);
            if (!keep) {
                ctx.cwd.deleteFile(ctx.io, path) catch {};
            }
        } else |err| {
            out_f.close(ctx.io);
            ctx.cwd.deleteFile(ctx.io, out_path) catch {};
            ctx.errPrint("{s}: {s}", .{ path, @errorName(err) });
            status = 1;
        }
    }
    return status;
}

pub fn compressStream(
    allocator: std.mem.Allocator,
    in_r: *std.Io.Reader,
    out_w: *std.Io.Writer,
    level: flate.Compress.Options,
) !void {
    const window = try allocator.alloc(u8, flate.max_window_len);
    defer allocator.free(window);

    // Ensure underlying writer has >= 16 bytes buffer for flate.Compress.
    var aw_fallback: std.Io.Writer.Allocating = .init(allocator);
    defer aw_fallback.deinit();
    const use_direct = out_w.buffer.len > 8;
    const target_w: *std.Io.Writer = if (use_direct) out_w else blk: {
        try aw_fallback.ensureUnusedCapacity(4096);
        break :blk &aw_fallback.writer;
    };

    const comp = try allocator.create(flate.Compress);
    defer allocator.destroy(comp);
    comp.* = try flate.Compress.init(target_w, window, .gzip, level);

    var buf: [16 * 1024]u8 = undefined;
    while (true) {
        const n = in_r.readSliceShort(&buf) catch |err| switch (err) {
            error.ReadFailed => return err,
        };
        if (n == 0) break;
        try comp.writer.writeAll(buf[0..n]);
    }
    try comp.finish();

    if (!use_direct) {
        try out_w.writeAll(aw_fallback.written());
    }
}

pub fn decompressStream(
    allocator: std.mem.Allocator,
    in_r: *std.Io.Reader,
    out_w: *std.Io.Writer,
) !void {
    const window = try allocator.alloc(u8, flate.max_window_len);
    defer allocator.free(window);

    const decomp = try allocator.create(flate.Decompress);
    defer allocator.destroy(decomp);
    decomp.* = flate.Decompress.init(in_r, .gzip, window);

    var buf: [16 * 1024]u8 = undefined;
    while (true) {
        const n = decomp.reader.readSliceShort(&buf) catch |err| switch (err) {
            error.ReadFailed => return decomp.err orelse err,
        };
        if (n == 0) break;
        try out_w.writeAll(buf[0..n]);
    }
}

test "gzip compress and decompress roundtrip" {
    const allocator = std.testing.allocator;
    const sample = "hello zbox gzip! hello zbox gzip! 1234567890\n";

    var compressed: std.Io.Writer.Allocating = .init(allocator);
    defer compressed.deinit();
    var in_r: std.Io.Reader = .fixed(sample);
    try compressStream(allocator, &in_r, &compressed.writer, .default);

    var decompressed: std.Io.Writer.Allocating = .init(allocator);
    defer decompressed.deinit();
    var gz_r: std.Io.Reader = .fixed(compressed.written());
    try decompressStream(allocator, &gz_r, &decompressed.writer);

    try std.testing.expectEqualStrings(sample, decompressed.written());
}
