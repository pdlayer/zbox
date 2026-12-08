const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "ln",
    .summary = "make links between files",
    .run = run,
};

const help_text =
    \\Usage: ln [OPTION]... TARGET [LINK_NAME]
    \\  or:  ln [OPTION]... TARGET... DIRECTORY
    \\Create hard links by default, symbolic links with --symbolic.
    \\
    \\  -f, --force               remove existing destination files
    \\  -n, --no-dereference      treat LINK_NAME as a normal file if it is a
    \\                            symbolic link to a directory
    \\  -s, --symbolic            make symbolic links instead of hard links
    \\  -v, --verbose             print name of each linked file
    \\      --help                display this help and exit
    \\      --version             output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'f', .long = "force" },
    .{ .short = 'n', .long = "no-dereference" },
    .{ .short = 's', .long = "symbolic" },
    .{ .short = 'v', .long = "verbose" },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var symbolic = false;
    var force = false;
    var no_deref = false;
    var verbose = false;

    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(ctx.allocator);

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
                        ctx.stdout.print("ln (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    's' => symbolic = true,
                    'f' => force = true,
                    'n' => no_deref = true,
                    'v' => verbose = true,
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

    if (pos.items.len == 0) {
        ctx.errPrint("missing file operand", .{});
        return 1;
    }

    if (pos.items.len == 1) {
        const target = pos.items[0];
        const link_name = std.fs.path.basename(target);
        return if (createLink(ctx, target, link_name, symbolic, force, verbose)) 0 else 1;
    }

    const last = pos.items[pos.items.len - 1];
    const dest_is_dir = isTargetDir(ctx, last, no_deref);

    if (pos.items.len > 2 and !dest_is_dir) {
        ctx.errPrint("target '{s}' is not a directory", .{last});
        return 1;
    }

    if (dest_is_dir) {
        var status: u8 = 0;
        for (pos.items[0 .. pos.items.len - 1]) |target| {
            const base = std.fs.path.basename(target);
            const dest = std.fs.path.join(ctx.allocator, &.{ last, base }) catch return 1;
            defer ctx.allocator.free(dest);
            if (!createLink(ctx, target, dest, symbolic, force, verbose)) {
                status = 1;
            }
        }
        return status;
    }

    return if (createLink(ctx, pos.items[0], last, symbolic, force, verbose)) 0 else 1;
}

fn isTargetDir(ctx: *Context, path: []const u8, no_deref: bool) bool {
    const st = ctx.cwd.statFile(ctx.io, path, .{ .follow_symlinks = !no_deref }) catch return false;
    return st.kind == .directory;
}

fn createLink(ctx: *Context, target: []const u8, link_path: []const u8, symbolic: bool, force: bool, verbose: bool) bool {
    if (force) {
        ctx.cwd.deleteFile(ctx.io, link_path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => {
                ctx.errFile(link_path, err);
                return false;
            },
        };
    }

    if (symbolic) {
        ctx.cwd.symLink(ctx.io, target, link_path, .{}) catch |err| {
            ctx.errFile(link_path, err);
            return false;
        };
        if (verbose) {
            ctx.stdout.print("'{s}' -> '{s}'\n", .{ link_path, target }) catch return false;
        }
    } else {
        ctx.cwd.hardLink(target, ctx.cwd, link_path, ctx.io, .{}) catch |err| {
            ctx.errFile(link_path, err);
            return false;
        };
        if (verbose) {
            ctx.stdout.print("'{s}' => '{s}'\n", .{ link_path, target }) catch return false;
        }
    }
    return true;
}

test "ln creates symbolic and hard links" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "orig.txt", .data = "hello" });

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
        .prog_name = "ln",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "-s", "orig.txt", "sym.txt" }));
    var buf: [64]u8 = undefined;
    const n = try tmp.dir.readLink(std.testing.io, "sym.txt", &buf);
    try std.testing.expectEqualStrings("orig.txt", buf[0..n]);

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "orig.txt", "hard.txt" }));
    const content = try tmp.dir.readFile(std.testing.io, "hard.txt", &buf);
    try std.testing.expectEqualStrings("hello", content);
}
