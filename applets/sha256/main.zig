const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const hashsum = @import("../../hashsum.zig");

pub const applet: Applet = .{
    .name = "sha256",
    .summary = "calculate SHA256 message digest (BSD-style)",
    .run = run,
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    return hashsum.runHash(ctx, args, .sha256, .bsd);
}
