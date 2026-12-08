const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;

pub const applet: Applet = .{
    .name = "arch",
    .summary = "print machine hardware name (same as uname -m)",
    .run = run,
};

const help_text =
    \\Usage: arch [OPTION]...
    \\Print machine architecture.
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
            ctx.stdout.print("arch (zbox) {s}\n", .{build_options.version}) catch return 1;
            return 0;
        }
    }
    if (args.len > 0) {
        ctx.errPrint("extra operand '{s}'", .{args[0]});
        return 1;
    }
    const u = std.posix.uname();
    ctx.stdout.print("{s}\n", .{std.mem.sliceTo(&u.machine, 0)}) catch return 1;
    return 0;
}
