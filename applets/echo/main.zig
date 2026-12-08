const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;

pub const applet: Applet = .{
    .name = "echo",
    .summary = "display a line of text",
    .run = run,
};

const help_text =
    \\Usage: echo [SHORT-OPTION]... [STRING]...
    \\  or:  echo LONG-OPTION
    \\Echo the STRING(s) to standard output.
    \\
    \\  -n             do not output the trailing newline
    \\  -e             enable interpretation of backslash escapes
    \\  -E             disable interpretation of backslash escapes (default)
    \\      --help     display this help and exit
    \\      --version  output version information and exit
    \\
;

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    if (args.len == 1) {
        if (std.mem.eql(u8, args[0], "--help")) {
            ctx.stdout.writeAll(help_text) catch return 1;
            return 0;
        }
        if (std.mem.eql(u8, args[0], "--version")) {
            ctx.stdout.print("echo (zbox) {s}\n", .{build_options.version}) catch return 1;
            return 0;
        }
    }

    var no_newline = false;
    var interpret_escapes = false;
    var i: usize = 0;

    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (arg.len < 2 or arg[0] != '-') break;

        var valid = true;
        for (arg[1..]) |ch| {
            if (ch != 'n' and ch != 'e' and ch != 'E') {
                valid = false;
                break;
            }
        }
        if (!valid) break;

        for (arg[1..]) |ch| {
            switch (ch) {
                'n' => no_newline = true,
                'e' => interpret_escapes = true,
                'E' => interpret_escapes = false,
                else => unreachable,
            }
        }
    }

    var first = true;
    while (i < args.len) : (i += 1) {
        if (!first) {
            ctx.stdout.writeByte(' ') catch return 1;
        }
        first = false;

        if (!interpret_escapes) {
            ctx.stdout.writeAll(args[i]) catch return 1;
        } else {
            const stopped = writeEscaped(ctx.stdout, args[i]) catch return 1;
            if (stopped) return 0;
        }
    }

    if (!no_newline) {
        ctx.stdout.writeByte('\n') catch return 1;
    }
    return 0;
}

/// Writes `s` interpreting backslash escapes. Returns `true` if `\c` was encountered.
fn writeEscaped(w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!bool {
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] != '\\' or i + 1 >= s.len) {
            try w.writeByte(s[i]);
            i += 1;
            continue;
        }
        i += 1;
        switch (s[i]) {
            '\\' => {
                try w.writeByte('\\');
                i += 1;
            },
            'a' => {
                try w.writeByte(0x07);
                i += 1;
            },
            'b' => {
                try w.writeByte(0x08);
                i += 1;
            },
            'c' => return true,
            'e' => {
                try w.writeByte(0x1B);
                i += 1;
            },
            'f' => {
                try w.writeByte(0x0C);
                i += 1;
            },
            'n' => {
                try w.writeByte('\n');
                i += 1;
            },
            'r' => {
                try w.writeByte('\r');
                i += 1;
            },
            't' => {
                try w.writeByte('\t');
                i += 1;
            },
            'v' => {
                try w.writeByte(0x0B);
                i += 1;
            },
            '0' => {
                i += 1;
                var val: u8 = 0;
                var digits: usize = 0;
                while (digits < 3 and i < s.len and s[i] >= '0' and s[i] <= '7') : ({
                    i += 1;
                    digits += 1;
                }) {
                    val = val *% 8 +% (s[i] - '0');
                }
                try w.writeByte(val);
            },
            'x' => {
                const start = i + 1;
                var val: u8 = 0;
                var digits: usize = 0;
                var j = start;
                while (digits < 2 and j < s.len) : (j += 1) {
                    const nibble = hexVal(s[j]) orelse break;
                    val = val *% 16 +% nibble;
                    digits += 1;
                }
                if (digits > 0) {
                    try w.writeByte(val);
                    i = start + digits;
                } else {
                    try w.writeAll("\\x");
                    i += 1;
                }
            },
            else => |ch| {
                try w.writeByte('\\');
                try w.writeByte(ch);
                i += 1;
            },
        }
    }
    return false;
}

fn hexVal(ch: u8) ?u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        'A'...'F' => ch - 'A' + 10,
        else => null,
    };
}

fn runTestEcho(args: []const []const u8) ![]u8 {
    var in_r: std.Io.Reader = .fixed("");
    var out_w: std.Io.Writer.Allocating = .init(std.testing.allocator);
    errdefer out_w.deinit();
    var err_w: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err_w.deinit();

    var ctx: Context = .{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .cwd = std.Io.Dir.cwd(),
        .stdin = &in_r,
        .stdout = &out_w.writer,
        .stderr = &err_w.writer,
        .prog_name = "echo",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, args));
    return out_w.toOwnedSlice();
}

test "echo basic, -n, -e, -E and invalid flags" {
    {
        const s = try runTestEcho(&.{ "hello", "world" });
        defer std.testing.allocator.free(s);
        try std.testing.expectEqualStrings("hello world\n", s);
    }
    {
        const s = try runTestEcho(&.{ "-n", "no-nl" });
        defer std.testing.allocator.free(s);
        try std.testing.expectEqualStrings("no-nl", s);
    }
    {
        const s = try runTestEcho(&.{ "-e", "a\\tb\\n\\x41\\0102" });
        defer std.testing.allocator.free(s);
        try std.testing.expectEqualStrings("a\tb\nAB\n", s);
    }
    {
        const s = try runTestEcho(&.{ "-e", "before\\cafter" });
        defer std.testing.allocator.free(s);
        try std.testing.expectEqualStrings("before", s);
    }
    {
        const s = try runTestEcho(&.{ "-z", "literal" });
        defer std.testing.allocator.free(s);
        try std.testing.expectEqualStrings("-z literal\n", s);
    }
}
