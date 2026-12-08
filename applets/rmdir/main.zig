const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "rmdir",
    .summary = "remove empty directories",
    .run = run,
};

const help_text =
    \\Usage: rmdir [OPTION]... DIRECTORY...
    \\Remove the DIRECTORY(ies), if they are empty.
    \\
    \\      --ignore-fail-on-non-empty  ignore each failure that is solely because
    \\                                  a directory is non-empty
    \\  -p, --parents                   remove DIRECTORY and its ancestors
    \\  -v, --verbose                   output a diagnostic for every directory processed
    \\      --help                      display this help and exit
    \\      --version                   output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .long = "ignore-fail-on-non-empty" },
    .{ .short = 'p', .long = "parents" },
    .{ .short = 'v', .long = "verbose" },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var parents = false;
    var verbose = false;
    var ignore_non_empty = false;

    var dirs: std.ArrayList([]const u8) = .empty;
    defer dirs.deinit(ctx.allocator);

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
                        ctx.stdout.print("rmdir (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "ignore-fail-on-non-empty")) {
                        ignore_non_empty = true;
                        continue;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'p' => parents = true,
                    'v' => verbose = true,
                    else => {},
                };
            },
            .positional => |p| dirs.append(ctx.allocator, p) catch return 1,
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 1;
            },
        }
    }

    if (dirs.items.len == 0) {
        ctx.errPrint("missing operand", .{});
        return 1;
    }

    var status: u8 = 0;
    for (dirs.items) |raw_path| {
        if (!removeOne(ctx, raw_path, ignore_non_empty, verbose)) {
            status = 1;
            continue;
        }
        if (parents) {
            var cur = std.mem.trimEnd(u8, raw_path, "/");
            while (std.fs.path.dirname(cur)) |parent| {
                if (parent.len == 0 or std.mem.eql(u8, parent, "/") or std.mem.eql(u8, parent, ".")) break;
                if (!removeOne(ctx, parent, ignore_non_empty, verbose)) {
                    status = 1;
                    break;
                }
                cur = parent;
            }
        }
    }

    return status;
}

fn removeOne(ctx: *Context, path: []const u8, ignore_non_empty: bool, verbose: bool) bool {
    if (verbose) {
        ctx.stdout.print("rmdir: removing directory, '{s}'\n", .{path}) catch return false;
    }
    ctx.cwd.deleteDir(ctx.io, path) catch |err| {
        if (ignore_non_empty and err == error.DirNotEmpty) return true;
        ctx.errFile(path, err);
        return false;
    };
    return true;
}

test "rmdir removes empty directories and parents" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(std.testing.io, "x/y/z");

    var in_r: std.Io.Reader = .fixed("");
    var out_w: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out_w.deinit();
    var err_w: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err_w.deinit();

    var ctx: Context = .{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .cwd = tmp.dir,
        .stdin = &in_r,
        .stdout = &out_w.writer,
        .stderr = &err_w.writer,
        .prog_name = "rmdir",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "-p", "x/y/z" }));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "x", .{}));
}
