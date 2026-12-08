const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "tac",
    .summary = "concatenate and print files in reverse",
    .run = run,
};

const help_text =
    \\Usage: tac [OPTION]... [FILE]...
    \\Write each FILE to standard output, last line first.
    \\
    \\  -b, --before          attach the separator before instead of after
    \\  -s, --separator=STR   use STR as the separator instead of newline
    \\      --help            display this help and exit
    \\      --version         output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'b', .long = "before" },
    .{ .short = 's', .long = "separator", .has_arg = .required },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var before = false;
    var sep: []const u8 = "\n";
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
                        ctx.stdout.print("tac (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'b' => before = true,
                    's' => sep = m.value.?,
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
            _ = ctx.stdin.streamRemaining(&aw.writer) catch |err| {
                ctx.errFile("-", err);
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
            var fr = f.reader(ctx.io, &rbuf);
            _ = fr.interface.streamRemaining(&aw.writer) catch |err| {
                ctx.errFile(path, err);
                status = 1;
                continue;
            };
        }

        emitTac(ctx.allocator, ctx.stdout, aw.written(), sep, before) catch return 1;
    }

    return status;
}

fn emitTac(allocator: std.mem.Allocator, w: *std.Io.Writer, data: []const u8, sep: []const u8, before: bool) !void {
    if (data.len == 0) return;
    if (sep.len == 0) {
        try w.writeAll(data);
        return;
    }

    var records: std.ArrayList([]const u8) = .empty;
    defer records.deinit(allocator);

    var pos: usize = 0;
    while (pos < data.len) {
        if (before) {
            const next_sep = std.mem.indexOfPos(u8, data, if (pos == 0 and std.mem.startsWith(u8, data, sep)) sep.len else pos + 1, sep);
            if (next_sep) |idx| {
                try records.append(allocator, data[pos..idx]);
                pos = idx;
            } else {
                try records.append(allocator, data[pos..]);
                break;
            }
        } else {
            if (std.mem.indexOfPos(u8, data, pos, sep)) |idx| {
                try records.append(allocator, data[pos .. idx + sep.len]);
                pos = idx + sep.len;
            } else {
                try records.append(allocator, data[pos..]);
                break;
            }
        }
    }

    var i = records.items.len;
    while (i > 0) {
        i -= 1;
        try w.writeAll(records.items[i]);
    }
}

test "tac reverses lines" {
    var in_r: std.Io.Reader = .fixed("one\ntwo\nthree\n");
    var out_w: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out_w.deinit();
    var err_w: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err_w.deinit();

    var ctx: Context = .{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .cwd = std.Io.Dir.cwd(),
        .stdin = &in_r,
        .stdout = &out_w.writer,
        .stderr = &err_w.writer,
        .prog_name = "tac",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{}));
    try std.testing.expectEqualStrings("three\ntwo\none\n", out_w.written());
}
