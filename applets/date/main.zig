const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "date",
    .summary = "print or set the system date and time",
    .run = run,
};

const help_text =
    \\Usage: date [OPTION]... [+FORMAT]
    \\Display the current time in the given FORMAT (UTC).
    \\
    \\  -d, --date=STRING  display time described by STRING (supports @EPOCH)
    \\  -I, --iso-8601     output date in ISO 8601 format (YYYY-MM-DD)
    \\  -u, --utc          print Coordinated Universal Time (UTC)
    \\      --help         display this help and exit
    \\      --version      output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'd', .long = "date", .has_arg = .required },
    .{ .short = 'I', .long = "iso-8601" },
    .{ .short = 'u', .long = "utc" },
    .{ .long = "universal" },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var date_str: ?[]const u8 = null;
    var iso8601 = false;
    var format_str: ?[]const u8 = null;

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
                        ctx.stdout.print("date (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'd' => date_str = m.value.?,
                    'I' => iso8601 = true,
                    'u' => {},
                    else => {},
                };
            },
            .positional => |p| {
                if (p.len > 0 and p[0] == '+') {
                    format_str = p[1..];
                } else {
                    ctx.errPrint("invalid date '{s}'", .{p});
                    return 1;
                }
            },
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 1;
            },
        }
    }

    const epoch_sec: i64 = if (date_str) |ds| blk: {
        if (ds.len >= 2 and ds[0] == '@') {
            break :blk std.fmt.parseInt(i64, ds[1..], 10) catch {
                ctx.errPrint("invalid date '{s}'", .{ds});
                return 1;
            };
        }
        ctx.errPrint("invalid date '{s}'", .{ds});
        return 1;
    } else @intCast(@divTrunc(std.Io.Clock.real.now(ctx.io).nanoseconds, std.time.ns_per_s));

    const fmt = format_str orelse if (iso8601) "%Y-%m-%d" else "%a %b %e %H:%M:%S UTC %Y";
    formatDate(ctx.stdout, fmt, epoch_sec) catch return 1;
    ctx.stdout.writeByte('\n') catch return 1;
    return 0;
}

fn formatDate(w: *std.Io.Writer, fmt: []const u8, epoch_sec: i64) std.Io.Writer.Error!void {
    const short_days = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
    const long_days = [_][]const u8{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };
    const short_months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    const long_months = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };

    const sec_u64: u64 = if (epoch_sec >= 0) @intCast(epoch_sec) else 0;
    const es = std.time.epoch.EpochSeconds{ .secs = sec_u64 };
    const ed = es.getEpochDay();
    const yd = ed.calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();

    // 1970-01-01 was Thursday (4).
    const wday: usize = @intCast((ed.day + 4) % 7);
    const iso_wday: usize = if (wday == 0) 7 else wday;
    const month_num: usize = md.month.numeric();
    const day_num: usize = md.day_index + 1;
    const hour: usize = ds.getHoursIntoDay();
    const min: usize = ds.getMinutesIntoHour();
    const sec: usize = ds.getSecondsIntoMinute();

    var i: usize = 0;
    while (i < fmt.len) {
        if (fmt[i] != '%' or i + 1 >= fmt.len) {
            try w.writeByte(fmt[i]);
            i += 1;
            continue;
        }
        i += 1;
        switch (fmt[i]) {
            '%' => try w.writeByte('%'),
            'Y' => try w.print("{d:0>4}", .{yd.year}),
            'y' => try w.print("{d:0>2}", .{yd.year % 100}),
            'm' => try w.print("{d:0>2}", .{month_num}),
            'd' => try w.print("{d:0>2}", .{day_num}),
            'e' => try w.print("{d:>2}", .{day_num}),
            'H' => try w.print("{d:0>2}", .{hour}),
            'M' => try w.print("{d:0>2}", .{min}),
            'S' => try w.print("{d:0>2}", .{sec}),
            's' => try w.print("{d}", .{epoch_sec}),
            'a' => try w.writeAll(short_days[wday]),
            'A' => try w.writeAll(long_days[wday]),
            'b', 'h' => try w.writeAll(short_months[month_num - 1]),
            'B' => try w.writeAll(long_months[month_num - 1]),
            'j' => try w.print("{d:0>3}", .{yd.day + 1}),
            'w' => try w.print("{d}", .{wday}),
            'u' => try w.print("{d}", .{iso_wday}),
            'F' => try w.print("{d:0>4}-{d:0>2}-{d:0>2}", .{ yd.year, month_num, day_num }),
            'T' => try w.print("{d:0>2}:{d:0>2}:{d:0>2}", .{ hour, min, sec }),
            'R' => try w.print("{d:0>2}:{d:0>2}", .{ hour, min }),
            'D' => try w.print("{d:0>2}/{d:0>2}/{d:0>2}", .{ month_num, day_num, yd.year % 100 }),
            'Z' => try w.writeAll("UTC"),
            'n' => try w.writeByte('\n'),
            't' => try w.writeByte('\t'),
            else => |ch| {
                try w.writeByte('%');
                try w.writeByte(ch);
            },
        }
        i += 1;
    }
}

test "date -d @0 formats epoch in UTC" {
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
        .prog_name = "date",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "-u", "-d", "@0", "+%F %T %a" }));
    try std.testing.expectEqualStrings("1970-01-01 00:00:00 Thu\n", out_w.written());
}
