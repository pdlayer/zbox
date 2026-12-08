const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "fmt",
    .summary = "simple optimal text formatter",
    .run = run,
};

const options = [_]args_mod.Option{
    .{ .short = 'w', .long = "width", .has_arg = .required },
    .{ .short = 's', .long = "split-only" },
    .{ .short = 'u', .long = "uniform-spacing" },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var width: usize = 75;
    var split_only = false;
    var files: std.ArrayList([]const u8) = .empty;
    defer files.deinit(ctx.allocator);

    var parser = args_mod.Parser.init(&options, args, .{});
    while (parser.next()) |item| {
        switch (item) {
            .opt => |m| {
                if (m.opt.long) |long| {
                    if (std.mem.eql(u8, long, "help")) {
                        ctx.stdout.writeAll("Usage: fmt [-su] [-w WIDTH] [FILE...]\n") catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "version")) {
                        ctx.stdout.print("fmt (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'w' => width = std.fmt.parseInt(usize, m.value.?, 10) catch 75,
                    's' => split_only = true,
                    'u' => {},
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
    var status: u8 = 0;

    for (targets) |path| {
        var aw: std.Io.Writer.Allocating = .init(ctx.allocator);
        defer aw.deinit();
        if (std.mem.eql(u8, path, "-")) {
            _ = ctx.stdin.streamRemaining(&aw.writer) catch {
                status = 1;
                continue;
            };
        } else {
            var f = ctx.cwd.openFile(ctx.io, path, .{}) catch |err| {
                ctx.errFile(path, err);
                status = 1;
                continue;
            };
            defer f.close(ctx.io);
            var rbuf: [16 * 1024]u8 = undefined;
            var fr = f.readerStreaming(ctx.io, &rbuf);
            _ = fr.interface.streamRemaining(&aw.writer) catch {
                status = 1;
                continue;
            };
        }

        formatText(ctx.stdout, aw.written(), width, split_only) catch return 1;
    }
    return status;
}

fn formatText(w: *std.Io.Writer, data: []const u8, width: usize, split_only: bool) !void {
    var col: usize = 0;
    var pos: usize = 0;

    while (pos < data.len) {
        const nl = std.mem.indexOfScalarPos(u8, data, pos, '\n');
        const line = if (nl) |n| data[pos..n] else data[pos..];
        pos = if (nl) |n| n + 1 else data.len;

        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) {
            if (col > 0) {
                try w.writeByte('\n');
                col = 0;
            }
            try w.writeByte('\n');
            continue;
        }

        var words = std.mem.tokenizeAny(u8, trimmed, " \t");
        while (words.next()) |word| {
            if (col == 0) {
                try w.writeAll(word);
                col = word.len;
            } else if (col + 1 + word.len <= width) {
                try w.writeByte(' ');
                try w.writeAll(word);
                col += 1 + word.len;
            } else {
                try w.writeByte('\n');
                try w.writeAll(word);
                col = word.len;
            }
        }
        if (split_only and col > 0) {
            try w.writeByte('\n');
            col = 0;
        }
    }
    if (col > 0) try w.writeByte('\n');
}
