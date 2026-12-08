const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "tr",
    .summary = "translate or delete characters",
    .run = run,
};

const help_text =
    \\Usage: tr [OPTION]... SET1 [SET2]
    \\Translate, squeeze, and/or delete characters from standard input,
    \\writing to standard output.
    \\
    \\  -c, -C, --complement      use the complement of SET1
    \\  -d, --delete              delete characters in SET1, do not translate
    \\  -s, --squeeze-repeats     replace each sequence of a repeated character
    \\                            that is listed in the last specified SET,
    \\                            with a single occurrence of that character
    \\      --help                display this help and exit
    \\      --version             output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'c', .long = "complement" },
    .{ .short = 'C' },
    .{ .short = 'd', .long = "delete" },
    .{ .short = 's', .long = "squeeze-repeats" },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var complement = false;
    var delete = false;
    var squeeze = false;

    var sets: std.ArrayList([]const u8) = .empty;
    defer sets.deinit(ctx.allocator);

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
                        ctx.stdout.print("tr (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'c', 'C' => complement = true,
                    'd' => delete = true,
                    's' => squeeze = true,
                    else => {},
                };
            },
            .positional => |p| sets.append(ctx.allocator, p) catch return 1,
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 1;
            },
        }
    }

    if (sets.items.len == 0) {
        ctx.errPrint("missing operand", .{});
        return 1;
    }
    if (!delete and !squeeze and sets.items.len < 2) {
        ctx.errPrint("missing operand after '{s}'", .{sets.items[0]});
        return 1;
    }
    if (delete and !squeeze and sets.items.len > 1) {
        ctx.errPrint("extra operand '{s}'", .{sets.items[1]});
        return 1;
    }
    if (sets.items.len > 2) {
        ctx.errPrint("extra operand '{s}'", .{sets.items[2]});
        return 1;
    }

    var set1 = expandSet(ctx.allocator, sets.items[0]) catch {
        ctx.errPrint("invalid set specification: '{s}'", .{sets.items[0]});
        return 1;
    };
    defer set1.deinit(ctx.allocator);

    if (complement) {
        var present: [256]bool = @splat(false);
        for (set1.items) |ch| present[ch] = true;
        set1.clearRetainingCapacity();
        for (0..256) |i| {
            if (!present[i]) {
                set1.append(ctx.allocator, @intCast(i)) catch return 1;
            }
        }
    }

    var set2: std.ArrayList(u8) = .empty;
    defer set2.deinit(ctx.allocator);
    if (sets.items.len == 2) {
        set2 = expandSet(ctx.allocator, sets.items[1]) catch {
            ctx.errPrint("invalid set specification: '{s}'", .{sets.items[1]});
            return 1;
        };
    }

    var delete_map: [256]bool = @splat(false);
    var squeeze_map: [256]bool = @splat(false);
    var trans_map: [256]u8 = undefined;
    for (0..256) |i| trans_map[i] = @intCast(i);

    if (delete) {
        for (set1.items) |ch| delete_map[ch] = true;
        if (squeeze) {
            const sq = if (sets.items.len == 2) set2.items else set1.items;
            for (sq) |ch| squeeze_map[ch] = true;
        }
    } else if (sets.items.len == 2) {
        if (set2.items.len == 0) {
            ctx.errPrint("when not truncating set1, string2 must be non-empty", .{});
            return 1;
        }
        for (set1.items, 0..) |ch, idx| {
            const target = if (idx < set2.items.len) set2.items[idx] else set2.items[set2.items.len - 1];
            trans_map[ch] = target;
        }
        if (squeeze) {
            for (set2.items) |ch| squeeze_map[ch] = true;
        }
    } else if (squeeze) {
        for (set1.items) |ch| squeeze_map[ch] = true;
    }

    var buf: [8192]u8 = undefined;
    var last_out: ?u8 = null;

    while (true) {
        const n = ctx.stdin.readSliceShort(&buf) catch |err| {
            ctx.errFile("standard input", err);
            return 1;
        };
        if (n == 0) break;

        for (buf[0..n]) |raw| {
            if (delete and delete_map[raw]) continue;
            const out_ch = if (!delete and sets.items.len == 2) trans_map[raw] else raw;
            if (squeeze and squeeze_map[out_ch]) {
                if (last_out) |prev| {
                    if (prev == out_ch) continue;
                }
            }
            ctx.stdout.writeByte(out_ch) catch return 1;
            last_out = out_ch;
        }
    }

    return 0;
}

fn expandSet(allocator: std.mem.Allocator, spec: []const u8) !std.ArrayList(u8) {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var i: usize = 0;
    while (i < spec.len) {
        // POSIX character class [:name:]
        if (spec[i] == '[' and i + 1 < spec.len and spec[i + 1] == ':') {
            if (std.mem.indexOfPos(u8, spec, i + 2, ":]")) |end| {
                const class_name = spec[i + 2 .. end];
                try appendClass(allocator, &out, class_name);
                i = end + 2;
                continue;
            }
        }

        const first = parseAtom(spec, &i);

        // Character range: first-last
        if (i + 1 < spec.len and spec[i] == '-') {
            i += 1;
            const last = parseAtom(spec, &i);
            if (first > last) return error.InvalidRange;
            var c: usize = first;
            while (c <= last) : (c += 1) {
                try out.append(allocator, @intCast(c));
            }
            continue;
        }

        try out.append(allocator, first);
    }

    return out;
}

fn parseAtom(spec: []const u8, idx: *usize) u8 {
    const ch = spec[idx.*];
    idx.* += 1;
    if (ch != '\\' or idx.* >= spec.len) return ch;

    const esc = spec[idx.*];
    idx.* += 1;
    return switch (esc) {
        'a' => 0x07,
        'b' => 0x08,
        'f' => 0x0C,
        'n' => '\n',
        'r' => '\r',
        't' => '\t',
        'v' => 0x0B,
        '\\' => '\\',
        '0'...'7' => blk: {
            var val: u8 = esc - '0';
            var digits: usize = 1;
            while (digits < 3 and idx.* < spec.len and spec[idx.*] >= '0' and spec[idx.*] <= '7') : ({
                idx.* += 1;
                digits += 1;
            }) {
                val = val *% 8 +% (spec[idx.*] - '0');
            }
            break :blk val;
        },
        else => esc,
    };
}

fn appendClass(allocator: std.mem.Allocator, out: *std.ArrayList(u8), name: []const u8) !void {
    if (std.mem.eql(u8, name, "lower")) {
        for ('a'..'z' + 1) |c| try out.append(allocator, @intCast(c));
    } else if (std.mem.eql(u8, name, "upper")) {
        for ('A'..'Z' + 1) |c| try out.append(allocator, @intCast(c));
    } else if (std.mem.eql(u8, name, "digit")) {
        for ('0'..'9' + 1) |c| try out.append(allocator, @intCast(c));
    } else if (std.mem.eql(u8, name, "alpha")) {
        for ('A'..'Z' + 1) |c| try out.append(allocator, @intCast(c));
        for ('a'..'z' + 1) |c| try out.append(allocator, @intCast(c));
    } else if (std.mem.eql(u8, name, "alnum")) {
        for ('0'..'9' + 1) |c| try out.append(allocator, @intCast(c));
        for ('A'..'Z' + 1) |c| try out.append(allocator, @intCast(c));
        for ('a'..'z' + 1) |c| try out.append(allocator, @intCast(c));
    } else if (std.mem.eql(u8, name, "blank")) {
        try out.appendSlice(allocator, " \t");
    } else if (std.mem.eql(u8, name, "space")) {
        try out.appendSlice(allocator, " \t\n\x0b\x0c\r");
    } else if (std.mem.eql(u8, name, "xdigit")) {
        try out.appendSlice(allocator, "0123456789ABCDEFabcdef");
    } else if (std.mem.eql(u8, name, "cntrl")) {
        for (0..32) |c| try out.append(allocator, @intCast(c));
        try out.append(allocator, 127);
    } else if (std.mem.eql(u8, name, "print")) {
        for (32..127) |c| try out.append(allocator, @intCast(c));
    } else if (std.mem.eql(u8, name, "graph")) {
        for (33..127) |c| try out.append(allocator, @intCast(c));
    } else if (std.mem.eql(u8, name, "punct")) {
        for (33..127) |c| {
            if (!std.ascii.isAlphanumeric(@intCast(c))) {
                try out.append(allocator, @intCast(c));
            }
        }
    } else {
        return error.InvalidClass;
    }
}

test "tr translates, deletes, squeezes, and supports classes" {
    {
        var in_r: std.Io.Reader = .fixed("hello   world 123\n");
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
            .prog_name = "tr",
        };
        try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "-s", "[:lower:]", "[:upper:]" }));
        try std.testing.expectEqualStrings("HELO   WORLD 123\n", out_w.written());
    }
    {
        var in_r: std.Io.Reader = .fixed("abc123def\n");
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
            .prog_name = "tr",
        };
        try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "-d", "0-9" }));
        try std.testing.expectEqualStrings("abcdef\n", out_w.written());
    }
}
