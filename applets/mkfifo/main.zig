const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "mkfifo",
    .summary = "make FIFOs (named pipes)",
    .run = run,
};

const help_text =
    \\Usage: mkfifo [OPTION]... NAME...
    \\Create named pipes (FIFOs) with the given NAMEs.
    \\
    \\  -m, --mode=MODE   set file permission bits to MODE (octal, default 0666)
    \\      --help        display this help and exit
    \\      --version     output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'm', .long = "mode", .has_arg = .required },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var mode: u32 = 0o666;
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(ctx.allocator);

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
                        ctx.stdout.print("mkfifo (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short == 'm') {
                    mode = std.fmt.parseInt(u32, m.value.?, 8) catch {
                        ctx.errPrint("invalid mode '{s}'", .{m.value.?});
                        return 1;
                    };
                }
            },
            .positional => |p| names.append(ctx.allocator, p) catch return 1,
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 1;
            },
        }
    }

    if (names.items.len == 0) {
        ctx.errPrint("missing operand", .{});
        return 1;
    }

    var status: u8 = 0;
    for (names.items) |path| {
        createFifo(ctx.cwd.handle, path, mode) catch |err| {
            ctx.errFile(path, err);
            status = 1;
        };
    }
    return status;
}

fn createFifo(dir_fd: std.posix.fd_t, path: []const u8, mode: u32) !void {
    var path_buf: [std.posix.PATH_MAX]u8 = undefined;
    if (path.len >= path_buf.len) return error.NameTooLong;
    @memcpy(path_buf[0..path.len], path);
    path_buf[path.len] = 0;
    const path_z: [*:0]const u8 = path_buf[0..path.len :0];

    const full_mode = std.posix.S.IFIFO | (mode & 0o777);
    const rc = if (builtin.os.tag == .linux)
        std.os.linux.mknodat(dir_fd, path_z, full_mode, 0)
    else
        std.posix.system.mkfifoat(dir_fd, path_z, @intCast(mode & 0o777));

    switch (std.posix.errno(rc)) {
        .SUCCESS => return,
        .EXIST => return error.PathAlreadyExists,
        .NOENT => return error.FileNotFound,
        .ACCES => return error.AccessDenied,
        .NOTDIR => return error.NotDir,
        else => return error.InputOutput,
    }
}

test "mkfifo creates named pipe" {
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
        .prog_name = "mkfifo",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{"pipe1"}));
    const st = try tmp.dir.statFile(std.testing.io, "pipe1", .{});
    try std.testing.expectEqual(std.Io.File.Kind.named_pipe, st.kind);
}
