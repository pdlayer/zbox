const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;

pub const applet: Applet = .{
    .name = "sleep",
    .summary = "delay for a specified amount of time",
    .run = run,
};

const help_text =
    \\Usage: sleep NUMBER[SUFFIX]...
    \\  or:  sleep OPTION
    \\Pause for NUMBER seconds. SUFFIX may be 's' for seconds (the default),
    \\\'m' for minutes, 'h' for hours or 'd' for days.
    \\
    \\      --help     display this help and exit
    \\      --version  output version information and exit
    \\
;

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    if (args.len == 0) {
        ctx.errPrint("missing operand", .{});
        return 1;
    }
    if (args.len == 1) {
        if (std.mem.eql(u8, args[0], "--help")) {
            ctx.stdout.writeAll(help_text) catch return 1;
            return 0;
        }
        if (std.mem.eql(u8, args[0], "--version")) {
            ctx.stdout.print("sleep (zbox) {s}\n", .{build_options.version}) catch return 1;
            return 0;
        }
    }

    var total_sec: f64 = 0.0;
    for (args) |arg| {
        const secs = parseDuration(arg) orelse {
            ctx.errPrint("invalid time interval '{s}'", .{arg});
            return 1;
        };
        total_sec += secs;
    }

    if (total_sec > 0.0) {
        const ns_f = total_sec * @as(f64, std.time.ns_per_s);
        const ns: i96 = @intFromFloat(@min(ns_f, @as(f64, @floatFromInt(std.math.maxInt(i64)))));
        ctx.io.sleep(.fromNanoseconds(ns), .awake) catch {};
    }
    return 0;
}

pub fn parseDuration(raw: []const u8) ?f64 {
    if (raw.len == 0) return null;
    var num_part = raw;
    var mult: f64 = 1.0;

    const last = raw[raw.len - 1];
    if (last == 's' or last == 'm' or last == 'h' or last == 'd') {
        num_part = raw[0 .. raw.len - 1];
        mult = switch (last) {
            's' => 1.0,
            'm' => 60.0,
            'h' => 3600.0,
            'd' => 86400.0,
            else => unreachable,
        };
    }

    if (num_part.len == 0) return null;
    const val = std.fmt.parseFloat(f64, num_part) catch return null;
    if (!std.math.isFinite(val) or val < 0.0) return null;
    return val * mult;
}

test "sleep parses durations and handles sleep 0" {
    try std.testing.expectEqual(@as(?f64, 1.5), parseDuration("1.5s"));
    try std.testing.expectEqual(@as(?f64, 120.0), parseDuration("2m"));
    try std.testing.expectEqual(@as(?f64, null), parseDuration("-1"));
    try std.testing.expectEqual(@as(?f64, null), parseDuration("abc"));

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
        .prog_name = "sleep",
    };
    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{"0"}));
}
