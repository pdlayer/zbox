const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "rm",
    .summary = "remove files or directories",
    .run = run,
};

const help_text =
    \\Usage: rm [OPTION]... [FILE]...
    \\Remove (unlink) the FILE(s).
    \\
    \\  -f, --force           ignore nonexistent files and arguments, never prompt
    \\  -r, -R, --recursive   remove directories and their contents recursively
    \\  -d, --dir             remove empty directories
    \\      --preserve-root   do not remove '/' (default)
    \\      --no-preserve-root do not treat '/' specially
    \\  -v, --verbose         explain what is being done
    \\      --help            display this help and exit
    \\      --version         output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'f', .long = "force" },
    .{ .short = 'r', .long = "recursive" },
    .{ .short = 'R' },
    .{ .short = 'd', .long = "dir" },
    .{ .long = "preserve-root" },
    .{ .long = "no-preserve-root" },
    .{ .short = 'v', .long = "verbose" },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub const RmOpts = struct {
    force: bool = false,
    recursive: bool = false,
    empty_dir: bool = false,
    preserve_root: bool = true,
    verbose: bool = false,
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var opts: RmOpts = .{};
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
                        ctx.stdout.print("rm (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "preserve-root")) {
                        opts.preserve_root = true;
                        continue;
                    }
                    if (std.mem.eql(u8, long, "no-preserve-root")) {
                        opts.preserve_root = false;
                        continue;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'f' => opts.force = true,
                    'r', 'R' => opts.recursive = true,
                    'd' => opts.empty_dir = true,
                    'v' => opts.verbose = true,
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
        if (opts.force) return 0;
        ctx.errPrint("missing operand", .{});
        return 1;
    }

    var status: u8 = 0;
    for (files.items) |path| {
        if (!removePath(ctx, path, opts)) {
            status = 1;
        }
    }
    return status;
}

pub fn removePath(ctx: *Context, path: []const u8, opts: RmOpts) bool {
    if (path.len == 0) {
        if (opts.force) return true;
        ctx.errPrint("cannot remove '': No such file or directory", .{});
        return false;
    }

    const trimmed = std.mem.trimEnd(u8, path, "/");
    if (trimmed.len == 0) {
        // Path consists solely of '/' characters (e.g. "/", "///").
        if (opts.preserve_root) {
            ctx.errPrint("it is dangerous to operate recursively on '{s}'", .{path});
            return false;
        }
    } else {
        const base = std.fs.path.basename(trimmed);
        if (std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..")) {
            ctx.errPrint("refusing to remove '.' or '..' directory: skipping '{s}'", .{path});
            return false;
        }
    }

    const st = ctx.cwd.statFile(ctx.io, path, .{ .follow_symlinks = false }) catch |err| {
        if (opts.force and err == error.FileNotFound) return true;
        ctx.errFile(path, err);
        return false;
    };

    if (st.kind == .directory and opts.recursive and opts.preserve_root) {
        if (std.Io.Dir.cwd().statFile(ctx.io, "/", .{ .follow_symlinks = true })) |root_st| {
            if (st.inode == root_st.inode) {
                ctx.errPrint("it is dangerous to operate recursively on '{s}' (same as '/')", .{path});
                return false;
            }
        } else |_| {}
    }

    if (st.kind == .directory) {
        if (opts.recursive) {
            ctx.cwd.deleteTree(ctx.io, path) catch |err| {
                if (opts.force and err == error.FileNotFound) return true;
                ctx.errFile(path, err);
                return false;
            };
            if (opts.verbose) {
                ctx.stdout.print("removed directory '{s}'\n", .{path}) catch return false;
            }
            return true;
        }
        if (opts.empty_dir) {
            ctx.cwd.deleteDir(ctx.io, path) catch |err| {
                ctx.errFile(path, err);
                return false;
            };
            if (opts.verbose) {
                ctx.stdout.print("removed directory '{s}'\n", .{path}) catch return false;
            }
            return true;
        }
        ctx.errFile(path, error.IsDir);
        return false;
    }

    ctx.cwd.deleteFile(ctx.io, path) catch |err| {
        if (opts.force and err == error.FileNotFound) return true;
        ctx.errFile(path, err);
        return false;
    };
    if (opts.verbose) {
        ctx.stdout.print("removed '{s}'\n", .{path}) catch return false;
    }
    return true;
}

test "rm removes files, trees with -r, and ignores missing with -f" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(std.testing.io, "dir/sub");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dir/sub/f.txt", .data = "hi" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "single.txt", .data = "ok" });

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
        .prog_name = "rm",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{"single.txt"}));
    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "-rf", "dir", "nonexistent" }));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "dir", .{}));

    // Safety refusals: ., .., /, ///, sub/., sub/..
    try std.testing.expectEqual(@as(u8, 1), run(&ctx, &.{ "-rf", "." }));
    try std.testing.expectEqual(@as(u8, 1), run(&ctx, &.{ "-rf", ".." }));
    try std.testing.expectEqual(@as(u8, 1), run(&ctx, &.{ "-rf", "/" }));
    try std.testing.expectEqual(@as(u8, 1), run(&ctx, &.{ "-rf", "///" }));
    try std.testing.expectEqual(@as(u8, 1), run(&ctx, &.{ "-rf", "sub/." }));
    try std.testing.expectEqual(@as(u8, 1), run(&ctx, &.{ "-rf", "sub/.." }));
}
