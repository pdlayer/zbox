const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");
const fmt_mod = @import("../../fmt.zig");

pub const applet: Applet = .{
    .name = "xxd",
    .summary = "make a hexdump or do the reverse",
    .run = run,
};

const options = [_]args_mod.Option{
    .{ .short = 'r', .long = "revert" },
    .{ .short = 'p', .long = "plain" },
    .{ .short = 'u', .long = "uppercase" },
    .{ .short = 'i', .long = "include" },
    .{ .short = 'c', .long = "cols", .has_arg = .required },
    .{ .short = 'g', .long = "groupsize", .has_arg = .required },
    .{ .short = 'l', .long = "len", .has_arg = .required },
    .{ .short = 's', .long = "seek", .has_arg = .required },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var revert = false;
    var plain = false;
    var upper = false;
    var c_include = false;
    var cols: usize = 16;
    var group: usize = 2;
    var limit: ?usize = null;
    var skip: usize = 0;

    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(ctx.allocator);

    var parser = args_mod.Parser.init(&options, args, .{});
    while (parser.next()) |item| {
        switch (item) {
            .opt => |m| {
                if (m.opt.long) |long| {
                    if (std.mem.eql(u8, long, "help")) {
                        ctx.stdout.writeAll("Usage: xxd [-r] [-p] [-u] [-i] [-c COLS] [-g GROUP] [-l LEN] [-s SEEK] [INFILE [OUTFILE]]\n") catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "version")) {
                        ctx.stdout.print("xxd (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'r' => revert = true,
                    'p' => plain = true,
                    'u' => upper = true,
                    'i' => c_include = true,
                    'c' => cols = @max(@as(usize, 1), std.fmt.parseInt(usize, m.value.?, 10) catch 16),
                    'g' => group = std.fmt.parseInt(usize, m.value.?, 10) catch 2,
                    'l' => limit = @intCast(fmt_mod.parseByteSize(m.value.?) catch return 1),
                    's' => skip = @intCast(fmt_mod.parseByteSize(m.value.?) catch return 1),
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

    var aw: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer aw.deinit();

    if (pos.items.len == 0 or std.mem.eql(u8, pos.items[0], "-")) {
        _ = ctx.stdin.streamRemaining(&aw.writer) catch return 1;
    } else {
        var f = ctx.cwd.openFile(ctx.io, pos.items[0], .{}) catch |err| {
            ctx.errFile(pos.items[0], err);
            return 1;
        };
        defer f.close(ctx.io);
        var rbuf: [16 * 1024]u8 = undefined;
        var fr = f.readerStreaming(ctx.io, &rbuf);
        _ = fr.interface.streamRemaining(&aw.writer) catch return 1;
    }

    if (revert) {
        return runRevert(ctx.stdout, aw.written(), plain);
    }

    const raw = aw.written();
    const start = @min(skip, raw.len);
    const avail = raw[start..];
    const data = if (limit) |l| avail[0..@min(l, avail.len)] else avail;
    const hex_chars = if (upper) "0123456789ABCDEF" else "0123456789abcdef";

    if (c_include) {
        ctx.stdout.writeAll("unsigned char data[] = {\n") catch return 1;
        for (data, 0..) |b, i| {
            if (i % 12 == 0) ctx.stdout.writeAll("  ") catch return 1;
            ctx.stdout.print("0x{c}{c}", .{ hex_chars[b >> 4], hex_chars[b & 0xf] }) catch return 1;
            if (i + 1 < data.len) ctx.stdout.writeAll(", ") catch return 1;
            if ((i + 1) % 12 == 0 or i + 1 == data.len) ctx.stdout.writeByte('\n') catch return 1;
        }
        ctx.stdout.print("}};\nunsigned int data_len = {d};\n", .{data.len}) catch return 1;
        return 0;
    }

    if (plain) {
        for (data, 0..) |b, i| {
            ctx.stdout.writeAll(&[_]u8{ hex_chars[b >> 4], hex_chars[b & 0xf] }) catch return 1;
            if ((i + 1) % 30 == 0 or i + 1 == data.len) ctx.stdout.writeByte('\n') catch return 1;
        }
        return 0;
    }

    var off: usize = 0;
    while (off < data.len) : (off += cols) {
        const end = @min(off + cols, data.len);
        const chunk = data[off..end];
        ctx.stdout.print("{x:0>8}: ", .{start + off}) catch return 1;
        for (0..cols) |i| {
            if (i < chunk.len) {
                const b = chunk[i];
                ctx.stdout.writeAll(&[_]u8{ hex_chars[b >> 4], hex_chars[b & 0xf] }) catch return 1;
            } else {
                ctx.stdout.writeAll("  ") catch return 1;
            }
            if (group > 0 and (i + 1) % group == 0) ctx.stdout.writeByte(' ') catch return 1;
        }
        ctx.stdout.writeByte(' ') catch return 1;
        for (chunk) |b| {
            ctx.stdout.writeByte(if (b >= 0x20 and b <= 0x7e) b else '.') catch return 1;
        }
        ctx.stdout.writeByte('\n') catch return 1;
    }
    return 0;
}

fn hexVal(ch: u8) ?u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        'A'...'F' => ch - 'A' + 10,
        else => null,
    };
}

fn runRevert(w: *std.Io.Writer, input: []const u8, plain: bool) u8 {
    if (plain) {
        var hi: ?u8 = null;
        for (input) |ch| {
            const v = hexVal(ch) orelse continue;
            if (hi) |h| {
                w.writeByte((h << 4) | v) catch return 1;
                hi = null;
            } else {
                hi = v;
            }
        }
        return 0;
    }

    var lines = std.mem.splitScalar(u8, input, '\n');
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const rest = line[colon + 1 ..];
        var hi: ?u8 = null;
        var spaces_in_row: usize = 0;
        for (rest) |ch| {
            if (ch == ' ') {
                spaces_in_row += 1;
                if (spaces_in_row >= 2) break;
                continue;
            }
            spaces_in_row = 0;
            const v = hexVal(ch) orelse break;
            if (hi) |h| {
                w.writeByte((h << 4) | v) catch return 1;
                hi = null;
            } else {
                hi = v;
            }
        }
    }
    return 0;
}
