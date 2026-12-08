const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");
const pgrep = @import("../pgrep/main.zig");

pub const applet: Applet = .{
    .name = "killall",
    .summary = "kill processes by name",
    .run = run,
};

const options = [_]args_mod.Option{
    .{ .short = 's', .long = "signal", .has_arg = .required },
    .{ .short = 'q', .long = "quiet" },
    .{ .short = 'v', .long = "verbose" },
    .{ .short = 'e', .long = "exact" },
    .{ .short = 'I', .long = "ignore-case" },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var sig: i32 = @intCast(@backingInt(std.posix.SIG.TERM));
    var quiet = false;
    var verbose = false;
    var ignore_case = false;

    var norm_args: std.ArrayList([]const u8) = .empty;
    defer norm_args.deinit(ctx.allocator);
    var arg_i: usize = 0;
    if (args.len > 0 and args[0].len > 1 and args[0][0] == '-' and args[0][1] != '-') {
        if (pgrep.parseSignal(args[0][1..])) |s| {
            sig = s;
            arg_i = 1;
        }
    }
    while (arg_i < args.len) : (arg_i += 1) {
        norm_args.append(ctx.allocator, args[arg_i]) catch return 1;
    }

    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(ctx.allocator);

    var parser = args_mod.Parser.init(&options, norm_args.items, .{});
    while (parser.next()) |item| {
        switch (item) {
            .opt => |m| {
                if (m.opt.long) |long| {
                    if (std.mem.eql(u8, long, "help")) {
                        ctx.stdout.writeAll("Usage: killall [-SIGNAL] [-q] [-v] [-I] NAME...\n") catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "version")) {
                        ctx.stdout.print("killall (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    's' => sig = pgrep.parseSignal(m.value.?) orelse {
                        ctx.errPrint("invalid signal: {s}", .{m.value.?});
                        return 1;
                    },
                    'q' => quiet = true,
                    'v' => verbose = true,
                    'I' => ignore_case = true,
                    'e' => {},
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
    if (names.items.len == 0) {
        ctx.errPrint("missing process name", .{});
        return 1;
    }

    const my_pid: u32 = @intCast(std.os.linux.getpid());
    var proc_dir = std.Io.Dir.openDirAbsolute(ctx.io, "/proc", .{ .iterate = true }) catch |err| {
        ctx.errFile("/proc", err);
        return 1;
    };
    defer proc_dir.close(ctx.io);

    var any_killed = false;
    var it = proc_dir.iterate();
    while (it.next(ctx.io) catch null) |entry| {
        const pid = std.fmt.parseInt(u32, entry.name, 10) catch continue;
        if (pid == my_pid) continue;
        const info = pgrep.readProcInfo(ctx.allocator, ctx.io, pid) orelse continue;
        defer {
            ctx.allocator.free(info.comm);
            ctx.allocator.free(info.cmdline);
        }

        for (names.items) |target| {
            const matched = if (ignore_case)
                std.ascii.eqlIgnoreCase(info.comm, target)
            else
                std.mem.eql(u8, info.comm, target);
            if (matched) {
                const rc = std.os.linux.kill(@intCast(pid), @fromBackingInt(@intCast(@as(u32, @intCast(sig)))));
                if (rc == 0) {
                    any_killed = true;
                    if (verbose) {
                        ctx.stdout.print("Killed {s}({d}) with signal {d}\n", .{ info.comm, pid, sig }) catch {};
                    }
                }
                break;
            }
        }
    }

    if (!any_killed) {
        if (!quiet) ctx.errPrint("{s}: no process found", .{names.items[0]});
        return 1;
    }
    return 0;
}
