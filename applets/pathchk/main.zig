const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "pathchk",
    .summary = "check whether file names are valid or portable",
    .run = run,
};

const options = [_]args_mod.Option{
    .{ .short = 'p' },
    .{ .short = 'P' },
    .{ .long = "portability" },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var check_posix = false;
    var check_extra = false;
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(ctx.allocator);

    var parser = args_mod.Parser.init(&options, args, .{});
    while (parser.next()) |item| {
        switch (item) {
            .opt => |m| {
                if (m.opt.long) |long| {
                    if (std.mem.eql(u8, long, "help")) {
                        ctx.stdout.writeAll("Usage: pathchk [-p] [-P] [--portability] NAME...\n") catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "version")) {
                        ctx.stdout.print("pathchk (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "portability")) {
                        check_posix = true;
                        check_extra = true;
                        continue;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'p' => check_posix = true,
                    'P' => check_extra = true,
                    else => {},
                };
            },
            .positional => |p| paths.append(ctx.allocator, p) catch return 1,
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 1;
            },
        }
    }

    if (paths.items.len == 0) {
        ctx.errPrint("missing operand", .{});
        return 1;
    }

    var status: u8 = 0;
    for (paths.items) |path| {
        if (!checkPath(ctx, path, check_posix, check_extra)) status = 1;
    }
    return status;
}

fn checkPath(ctx: *Context, path: []const u8, posix: bool, extra: bool) bool {
    if (path.len == 0) {
        if (extra) {
            ctx.errPrint("empty file name", .{});
            return false;
        }
        return true;
    }

    const max_path: usize = if (posix) 256 else 4096;
    const max_name: usize = if (posix) 14 else 255;

    if (path.len > max_path) {
        ctx.errPrint("limit {d} exceeded by length {d} of file name '{s}'", .{ max_path, path.len, path });
        return false;
    }

    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |comp| {
        if (comp.len == 0) continue;
        if (extra and comp[0] == '-') {
            ctx.errPrint("leading '-' in a component of file name '{s}'", .{path});
            return false;
        }
        if (comp.len > max_name) {
            ctx.errPrint("limit {d} exceeded by length {d} of file name component '{s}'", .{ max_name, comp.len, comp });
            return false;
        }
        if (posix) {
            for (comp) |ch| {
                const portable = std.ascii.isAlphanumeric(ch) or ch == '.' or ch == '_' or ch == '-';
                if (!portable) {
                    ctx.errPrint("non-portable character '{c}' in file name '{s}'", .{ ch, path });
                    return false;
                }
            }
        }
    }
    return true;
}
