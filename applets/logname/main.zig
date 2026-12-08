const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const passwd = @import("../../passwd.zig");

pub const applet: Applet = .{
    .name = "logname",
    .summary = "print user's login name",
    .run = run,
};

const help_text =
    \\Usage: logname [OPTION]
    \\Print the name of the current user.
    \\
    \\      --help     display this help and exit
    \\      --version  output version information and exit
    \\
;

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    if (args.len == 1) {
        if (std.mem.eql(u8, args[0], "--help")) {
            ctx.stdout.writeAll(help_text) catch return 1;
            return 0;
        }
        if (std.mem.eql(u8, args[0], "--version")) {
            ctx.stdout.print("logname (zbox) {s}\n", .{build_options.version}) catch return 1;
            return 0;
        }
    }
    if (args.len > 0) {
        ctx.errPrint("extra operand '{s}'", .{args[0]});
        return 1;
    }

    if (ctx.getEnv("LOGNAME")) |ln| {
        if (ln.len > 0) {
            ctx.stdout.print("{s}\n", .{ln}) catch return 1;
            return 0;
        }
    }

    const uid: u32 = if (builtin.os.tag == .linux)
        @intCast(std.os.linux.getuid())
    else
        @intCast(std.posix.system.getuid());

    var cache = passwd.IdCache.init(ctx.allocator);
    defer cache.deinit();
    cache.ensureLoaded(ctx.io);

    const name = cache.userNameExact(uid) orelse {
        ctx.errPrint("no login name", .{});
        return 1;
    };
    ctx.stdout.print("{s}\n", .{name}) catch return 1;
    return 0;
}
