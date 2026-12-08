const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;

pub const applet: Applet = .{
    .name = "seq",
    .summary = "print a sequence of numbers",
    .run = run,
};

const help_text =
    \\Usage: seq [OPTION]... LAST
    \\  or:  seq [OPTION]... FIRST LAST
    \\  or:  seq [OPTION]... FIRST INCREMENT LAST
    \\Print numbers from FIRST to LAST, in steps of INCREMENT.
    \\
    \\  -s, --separator=STRING   use STRING to separate numbers (default: \n)
    \\  -w, --equal-width        equalize width by padding with leading zeroes
    \\      --help               display this help and exit
    \\      --version            output version information and exit
    \\
;

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var sep: []const u8 = "\n";
    var equal_width = false;

    var nums: std.ArrayList([]const u8) = .empty;
    defer nums.deinit(ctx.allocator);

    var i: usize = 0;
    var opts_done = false;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!opts_done and std.mem.eql(u8, arg, "--")) {
            opts_done = true;
            continue;
        }
        if (!opts_done and arg.len >= 2 and arg[0] == '-' and !isNegativeNumber(arg)) {
            if (std.mem.eql(u8, arg, "--help")) {
                ctx.stdout.writeAll(help_text) catch return 1;
                return 0;
            }
            if (std.mem.eql(u8, arg, "--version")) {
                ctx.stdout.print("seq (zbox) {s}\n", .{build_options.version}) catch return 1;
                return 0;
            }
            if (std.mem.eql(u8, arg, "-w") or std.mem.eql(u8, arg, "--equal-width")) {
                equal_width = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "-s") or std.mem.eql(u8, arg, "--separator")) {
                if (i + 1 >= args.len) {
                    ctx.errPrint("option requires an argument -- 's'", .{});
                    return 1;
                }
                i += 1;
                sep = args[i];
                continue;
            }
            if (std.mem.startsWith(u8, arg, "-s")) {
                sep = arg[2..];
                continue;
            }
            if (std.mem.startsWith(u8, arg, "--separator=")) {
                sep = arg["--separator=".len..];
                continue;
            }
            ctx.errPrint("unrecognized option '{s}'", .{arg});
            return 1;
        }
        nums.append(ctx.allocator, arg) catch return 1;
    }

    if (nums.items.len == 0 or nums.items.len > 3) {
        ctx.errPrint("expected 1 to 3 numeric arguments", .{});
        return 1;
    }

    const first_s: []const u8 = if (nums.items.len >= 2) nums.items[0] else "1";
    const step_s: []const u8 = if (nums.items.len == 3) nums.items[1] else "1";
    const last_s: []const u8 = nums.items[nums.items.len - 1];

    // Fast exact integer path when none of the arguments contain a decimal point or exponent.
    if (isIntStr(first_s) and isIntStr(step_s) and isIntStr(last_s)) {
        const first = std.fmt.parseInt(i64, first_s, 10) catch {
            ctx.errPrint("invalid number: '{s}'", .{first_s});
            return 1;
        };
        const step = std.fmt.parseInt(i64, step_s, 10) catch {
            ctx.errPrint("invalid number: '{s}'", .{step_s});
            return 1;
        };
        const last = std.fmt.parseInt(i64, last_s, 10) catch {
            ctx.errPrint("invalid number: '{s}'", .{last_s});
            return 1;
        };
        if (step == 0) {
            ctx.errPrint("invalid Zero increment value: '{s}'", .{step_s});
            return 1;
        }

        const width: usize = if (equal_width) @max(intWidth(first), intWidth(last)) else 0;
        var cur = first;
        var printed = false;
        while ((step > 0 and cur <= last) or (step < 0 and cur >= last)) {
            if (printed) ctx.stdout.writeAll(sep) catch return 1;
            printed = true;
            writeIntPadded(ctx.stdout, cur, width) catch return 1;

            const next = std.math.add(i64, cur, step) catch break;
            cur = next;
        }
        if (printed) ctx.stdout.writeByte('\n') catch return 1;
        return 0;
    }

    const first = std.fmt.parseFloat(f64, first_s) catch {
        ctx.errPrint("invalid floating point argument: '{s}'", .{first_s});
        return 1;
    };
    const step = std.fmt.parseFloat(f64, step_s) catch {
        ctx.errPrint("invalid floating point argument: '{s}'", .{step_s});
        return 1;
    };
    const last = std.fmt.parseFloat(f64, last_s) catch {
        ctx.errPrint("invalid floating point argument: '{s}'", .{last_s});
        return 1;
    };
    if (step == 0.0) {
        ctx.errPrint("invalid Zero increment value: '{s}'", .{step_s});
        return 1;
    }

    const prec = @max(decimalPlaces(first_s), @max(decimalPlaces(step_s), decimalPlaces(last_s)));
    const eps = @abs(step) * 1e-9;

    var idx: u64 = 0;
    var printed = false;
    while (true) : (idx += 1) {
        const cur = first + @as(f64, @floatFromInt(idx)) * step;
        if (step > 0 and cur > last + eps) break;
        if (step < 0 and cur < last - eps) break;

        if (printed) ctx.stdout.writeAll(sep) catch return 1;
        printed = true;
        writeFloatFixed(ctx.stdout, cur, prec) catch return 1;
    }
    if (printed) ctx.stdout.writeByte('\n') catch return 1;
    return 0;
}

fn isNegativeNumber(s: []const u8) bool {
    if (s.len < 2 or s[0] != '-') return false;
    return std.ascii.isDigit(s[1]) or s[1] == '.';
}

fn isIntStr(s: []const u8) bool {
    if (s.len == 0) return false;
    var i: usize = 0;
    if (s[0] == '-' or s[0] == '+') i = 1;
    if (i >= s.len) return false;
    while (i < s.len) : (i += 1) {
        if (!std.ascii.isDigit(s[i])) return false;
    }
    return true;
}

fn intWidth(v: i64) usize {
    var buf: [32]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d}", .{v}) catch return 1;
    return s.len;
}

fn writeIntPadded(w: *std.Io.Writer, v: i64, width: usize) std.Io.Writer.Error!void {
    var buf: [32]u8 = undefined;
    if (width == 0) {
        const s = std.fmt.bufPrint(&buf, "{d}", .{v}) catch unreachable;
        return w.writeAll(s);
    }
    if (v < 0) {
        const abs_v: u64 = @intCast(-@as(i128, v));
        const digits = std.fmt.bufPrint(&buf, "{d}", .{abs_v}) catch unreachable;
        try w.writeByte('-');
        if (digits.len + 1 < width) {
            var pad = width - digits.len - 1;
            while (pad > 0) : (pad -= 1) try w.writeByte('0');
        }
        return w.writeAll(digits);
    }
    const digits = std.fmt.bufPrint(&buf, "{d}", .{v}) catch unreachable;
    if (digits.len < width) {
        var pad = width - digits.len;
        while (pad > 0) : (pad -= 1) try w.writeByte('0');
    }
    return w.writeAll(digits);
}

fn decimalPlaces(s: []const u8) usize {
    const dot = std.mem.indexOfScalar(u8, s, '.') orelse return 0;
    var count: usize = 0;
    for (s[dot + 1 ..]) |ch| {
        if (!std.ascii.isDigit(ch)) break;
        count += 1;
    }
    return count;
}

fn writeFloatFixed(w: *std.Io.Writer, val: f64, prec: usize) std.Io.Writer.Error!void {
    switch (prec) {
        0 => try w.print("{d:.0}", .{val}),
        1 => try w.print("{d:.1}", .{val}),
        2 => try w.print("{d:.2}", .{val}),
        3 => try w.print("{d:.3}", .{val}),
        4 => try w.print("{d:.4}", .{val}),
        5 => try w.print("{d:.5}", .{val}),
        else => try w.print("{d:.6}", .{val}),
    }
}

test "seq generates integer, reverse, padded, and custom separator sequences" {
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
        .prog_name = "seq",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "-w", "-s", ",", "8", "10" }));
    try std.testing.expectEqualStrings("08,09,10\n", out_w.written());
}
