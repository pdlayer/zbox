const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;

pub const applet: Applet = .{
    .name = "chroot",
    .summary = "run command or interactive shell with special root directory",
    .run = run,
};

const help_text =
    \\Usage: chroot NEWROOT [COMMAND [ARG]...]
    \\Run COMMAND with root directory set to NEWROOT.
    \\
;

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    if (args.len == 0) {
        ctx.errPrint("missing operand", .{});
        return 125;
    }
    if (args.len == 1) {
        if (std.mem.eql(u8, args[0], "--help")) {
            ctx.stdout.writeAll(help_text) catch return 125;
            return 0;
        }
        if (std.mem.eql(u8, args[0], "--version")) {
            ctx.stdout.print("chroot (zbox) {s}\n", .{build_options.version}) catch return 125;
            return 0;
        }
    }

    const newroot = args[0];
    var path_buf: [std.posix.PATH_MAX]u8 = undefined;
    if (newroot.len >= path_buf.len) {
        ctx.errFile(newroot, error.NameTooLong);
        return 125;
    }
    @memcpy(path_buf[0..newroot.len], newroot);
    path_buf[newroot.len] = 0;

    if (builtin.os.tag == .linux) {
        const rc = std.os.linux.syscall1(.chroot, @intFromPtr(&path_buf));
        if (std.posix.errno(rc) != .SUCCESS) {
            ctx.errFile(newroot, error.PermissionDenied);
            return 125;
        }
        const root_z = "/";
        _ = std.os.linux.syscall1(.chdir, @intFromPtr(root_z.ptr));
    } else {
        ctx.errPrint("chroot unsupported on this OS", .{});
        return 125;
    }

    const default_shell = ctx.getEnv("SHELL") orelse "/bin/sh";
    const default_cmd = [_][]const u8{ default_shell, "-i" };
    const cmd: []const []const u8 = if (args.len > 1) args[1..] else &default_cmd;

    var child = std.process.spawn(ctx.io, .{
        .argv = cmd,
        .environ_map = ctx.environ_map,
    }) catch |err| {
        ctx.errFile(cmd[0], err);
        return switch (err) {
            error.FileNotFound => 127,
            else => 126,
        };
    };

    const term = child.wait(ctx.io) catch return 125;
    return switch (term) {
        .exited => |c| c,
        .signal => |s| @truncate(128 +% @backingInt(s)),
        else => 125,
    };
}
