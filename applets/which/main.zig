const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "which",
    .summary = "locate a command in PATH",
    .run = run,
};

const help_text =
    \\Usage: which [-a] COMMAND...
    \\Locate executable COMMAND(s) in PATH.
    \\
    \\  -a         print all matching pathnames of each argument
    \\      --help     display this help and exit
    \\      --version  output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'a' },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var all = false;
    var cmds: std.ArrayList([]const u8) = .empty;
    defer cmds.deinit(ctx.allocator);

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
                        ctx.stdout.print("which (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short == 'a') all = true;
            },
            .positional => |p| cmds.append(ctx.allocator, p) catch return 1,
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 1;
            },
        }
    }

    if (cmds.items.len == 0) return 1;

    const path_env = ctx.getEnv("PATH") orelse "/usr/bin:/bin";
    var status: u8 = 0;

    for (cmds.items) |cmd| {
        if (std.mem.indexOfScalar(u8, cmd, '/') != null) {
            if (isExecFile(ctx, cmd)) {
                ctx.stdout.print("{s}\n", .{cmd}) catch return 1;
            } else {
                status = 1;
            }
            continue;
        }

        var found = false;
        var it = std.mem.splitScalar(u8, path_env, ':');
        while (it.next()) |dir_raw| {
            const dir = if (dir_raw.len == 0) "." else dir_raw;
            const full = std.fs.path.join(ctx.allocator, &.{ dir, cmd }) catch return 1;
            defer ctx.allocator.free(full);

            if (isExecFile(ctx, full)) {
                ctx.stdout.print("{s}\n", .{full}) catch return 1;
                found = true;
                if (!all) break;
            }
        }
        if (!found) status = 1;
    }

    return status;
}

fn isExecFile(ctx: *Context, path: []const u8) bool {
    const st = ctx.cwd.statFile(ctx.io, path, .{}) catch return false;
    if (st.kind != .file) return false;

    var buf: [std.posix.PATH_MAX]u8 = undefined;
    if (path.len >= buf.len) return false;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    const z: [*:0]const u8 = buf[0..path.len :0];
    const rc = if (builtin.os.tag == .linux)
        std.os.linux.faccessat(ctx.cwd.handle, z, std.posix.X_OK, 0)
    else
        std.posix.system.faccessat(ctx.cwd.handle, z, @intCast(std.posix.X_OK), 0);
    return std.posix.errno(rc) == .SUCCESS;
}
