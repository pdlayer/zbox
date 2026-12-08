const std = @import("std");
const build_options = @import("build_options");
const Context = @import("../../ctx.zig").Context;
const Applet = @import("../../registry.zig").Applet;
const regex_mod = @import("../../regex.zig");

pub const applet: Applet = .{
    .name = "expr",
    .summary = "evaluate expressions",
    .run = run,
};

const help_text =
    \\Usage: expr EXPRESSION
    \\Print the value of EXPRESSION to standard output.
    \\Supports |, &, comparisons, +, -, *, /, %, :, length, substr, index, ( ... ).
    \\
;

const Val = union(enum) {
    int: i64,
    str: []const u8,

    fn isTruthy(self: Val) bool {
        return switch (self) {
            .int => |n| n != 0,
            .str => |s| s.len > 0 and !std.mem.eql(u8, s, "0"),
        };
    }

    fn asInt(self: Val) ?i64 {
        return switch (self) {
            .int => |n| n,
            .str => |s| std.fmt.parseInt(i64, s, 10) catch null,
        };
    }

    fn asStr(self: Val, alloc: std.mem.Allocator) ![]const u8 {
        return switch (self) {
            .str => |s| s,
            .int => |n| std.fmt.allocPrint(alloc, "{d}", .{n}),
        };
    }
};

const ExprErr = error{ SyntaxError, NonInteger, DivByZero, OutOfMemory };

const Parser = struct {
    alloc: std.mem.Allocator,
    args: []const []const u8,
    pos: usize = 0,

    fn peek(self: *const Parser) ?[]const u8 {
        if (self.pos >= self.args.len) return null;
        return self.args[self.pos];
    }

    fn next(self: *Parser) ?[]const u8 {
        const t = self.peek() orelse return null;
        self.pos += 1;
        return t;
    }

    fn parseOr(self: *Parser) ExprErr!Val {
        var left = try self.parseAnd();
        while (self.peek()) |tok| {
            if (!std.mem.eql(u8, tok, "|")) break;
            _ = self.next();
            const right = try self.parseAnd();
            if (!left.isTruthy()) left = right;
        }
        return left;
    }

    fn parseAnd(self: *Parser) ExprErr!Val {
        var left = try self.parseCmp();
        while (self.peek()) |tok| {
            if (!std.mem.eql(u8, tok, "&")) break;
            _ = self.next();
            const right = try self.parseCmp();
            if (!left.isTruthy() or !right.isTruthy()) left = .{ .int = 0 };
        }
        return left;
    }

    fn parseCmp(self: *Parser) ExprErr!Val {
        var left = try self.parseAdd();
        while (self.peek()) |tok| {
            const is_op = std.mem.eql(u8, tok, "=") or std.mem.eql(u8, tok, "!=") or
                std.mem.eql(u8, tok, "<") or std.mem.eql(u8, tok, "<=") or
                std.mem.eql(u8, tok, ">") or std.mem.eql(u8, tok, ">=");
            if (!is_op) break;
            _ = self.next();
            const right = try self.parseAdd();

            const ord: std.math.Order = if (left.asInt()) |li| blk: {
                if (right.asInt()) |ri| break :blk std.math.order(li, ri);
                break :blk std.mem.order(u8, try left.asStr(self.alloc), try right.asStr(self.alloc));
            } else std.mem.order(u8, try left.asStr(self.alloc), try right.asStr(self.alloc));

            const ok = if (std.mem.eql(u8, tok, "="))
                ord == .eq
            else if (std.mem.eql(u8, tok, "!="))
                ord != .eq
            else if (std.mem.eql(u8, tok, "<"))
                ord == .lt
            else if (std.mem.eql(u8, tok, "<="))
                ord != .gt
            else if (std.mem.eql(u8, tok, ">"))
                ord == .gt
            else
                ord != .lt;
            left = .{ .int = if (ok) 1 else 0 };
        }
        return left;
    }

    fn parseAdd(self: *Parser) ExprErr!Val {
        var left = try self.parseMul();
        while (self.peek()) |tok| {
            if (!std.mem.eql(u8, tok, "+") and !std.mem.eql(u8, tok, "-")) break;
            _ = self.next();
            const right = try self.parseMul();
            const a = left.asInt() orelse return error.NonInteger;
            const b = right.asInt() orelse return error.NonInteger;
            left = .{ .int = if (tok[0] == '+') a +% b else a -% b };
        }
        return left;
    }

    fn parseMul(self: *Parser) ExprErr!Val {
        var left = try self.parseMatch();
        while (self.peek()) |tok| {
            if (!std.mem.eql(u8, tok, "*") and !std.mem.eql(u8, tok, "/") and !std.mem.eql(u8, tok, "%")) break;
            _ = self.next();
            const right = try self.parseMatch();
            const a = left.asInt() orelse return error.NonInteger;
            const b = right.asInt() orelse return error.NonInteger;
            if (tok[0] == '*') {
                left = .{ .int = a *% b };
            } else {
                if (b == 0) return error.DivByZero;
                left = .{ .int = if (tok[0] == '/') @divTrunc(a, b) else @rem(a, b) };
            }
        }
        return left;
    }

    fn parseMatch(self: *Parser) ExprErr!Val {
        var left = try self.parsePrimary();
        while (self.peek()) |tok| {
            if (!std.mem.eql(u8, tok, ":")) break;
            _ = self.next();
            const right = try self.parsePrimary();
            const s = try left.asStr(self.alloc);
            const raw_pat = try right.asStr(self.alloc);
            // POSIX expr ':' is implicitly anchored at start of string (BRE).
            const anchored = try std.fmt.allocPrint(self.alloc, "^{s}", .{raw_pat});
            var re = regex_mod.Regex.compile(self.alloc, anchored, .{ .extended = false }) catch return error.SyntaxError;
            defer re.deinit(self.alloc);

            const m_opt = re.find(self.alloc, s) catch return error.SyntaxError;
            if (re.num_groups > 1) {
                if (m_opt) |m| {
                    if (m.groups[1]) |g| {
                        left = .{ .str = s[g.start..g.end] };
                    } else {
                        left = .{ .str = "" };
                    }
                } else {
                    left = .{ .str = "" };
                }
            } else {
                left = .{ .int = if (m_opt) |m| @intCast(m.end - m.start) else 0 };
            }
        }
        return left;
    }

    fn parsePrimary(self: *Parser) ExprErr!Val {
        const tok = self.next() orelse return error.SyntaxError;
        if (std.mem.eql(u8, tok, "(")) {
            const v = try self.parseOr();
            const close = self.next() orelse return error.SyntaxError;
            if (!std.mem.eql(u8, close, ")")) return error.SyntaxError;
            return v;
        }
        if (std.mem.eql(u8, tok, "length")) {
            const v = try self.parsePrimary();
            const s = try v.asStr(self.alloc);
            return .{ .int = @intCast(s.len) };
        }
        if (std.mem.eql(u8, tok, "substr")) {
            const sv = try self.parsePrimary();
            const pv = try self.parsePrimary();
            const lv = try self.parsePrimary();
            const s = try sv.asStr(self.alloc);
            const pos1 = pv.asInt() orelse return error.NonInteger;
            const len = lv.asInt() orelse return error.NonInteger;
            if (pos1 < 1 or len <= 0 or @as(usize, @intCast(pos1 - 1)) >= s.len) return .{ .str = "" };
            const start: usize = @intCast(pos1 - 1);
            const end = @min(s.len, start + @as(usize, @intCast(len)));
            return .{ .str = s[start..end] };
        }
        if (std.mem.eql(u8, tok, "index")) {
            const sv = try self.parsePrimary();
            const cv = try self.parsePrimary();
            const s = try sv.asStr(self.alloc);
            const chars = try cv.asStr(self.alloc);
            for (s, 0..) |ch, i| {
                if (std.mem.indexOfScalar(u8, chars, ch) != null) {
                    return .{ .int = @intCast(i + 1) };
                }
            }
            return .{ .int = 0 };
        }
        return .{ .str = tok };
    }
};

pub fn run(ctx: *Context, args: []const []const u8) u8 {
    if (args.len == 0) {
        ctx.errPrint("missing operand", .{});
        return 2;
    }
    if (args.len == 1) {
        if (std.mem.eql(u8, args[0], "--help")) {
            ctx.stdout.writeAll(help_text) catch return 2;
            return 0;
        }
        if (std.mem.eql(u8, args[0], "--version")) {
            ctx.stdout.print("expr (zbox) {s}\n", .{build_options.version}) catch return 2;
            return 0;
        }
    }

    var arena = std.heap.ArenaAllocator.init(ctx.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var p: Parser = .{ .alloc = alloc, .args = args };
    const val = p.parseOr() catch |err| {
        switch (err) {
            error.SyntaxError => ctx.errPrint("syntax error", .{}),
            error.NonInteger => ctx.errPrint("non-integer argument", .{}),
            error.DivByZero => ctx.errPrint("division by zero", .{}),
            error.OutOfMemory => ctx.errPrint("out of memory", .{}),
        }
        return 2;
    };
    if (p.pos < p.args.len) {
        ctx.errPrint("syntax error: unexpected argument '{s}'", .{p.args[p.pos]});
        return 2;
    }

    const s = val.asStr(alloc) catch return 2;
    ctx.stdout.print("{s}\n", .{s}) catch return 2;
    return if (val.isTruthy()) 0 else 1;
}

test "expr evaluates arithmetic, comparisons, and : regex" {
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
        .prog_name = "expr",
    };

    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "2", "+", "3", "*", "4" }));
    try std.testing.expectEqualStrings("14\n", out_w.written());

    out_w.clearRetainingCapacity();
    try std.testing.expectEqual(@as(u8, 0), run(&ctx, &.{ "hello123", ":", "hello\\([0-9]*\\)" }));
    try std.testing.expectEqualStrings("123\n", out_w.written());
}
