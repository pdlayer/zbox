const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");
const cp_mod = @import("../cp/main.zig");
const rm_mod = @import("../rm/main.zig");

pub const applet: Applet = .{
    .name = "mv",
    .summary = "move (rename) files",
    .run = run,
};

const help_text =
    \\Usage: mv [OPTION]... SOURCE DEST
    \\  or:  mv [OPTION]... SOURCE... DIRECTORY
    \\Rename SOURCE to DEST, or move SOURCE(s) to DIRECTORY.
    \\
    \\  -f, --force       do not prompt before overwriting
    \\  -n, --no-clobber  do not overwrite an existing file
    \\  -v, --verbose     explain what is being done
    \\      --help        display this help and exit
    \\      --version     output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'f', .long = "force" },
    .{ .short = 'n', .long = "no-clobber" },
    .{ .short = 'v', .long = "verbose" },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var no_clobber = false;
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
                        ctx.stdout.print("mv (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'f' => no_clobber = false,
                    'n' => no_clobber = true,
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

    if (pos.items.len < 2) {
        ctx.errPrint("missing file operand", .{});
        return 1;
    }

    const dest_arg = pos.items[pos.items.len - 1];
    const sources = pos.items[0 .. pos.items.len - 1];

    const dest_is_dir = blk: {
        const st = ctx.cwd.statFile(ctx.io, dest_arg, .{}) catch break :blk false;
        break :blk st.kind == .directory;
    };

    if (sources.len > 1 and !dest_is_dir) {
        ctx.errPrint("target '{s}' is not a directory", .{dest_arg});
        return 1;
    }

    var status: u8 = 0;
    for (sources) |src| {
        if (dest_is_dir) {
            const base = std.fs.path.basename(std.mem.trimEnd(u8, src, "/"));
            const dst = std.fs.path.join(ctx.allocator, &.{ dest_arg, base }) catch return 1;
            defer ctx.allocator.free(dst);
            if (!moveOne(ctx, src, dst, no_clobber, verbose)) status = 1;
        } else {
            if (!moveOne(ctx, src, dest_arg, no_clobber, verbose)) status = 1;
        }
    }

    return status;
}

fn moveOne(ctx: *Context, src: []const u8, dst: []const u8, no_clobber: bool, verbose: bool) bool {
    if (no_clobber) {
        if (ctx.cwd.statFile(ctx.io, dst, .{ .follow_symlinks = false })) |_| return true else |_| {}
    }

    ctx.cwd.rename(src, ctx.cwd, dst, ctx.io) catch |err| switch (err) {
        error.CrossDevice => {
            if (!cp_mod.copyPath(ctx, src, dst, .{
                .recursive = true,
                .force = true,
                .no_deref = true,
                .preserve = true,
            })) return false;
            if (!rm_mod.removePath(ctx, src, .{ .recursive = true, .force = true })) return false;
        },
        else => {
            ctx.errFile(src, err);
            return false;
        },
    };

    if (verbose) {
        ctx.stdout.print("renamed '{s}' -> '{s}'\n", .{ src, dst }) catch return false;
    }
    return true;
}

test "mv renames files and moves into directory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "hello" });
    try tmp.dir.createDir(std.testing.io, "dir", .default_dir);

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
        .prog_name = "mv",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "a.txt", "b.txt" }));
    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "b.txt", "dir" }));

    var buf: [32]u8 = undefined;
    const got = try tmp.dir.readFile(std.testing.io, "dir/b.txt", &buf);
    try std.testing.expectEqualStrings("hello", got);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "b.txt", .{}));
}
