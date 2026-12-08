const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "touch",
    .summary = "change file timestamps",
    .run = run,
};

const help_text =
    \\Usage: touch [OPTION]... FILE...
    \\Update the access and modification times of each FILE to the current time.
    \\A FILE argument that does not exist is created empty, unless -c is supplied.
    \\
    \\  -a                     change only the access time
    \\  -c, --no-create        do not create any files
    \\  -m                     change only the modification time
    \\  -r, --reference=FILE   use this file's times instead of current time
    \\      --help             display this help and exit
    \\      --version          output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'a' },
    .{ .short = 'c', .long = "no-create" },
    .{ .short = 'm' },
    .{ .short = 'r', .long = "reference", .has_arg = .required },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var change_atime = false;
    var change_mtime = false;
    var no_create = false;
    var ref_path: ?[]const u8 = null;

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
                        ctx.stdout.print("touch (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'a' => change_atime = true,
                    'c' => no_create = true,
                    'm' => change_mtime = true,
                    'r' => ref_path = m.value.?,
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
        ctx.errPrint("missing file operand", .{});
        return 1;
    }

    if (!change_atime and !change_mtime) {
        change_atime = true;
        change_mtime = true;
    }

    var ref_atime: std.Io.File.SetTimestamp = .now;
    var ref_mtime: std.Io.File.SetTimestamp = .now;

    if (ref_path) |rp| {
        const st = ctx.cwd.statFile(ctx.io, rp, .{}) catch |err| {
            ctx.errFile(rp, err);
            return 1;
        };
        ref_atime = if (st.atime) |at| .{ .new = at } else .now;
        ref_mtime = .{ .new = st.mtime };
    }

    const ts_opts: std.Io.File.SetTimestampsOptions = .{
        .access_timestamp = if (change_atime) ref_atime else .unchanged,
        .modify_timestamp = if (change_mtime) ref_mtime else .unchanged,
    };

    var status: u8 = 0;
    for (files.items) |path| {
        var file = ctx.cwd.openFile(ctx.io, path, .{ .mode = .read_write }) catch |err| switch (err) {
            error.FileNotFound => blk: {
                if (no_create) continue;
                break :blk ctx.cwd.createFile(ctx.io, path, .{ .truncate = false }) catch |cerr| {
                    ctx.errFile(path, cerr);
                    status = 1;
                    continue;
                };
            },
            error.IsDir => {
                // On POSIX, directories can be opened read-only to update timestamps.
                var dir = ctx.cwd.openDir(ctx.io, path, .{}) catch |derr| {
                    ctx.errFile(path, derr);
                    status = 1;
                    continue;
                };
                defer dir.close(ctx.io);
                const dir_file: std.Io.File = .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
                dir_file.setTimestamps(ctx.io, ts_opts) catch |terr| {
                    ctx.errFile(path, terr);
                    status = 1;
                };
                continue;
            },
            else => {
                ctx.errFile(path, err);
                status = 1;
                continue;
            },
        };
        defer file.close(ctx.io);

        file.setTimestamps(ctx.io, ts_opts) catch |err| {
            ctx.errFile(path, err);
            status = 1;
        };
    }

    return status;
}

test "touch creates file and respects -c" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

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
        .prog_name = "touch",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "-c", "missing.txt" }));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(std.testing.io, "missing.txt", .{}));

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{"created.txt"}));
    const st = try tmp.dir.statFile(std.testing.io, "created.txt", .{});
    try std.testing.expectEqual(@as(u64, 0), st.size);
}
