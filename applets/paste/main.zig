const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "paste",
    .summary = "merge lines of files",
    .run = run,
};

const help_text =
    \\Usage: paste [OPTION]... [FILE]...
    \\Write lines consisting of the sequentially corresponding lines from
    \\each FILE, separated by TABs, to standard output.
    \\
    \\  -d, --delimiters=LIST  reuse characters from LIST instead of TABs
    \\  -s, --serial           paste one file at a time instead of in parallel
    \\      --help             display this help and exit
    \\      --version          output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'd', .long = "delimiters", .has_arg = .required },
    .{ .short = 's', .long = "serial" },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var delims: []const u8 = "\t";
    var serial = false;
    var files: std.ArrayList([]const u8) = .empty;
    defer files.deinit(ctx.allocator);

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
                        ctx.stdout.print("paste (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'd' => delims = m.value.?,
                    's' => serial = true,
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

    const FileLines = struct {
        buf: []u8,
        lines: [][]const u8,
    };
    var loaded: std.ArrayList(FileLines) = .empty;
    defer {
        for (loaded.items) |fl| {
            ctx.allocator.free(fl.lines);
            ctx.allocator.free(fl.buf);
        }
        loaded.deinit(ctx.allocator);
    }

    for (targets) |path| {
        var aw: std.Io.Writer.Allocating = .init(ctx.allocator);
        errdefer aw.deinit();
        if (std.mem.eql(u8, path, "-")) {
            _ = ctx.stdin.streamRemaining(&aw.writer) catch |err| {
                ctx.errFile("-", err);
                return 1;
            };
        } else {
            var f = ctx.cwd.openFile(ctx.io, path, .{}) catch |err| {
                ctx.errFile(path, err);
                return 1;
            };
            defer f.close(ctx.io);
            var rbuf: [16 * 1024]u8 = undefined;
            var fr = f.reader(ctx.io, &rbuf);
            _ = fr.interface.streamRemaining(&aw.writer) catch |err| {
                ctx.errFile(path, err);
                return 1;
            };
        }
        const buf = aw.toOwnedSlice() catch return 1;
        var llist: std.ArrayList([]const u8) = .empty;
        var pos: usize = 0;
        while (pos < buf.len) {
            const nl = std.mem.indexOfScalarPos(u8, buf, pos, '\n');
            if (nl) |n| {
                llist.append(ctx.allocator, buf[pos..n]) catch return 1;
                pos = n + 1;
            } else {
                llist.append(ctx.allocator, buf[pos..]) catch return 1;
                break;
            }
        }
        loaded.append(ctx.allocator, .{ .buf = buf, .lines = llist.toOwnedSlice(ctx.allocator) catch return 1 }) catch return 1;
    }

    if (serial) {
        for (loaded.items) |fl| {
            for (fl.lines, 0..) |line, i| {
                if (i > 0 and delims.len > 0) {
                    ctx.stdout.writeByte(delims[(i - 1) % delims.len]) catch return 1;
                }
                ctx.stdout.writeAll(line) catch return 1;
            }
            ctx.stdout.writeByte('\n') catch return 1;
        }
        return 0;
    }

    var max_lines: usize = 0;
    for (loaded.items) |fl| max_lines = @max(max_lines, fl.lines.len);

    for (0..max_lines) |row| {
        for (loaded.items, 0..) |fl, col| {
            if (col > 0 and delims.len > 0) {
                ctx.stdout.writeByte(delims[(col - 1) % delims.len]) catch return 1;
            }
            if (row < fl.lines.len) {
                ctx.stdout.writeAll(fl.lines[row]) catch return 1;
            }
        }
        ctx.stdout.writeByte('\n') catch return 1;
    }
    return 0;
}
