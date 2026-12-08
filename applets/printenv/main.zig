const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "printenv",
    .summary = "print all or part of environment",
    .run = run,
};

const help_text =
    \\Usage: printenv [OPTION]... [VARIABLE]...
    \\Print the values of the specified environment VARIABLE(s).
    \\If no VARIABLE is specified, print name and value pairs for them all.
    \\
    \\  -0, --null     end each output line with NUL, not newline
    \\      --help     display this help and exit
    \\      --version  output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = '0', .long = "null" },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var zero = false;
    var vars: std.ArrayList([]const u8) = .empty;
    defer vars.deinit(ctx.allocator);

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
                        ctx.stdout.print("printenv (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short == '0') zero = true;
            },
            .positional => |p| vars.append(ctx.allocator, p) catch return 1,
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 2;
            },
        }
    }

    const delim: u8 = if (zero) 0 else '\n';
    const env_map = ctx.environ_map orelse {
        return if (vars.items.len == 0) 0 else 1;
    };

    if (vars.items.len == 0) {
        var it = env_map.iterator();
        while (it.next()) |entry| {
            ctx.stdout.print("{s}={s}", .{ entry.key_ptr.*, entry.value_ptr.* }) catch return 1;
            ctx.stdout.writeByte(delim) catch return 1;
        }
        return 0;
    }

    var status: u8 = 0;
    for (vars.items) |name| {
        if (env_map.get(name)) |val| {
            ctx.stdout.writeAll(val) catch return 1;
            ctx.stdout.writeByte(delim) catch return 1;
        } else {
            status = 1;
        }
    }
    return status;
}

test "printenv prints specific variables and returns 1 when missing" {
    var env_map: std.process.Environ.Map = .init(std.testing.allocator);
    defer env_map.deinit();
    try env_map.put("FOO", "bar");

    var in_r: std.Io.Reader = .fixed("");
    var out_w: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out_w.deinit();
    var err_w: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err_w.deinit();

    var ctx: Context = .{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .environ_map = &env_map,
        .cwd = std.Io.Dir.cwd(),
        .stdin = &in_r,
        .stdout = &out_w.writer,
        .stderr = &err_w.writer,
        .prog_name = "printenv",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{"FOO"}));
    try std.testing.expectEqualStrings("bar\n", out_w.written());
    try std.testing.expectEqual(@as(u8, 1), run(&ctx, &.{"MISSING"}));
}
