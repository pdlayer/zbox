const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "nproc",
    .summary = "print the number of processing units available",
    .run = run,
};

const help_text =
    \\Usage: nproc [OPTION]...
    \\Print the number of processing units available to the current process.
    \\
    \\      --all       print the number of installed processors
    \\      --ignore=N  if possible, exclude N processing units
    \\      --help      display this help and exit
    \\      --version   output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .long = "all" },
    .{ .long = "ignore", .has_arg = .required },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var ignore: usize = 0;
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
                        ctx.stdout.print("nproc (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "ignore")) {
                        ignore = std.fmt.parseInt(usize, m.value.?, 10) catch {
                            ctx.errPrint("invalid number: '{s}'", .{m.value.?});
                            return 1;
                        };
                    }
                }
            },
            .positional => |p| {
                ctx.errPrint("extra operand '{s}'", .{p});
                return 1;
            },
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 1;
            },
        }
    }

    const total = std.Thread.getCpuCount() catch 1;
    const result: usize = if (total > ignore) total - ignore else 1;
    ctx.stdout.print("{d}\n", .{result}) catch return 1;
    return 0;
}

test "nproc prints positive CPU count" {
    var in_r: std.Io.Reader = .fixed("");
    var out_w: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out_w.deinit();
    var err_w: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err_w.deinit();

    var ctx: Context = .{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .cwd = std.Io.Dir.cwd(),
        .stdin = &in_r,
        .stdout = &out_w.writer,
        .stderr = &err_w.writer,
        .prog_name = "nproc",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{}));
    const trimmed = std.mem.trimEnd(u8, out_w.written(), "\n");
    const count = try std.fmt.parseInt(usize, trimmed, 10);
    try std.testing.expect(count >= 1);
}
