const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");
const fmt_mod = @import("../../fmt.zig");

pub const applet: Applet = .{
    .name = "hexdump",
    .summary = "display file contents in hexadecimal, decimal, octal, or ascii",
    .run = runHexdump,
};

pub const hd_applet: Applet = .{
    .name = "hd",
    .summary = "canonical hex+ASCII display",
    .run = runHd,
};

const options = [_]args_mod.Option{
    .{ .short = 'C', .long = "canonical" },
    .{ .short = 'b', .long = "one-byte-octal" },
    .{ .short = 'c', .long = "one-byte-char" },
    .{ .short = 'd', .long = "two-bytes-decimal" },
    .{ .short = 'o', .long = "two-bytes-octal" },
    .{ .short = 'x', .long = "two-bytes-hex" },
    .{ .short = 'v', .long = "no-squeezing" },
    .{ .short = 'n', .long = "length", .has_arg = .required },
    .{ .short = 's', .long = "skip", .has_arg = .required },
    .{ .long = "help" },
    .{ .long = "version" },
};

const Mode = enum { default_hex16, canonical, byte_oct, byte_char, u16_dec, u16_oct, u16_hex };

fn runHexdump(ctx: *Context, args: []const []const u8) u8 {
    return runCommon(ctx, args, false);
}

fn runHd(ctx: *Context, args: []const []const u8) u8 {
    return runCommon(ctx, args, true);
}

fn runCommon(ctx: *Context, args: []const []const u8, is_hd: bool) u8 {
    var mode: Mode = if (is_hd) .canonical else .default_hex16;
    var no_squeeze = false;
    var limit: ?usize = null;
    var skip: usize = 0;
    var files: std.ArrayList([]const u8) = .empty;
    defer files.deinit(ctx.allocator);

    var parser = args_mod.Parser.init(&options, args, .{});
    while (parser.next()) |item| {
        switch (item) {
            .opt => |m| {
                if (m.opt.long) |long| {
                    if (std.mem.eql(u8, long, "help")) {
                        ctx.stdout.print("Usage: {s} [-Cbcdo vx] [-n LEN] [-s SKIP] [FILE...]\n", .{ctx.prog_name}) catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "version")) {
                        ctx.stdout.print("{s} (zbox) {s}\n", .{ ctx.prog_name, build_options.version }) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'C' => mode = .canonical,
                    'b' => mode = .byte_oct,
                    'c' => mode = .byte_char,
                    'd' => mode = .u16_dec,
                    'o' => mode = .u16_oct,
                    'x' => mode = .u16_hex,
                    'v' => no_squeeze = true,
                    'n' => limit = @intCast(fmt_mod.parseByteSize(m.value.?) catch return 1),
                    's' => skip = @intCast(fmt_mod.parseByteSize(m.value.?) catch return 1),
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

    var aw: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer aw.deinit();

    const targets: []const []const u8 = if (files.items.len == 0) &.{"-"} else files.items;
    for (targets) |path| {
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
    }

    const raw = aw.written();
    const start = @min(skip, raw.len);
    const avail = raw[start..];
    const data = if (limit) |l| avail[0..@min(l, avail.len)] else avail;
    if (data.len == 0) return 0;

    var prev_chunk: [16]u8 = undefined;
    var has_prev = false;
    var squeezed = false;

    var off: usize = 0;
    while (off < data.len) : (off += 16) {
        const end = @min(off + 16, data.len);
        const chunk = data[off..end];

        if (!no_squeeze and has_prev and chunk.len == 16 and std.mem.eql(u8, chunk, &prev_chunk)) {
            if (!squeezed) {
                ctx.stdout.writeAll("*\n") catch return 1;
                squeezed = true;
            }
            continue;
        }
        squeezed = false;
        if (chunk.len == 16) {
            @memcpy(&prev_chunk, chunk);
            has_prev = true;
        }

        const addr = start + off;
        switch (mode) {
            .canonical => {
                ctx.stdout.print("{x:0>8}  ", .{addr}) catch return 1;
                for (0..16) |i| {
                    if (i == 8) ctx.stdout.writeByte(' ') catch return 1;
                    if (i < chunk.len) {
                        ctx.stdout.print("{x:0>2} ", .{chunk[i]}) catch return 1;
                    } else {
                        ctx.stdout.writeAll("   ") catch return 1;
                    }
                }
                ctx.stdout.writeAll(" |") catch return 1;
                for (chunk) |b| {
                    ctx.stdout.writeByte(if (b >= 0x20 and b <= 0x7e) b else '.') catch return 1;
                }
                ctx.stdout.writeAll("|\n") catch return 1;
            },
            .byte_oct => {
                ctx.stdout.print("{x:0>7}", .{addr}) catch return 1;
                for (chunk) |b| ctx.stdout.print(" {o:0>3}", .{b}) catch return 1;
                ctx.stdout.writeByte('\n') catch return 1;
            },
            .byte_char => {
                ctx.stdout.print("{x:0>7}", .{addr}) catch return 1;
                for (chunk) |b| {
                    switch (b) {
                        '\n' => ctx.stdout.writeAll("  \\n") catch return 1,
                        '\t' => ctx.stdout.writeAll("  \\t") catch return 1,
                        '\r' => ctx.stdout.writeAll("  \\r") catch return 1,
                        0 => ctx.stdout.writeAll("  \\0") catch return 1,
                        0x20...0x7e => ctx.stdout.print("   {c}", .{b}) catch return 1,
                        else => ctx.stdout.print(" {o:0>3}", .{b}) catch return 1,
                    }
                }
                ctx.stdout.writeByte('\n') catch return 1;
            },
            .default_hex16, .u16_hex => {
                ctx.stdout.print("{x:0>7}", .{addr}) catch return 1;
                var i: usize = 0;
                while (i < chunk.len) : (i += 2) {
                    const lo: u16 = chunk[i];
                    const hi: u16 = if (i + 1 < chunk.len) chunk[i + 1] else 0;
                    ctx.stdout.print(" {x:0>4}", .{lo | (hi << 8)}) catch return 1;
                }
                ctx.stdout.writeByte('\n') catch return 1;
            },
            .u16_dec => {
                ctx.stdout.print("{x:0>7}", .{addr}) catch return 1;
                var i: usize = 0;
                while (i < chunk.len) : (i += 2) {
                    const lo: u16 = chunk[i];
                    const hi: u16 = if (i + 1 < chunk.len) chunk[i + 1] else 0;
                    ctx.stdout.print("   {d:0>5}", .{lo | (hi << 8)}) catch return 1;
                }
                ctx.stdout.writeByte('\n') catch return 1;
            },
            .u16_oct => {
                ctx.stdout.print("{x:0>7}", .{addr}) catch return 1;
                var i: usize = 0;
                while (i < chunk.len) : (i += 2) {
                    const lo: u16 = chunk[i];
                    const hi: u16 = if (i + 1 < chunk.len) chunk[i + 1] else 0;
                    ctx.stdout.print("  {o:0>6}", .{lo | (hi << 8)}) catch return 1;
                }
                ctx.stdout.writeByte('\n') catch return 1;
            },
        }
    }

    if (mode == .canonical) {
        ctx.stdout.print("{x:0>8}\n", .{start + data.len}) catch return 1;
    } else {
        ctx.stdout.print("{x:0>7}\n", .{start + data.len}) catch return 1;
    }
    return 0;
}
