const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "uname",
    .summary = "print system information",
    .run = run,
};

const help_text =
    \\Usage: uname [OPTION]...
    \\Print certain system information. With no OPTION, same as -s.
    \\
    \\  -a, --all                print all information, in the following order:
    \\  -s, --kernel-name        print the kernel name
    \\  -n, --nodename           print the network node hostname
    \\  -r, --kernel-release     print the kernel release
    \\  -v, --kernel-version     print the kernel version
    \\  -m, --machine            print the machine hardware name
    \\  -p, --processor          print the processor type
    \\  -i, --hardware-platform  print the hardware platform
    \\  -o, --operating-system   print the operating system
    \\      --help               display this help and exit
    \\      --version            output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'a', .long = "all" },
    .{ .short = 's', .long = "kernel-name" },
    .{ .short = 'n', .long = "nodename" },
    .{ .short = 'r', .long = "kernel-release" },
    .{ .short = 'v', .long = "kernel-version" },
    .{ .short = 'm', .long = "machine" },
    .{ .short = 'p', .long = "processor" },
    .{ .short = 'i', .long = "hardware-platform" },
    .{ .short = 'o', .long = "operating-system" },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var show_s = false;
    var show_n = false;
    var show_r = false;
    var show_v = false;
    var show_m = false;
    var show_p = false;
    var show_i = false;
    var show_o = false;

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
                        ctx.stdout.print("uname (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'a' => {
                        show_s = true;
                        show_n = true;
                        show_r = true;
                        show_v = true;
                        show_m = true;
                        show_o = true;
                    },
                    's' => show_s = true,
                    'n' => show_n = true,
                    'r' => show_r = true,
                    'v' => show_v = true,
                    'm' => show_m = true,
                    'p' => show_p = true,
                    'i' => show_i = true,
                    'o' => show_o = true,
                    else => {},
                };
            },
            .positional => |p| {
                ctx.errPrint("extra operand '{s}'", .{p});
                return 1;
            },
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 1;
            },
        }
    }

    if (!show_s and !show_n and !show_r and !show_v and !show_m and !show_p and !show_i and !show_o) {
        show_s = true;
    }

    const u = std.posix.uname();
    const sysname = std.mem.sliceTo(&u.sysname, 0);
    const nodename = std.mem.sliceTo(&u.nodename, 0);
    const release = std.mem.sliceTo(&u.release, 0);
    const version = std.mem.sliceTo(&u.version, 0);
    const machine = std.mem.sliceTo(&u.machine, 0);
    const os_name: []const u8 = switch (builtin.os.tag) {
        .linux => "Linux",
        .macos => "Darwin",
        .freebsd => "FreeBSD",
        .openbsd => "OpenBSD",
        .netbsd => "NetBSD",
        else => sysname,
    };

    var first = true;
    if (show_s) emitField(ctx.stdout, sysname, &first) catch return 1;
    if (show_n) emitField(ctx.stdout, nodename, &first) catch return 1;
    if (show_r) emitField(ctx.stdout, release, &first) catch return 1;
    if (show_v) emitField(ctx.stdout, version, &first) catch return 1;
    if (show_m) emitField(ctx.stdout, machine, &first) catch return 1;
    if (show_p) emitField(ctx.stdout, machine, &first) catch return 1;
    if (show_i) emitField(ctx.stdout, "unknown", &first) catch return 1;
    if (show_o) emitField(ctx.stdout, os_name, &first) catch return 1;

    ctx.stdout.writeByte('\n') catch return 1;
    return 0;
}

fn emitField(w: *std.Io.Writer, val: []const u8, first: *bool) std.Io.Writer.Error!void {
    if (!first.*) try w.writeByte(' ');
    first.* = false;
    try w.writeAll(val);
}

test "uname -s prints non-empty kernel name" {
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
        .prog_name = "uname",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{"-s"}));
    try std.testing.expect(out_w.written().len > 1);
}
