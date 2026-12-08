const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "env",
    .summary = "run a program in a modified environment",
    .run = run,
};

const help_text =
    \\Usage: env [OPTION]... [-] [NAME=VALUE]... [COMMAND [ARG]...]
    \\Set each NAME to VALUE in the environment and run COMMAND.
    \\With no COMMAND, print the resulting environment.
    \\
    \\  -i, --ignore-environment  start with an empty environment
    \\  -0, --null                end each output line with NUL, not newline
    \\  -u, --unset=NAME          remove variable from the environment
    \\      --help                display this help and exit
    \\      --version             output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'i', .long = "ignore-environment" },
    .{ .short = '0', .long = "null" },
    .{ .short = 'u', .long = "unset", .has_arg = .required },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var ignore_env = false;
    var zero = false;
    var unsets: std.ArrayList([]const u8) = .empty;
    defer unsets.deinit(ctx.allocator);

    var first_pos: ?[]const u8 = null;
    var parser = args_mod.Parser.init(&options, args, .{ .stop_at_first_positional = true });
    while (parser.next()) |item| {
        switch (item) {
            .opt => |m| {
                if (m.opt.long) |long| {
                    if (std.mem.eql(u8, long, "help")) {
                        ctx.stdout.writeAll(help_text) catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "version")) {
                        ctx.stdout.print("env (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'i' => ignore_env = true,
                    '0' => zero = true,
                    'u' => unsets.append(ctx.allocator, m.value.?) catch return 1,
                    else => {},
                };
            },
            .positional => |p| {
                if (std.mem.eql(u8, p, "-") and first_pos == null) {
                    ignore_env = true;
                    // Continue parsing options/assignments after bare '-'.
                    parser.ended_opts = false;
                    continue;
                }
                first_pos = p;
                break;
            },
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 125;
            },
        }
    }

    var env_map: std.process.Environ.Map = .init(ctx.allocator);
    defer env_map.deinit();

    if (!ignore_env) {
        if (ctx.environ_map) |parent_env| {
            var it = parent_env.iterator();
            while (it.next()) |entry| {
                env_map.put(entry.key_ptr.*, entry.value_ptr.*) catch return 125;
            }
        }
    }

    for (unsets.items) |name| {
        _ = env_map.swapRemove(name);
    }

    var remaining: std.ArrayList([]const u8) = .empty;
    defer remaining.deinit(ctx.allocator);
    if (first_pos) |p| remaining.append(ctx.allocator, p) catch return 125;
    remaining.appendSlice(ctx.allocator, parser.rest()) catch return 125;

    var cmd_idx: usize = 0;
    while (cmd_idx < remaining.items.len) : (cmd_idx += 1) {
        const arg = remaining.items[cmd_idx];
        if (std.mem.indexOfScalar(u8, arg, '=')) |eq| {
            if (eq > 0) {
                env_map.put(arg[0..eq], arg[eq + 1 ..]) catch return 125;
                continue;
            }
        }
        break;
    }

    if (cmd_idx >= remaining.items.len) {
        const delim: u8 = if (zero) 0 else '\n';
        var it = env_map.iterator();
        while (it.next()) |entry| {
            ctx.stdout.print("{s}={s}", .{ entry.key_ptr.*, entry.value_ptr.* }) catch return 1;
            ctx.stdout.writeByte(delim) catch return 1;
        }
        return 0;
    }

    if (zero) {
        ctx.errPrint("cannot specify --null (-0) with command", .{});
        return 125;
    }

    const cmd_argv = remaining.items[cmd_idx..];
    var child = std.process.spawn(ctx.io, .{
        .argv = cmd_argv,
        .cwd = .{ .dir = ctx.cwd },
        .environ_map = &env_map,
    }) catch |err| {
        ctx.errFile(cmd_argv[0], err);
        return switch (err) {
            error.FileNotFound => 127,
            error.AccessDenied, error.PermissionDenied => 126,
            else => 126,
        };
    };

    const term = child.wait(ctx.io) catch return 125;
    return switch (term) {
        .exited => |c| c,
        .signal => |sig| @truncate(128 +% @backingInt(sig)),
        else => 125,
    };
}

test "env -i sets variables and prints clean environment" {
    var parent_env: std.process.Environ.Map = .init(std.testing.allocator);
    defer parent_env.deinit();
    try parent_env.put("SHOULD_NOT_APPEAR", "1");

    var in_r: std.Io.Reader = .fixed("");
    var out_w: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out_w.deinit();
    var err_w: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err_w.deinit();

    var ctx: Context = .{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .environ_map = &parent_env,
        .cwd = std.Io.Dir.cwd(),
        .stdin = &in_r,
        .stdout = &out_w.writer,
        .stderr = &err_w.writer,
        .prog_name = "env",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "-i", "A=1" }));
    try std.testing.expectEqualStrings("A=1\n", out_w.written());
}
