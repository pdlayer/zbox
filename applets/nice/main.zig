const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "nice",
    .summary = "run a program with modified scheduling priority",
    .run = run,
};

const help_text =
    \\Usage: nice [OPTION] [COMMAND [ARG]...]
    \\Run COMMAND with an adjusted niceness. With no COMMAND, print current niceness.
    \\
    \\  -n, --adjustment=N   add integer N to the niceness (default 10)
    \\      --help           display this help and exit
    \\      --version        output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'n', .long = "adjustment", .has_arg = .required },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var adj: i32 = 10;
    var first_pos: ?[]const u8 = null;

    var parser = args_mod.Parser.init(&options, args, .{ .stop_at_first_positional = true });
    while (parser.next()) |item| {
        switch (item) {
            .opt => |m| {
                if (m.opt.long) |long| {
                    if (std.mem.eql(u8, long, "help")) {
                        ctx.stdout.writeAll(help_text) catch return 125;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "version")) {
                        ctx.stdout.print("nice (zbox) {s}\n", .{build_options.version}) catch return 125;
                        return 0;
                    }
                }
                if (m.opt.short == 'n') {
                    adj = std.fmt.parseInt(i32, m.value.?, 10) catch {
                        ctx.errPrint("invalid adjustment '{s}'", .{m.value.?});
                        return 125;
                    };
                }
            },
            .positional => |p| {
                first_pos = p;
                break;
            },
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 125;
            },
        }
    }

    const cur_prio = getCurrentPriority();
    if (first_pos == null) {
        ctx.stdout.print("{d}\n", .{cur_prio}) catch return 125;
        return 0;
    }

    const new_prio = std.math.clamp(cur_prio + adj, -20, 19);
    setCurrentPriority(new_prio);

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(ctx.allocator);
    argv.append(ctx.allocator, first_pos.?) catch return 125;
    argv.appendSlice(ctx.allocator, parser.rest()) catch return 125;

    var child = std.process.spawn(ctx.io, .{
        .argv = argv.items,
        .cwd = .{ .dir = ctx.cwd },
        .environ_map = ctx.environ_map,
    }) catch |err| {
        ctx.errFile(argv.items[0], err);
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

fn getCurrentPriority() i32 {
    if (builtin.os.tag == .linux) {
        // Linux getpriority syscall returns 20 - nice (in range 1..40).
        const rc = std.os.linux.syscall2(.getpriority, 0, 0);
        if (std.posix.errno(rc) != .SUCCESS) return 0;
        return 20 - @as(i32, @intCast(rc));
    }
    return 0;
}

fn setCurrentPriority(prio: i32) void {
    if (builtin.os.tag == .linux) {
        const p_usize: usize = @bitCast(@as(isize, prio));
        _ = std.os.linux.syscall3(.setpriority, 0, 0, p_usize);
    }
}
