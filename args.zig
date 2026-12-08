const std = @import("std");

pub const ArgKind = enum {
    none,
    required,
    optional,
};

pub const Option = struct {
    short: ?u8 = null,
    long: ?[]const u8 = null,
    has_arg: ArgKind = .none,
};

pub const Match = struct {
    opt: Option,
    value: ?[]const u8 = null,
};

pub const Item = union(enum) {
    opt: Match,
    positional: []const u8,
    unknown_short: u8,
    unknown_long: []const u8,
    missing_arg: []const u8,
};

pub const Config = struct {
    stop_at_first_positional: bool = false,
};

pub const Parser = struct {
    options: []const Option,
    args: []const []const u8,
    config: Config,
    idx: usize = 0,
    short_pos: usize = 0,
    ended_opts: bool = false,

    pub fn init(options: []const Option, args: []const []const u8, config: Config) Parser {
        return .{
            .options = options,
            .args = args,
            .config = config,
        };
    }

    pub fn next(self: *Parser) ?Item {
        if (self.short_pos > 0) {
            return self.nextShort();
        }

        if (self.idx >= self.args.len) return null;
        const arg = self.args[self.idx];

        if (self.ended_opts) {
            self.idx += 1;
            return .{ .positional = arg };
        }

        if (std.mem.eql(u8, arg, "--")) {
            self.ended_opts = true;
            self.idx += 1;
            return self.next();
        }

        if (arg.len < 2 or arg[0] != '-') {
            if (self.config.stop_at_first_positional) {
                self.ended_opts = true;
            }
            self.idx += 1;
            return .{ .positional = arg };
        }

        // Long option: --name or --name=value
        if (arg[1] == '-') {
            self.idx += 1;
            const body = arg[2..];
            const eq_pos = std.mem.indexOfScalar(u8, body, '=');
            const name = if (eq_pos) |p| body[0..p] else body;
            const inline_val: ?[]const u8 = if (eq_pos) |p| body[p + 1 ..] else null;

            const opt = self.findLong(name) orelse return .{ .unknown_long = name };
            return switch (opt.has_arg) {
                .none => .{ .opt = .{ .opt = opt, .value = inline_val } },
                .optional => .{ .opt = .{ .opt = opt, .value = inline_val } },
                .required => blk: {
                    if (inline_val) |v| {
                        break :blk .{ .opt = .{ .opt = opt, .value = v } };
                    }
                    if (self.idx >= self.args.len) {
                        break :blk .{ .missing_arg = name };
                    }
                    const v = self.args[self.idx];
                    self.idx += 1;
                    break :blk .{ .opt = .{ .opt = opt, .value = v } };
                },
            };
        }

        // Short option cluster: -a, -la, -n5, -n 5
        self.short_pos = 1;
        return self.nextShort();
    }

    /// Returns all remaining unconsumed arguments (useful after stop_at_first_positional).
    pub fn rest(self: *const Parser) []const []const u8 {
        if (self.idx >= self.args.len) return &.{};
        return self.args[self.idx..];
    }

    fn nextShort(self: *Parser) Item {
        const arg = self.args[self.idx];
        const ch = arg[self.short_pos];
        self.short_pos += 1;

        const opt = self.findShort(ch) orelse {
            if (self.short_pos >= arg.len) {
                self.short_pos = 0;
                self.idx += 1;
            }
            return .{ .unknown_short = ch };
        };

        switch (opt.has_arg) {
            .none => {
                if (self.short_pos >= arg.len) {
                    self.short_pos = 0;
                    self.idx += 1;
                }
                return .{ .opt = .{ .opt = opt, .value = null } };
            },
            .optional => {
                const val: ?[]const u8 = if (self.short_pos < arg.len) arg[self.short_pos..] else null;
                self.short_pos = 0;
                self.idx += 1;
                return .{ .opt = .{ .opt = opt, .value = val } };
            },
            .required => {
                if (self.short_pos < arg.len) {
                    const val = arg[self.short_pos..];
                    self.short_pos = 0;
                    self.idx += 1;
                    return .{ .opt = .{ .opt = opt, .value = val } };
                }
                self.short_pos = 0;
                self.idx += 1;
                if (self.idx >= self.args.len) {
                    return .{ .missing_arg = arg[arg.len - 1 ..] };
                }
                const val = self.args[self.idx];
                self.idx += 1;
                return .{ .opt = .{ .opt = opt, .value = val } };
            },
        }
    }

    fn findShort(self: *const Parser, ch: u8) ?Option {
        for (self.options) |opt| {
            if (opt.short == ch) return opt;
        }
        return null;
    }

    fn findLong(self: *const Parser, name: []const u8) ?Option {
        for (self.options) |opt| {
            if (opt.long) |long| {
                if (std.mem.eql(u8, long, name)) return opt;
            }
        }
        return null;
    }
};

test "Parser handles short clusters, attached args, long args, -- and -" {
    const opts = [_]Option{
        .{ .short = 'a', .long = "all" },
        .{ .short = 'l' },
        .{ .short = 'n', .long = "lines", .has_arg = .required },
        .{ .long = "color", .has_arg = .optional },
    };

    const argv = [_][]const u8{
        "-la",
        "-n5",
        "--lines=10",
        "--lines",
        "20",
        "--color",
        "--color=always",
        "-",
        "--",
        "-x",
    };

    var p = Parser.init(&opts, &argv, .{});

    try std.testing.expectEqual(@as(?u8, 'l'), p.next().?.opt.opt.short);
    try std.testing.expectEqual(@as(?u8, 'a'), p.next().?.opt.opt.short);

    const m1 = p.next().?.opt;
    try std.testing.expectEqual(@as(?u8, 'n'), m1.opt.short);
    try std.testing.expectEqualStrings("5", m1.value.?);

    const m2 = p.next().?.opt;
    try std.testing.expectEqualStrings("lines", m2.opt.long.?);
    try std.testing.expectEqualStrings("10", m2.value.?);

    const m3 = p.next().?.opt;
    try std.testing.expectEqualStrings("20", m3.value.?);

    const m4 = p.next().?.opt;
    try std.testing.expectEqualStrings("color", m4.opt.long.?);
    try std.testing.expectEqual(@as(?[]const u8, null), m4.value);

    const m5 = p.next().?.opt;
    try std.testing.expectEqualStrings("always", m5.value.?);

    try std.testing.expectEqualStrings("-", p.next().?.positional);
    try std.testing.expectEqualStrings("-x", p.next().?.positional);
    try std.testing.expectEqual(@as(?Item, null), p.next());
}

test "Parser reports unknown options and missing arguments" {
    const opts = [_]Option{
        .{ .short = 'n', .long = "lines", .has_arg = .required },
    };

    const argv = [_][]const u8{ "-z", "--bogus", "-n" };
    var p = Parser.init(&opts, &argv, .{});

    try std.testing.expectEqual(@as(u8, 'z'), p.next().?.unknown_short);
    try std.testing.expectEqualStrings("bogus", p.next().?.unknown_long);
    try std.testing.expectEqualStrings("n", p.next().?.missing_arg);
    try std.testing.expectEqual(@as(?Item, null), p.next());
}
