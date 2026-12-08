const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "cp",
    .summary = "copy files and directories",
    .run = run,
};

const help_text =
    \\Usage: cp [OPTION]... SOURCE DEST
    \\  or:  cp [OPTION]... SOURCE... DIRECTORY
    \\Copy SOURCE to DEST, or multiple SOURCE(s) to DIRECTORY.
    \\
    \\  -a, --archive          same as -dR --preserve
    \\  -d                     same as --no-dereference
    \\  -f, --force            if an existing destination file cannot be opened,
    \\                         remove it and try again
    \\  -n, --no-clobber       do not overwrite an existing file
    \\  -p                     preserve mode and timestamps
    \\  -P, --no-dereference   never follow symbolic links in SOURCE
    \\  -r, -R, --recursive    copy directories recursively
    \\  -v, --verbose          explain what is being done
    \\      --help             display this help and exit
    \\      --version          output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'a', .long = "archive" },
    .{ .short = 'd' },
    .{ .short = 'f', .long = "force" },
    .{ .short = 'n', .long = "no-clobber" },
    .{ .short = 'p' },
    .{ .short = 'P', .long = "no-dereference" },
    .{ .short = 'r', .long = "recursive" },
    .{ .short = 'R' },
    .{ .short = 'v', .long = "verbose" },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub const CpOpts = struct {
    recursive: bool = false,
    force: bool = false,
    no_clobber: bool = false,
    preserve: bool = false,
    no_deref: bool = false,
    verbose: bool = false,
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var opts: CpOpts = .{};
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
                        ctx.stdout.print("cp (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'a' => {
                        opts.recursive = true;
                        opts.no_deref = true;
                        opts.preserve = true;
                    },
                    'd', 'P' => opts.no_deref = true,
                    'f' => opts.force = true,
                    'n' => opts.no_clobber = true,
                    'p' => opts.preserve = true,
                    'r', 'R' => opts.recursive = true,
                    'v' => opts.verbose = true,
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
            if (!copyPath(ctx, src, dst, opts)) status = 1;
        } else {
            if (!copyPath(ctx, src, dest_arg, opts)) status = 1;
        }
    }
    return status;
}

pub fn copyPath(ctx: *Context, src: []const u8, dst: []const u8, opts: CpOpts) bool {
    const st = ctx.cwd.statFile(ctx.io, src, .{ .follow_symlinks = !opts.no_deref }) catch |err| {
        ctx.errFile(src, err);
        return false;
    };

    if (st.kind == .sym_link) {
        if (opts.no_clobber) {
            if (ctx.cwd.statFile(ctx.io, dst, .{ .follow_symlinks = false })) |_| return true else |_| {}
        }
        var link_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const n = ctx.cwd.readLink(ctx.io, src, &link_buf) catch |err| {
            ctx.errFile(src, err);
            return false;
        };
        if (opts.force) {
            ctx.cwd.deleteFile(ctx.io, dst) catch {};
        }
        ctx.cwd.symLink(ctx.io, link_buf[0..n], dst, .{}) catch |err| {
            ctx.errFile(dst, err);
            return false;
        };
        if (opts.verbose) {
            ctx.stdout.print("'{s}' -> '{s}'\n", .{ src, dst }) catch return false;
        }
        return true;
    }

    if (st.kind == .directory) {
        if (!opts.recursive) {
            ctx.errPrint("-r not specified; omitting directory '{s}'", .{src});
            return false;
        }
        ctx.cwd.createDir(ctx.io, dst, if (opts.preserve) st.permissions else .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => {
                ctx.errFile(dst, err);
                return false;
            },
        };
        if (opts.verbose) {
            ctx.stdout.print("'{s}' -> '{s}'\n", .{ src, dst }) catch return false;
        }

        var src_dir = ctx.cwd.openDir(ctx.io, src, .{ .iterate = true }) catch |err| {
            ctx.errFile(src, err);
            return false;
        };
        defer src_dir.close(ctx.io);

        var ok = true;
        var it = src_dir.iterate();
        while (it.next(ctx.io) catch |err| {
            ctx.errFile(src, err);
            return false;
        }) |entry| {
            const child_src = std.fs.path.join(ctx.allocator, &.{ src, entry.name }) catch return false;
            defer ctx.allocator.free(child_src);
            const child_dst = std.fs.path.join(ctx.allocator, &.{ dst, entry.name }) catch return false;
            defer ctx.allocator.free(child_dst);
            if (!copyPath(ctx, child_src, child_dst, opts)) ok = false;
        }
        return ok;
    }

    // Regular file copy.
    if (opts.no_clobber) {
        if (ctx.cwd.statFile(ctx.io, dst, .{ .follow_symlinks = false })) |_| return true else |_| {}
    }

    var src_file = ctx.cwd.openFile(ctx.io, src, .{}) catch |err| {
        ctx.errFile(src, err);
        return false;
    };
    defer src_file.close(ctx.io);

    const perms: std.Io.File.Permissions = if (opts.preserve) st.permissions else .default_file;
    var dst_file = ctx.cwd.createFile(ctx.io, dst, .{ .truncate = true, .permissions = perms }) catch |err| blk: {
        if (opts.force) {
            ctx.cwd.deleteFile(ctx.io, dst) catch {};
            break :blk ctx.cwd.createFile(ctx.io, dst, .{ .truncate = true, .permissions = perms }) catch |err2| {
                ctx.errFile(dst, err2);
                return false;
            };
        }
        ctx.errFile(dst, err);
        return false;
    };
    defer dst_file.close(ctx.io);

    var rbuf: [16 * 1024]u8 = undefined;
    var wbuf: [16 * 1024]u8 = undefined;
    var reader = src_file.reader(ctx.io, &rbuf);
    var writer = dst_file.writer(ctx.io, &wbuf);

    _ = reader.interface.streamRemaining(&writer.interface) catch |err| {
        ctx.errFile(dst, err);
        return false;
    };
    writer.interface.flush() catch |err| {
        ctx.errFile(dst, err);
        return false;
    };

    if (opts.preserve) {
        dst_file.setTimestamps(ctx.io, .{
            .access_timestamp = if (st.atime) |at| .{ .new = at } else .unchanged,
            .modify_timestamp = .{ .new = st.mtime },
        }) catch {};
    }

    if (opts.verbose) {
        ctx.stdout.print("'{s}' -> '{s}'\n", .{ src, dst }) catch return false;
    }
    return true;
}

test "cp copies files and directory trees recursively" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(std.testing.io, "src/sub");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/sub/data.txt", .data = "payload" });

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
        .prog_name = "cp",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "-r", "src", "dst" }));
    var buf: [32]u8 = undefined;
    const got = try tmp.dir.readFile(std.testing.io, "dst/sub/data.txt", &buf);
    try std.testing.expectEqualStrings("payload", got);
}
