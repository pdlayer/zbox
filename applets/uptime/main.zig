const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "uptime",
    .summary = "tell how long the system has been running",
    .run = run,
};

const help_text =
    \\Usage: uptime [OPTION]...
    \\Tell how long the system has been running (reads /proc/uptime and /proc/loadavg).
    \\
    \\  -p, --pretty   show uptime in pretty format
    \\  -s, --since    system up since, in yyyy-mm-dd HH:MM:SS format (UTC)
    \\      --help     display this help and exit
    \\      --version  output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'p', .long = "pretty" },
    .{ .short = 's', .long = "since" },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var pretty = false;
    var since = false;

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
                        ctx.stdout.print("uptime (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'p' => pretty = true,
                    's' => since = true,
                    else => {},
                };
            },
            .positional => |p| {
                ctx.errPrint("unexpected argument '{s}'", .{p});
                return 1;
            },
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 1;
            },
        }
    }

    var up_buf: [128]u8 = undefined;
    const up_raw = readSmallFile(ctx.io, "/proc/uptime", &up_buf) catch |err| {
        ctx.errFile("/proc/uptime", err);
        return 1;
    };
    var up_tok = std.mem.tokenizeAny(u8, up_raw, " \t\n");
    const up_sec_f = std.fmt.parseFloat(f64, up_tok.next() orelse "0") catch 0.0;
    const up_secs: u64 = @intFromFloat(@max(0.0, up_sec_f));

    const days = up_secs / 86400;
    const hours = (up_secs % 86400) / 3600;
    const mins = (up_secs % 3600) / 60;

    if (since) {
        const now_sec: u64 = @intCast(@max(0, @divTrunc(std.Io.Clock.real.now(ctx.io).nanoseconds, std.time.ns_per_s)));
        const boot_sec = if (now_sec >= up_secs) now_sec - up_secs else 0;
        const es = std.time.epoch.EpochSeconds{ .secs = boot_sec };
        const yd = es.getEpochDay().calculateYearDay();
        const md = yd.calculateMonthDay();
        const ds = es.getDaySeconds();
        ctx.stdout.print("{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}\n", .{
            yd.year,
            md.month.numeric(),
            md.day_index + 1,
            ds.getHoursIntoDay(),
            ds.getMinutesIntoHour(),
            ds.getSecondsIntoMinute(),
        }) catch return 1;
        return 0;
    }

    if (pretty) {
        ctx.stdout.writeAll("up ") catch return 1;
        var first = true;
        if (days > 0) {
            ctx.stdout.print("{d} day{s}", .{ days, if (days == 1) "" else "s" }) catch return 1;
            first = false;
        }
        if (hours > 0) {
            if (!first) ctx.stdout.writeAll(", ") catch return 1;
            ctx.stdout.print("{d} hour{s}", .{ hours, if (hours == 1) "" else "s" }) catch return 1;
            first = false;
        }
        if (mins > 0 or first) {
            if (!first) ctx.stdout.writeAll(", ") catch return 1;
            ctx.stdout.print("{d} minute{s}", .{ mins, if (mins == 1) "" else "s" }) catch return 1;
        }
        ctx.stdout.writeByte('\n') catch return 1;
        return 0;
    }

    var la_buf: [128]u8 = undefined;
    const la_raw = readSmallFile(ctx.io, "/proc/loadavg", &la_buf) catch "0.00 0.00 0.00";
    var la_tok = std.mem.tokenizeAny(u8, la_raw, " \t\n");
    const l1 = la_tok.next() orelse "0.00";
    const l5 = la_tok.next() orelse "0.00";
    const l15 = la_tok.next() orelse "0.00";

    const now_sec: u64 = @intCast(@max(0, @divTrunc(std.Io.Clock.real.now(ctx.io).nanoseconds, std.time.ns_per_s)));
    const ds = (std.time.epoch.EpochSeconds{ .secs = now_sec }).getDaySeconds();
    ctx.stdout.print(" {d:0>2}:{d:0>2}:{d:0>2} up ", .{ ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute() }) catch return 1;
    if (days > 0) {
        ctx.stdout.print("{d} day{s}, ", .{ days, if (days == 1) "" else "s" }) catch return 1;
    }
    if (hours > 0) {
        ctx.stdout.print("{d:>2}:{d:0>2},  ", .{ hours, mins }) catch return 1;
    } else {
        ctx.stdout.print("{d} min,  ", .{mins}) catch return 1;
    }
    ctx.stdout.print("load average: {s}, {s}, {s}\n", .{ l1, l5, l15 }) catch return 1;
    return 0;
}

fn readSmallFile(io: std.Io, abs_path: []const u8, buf: []u8) ![]const u8 {
    var f = try std.Io.Dir.openFileAbsolute(io, abs_path, .{});
    defer f.close(io);
    var rbuf: [256]u8 = undefined;
    var fr = f.reader(io, &rbuf);
    const n = try fr.interface.readSliceShort(buf);
    return buf[0..n];
}
