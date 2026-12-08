const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");
const pgrep = @import("../pgrep/main.zig");

pub const applet: Applet = .{
    .name = "pidof",
    .summary = "find the process ID of a running program",
    .run = run,
};

const options = [_]args_mod.Option{
    .{ .short = 's' },
    .{ .short = 'x' },
    .{ .short = 'o', .has_arg = .required },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var single_shot = false;
    var omit_pids: std.ArrayList(u32) = .empty;
    defer omit_pids.deinit(ctx.allocator);
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(ctx.allocator);

    var parser = args_mod.Parser.init(&options, args, .{});
    while (parser.next()) |item| {
        switch (item) {
            .opt => |m| {
                if (m.opt.long) |long| {
                    if (std.mem.eql(u8, long, "help")) {
                        ctx.stdout.writeAll("Usage: pidof [-s] [-x] [-o omitpid] program ...\n") catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "version")) {
                        ctx.stdout.print("pidof (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    's' => single_shot = true,
                    'x' => {},
                    'o' => {
                        if (std.fmt.parseInt(u32, m.value.?, 10)) |p| {
                            omit_pids.append(ctx.allocator, p) catch return 1;
                        } else |_| {}
                    },
                    else => {},
                };
            },
            .positional => |p| names.append(ctx.allocator, p) catch return 1,
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 1;
            },
        }
    }

    if (builtin.os.tag != .linux) {
        ctx.errPrint("/proc is required", .{});
        return 1;
    }
    if (names.items.len == 0) return 1;

    const my_pid: u32 = @intCast(std.os.linux.getpid());
    var proc_dir = std.Io.Dir.openDirAbsolute(ctx.io, "/proc", .{ .iterate = true }) catch |err| {
        ctx.errFile("/proc", err);
        return 1;
    };
    defer proc_dir.close(ctx.io);

    var found: std.ArrayList(u32) = .empty;
    defer found.deinit(ctx.allocator);

    var it = proc_dir.iterate();
    while (it.next(ctx.io) catch null) |entry| {
        const pid = std.fmt.parseInt(u32, entry.name, 10) catch continue;
        if (pid == my_pid) continue;
        var omitted = false;
        for (omit_pids.items) |op| if (op == pid) {
            omitted = true;
            break;
        };
        if (omitted) continue;

        const info = pgrep.readProcInfo(ctx.allocator, ctx.io, pid) orelse continue;
        defer {
            ctx.allocator.free(info.comm);
            ctx.allocator.free(info.cmdline);
        }

        const argv0 = if (std.mem.indexOfScalar(u8, info.cmdline, ' ')) |sp| info.cmdline[0..sp] else info.cmdline;
        const argv0_base = std.fs.path.basename(argv0);

        for (names.items) |target| {
            const target_base = std.fs.path.basename(target);
            if (std.mem.eql(u8, info.comm, target_base) or
                (argv0_base.len > 0 and std.mem.eql(u8, argv0_base, target_base)))
            {
                found.append(ctx.allocator, pid) catch return 1;
                break;
            }
        }
    }

    if (found.items.len == 0) return 1;
    // Standard pidof prints highest PIDs first.
    std.mem.sort(u32, found.items, {}, struct {
        fn gt(_: void, a: u32, b: u32) bool {
            return a > b;
        }
    }.gt);

    const out = if (single_shot) found.items[0..1] else found.items;
    for (out, 0..) |pid, idx| {
        if (idx > 0) ctx.stdout.writeByte(' ') catch return 1;
        ctx.stdout.print("{d}", .{pid}) catch return 1;
    }
    ctx.stdout.writeByte('\n') catch return 1;
    return 0;
}
