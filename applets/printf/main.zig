const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;

pub const applet: Applet = .{
    .name = "printf",
    .summary = "format and print data",
    .run = run,
};

const help_text =
    \\Usage: printf FORMAT [ARGUMENT]...
    \\  or:  printf OPTION
    \\Print ARGUMENT(s) according to FORMAT.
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

    var start_idx: usize = 0;
    if (std.mem.eql(u8, args[0], "--")) {
        start_idx = 1;
    } else if (args.len == 1) {
        if (std.mem.eql(u8, args[0], "--help")) {
            ctx.stdout.writeAll(help_text) catch return 1;
            return 0;
        }
        if (std.mem.eql(u8, args[0], "--version")) {
            ctx.stdout.print("printf (zbox) {s}\n", .{build_options.version}) catch return 1;
            return 0;
        }
    }

    if (start_idx >= args.len) {
        ctx.errPrint("missing operand", .{});
        return 1;
    }

    const fmt = args[start_idx];
    const rest = args[start_idx + 1 ..];

    var arg_idx: usize = 0;
    var status: u8 = 0;

    // POSIX: repeat format string until all arguments are consumed.
    while (true) {
        const before = arg_idx;
        const stop = formatOnce(ctx, fmt, rest, &arg_idx, &status) catch return 1;
        if (stop) break;
        if (arg_idx >= rest.len or arg_idx == before) break;
    }

    return status;
}

fn formatOnce(
    ctx: *Context,
    fmt: []const u8,
    args: []const []const u8,
    arg_idx: *usize,
    status: *u8,
) std.Io.Writer.Error!bool {
    var i: usize = 0;
    while (i < fmt.len) {
        if (fmt[i] == '\\') {
            i += 1;
            if (i >= fmt.len) {
                try ctx.stdout.writeByte('\\');
                break;
            }
            const res = try writeEscape(ctx.stdout, fmt, &i, false);
            if (res) return true;
            continue;
        }
        if (fmt[i] != '%') {
            try ctx.stdout.writeByte(fmt[i]);
            i += 1;
            continue;
        }
        i += 1;
        if (i >= fmt.len) {
            try ctx.stdout.writeByte('%');
            break;
        }
        if (fmt[i] == '%') {
            try ctx.stdout.writeByte('%');
            i += 1;
            continue;
        }

        // Parse flags: -, +, space, 0, #
        var left_align = false;
        var plus_sign = false;
        var space_sign = false;
        var zero_pad = false;
        var alt_form = false;

        while (i < fmt.len) : (i += 1) {
            switch (fmt[i]) {
                '-' => left_align = true,
                '+' => plus_sign = true,
                ' ' => space_sign = true,
                '0' => zero_pad = true,
                '#' => alt_form = true,
                else => break,
            }
        }

        // Width
        var width: usize = 0;
        if (i < fmt.len and fmt[i] == '*') {
            i += 1;
            const w_s = nextArg(args, arg_idx);
            const w_i = parseIntArg(w_s, status);
            if (w_i < 0) {
                left_align = true;
                width = @intCast(-w_i);
            } else {
                width = @intCast(w_i);
            }
        } else {
            while (i < fmt.len and std.ascii.isDigit(fmt[i])) : (i += 1) {
                width = width * 10 + (fmt[i] - '0');
            }
        }

        // Precision
        var prec: ?usize = null;
        if (i < fmt.len and fmt[i] == '.') {
            i += 1;
            if (i < fmt.len and fmt[i] == '*') {
                i += 1;
                const p_s = nextArg(args, arg_idx);
                const p_i = parseIntArg(p_s, status);
                prec = if (p_i < 0) null else @intCast(p_i);
            } else {
                var p: usize = 0;
                while (i < fmt.len and std.ascii.isDigit(fmt[i])) : (i += 1) {
                    p = p * 10 + (fmt[i] - '0');
                }
                prec = p;
            }
        }

        if (i >= fmt.len) break;
        const spec = fmt[i];
        i += 1;

        const arg = nextArg(args, arg_idx);
        switch (spec) {
            's' => {
                const slice = if (prec) |p| arg[0..@min(arg.len, p)] else arg;
                try writePadded(ctx.stdout, slice, width, left_align, ' ');
            },
            'b' => {
                var aw: std.Io.Writer.Allocating = .init(ctx.allocator);
                defer aw.deinit();
                var j: usize = 0;
                var stopped = false;
                while (j < arg.len) {
                    if (arg[j] == '\\' and j + 1 < arg.len) {
                        j += 1;
                        if (try writeEscape(&aw.writer, arg, &j, true)) {
                            stopped = true;
                            break;
                        }
                    } else {
                        try aw.writer.writeByte(arg[j]);
                        j += 1;
                    }
                }
                try writePadded(ctx.stdout, aw.written(), width, left_align, ' ');
                if (stopped) return true;
            },
            'c' => {
                const ch: u8 = if (arg.len > 0) arg[0] else 0;
                try writePadded(ctx.stdout, &.{ch}, width, left_align, ' ');
            },
            'd', 'i' => {
                const val = parseIntArg(arg, status);
                var buf: [64]u8 = undefined;
                const sign: []const u8 = if (val < 0) "-" else if (plus_sign) "+" else if (space_sign) " " else "";
                const abs_val: u64 = if (val < 0) @intCast(-@as(i128, val)) else @intCast(val);
                const digits = std.fmt.bufPrint(&buf, "{d}", .{abs_val}) catch unreachable;
                try writeNumPadded(ctx.stdout, sign, digits, width, left_align, zero_pad and prec == null);
            },
            'u', 'o', 'x', 'X' => {
                const val = parseUintArg(arg, status);
                var buf: [64]u8 = undefined;
                const prefix: []const u8 = if (alt_form and val != 0) switch (spec) {
                    'o' => "0",
                    'x' => "0x",
                    'X' => "0X",
                    else => "",
                } else "";
                const digits = switch (spec) {
                    'u' => std.fmt.bufPrint(&buf, "{d}", .{val}) catch unreachable,
                    'o' => std.fmt.bufPrint(&buf, "{o}", .{val}) catch unreachable,
                    'x' => std.fmt.bufPrint(&buf, "{x}", .{val}) catch unreachable,
                    'X' => std.fmt.bufPrint(&buf, "{X}", .{val}) catch unreachable,
                    else => unreachable,
                };
                try writeNumPadded(ctx.stdout, prefix, digits, width, left_align, zero_pad and prec == null);
            },
            'f', 'F' => {
                const val = std.fmt.parseFloat(f64, std.mem.trim(u8, arg, " \t")) catch blk: {
                    if (arg.len > 0) status.* = 1;
                    break :blk 0.0;
                };
                var buf: [128]u8 = undefined;
                const p = prec orelse 6;
                const s = switch (p) {
                    0 => std.fmt.bufPrint(&buf, "{d:.0}", .{val}) catch "0",
                    1 => std.fmt.bufPrint(&buf, "{d:.1}", .{val}) catch "0",
                    2 => std.fmt.bufPrint(&buf, "{d:.2}", .{val}) catch "0",
                    3 => std.fmt.bufPrint(&buf, "{d:.3}", .{val}) catch "0",
                    4 => std.fmt.bufPrint(&buf, "{d:.4}", .{val}) catch "0",
                    5 => std.fmt.bufPrint(&buf, "{d:.5}", .{val}) catch "0",
                    else => std.fmt.bufPrint(&buf, "{d:.6}", .{val}) catch "0",
                };
                try writePadded(ctx.stdout, s, width, left_align, if (zero_pad and !left_align) '0' else ' ');
            },
            else => {
                try ctx.stdout.writeByte('%');
                try ctx.stdout.writeByte(spec);
            },
        }
    }
    return false;
}

fn nextArg(args: []const []const u8, idx: *usize) []const u8 {
    if (idx.* >= args.len) return "";
    const v = args[idx.*];
    idx.* += 1;
    return v;
}

fn parseIntArg(s: []const u8, status: *u8) i64 {
    if (s.len == 0) return 0;
    if (s.len >= 2 and (s[0] == '\'' or s[0] == '"')) return s[1];
    const trimmed = std.mem.trim(u8, s, " \t");
    return std.fmt.parseInt(i64, trimmed, 0) catch {
        status.* = 1;
        return 0;
    };
}

fn parseUintArg(s: []const u8, status: *u8) u64 {
    if (s.len == 0) return 0;
    if (s.len >= 2 and (s[0] == '\'' or s[0] == '"')) return s[1];
    const trimmed = std.mem.trim(u8, s, " \t");
    if (trimmed.len > 0 and trimmed[0] == '-') {
        const signed = std.fmt.parseInt(i64, trimmed, 0) catch {
            status.* = 1;
            return 0;
        };
        return @bitCast(signed);
    }
    return std.fmt.parseInt(u64, trimmed, 0) catch {
        status.* = 1;
        return 0;
    };
}

fn writePadded(w: *std.Io.Writer, s: []const u8, width: usize, left_align: bool, pad_ch: u8) std.Io.Writer.Error!void {
    if (s.len >= width) return w.writeAll(s);
    const pad = width - s.len;
    if (!left_align) {
        for (0..pad) |_| try w.writeByte(pad_ch);
    }
    try w.writeAll(s);
    if (left_align) {
        for (0..pad) |_| try w.writeByte(' ');
    }
}

fn writeNumPadded(w: *std.Io.Writer, prefix: []const u8, digits: []const u8, width: usize, left_align: bool, zero_pad: bool) std.Io.Writer.Error!void {
    const total = prefix.len + digits.len;
    if (total >= width) {
        try w.writeAll(prefix);
        return w.writeAll(digits);
    }
    const pad = width - total;
    if (left_align) {
        try w.writeAll(prefix);
        try w.writeAll(digits);
        for (0..pad) |_| try w.writeByte(' ');
    } else if (zero_pad) {
        try w.writeAll(prefix);
        for (0..pad) |_| try w.writeByte('0');
        try w.writeAll(digits);
    } else {
        for (0..pad) |_| try w.writeByte(' ');
        try w.writeAll(prefix);
        try w.writeAll(digits);
    }
}

fn writeEscape(w: *std.Io.Writer, s: []const u8, idx: *usize, is_b: bool) std.Io.Writer.Error!bool {
    const ch = s[idx.*];
    idx.* += 1;
    switch (ch) {
        '\\' => try w.writeByte('\\'),
        '"' => try w.writeByte('"'),
        'a' => try w.writeByte(0x07),
        'b' => try w.writeByte(0x08),
        'c' => if (is_b) return true else try w.writeAll("\\c"),
        'e' => try w.writeByte(0x1B),
        'f' => try w.writeByte(0x0C),
        'n' => try w.writeByte('\n'),
        'r' => try w.writeByte('\r'),
        't' => try w.writeByte('\t'),
        'v' => try w.writeByte(0x0B),
        '0'...'7' => {
            var val: u8 = ch - '0';
            var digits: usize = 1;
            const max_digits: usize = if (is_b and ch == '0') 4 else 3;
            while (digits < max_digits and idx.* < s.len and s[idx.*] >= '0' and s[idx.*] <= '7') : ({
                idx.* += 1;
                digits += 1;
            }) {
                val = val *% 8 +% (s[idx.*] - '0');
            }
            try w.writeByte(val);
        },
        'x' => {
            var val: u8 = 0;
            var digits: usize = 0;
            while (digits < 2 and idx.* < s.len) {
                const nib: u8 = switch (s[idx.*]) {
                    '0'...'9' => s[idx.*] - '0',
                    'a'...'f' => s[idx.*] - 'a' + 10,
                    'A'...'F' => s[idx.*] - 'A' + 10,
                    else => break,
                };
                val = val *% 16 +% nib;
                idx.* += 1;
                digits += 1;
            }
            if (digits > 0) try w.writeByte(val) else try w.writeAll("\\x");
        },
        else => {
            try w.writeByte('\\');
            try w.writeByte(ch);
        },
    }
    return false;
}

test "printf formats strings, ints, hex, width, and recycles format" {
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
        .prog_name = "printf",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "%s=%04x\\n", "a", "10", "b", "255" }));
    try std.testing.expectEqualStrings("a=000a\nb=00ff\n", out_w.written());
}
