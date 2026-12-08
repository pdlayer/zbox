const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;

pub const applet: Applet = .{
    .name = "test",
    .summary = "check file types and compare values",
    .run = runTest,
};

pub const lbracket_applet: Applet = .{
    .name = "[",
    .summary = "check file types and compare values",
    .run = runBracket,
};

pub fn runTest(ctx: *Context, args: []const []const u8) u8 {
    return evalEntry(ctx, args);
}

pub fn runBracket(ctx: *Context, args: []const []const u8) u8 {
    if (args.len == 1) {
        if (std.mem.eql(u8, args[0], "--help")) {
            ctx.stdout.writeAll("Usage: [ EXPRESSION ]\nEvaluate conditional expression.\n") catch return 2;
            return 0;
        }
        if (std.mem.eql(u8, args[0], "--version")) {
            ctx.stdout.print("[ (zbox) {s}\n", .{build_options.version}) catch return 2;
            return 0;
        }
    }
    if (args.len == 0 or !std.mem.eql(u8, args[args.len - 1], "]")) {
        ctx.errPrint("missing ']'", .{});
        return 2;
    }
    return evalEntry(ctx, args[0 .. args.len - 1]);
}

fn evalEntry(ctx: *Context, args: []const []const u8) u8 {
    if (args.len == 0) return 1;
    var p: ExprParser = .{ .ctx = ctx, .args = args };
    const val = p.parseOr() catch |err| {
        switch (err) {
            error.SyntaxError => ctx.errPrint("syntax error", .{}),
            error.InvalidInteger => ctx.errPrint("integer expression expected", .{}),
        }
        return 2;
    };
    if (p.pos < p.args.len) {
        ctx.errPrint("extra argument '{s}'", .{p.args[p.pos]});
        return 2;
    }
    return if (val) 0 else 1;
}

const EvalError = error{ SyntaxError, InvalidInteger };

const ExprParser = struct {
    ctx: *Context,
    args: []const []const u8,
    pos: usize = 0,

    fn peek(self: *const ExprParser) ?[]const u8 {
        if (self.pos >= self.args.len) return null;
        return self.args[self.pos];
    }

    fn parseOr(self: *ExprParser) EvalError!bool {
        var left = try self.parseAnd();
        while (self.peek()) |tok| {
            if (!std.mem.eql(u8, tok, "-o")) break;
            self.pos += 1;
            const right = try self.parseAnd();
            left = left or right;
        }
        return left;
    }

    fn parseAnd(self: *ExprParser) EvalError!bool {
        var left = try self.parseNot();
        while (self.peek()) |tok| {
            if (!std.mem.eql(u8, tok, "-a")) break;
            self.pos += 1;
            const right = try self.parseNot();
            left = left and right;
        }
        return left;
    }

    fn parseNot(self: *ExprParser) EvalError!bool {
        if (self.peek()) |tok| {
            if (std.mem.eql(u8, tok, "!") and self.pos + 1 < self.args.len) {
                self.pos += 1;
                return !(try self.parseNot());
            }
        }
        return self.parsePrimary();
    }

    fn parsePrimary(self: *ExprParser) EvalError!bool {
        const tok = self.peek() orelse return error.SyntaxError;

        if (std.mem.eql(u8, tok, "(") and self.pos + 2 < self.args.len) {
            self.pos += 1;
            const inner = try self.parseOr();
            const close = self.peek() orelse return error.SyntaxError;
            if (!std.mem.eql(u8, close, ")")) return error.SyntaxError;
            self.pos += 1;
            return inner;
        }

        // Binary expression: <lhs> <op> <rhs>
        if (self.pos + 2 < self.args.len and isBinaryOp(self.args[self.pos + 1])) {
            const lhs = self.args[self.pos];
            const op = self.args[self.pos + 1];
            const rhs = self.args[self.pos + 2];
            self.pos += 3;
            return evalBinary(self.ctx, lhs, op, rhs);
        }

        // Unary expression: <op> <arg>
        if (self.pos + 1 < self.args.len and isUnaryOp(tok)) {
            const op = tok;
            const arg = self.args[self.pos + 1];
            self.pos += 2;
            return evalUnary(self.ctx, op, arg);
        }

        // Single string truthiness: non-empty string is true.
        self.pos += 1;
        return tok.len > 0;
    }
};

fn isUnaryOp(s: []const u8) bool {
    if (s.len != 2 or s[0] != '-') return false;
    return switch (s[1]) {
        'b', 'c', 'd', 'e', 'f', 'g', 'h', 'k', 'L', 'n', 'p', 'r', 's', 'S', 'u', 'w', 'x', 'z' => true,
        else => false,
    };
}

fn isBinaryOp(s: []const u8) bool {
    const ops = [_][]const u8{
        "=",   "==",  "!=",  "<",   ">",
        "-eq", "-ne", "-lt", "-le", "-gt",
        "-ge", "-nt", "-ot", "-ef",
    };
    for (ops) |op| {
        if (std.mem.eql(u8, s, op)) return true;
    }
    return false;
}

fn evalUnary(ctx: *Context, op: []const u8, arg: []const u8) bool {
    const ch = op[1];
    switch (ch) {
        'z' => return arg.len == 0,
        'n' => return arg.len > 0,
        'L', 'h' => {
            const st = ctx.cwd.statFile(ctx.io, arg, .{ .follow_symlinks = false }) catch return false;
            return st.kind == .sym_link;
        },
        'e' => {
            _ = ctx.cwd.statFile(ctx.io, arg, .{}) catch return false;
            return true;
        },
        'f' => {
            const st = ctx.cwd.statFile(ctx.io, arg, .{}) catch return false;
            return st.kind == .file;
        },
        'd' => {
            const st = ctx.cwd.statFile(ctx.io, arg, .{}) catch return false;
            return st.kind == .directory;
        },
        's' => {
            const st = ctx.cwd.statFile(ctx.io, arg, .{}) catch return false;
            return st.size > 0;
        },
        'p' => {
            const st = ctx.cwd.statFile(ctx.io, arg, .{}) catch return false;
            return st.kind == .named_pipe;
        },
        'S' => {
            const st = ctx.cwd.statFile(ctx.io, arg, .{}) catch return false;
            return st.kind == .unix_domain_socket;
        },
        'b' => {
            const st = ctx.cwd.statFile(ctx.io, arg, .{}) catch return false;
            return st.kind == .block_device;
        },
        'c' => {
            const st = ctx.cwd.statFile(ctx.io, arg, .{}) catch return false;
            return st.kind == .character_device;
        },
        'r' => return accessOk(ctx.cwd.handle, arg, std.posix.R_OK),
        'w' => return accessOk(ctx.cwd.handle, arg, std.posix.W_OK),
        'x' => return accessOk(ctx.cwd.handle, arg, std.posix.X_OK),
        'u' => {
            const st = ctx.cwd.statFile(ctx.io, arg, .{}) catch return false;
            return (@backingInt(st.permissions) & 0o4000) != 0;
        },
        'g' => {
            const st = ctx.cwd.statFile(ctx.io, arg, .{}) catch return false;
            return (@backingInt(st.permissions) & 0o2000) != 0;
        },
        'k' => {
            const st = ctx.cwd.statFile(ctx.io, arg, .{}) catch return false;
            return (@backingInt(st.permissions) & 0o1000) != 0;
        },
        else => return false,
    }
}

fn evalBinary(ctx: *Context, lhs: []const u8, op: []const u8, rhs: []const u8) EvalError!bool {
    if (std.mem.eql(u8, op, "=") or std.mem.eql(u8, op, "==")) return std.mem.eql(u8, lhs, rhs);
    if (std.mem.eql(u8, op, "!=")) return !std.mem.eql(u8, lhs, rhs);
    if (std.mem.eql(u8, op, "<")) return std.mem.order(u8, lhs, rhs) == .lt;
    if (std.mem.eql(u8, op, ">")) return std.mem.order(u8, lhs, rhs) == .gt;

    if (std.mem.eql(u8, op, "-nt")) {
        const s1 = ctx.cwd.statFile(ctx.io, lhs, .{}) catch return false;
        const s2 = ctx.cwd.statFile(ctx.io, rhs, .{}) catch return true;
        return s1.mtime.nanoseconds > s2.mtime.nanoseconds;
    }
    if (std.mem.eql(u8, op, "-ot")) {
        const s1 = ctx.cwd.statFile(ctx.io, lhs, .{}) catch return true;
        const s2 = ctx.cwd.statFile(ctx.io, rhs, .{}) catch return false;
        return s1.mtime.nanoseconds < s2.mtime.nanoseconds;
    }
    if (std.mem.eql(u8, op, "-ef")) {
        const s1 = ctx.cwd.statFile(ctx.io, lhs, .{}) catch return false;
        const s2 = ctx.cwd.statFile(ctx.io, rhs, .{}) catch return false;
        return s1.inode == s2.inode;
    }

    const a = std.fmt.parseInt(i64, std.mem.trim(u8, lhs, " \t"), 10) catch return error.InvalidInteger;
    const b = std.fmt.parseInt(i64, std.mem.trim(u8, rhs, " \t"), 10) catch return error.InvalidInteger;

    if (std.mem.eql(u8, op, "-eq")) return a == b;
    if (std.mem.eql(u8, op, "-ne")) return a != b;
    if (std.mem.eql(u8, op, "-lt")) return a < b;
    if (std.mem.eql(u8, op, "-le")) return a <= b;
    if (std.mem.eql(u8, op, "-gt")) return a > b;
    if (std.mem.eql(u8, op, "-ge")) return a >= b;
    return error.SyntaxError;
}

fn accessOk(dir_fd: std.posix.fd_t, path: []const u8, mode: u32) bool {
    var path_buf: [std.posix.PATH_MAX]u8 = undefined;
    if (path.len >= path_buf.len) return false;
    @memcpy(path_buf[0..path.len], path);
    path_buf[path.len] = 0;
    const path_z: [*:0]const u8 = path_buf[0..path.len :0];

    const rc = if (builtin.os.tag == .linux)
        std.os.linux.faccessat(dir_fd, path_z, mode, 0)
    else
        std.posix.system.faccessat(dir_fd, path_z, @intCast(mode), 0);

    return std.posix.errno(rc) == .SUCCESS;
}

test "test and [ evaluate string, integer, file, and boolean expressions" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "hi" });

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
        .prog_name = "test",
    };

    try std.testing.expectEqual(@as(u8, 0), runTest(&ctx, &.{ "10", "-gt", "2", "-a", "-f", "a.txt" }));
    try std.testing.expectEqual(@as(u8, 1), runTest(&ctx, &.{ "!", "-s", "a.txt" }));
    try std.testing.expectEqual(@as(u8, 0), runBracket(&ctx, &.{ "foo", "=", "foo", "]" }));
    try std.testing.expectEqual(@as(u8, 2), runBracket(&ctx, &.{ "foo", "=", "foo" }));
}
