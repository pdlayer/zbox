const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "basename",
    .summary = "strip directory and suffix from filenames",
    .run = run,
};

const help_text =
    \\Usage: basename NAME [SUFFIX]
    \\  or:  basename OPTION... NAME...
    \\Print NAME with any leading directory components removed.
    \\If specified, also remove a trailing SUFFIX.
    \\
    \\  -a, --multiple       support multiple arguments and treat each as a NAME
    \\  -s, --suffix=SUFFIX  remove a trailing SUFFIX; implies -a
    \\  -z, --zero           end each output line with NUL, not newline
    \\      --help           display this help and exit
    \\      --version        output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'a', .long = "multiple" },
    .{ .short = 's', .long = "suffix", .has_arg = .required },
    .{ .short = 'z', .long = "zero" },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var multiple = false;
    var suffix: ?[]const u8 = null;
    var zero = false;

    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(ctx.allocator);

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
                        ctx.stdout.print("basename (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'a' => multiple = true,
                    's' => {
                        suffix = m.value.?;
                        multiple = true;
                    },
                    'z' => zero = true,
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

    if (pos.items.len == 0) {
        ctx.errPrint("missing operand", .{});
        return 1;
    }

    const delim: u8 = if (zero) 0 else '\n';

    if (!multiple) {
        if (pos.items.len > 2) {
            ctx.errPrint("extra operand '{s}'", .{pos.items[2]});
            return 1;
        }
        const suf: ?[]const u8 = if (pos.items.len == 2) pos.items[1] else null;
        const out = computeBasename(pos.items[0], suf);
        ctx.stdout.writeAll(out) catch return 1;
        ctx.stdout.writeByte(delim) catch return 1;
        return 0;
    }

    for (pos.items) |name| {
        const out = computeBasename(name, suffix);
        ctx.stdout.writeAll(out) catch return 1;
        ctx.stdout.writeByte(delim) catch return 1;
    }
    return 0;
}

pub fn computeBasename(raw: []const u8, suffix: ?[]const u8) []const u8 {
    if (raw.len == 0) return "";
    const trimmed = std.mem.trimEnd(u8, raw, "/");
    if (trimmed.len == 0) return "/";

    const base = if (std.mem.lastIndexOfScalar(u8, trimmed, '/')) |idx|
        trimmed[idx + 1 ..]
    else
        trimmed;

    if (suffix) |suf| {
        if (suf.len > 0 and base.len > suf.len and std.mem.endsWith(u8, base, suf)) {
            return base[0 .. base.len - suf.len];
        }
    }
    return base;
}

test "computeBasename handles slashes and suffixes" {
    try std.testing.expectEqualStrings("/", computeBasename("/", null));
    try std.testing.expectEqualStrings("/", computeBasename("///", null));
    try std.testing.expectEqualStrings("b", computeBasename("/a/b/", null));
    try std.testing.expectEqualStrings("foo", computeBasename("/dir/foo.txt", ".txt"));
    try std.testing.expectEqualStrings(".txt", computeBasename(".txt", ".txt"));
}
