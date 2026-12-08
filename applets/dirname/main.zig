const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "dirname",
    .summary = "strip last component from file name",
    .run = run,
};

const help_text =
    \\Usage: dirname [OPTION] NAME...
    \\Output each NAME with its last non-slash component and trailing slashes
    \\removed; if NAME contains no /'s, output '.' (meaning the current directory).
    \\
    \\  -z, --zero     end each output line with NUL, not newline
    \\      --help     display this help and exit
    \\      --version  output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'z', .long = "zero" },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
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
                        ctx.stdout.print("dirname (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short == 'z') zero = true;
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
    for (pos.items) |path| {
        const out = computeDirname(path);
        ctx.stdout.writeAll(out) catch return 1;
        ctx.stdout.writeByte(delim) catch return 1;
    }
    return 0;
}

pub fn computeDirname(raw: []const u8) []const u8 {
    if (raw.len == 0) return ".";
    const trimmed = std.mem.trimEnd(u8, raw, "/");
    if (trimmed.len == 0) return "/";

    const last_slash = std.mem.lastIndexOfScalar(u8, trimmed, '/') orelse return ".";
    const parent = std.mem.trimEnd(u8, trimmed[0..last_slash], "/");
    if (parent.len == 0) return "/";
    return parent;
}

test "computeDirname handles root, trailing slashes, and relative paths" {
    try std.testing.expectEqualStrings("/", computeDirname("/"));
    try std.testing.expectEqualStrings("/", computeDirname("///"));
    try std.testing.expectEqualStrings("/", computeDirname("/usr"));
    try std.testing.expectEqualStrings("/usr", computeDirname("/usr/bin/"));
    try std.testing.expectEqualStrings(".", computeDirname("file.txt"));
    try std.testing.expectEqualStrings(".", computeDirname(""));
}
