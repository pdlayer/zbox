const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "pwd",
    .summary = "print name of current working directory",
    .run = run,
};

const help_text =
    \\Usage: pwd [OPTION]...
    \\Print the full filename of the current working directory.
    \\
    \\  -L, --logical   use PWD from environment, even if it contains symlinks
    \\  -P, --physical  avoid all symlinks
    \\      --help      display this help and exit
    \\      --version   output version information and exit
    \\
;

const options = [_]args_mod.Option{
    .{ .short = 'L', .long = "logical" },
    .{ .short = 'P', .long = "physical" },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var logical = true;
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
                        ctx.stdout.print("pwd (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short == 'L') {
                    logical = true;
                } else if (m.opt.short == 'P') {
                    logical = false;
                }
            },
            .positional => {}, // GNU pwd ignores non-option arguments
            .unknown_short, .unknown_long, .missing_arg => {
                ctx.errArg(item);
                return 1;
            },
        }
    }

    if (logical) {
        if (logicalPwd(ctx)) |pwd_env| {
            ctx.stdout.print("{s}\n", .{pwd_env}) catch return 1;
            return 0;
        }
    }

    const physical = ctx.cwd.realPathFileAlloc(ctx.io, ".", ctx.allocator) catch |err| {
        ctx.errFile(".", err);
        return 1;
    };
    defer ctx.allocator.free(physical);

    ctx.stdout.print("{s}\n", .{physical}) catch return 1;
    return 0;
}

fn logicalPwd(ctx: *Context) ?[]const u8 {
    const pwd_env = ctx.getEnv("PWD") orelse return null;
    if (!isCleanAbsolutePath(pwd_env)) return null;

    const env_stat = ctx.cwd.statFile(ctx.io, pwd_env, .{}) catch return null;
    const dot_stat = ctx.cwd.statFile(ctx.io, ".", .{}) catch return null;
    if (env_stat.inode != dot_stat.inode) return null;
    return pwd_env;
}

fn isCleanAbsolutePath(path: []const u8) bool {
    if (path.len == 0 or path[0] != '/') return false;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return false;
    }
    return true;
}

test "isCleanAbsolutePath validates logical PWD candidates" {
    try std.testing.expect(isCleanAbsolutePath("/"));
    try std.testing.expect(isCleanAbsolutePath("/home/user/project"));
    try std.testing.expect(!isCleanAbsolutePath("relative/path"));
    try std.testing.expect(!isCleanAbsolutePath("/home/./user"));
    try std.testing.expect(!isCleanAbsolutePath("/home/../user"));
}

test "pwd -P prints physical working directory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var in_r: std.Io.Reader = .fixed("");
    var out_w: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out_w.deinit();
    var err_w: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err_w.deinit();

    var ctx: Context = .{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .cwd = tmp.dir,
        .stdin = &in_r,
        .stdout = &out_w.writer,
        .stderr = &err_w.writer,
        .prog_name = "pwd",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{"-P"}));
    try std.testing.expect(out_w.written().len > 1);
    try std.testing.expectEqual(@as(u8, '/'), out_w.written()[0]);
    try std.testing.expectEqual(@as(u8, '\n'), out_w.written()[out_w.written().len - 1]);
}
