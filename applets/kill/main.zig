const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;

pub const applet: Applet = .{
    .name = "kill",
    .summary = "send a signal to a process",
    .run = run,
};

const help_text =
    \\Usage: kill [-s SIGNAL | -SIGNAL] PID...
    \\  or:  kill -l [SIGNAL]
    \\Send signals to processes, or list signals.
    \\
    \\  -s, --signal=SIG   specify the signal to be sent (default: TERM)
    \\  -n SIGNUM          specify the signal number to be sent
    \\  -l, --list [SIG]   list signal names, or convert a signal name/number
    \\      --help         display this help and exit
    \\      --version      output version information and exit
    \\
;

const SigEntry = struct {
    name: []const u8,
    sig: std.posix.SIG,
};

const signal_table = [_]SigEntry{
    .{ .name = "HUP", .sig = .HUP },
    .{ .name = "INT", .sig = .INT },
    .{ .name = "QUIT", .sig = .QUIT },
    .{ .name = "ILL", .sig = .ILL },
    .{ .name = "TRAP", .sig = .TRAP },
    .{ .name = "ABRT", .sig = .ABRT },
    .{ .name = "BUS", .sig = .BUS },
    .{ .name = "FPE", .sig = .FPE },
    .{ .name = "KILL", .sig = .KILL },
    .{ .name = "USR1", .sig = .USR1 },
    .{ .name = "SEGV", .sig = .SEGV },
    .{ .name = "USR2", .sig = .USR2 },
    .{ .name = "PIPE", .sig = .PIPE },
    .{ .name = "ALRM", .sig = .ALRM },
    .{ .name = "TERM", .sig = .TERM },
    .{ .name = "CHLD", .sig = .CHLD },
    .{ .name = "CONT", .sig = .CONT },
    .{ .name = "STOP", .sig = .STOP },
    .{ .name = "TSTP", .sig = .TSTP },
    .{ .name = "TTIN", .sig = .TTIN },
    .{ .name = "TTOU", .sig = .TTOU },
    .{ .name = "URG", .sig = .URG },
    .{ .name = "XCPU", .sig = .XCPU },
    .{ .name = "XFSZ", .sig = .XFSZ },
    .{ .name = "VTALRM", .sig = .VTALRM },
    .{ .name = "PROF", .sig = .PROF },
    .{ .name = "WINCH", .sig = .WINCH },
    .{ .name = "SYS", .sig = .SYS },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    if (args.len == 0) {
        ctx.errPrint("not enough arguments", .{});
        return 1;
    }

    var sig_num: u8 = @backingInt(std.posix.SIG.TERM);
    var pids: std.ArrayList([]const u8) = .empty;
    defer pids.deinit(ctx.allocator);

    var i: usize = 0;
    var opts_done = false;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!opts_done and std.mem.eql(u8, arg, "--")) {
            opts_done = true;
            continue;
        }
        if (!opts_done and arg.len >= 2 and arg[0] == '-') {
            if (std.mem.eql(u8, arg, "--help")) {
                ctx.stdout.writeAll(help_text) catch return 1;
                return 0;
            }
            if (std.mem.eql(u8, arg, "--version")) {
                ctx.stdout.print("kill (zbox) {s}\n", .{build_options.version}) catch return 1;
                return 0;
            }
            if (std.mem.eql(u8, arg, "-l") or std.mem.eql(u8, arg, "--list")) {
                return handleList(ctx, args[i + 1 ..]);
            }
            if (std.mem.eql(u8, arg, "-s") or std.mem.eql(u8, arg, "-n") or std.mem.eql(u8, arg, "--signal")) {
                if (i + 1 >= args.len) {
                    ctx.errPrint("option requires an argument -- '{s}'", .{arg});
                    return 1;
                }
                i += 1;
                sig_num = parseSignal(args[i]) orelse {
                    ctx.errPrint("invalid signal specification: '{s}'", .{args[i]});
                    return 1;
                };
                continue;
            }
            if (std.mem.startsWith(u8, arg, "--signal=")) {
                const raw = arg["--signal=".len..];
                sig_num = parseSignal(raw) orelse {
                    ctx.errPrint("invalid signal specification: '{s}'", .{raw});
                    return 1;
                };
                continue;
            }
            // Shorthand -KILL, -TERM, -9, etc.
            if (pids.items.len == 0) {
                if (parseSignal(arg[1..])) |s| {
                    sig_num = s;
                    continue;
                }
            }
        }
        pids.append(ctx.allocator, arg) catch return 1;
    }

    if (pids.items.len == 0) {
        ctx.errPrint("not enough arguments", .{});
        return 1;
    }

    var status: u8 = 0;
    for (pids.items) |pid_str| {
        const pid = std.fmt.parseInt(std.posix.pid_t, pid_str, 10) catch {
            ctx.errPrint("invalid pid: '{s}'", .{pid_str});
            status = 1;
            continue;
        };
        std.posix.kill(pid, @fromBackingInt(@intCast(sig_num))) catch |err| {
            ctx.errFile(pid_str, err);
            status = 1;
        };
    }

    return status;
}

fn handleList(ctx: *Context, rest: []const []const u8) u8 {
    if (rest.len == 0) {
        for (signal_table, 0..) |entry, idx| {
            if (idx > 0) ctx.stdout.writeByte(' ') catch return 1;
            ctx.stdout.writeAll(entry.name) catch return 1;
        }
        ctx.stdout.writeByte('\n') catch return 1;
        return 0;
    }

    var status: u8 = 0;
    for (rest) |spec| {
        if (std.fmt.parseInt(u32, spec, 10)) |num| {
            const sig_val: u32 = if (num > 128) num - 128 else num;
            var found = false;
            for (signal_table) |entry| {
                if (@backingInt(entry.sig) == sig_val) {
                    ctx.stdout.print("{s}\n", .{entry.name}) catch return 1;
                    found = true;
                    break;
                }
            }
            if (!found) {
                ctx.errPrint("invalid signal number: '{s}'", .{spec});
                status = 1;
            }
        } else |_| {
            if (parseSignal(spec)) |num| {
                ctx.stdout.print("{d}\n", .{num}) catch return 1;
            } else {
                ctx.errPrint("invalid signal name: '{s}'", .{spec});
                status = 1;
            }
        }
    }
    return status;
}

pub fn parseSignal(raw: []const u8) ?u8 {
    if (raw.len == 0) return null;
    if (std.fmt.parseInt(u8, raw, 10)) |n| {
        if (n <= 64) return n;
        return null;
    } else |_| {}

    const trimmed = if (raw.len > 3 and std.ascii.eqlIgnoreCase(raw[0..3], "SIG"))
        raw[3..]
    else
        raw;

    for (signal_table) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.name, trimmed)) {
            return @intCast(@backingInt(entry.sig));
        }
    }
    return null;
}

test "kill parses signal names, numbers, and -l" {
    try std.testing.expectEqual(@as(?u8, 9), parseSignal("KILL"));
    try std.testing.expectEqual(@as(?u8, 9), parseSignal("sigkill"));
    try std.testing.expectEqual(@as(?u8, 15), parseSignal("15"));
    try std.testing.expectEqual(@as(?u8, null), parseSignal("BOGUS"));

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
        .prog_name = "kill",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "-l", "9" }));
    try std.testing.expectEqualStrings("KILL\n", out_w.written());
}
