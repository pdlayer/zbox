const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "cat",
    .summary = "concatenate files and print on the standard output",
    .run = run,
};

const help_text =
    \\Usage: cat [OPTION]... [FILE]...
    \\Concatenate FILE(s) to standard output.
    \\
    \\With no FILE, or when FILE is -, read standard input.
    \\
    \\  -A, --show-all           equivalent to -vET
    \\  -b, --number-nonblank    number nonempty output lines, overrides -n
    \\  -e                       equivalent to -vE
    \\  -E, --show-ends          display $ at end of each line
    \\  -n, --number             number all output lines
    \\  -s, --squeeze-blank      suppress repeated empty output lines
    \\  -t                       equivalent to -vT
    \\  -T, --show-tabs          display TAB characters as ^I
    \\  -u                       (ignored)
    \\  -v, --show-nonprinting   use ^ and M- notation, except for LFD and TAB
    \\      --help               display this help and exit
    \\      --version            output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'A', .long = "show-all" },
    .{ .short = 'b', .long = "number-nonblank" },
    .{ .short = 'e' },
    .{ .short = 'E', .long = "show-ends" },
    .{ .short = 'n', .long = "number" },
    .{ .short = 's', .long = "squeeze-blank" },
    .{ .short = 't' },
    .{ .short = 'T', .long = "show-tabs" },
    .{ .short = 'u' },
    .{ .short = 'v', .long = "show-nonprinting" },
    .{ .long = "help" },
    .{ .long = "version" },
};

const Flags = struct {
    number: bool = false,
    number_nonblank: bool = false,
    squeeze_blank: bool = false,
    show_ends: bool = false,
    show_tabs: bool = false,
    show_nonprinting: bool = false,

    fn isPlain(self: Flags) bool {
        return !self.number and !self.number_nonblank and !self.squeeze_blank and
            !self.show_ends and !self.show_tabs and !self.show_nonprinting;
    }
};

const LineState = struct {
    line_num: u64 = 1,
    at_line_start: bool = true,
    prev_blank: bool = false,
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var flags: Flags = .{};
    var files: std.ArrayList([]const u8) = .empty;
    defer files.deinit(ctx.allocator);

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
                        ctx.stdout.print("cat (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'A' => {
                        flags.show_nonprinting = true;
                        flags.show_ends = true;
                        flags.show_tabs = true;
                    },
                    'b' => flags.number_nonblank = true,
                    'e' => {
                        flags.show_nonprinting = true;
                        flags.show_ends = true;
                    },
                    'E' => flags.show_ends = true,
                    'n' => flags.number = true,
                    's' => flags.squeeze_blank = true,
                    't' => {
                        flags.show_nonprinting = true;
                        flags.show_tabs = true;
                    },
                    'T' => flags.show_tabs = true,
                    'u' => {},
                    'v' => flags.show_nonprinting = true,
                    else => {},
                };
            },
            .positional => |p| files.append(ctx.allocator, p) catch return 1,
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 1;
            },
        }
    }

    if (flags.number_nonblank) {
        flags.number = false;
    }

    var state: LineState = .{};
    if (files.items.len == 0) {
        catReader(ctx.stdin, ctx.stdout, flags, &state) catch |err| {
            ctx.errFile("-", err);
            return 1;
        };
        return 0;
    }

    var status: u8 = 0;
    var read_buf: [16 * 1024]u8 = undefined;
    for (files.items) |path| {
        if (std.mem.eql(u8, path, "-")) {
            catReader(ctx.stdin, ctx.stdout, flags, &state) catch |err| {
                ctx.errFile("-", err);
                status = 1;
            };
            continue;
        }
        var file = ctx.cwd.openFile(ctx.io, path, .{}) catch |err| {
            ctx.errFile(path, err);
            status = 1;
            continue;
        };
        defer file.close(ctx.io);

        var file_reader = file.reader(ctx.io, &read_buf);
        catReader(&file_reader.interface, ctx.stdout, flags, &state) catch |err| {
            ctx.errFile(path, err);
            status = 1;
        };
    }

    return status;
}

fn catReader(r: *std.Io.Reader, w: *std.Io.Writer, flags: Flags, state: *LineState) !void {
    if (flags.isPlain()) {
        _ = try r.streamRemaining(w);
        return;
    }

    var buf: [8192]u8 = undefined;
    while (true) {
        const n = r.readSliceShort(&buf) catch |err| switch (err) {
            error.ReadFailed => return err,
        };
        if (n == 0) break;

        for (buf[0..n]) |ch| {
            if (state.at_line_start) {
                if (ch == '\n') {
                    if (flags.squeeze_blank and state.prev_blank) {
                        continue;
                    }
                    state.prev_blank = true;
                    if (flags.number) {
                        try w.print("{d:>6}\t", .{state.line_num});
                        state.line_num += 1;
                    }
                    if (flags.show_ends) try w.writeByte('$');
                    try w.writeByte('\n');
                    continue;
                }
                state.prev_blank = false;
                state.at_line_start = false;
                if (flags.number or flags.number_nonblank) {
                    try w.print("{d:>6}\t", .{state.line_num});
                    state.line_num += 1;
                }
            }

            if (ch == '\n') {
                if (flags.show_ends) try w.writeByte('$');
                try w.writeByte('\n');
                state.at_line_start = true;
            } else if (ch == '\t') {
                if (flags.show_tabs) {
                    try w.writeAll("^I");
                } else {
                    try w.writeByte('\t');
                }
            } else if (flags.show_nonprinting) {
                try writeVisibleByte(w, ch);
            } else {
                try w.writeByte(ch);
            }
        }
    }
}

fn writeVisibleByte(w: *std.Io.Writer, raw: u8) std.Io.Writer.Error!void {
    var ch = raw;
    if (ch >= 128) {
        try w.writeAll("M-");
        ch -= 128;
    }
    if (ch < 32) {
        try w.writeByte('^');
        try w.writeByte(ch + 64);
    } else if (ch == 127) {
        try w.writeAll("^?");
    } else {
        try w.writeByte(ch);
    }
}

test "cat plain, -n, -b, -s, -A" {
    const input = "hello\t\n\n\nworld\x01\n";

    // Plain
    {
        var in_r: std.Io.Reader = .fixed(input);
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
            .prog_name = "cat",
        };
        try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{}));
        try std.testing.expectEqualStrings(input, out_w.written());
    }

    // -s -b -A
    {
        var in_r: std.Io.Reader = .fixed(input);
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
            .prog_name = "cat",
        };
        try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{"-sbA"}));
        try std.testing.expectEqualStrings("     1\thello^I$\n$\n     2\tworld^A$\n", out_w.written());
    }
}
