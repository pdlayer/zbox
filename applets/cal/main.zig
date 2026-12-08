const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "cal",
    .summary = "display a calendar",
    .run = run,
};

const options = [_]args_mod.Option{
    .{ .short = 'm', .long = "monday" },
    .{ .short = 'y', .long = "year" },
    .{ .long = "help" },
    .{ .long = "version" },
};

const month_names = [_][]const u8{
    "January", "February", "March",     "April",   "May",      "June",
    "July",    "August",   "September", "October", "November", "December",
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var monday_first = false;
    var whole_year = false;
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(ctx.allocator);

    var parser = args_mod.Parser.init(&options, args, .{});
    while (parser.next()) |item| {
        switch (item) {
            .opt => |m| {
                if (m.opt.long) |long| {
                    if (std.mem.eql(u8, long, "help")) {
                        ctx.stdout.writeAll("Usage: cal [-m] [-y] [[MONTH] YEAR]\n") catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "version")) {
                        ctx.stdout.print("cal (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'm' => monday_first = true,
                    'y' => whole_year = true,
                    else => {},
                };
            },
            .positional => |p| pos.append(ctx.allocator, p) catch return 1,
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 1;
            },
        }
    }

    const now_ts = std.Io.Clock.real.now(ctx.io);
    const secs: u64 = @intCast(@max(@as(i96, 0), @divFloor(now_ts.nanoseconds, std.time.ns_per_s)));
    const es = std.time.epoch.EpochSeconds{ .secs = secs };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();

    var year: u32 = yd.year;
    var month: u8 = md.month.numeric();

    if (pos.items.len == 1) {
        year = std.fmt.parseInt(u32, pos.items[0], 10) catch {
            ctx.errPrint("invalid year '{s}'", .{pos.items[0]});
            return 1;
        };
        whole_year = true;
    } else if (pos.items.len == 2) {
        month = std.fmt.parseInt(u8, pos.items[0], 10) catch {
            ctx.errPrint("invalid month '{s}'", .{pos.items[0]});
            return 1;
        };
        year = std.fmt.parseInt(u32, pos.items[1], 10) catch {
            ctx.errPrint("invalid year '{s}'", .{pos.items[1]});
            return 1;
        };
        if (month < 1 or month > 12) {
            ctx.errPrint("month must be 1..12", .{});
            return 1;
        }
    } else if (pos.items.len > 2) {
        ctx.errPrint("too many arguments", .{});
        return 1;
    }

    if (whole_year) {
        for (1..13) |m| {
            printMonth(ctx.stdout, year, @intCast(m), monday_first) catch return 1;
            if (m < 12) ctx.stdout.writeByte('\n') catch return 1;
        }
    } else {
        printMonth(ctx.stdout, year, month, monday_first) catch return 1;
    }
    return 0;
}

fn isLeap(y: u32) bool {
    return (y % 4 == 0 and y % 100 != 0) or (y % 400 == 0);
}

fn daysInMonth(y: u32, m: u8) u8 {
    return switch (m) {
        1, 3, 5, 7, 8, 10, 12 => 31,
        4, 6, 9, 11 => 30,
        2 => if (isLeap(y)) 29 else 28,
        else => 30,
    };
}

// Sakamoto's algorithm: 0=Sunday .. 6=Saturday
fn dayOfWeek(y_in: u32, m: u8, d: u8) u8 {
    const t = [_]u32{ 0, 3, 2, 5, 0, 3, 5, 1, 4, 6, 2, 4 };
    var y = y_in;
    if (m < 3) y -= 1;
    return @intCast((y + y / 4 - y / 100 + y / 400 + t[m - 1] + d) % 7);
}

fn printMonth(w: *std.Io.Writer, year: u32, month: u8, monday_first: bool) !void {
    var title_buf: [32]u8 = undefined;
    const title = std.fmt.bufPrint(&title_buf, "{s} {d}", .{ month_names[month - 1], year }) catch "";
    const pad = if (title.len < 20) (20 - title.len) / 2 else 0;
    for (0..pad) |_| try w.writeByte(' ');
    try w.print("{s}\n", .{title});
    if (monday_first) {
        try w.writeAll("Mo Tu We Th Fr Sa Su\n");
    } else {
        try w.writeAll("Su Mo Tu We Th Fr Sa\n");
    }

    const dow_sun = dayOfWeek(year, month, 1);
    const start_col: u8 = if (monday_first) (dow_sun + 6) % 7 else dow_sun;
    const ndays = daysInMonth(year, month);

    var col: u8 = 0;
    while (col < start_col) : (col += 1) {
        try w.writeAll("   ");
    }
    var d: u8 = 1;
    while (d <= ndays) : (d += 1) {
        try w.print("{d:>2}", .{d});
        col += 1;
        if (col == 7) {
            try w.writeByte('\n');
            col = 0;
        } else if (d < ndays) {
            try w.writeByte(' ');
        }
    }
    if (col > 0) try w.writeByte('\n');
}
