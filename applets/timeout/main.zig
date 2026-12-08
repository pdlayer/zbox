const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");
const sleep_mod = @import("../sleep/main.zig");
const kill_mod = @import("../kill/main.zig");

pub const applet: Applet = .{
    .name = "timeout",
    .summary = "run a command with a time limit",
    .run = run,
};

const help_text =
    \\Usage: timeout [OPTION] DURATION COMMAND [ARG]...
    \\Start COMMAND, and kill it if still running after DURATION.
    \\
    \\  -k, --kill-after=DURATION  also send a KILL signal if COMMAND is still
    \\                             running this long after the initial signal
    \\  -s, --signal=SIGNAL        specify the signal to be sent on timeout (default: TERM)
    \\      --preserve-status      exit with the same status as COMMAND, even when it times out
    \\      --help                 display this help and exit
    \\      --version              output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'k', .long = "kill-after", .has_arg = .required },
    .{ .short = 's', .long = "signal", .has_arg = .required },
    .{ .long = "preserve-status" },
    .{ .long = "help" },
    .{ .long = "version" },
};

const WatchdogCtx = struct {
    io: std.Io,
    pid: std.posix.pid_t,
    timeout_ns: u64,
    kill_after_ns: ?u64,
    sig: std.posix.SIG,
    done: std.atomic.Value(bool),
    timed_out: std.atomic.Value(bool),
};

fn watchdogFn(w: *WatchdogCtx) void {
    sleepCheckingDone(w.io, w.timeout_ns, &w.done);
    if (w.done.load(.acquire)) return;

    w.timed_out.store(true, .release);
    std.posix.kill(w.pid, w.sig) catch return;

    if (w.kill_after_ns) |kns| {
        sleepCheckingDone(w.io, kns, &w.done);
        if (!w.done.load(.acquire)) {
            std.posix.kill(w.pid, .KILL) catch {};
        }
    }
}

fn sleepCheckingDone(io: std.Io, total_ns: u64, done: *const std.atomic.Value(bool)) void {
    const step_ns: u64 = 10 * std.time.ns_per_ms;
    var elapsed: u64 = 0;
    while (elapsed < total_ns) {
        if (done.load(.acquire)) return;
        const rem = total_ns - elapsed;
        const chunk = @min(rem, step_ns);
        io.sleep(.fromNanoseconds(@intCast(chunk)), .awake) catch return;
        elapsed += chunk;
    }
}

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var sig_num: u8 = @backingInt(std.posix.SIG.TERM);
    var kill_after_sec: ?f64 = null;
    var preserve_status = false;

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
                        ctx.stdout.print("timeout (zbox) {s}\n", .{build_options.version}) catch return 125;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "preserve-status")) {
                        preserve_status = true;
                        continue;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    's' => {
                        sig_num = kill_mod.parseSignal(m.value.?) orelse {
                            ctx.errPrint("invalid signal '{s}'", .{m.value.?});
                            return 125;
                        };
                    },
                    'k' => {
                        kill_after_sec = sleep_mod.parseDuration(m.value.?) orelse {
                            ctx.errPrint("invalid time interval '{s}'", .{m.value.?});
                            return 125;
                        };
                    },
                    else => {},
                };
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

    const dur_str = first_pos orelse {
        ctx.errPrint("missing operand", .{});
        return 125;
    };
    const rest = parser.rest();
    if (rest.len == 0) {
        ctx.errPrint("missing command", .{});
        return 125;
    }

    const dur_sec = sleep_mod.parseDuration(dur_str) orelse {
        ctx.errPrint("invalid time interval '{s}'", .{dur_str});
        return 125;
    };

    var child = std.process.spawn(ctx.io, .{
        .argv = rest,
        .cwd = .{ .dir = ctx.cwd },
        .environ_map = ctx.environ_map,
    }) catch |err| {
        ctx.errFile(rest[0], err);
        return switch (err) {
            error.FileNotFound => 127,
            else => 126,
        };
    };

    var wd: WatchdogCtx = .{
        .io = ctx.io,
        .pid = child.id.?,
        .timeout_ns = @intFromFloat(@min(dur_sec * @as(f64, std.time.ns_per_s), @as(f64, @floatFromInt(std.math.maxInt(u64))))),
        .kill_after_ns = if (kill_after_sec) |ks| @intFromFloat(@min(ks * @as(f64, std.time.ns_per_s), @as(f64, @floatFromInt(std.math.maxInt(u64))))) else null,
        .sig = @fromBackingInt(@intCast(sig_num)),
        .done = .init(false),
        .timed_out = .init(false),
    };

    const thread: ?std.Thread = if (dur_sec > 0.0)
        std.Thread.spawn(.{}, watchdogFn, .{&wd}) catch null
    else
        null;

    const term = child.wait(ctx.io) catch {
        wd.done.store(true, .release);
        if (thread) |t| t.join();
        return 125;
    };

    wd.done.store(true, .release);
    if (thread) |t| t.join();

    if (wd.timed_out.load(.acquire) and !preserve_status) {
        return 124;
    }

    return switch (term) {
        .exited => |c| c,
        .signal => |s| @truncate(128 +% @backingInt(s)),
        else => 125,
    };
}
