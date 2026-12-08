const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const args_mod = @import("../../args.zig");

pub const applet: Applet = .{
    .name = "mknod",
    .summary = "make block or character special files",
    .run = run,
};

const options = [_]args_mod.Option{
    .{ .short = 'm', .long = "mode", .has_arg = .required },
    .{ .long = "help" },
    .{ .long = "version" },
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    var mode_perm: u32 = 0o666;
    var pos: std.ArrayList([]const u8) = .empty;
    defer pos.deinit(ctx.allocator);

    var parser = args_mod.Parser.init(&options, args, .{});
    while (parser.next()) |item| {
        switch (item) {
            .opt => |m| {
                if (m.opt.long) |long| {
                    if (std.mem.eql(u8, long, "help")) {
                        ctx.stdout.writeAll("Usage: mknod [-m MODE] NAME TYPE [MAJOR MINOR]\n") catch return 1;
                        return 0;
                    }
                    if (std.mem.eql(u8, long, "version")) {
                        ctx.stdout.print("mknod (zbox) {s}\n", .{build_options.version}) catch return 1;
                        return 0;
                    }
                }
                if (m.opt.short) |ch| switch (ch) {
                    'm' => mode_perm = std.fmt.parseInt(u32, m.value.?, 8) catch {
                        ctx.errPrint("invalid mode '{s}'", .{m.value.?});
                        return 1;
                    },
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

    if (builtin.os.tag != .linux) {
        ctx.errPrint("mknod requires Linux", .{});
        return 1;
    }

    if (pos.items.len < 2) {
        ctx.errPrint("missing operand", .{});
        return 1;
    }

    const name = pos.items[0];
    const kind = pos.items[1];
    if (kind.len != 1) {
        ctx.errPrint("invalid file type '{s}'", .{kind});
        return 1;
    }

    var file_type: u32 = 0;
    var dev: u64 = 0;

    switch (kind[0]) {
        'p' => {
            if (pos.items.len != 2) {
                ctx.errPrint("Fifos do not have major and minor device numbers", .{});
                return 1;
            }
            file_type = 0o010000; // S_IFIFO
        },
        'b', 'c', 'u' => {
            if (pos.items.len != 4) {
                ctx.errPrint("special files require major and minor device numbers", .{});
                return 1;
            }
            const major = std.fmt.parseInt(u64, pos.items[2], 10) catch {
                ctx.errPrint("invalid major device number '{s}'", .{pos.items[2]});
                return 1;
            };
            const minor = std.fmt.parseInt(u64, pos.items[3], 10) catch {
                ctx.errPrint("invalid minor device number '{s}'", .{pos.items[3]});
                return 1;
            };
            file_type = if (kind[0] == 'b') 0o060000 else 0o020000; // S_IFBLK / S_IFCHR
            dev = ((minor & 0xff) | ((major & 0xfff) << 8) | ((minor & ~@as(u64, 0xff)) << 12) | ((major & ~@as(u64, 0xfff)) << 32));
        },
        else => {
            ctx.errPrint("invalid file type '{s}'", .{kind});
            return 1;
        },
    }

    const name_z = ctx.allocator.allocSentinel(u8, name.len, 0) catch return 1;
    defer ctx.allocator.free(name_z);
    @memcpy(name_z, name);
    const rc = std.os.linux.mknodat(ctx.cwd.handle, name_z, file_type | (mode_perm & 0o7777), @truncate(dev));
    if (@as(isize, @bitCast(rc)) < 0) {
        ctx.errPrint("cannot create special file '{s}'", .{name});
        return 1;
    }
    return 0;
}
