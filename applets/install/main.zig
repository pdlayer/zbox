const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "install",
    .summary = "copy files and set attributes",
    .run = run,
};

const help_text =
    \\Usage: install [OPTION]... SOURCE DEST
    \\  or:  install [OPTION]... SOURCE... DIRECTORY
    \\  or:  install -d [OPTION]... DIRECTORY...
    \\Copy files and set permissions.
    \\
    \\  -d, --directory          treat all arguments as directory names; create all components
    \\  -D                       create all leading components of DEST except the last
    \\  -m, --mode=MODE          set permission mode (octal, default 0755)
    \\  -p, --preserve-timestamps  apply access/modification times of SOURCE to DEST
    \\  -t, --target-directory=DIR copy all SOURCE arguments into DIR
    \\  -v, --verbose            print the name of each directory/file as it is created
    \\  -s, --strip              (ignored)
    \\      --help               display this help and exit
    \\      --version            output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'd', .long = "directory" },
    .{ .short = 'D' },
    .{ .short = 'm', .long = "mode", .has_arg = .required },
    .{ .short = 'p', .long = "preserve-timestamps" },
    .{ .short = 't', .long = "target-directory", .has_arg = .required },
    .{ .short = 'v', .long = "verbose" },
    .{ .short = 's', .long = "strip" },
    .{ .short = 'c' }, // ignored historical flag
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var dir_mode = false;
    var create_leading = false;
    var mode: u32 = 0o755;
    var preserve = false;
    var target_dir: ?[]const u8 = null;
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
                        ctx.stdout.print("install (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'd' => dir_mode = true,
                    'D' => create_leading = true,
                    'm' => {
                        mode = std.fmt.parseInt(u32, m.value.?, 8) catch {
                            ctx.errPrint("invalid mode '{s}'", .{m.value.?});
                            return 1;
                        };
                    },
                    'p' => preserve = true,
                    't' => target_dir = m.value.?,
                    'v' => verbose = true,
                    's', 'c' => {},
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

    var status: u8 = 0;

    if (dir_mode) {
        for (pos.items) |d| {
            ctx.cwd.createDirPath(ctx.io, d) catch |err| {
                ctx.errFile(d, err);
                status = 1;
                continue;
            };
            chmodAt(ctx.cwd.handle, d, mode) catch {};
            if (verbose) ctx.stdout.print("install: creating directory '{s}'\n", .{d}) catch return 1;
        }
        return status;
    }

    if (target_dir) |tdir| {
        if (create_leading) {
            ctx.cwd.createDirPath(ctx.io, tdir) catch |err| {
                ctx.errFile(tdir, err);
                return 1;
            };
        }
        for (pos.items) |src| {
            const dst = std.fs.path.join(ctx.allocator, &.{ tdir, std.fs.path.basename(src) }) catch return 1;
            defer ctx.allocator.free(dst);
            if (!installOne(ctx, src, dst, mode, preserve, verbose)) status = 1;
        }
        return status;
    }

    if (pos.items.len < 2) {
        ctx.errPrint("missing destination file operand", .{});
        return 1;
    }

    const last = pos.items[pos.items.len - 1];
    const dest_is_dir = blk: {
        const st = ctx.cwd.statFile(ctx.io, last, .{}) catch break :blk false;
        break :blk st.kind == .directory;
    };

    if (pos.items.len > 2 and !dest_is_dir) {
        ctx.errPrint("target '{s}' is not a directory", .{last});
        return 1;
    }

    if (dest_is_dir) {
        for (pos.items[0 .. pos.items.len - 1]) |src| {
            const dst = std.fs.path.join(ctx.allocator, &.{ last, std.fs.path.basename(src) }) catch return 1;
            defer ctx.allocator.free(dst);
            if (!installOne(ctx, src, dst, mode, preserve, verbose)) status = 1;
        }
        return status;
    }

    if (create_leading) {
        if (std.fs.path.dirname(last)) |parent| {
            ctx.cwd.createDirPath(ctx.io, parent) catch |err| {
                ctx.errFile(parent, err);
                return 1;
            };
        }
    }

    return if (installOne(ctx, pos.items[0], last, mode, preserve, verbose)) 0 else 1;
}

fn installOne(ctx: *Context, src: []const u8, dst: []const u8, mode: u32, preserve: bool, verbose: bool) bool {
    const st = ctx.cwd.statFile(ctx.io, src, .{}) catch |err| {
        ctx.errFile(src, err);
        return false;
    };
    var src_file = ctx.cwd.openFile(ctx.io, src, .{}) catch |err| {
        ctx.errFile(src, err);
        return false;
    };
    defer src_file.close(ctx.io);

    // Unlink existing destination before creating fresh file (install semantics).
    ctx.cwd.deleteFile(ctx.io, dst) catch {};

    var dst_file = ctx.cwd.createFile(ctx.io, dst, .{ .truncate = true }) catch |err| {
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

    chmodAt(ctx.cwd.handle, dst, mode) catch |err| {
        ctx.errFile(dst, err);
        return false;
    };

    if (preserve) {
        dst_file.setTimestamps(ctx.io, .{
            .access_timestamp = if (st.atime) |at| .{ .new = at } else .unchanged,
            .modify_timestamp = .{ .new = st.mtime },
        }) catch {};
    }

    if (verbose) {
        ctx.stdout.print("'{s}' -> '{s}'\n", .{ src, dst }) catch return false;
    }
    return true;
}

fn chmodAt(dir_fd: std.posix.fd_t, path: []const u8, mode: u32) !void {
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    if (path.len >= buf.len) return error.NameTooLong;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    const z: [*:0]const u8 = buf[0..path.len :0];
    const rc = if (builtin.os.tag == .linux)
        std.os.linux.fchmodat(dir_fd, z, mode)
    else
        std.posix.system.fchmodat(dir_fd, z, @intCast(mode), 0);
    if (std.posix.errno(rc) != .SUCCESS) return error.AccessDenied;
}

test "install -Dm644 creates parent dirs and sets mode" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src.txt", .data = "hello" });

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
        .prog_name = "install",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "-D", "-m", "644", "src.txt", "a/b/dst.txt" }));
    const st = try tmp.dir.statFile(std.testing.io, "a/b/dst.txt", .{});
    try std.testing.expectEqual(@as(u32, 0o644), @backingInt(st.permissions) & 0o777);
}
