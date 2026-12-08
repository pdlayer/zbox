const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;

pub const applet: Applet = .{
    .name = "sync",
    .summary = "synchronize cached writes to persistent storage",
    .run = run,
};

const help_text =
    \\Usage: sync [OPTION] [FILE]...
    \\Synchronize cached writes to persistent storage.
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
            ctx.stdout.print("sync (zbox) {s}\n", .{build_options.version}) catch return 1;
            return 0;
        }
    }

    if (args.len == 0) {
        if (builtin.os.tag == .linux) {
            _ = std.os.linux.syscall0(.sync);
        } else {
            std.posix.system.sync();
        }
        return 0;
    }

    var status: u8 = 0;
    for (args) |path| {
        var f = ctx.cwd.openFile(ctx.io, path, .{}) catch |err| {
            ctx.errFile(path, err);
            status = 1;
            continue;
        };
        defer f.close(ctx.io);
        f.sync(ctx.io) catch |err| {
            ctx.errFile(path, err);
            status = 1;
        };
    }
    return status;
}
